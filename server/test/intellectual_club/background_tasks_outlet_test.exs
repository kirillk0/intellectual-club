defmodule IntellectualClub.BackgroundTasksOutletTest do
  @moduledoc """
  Background tasks executed by an outlet runner: launch and start
  acknowledgement, paged snapshots, cancellation races and reconciliation after
  reconnects, runtime restarts and reaper sweeps. The test plays the runner
  (see `IntellectualClub.OutletBackgroundFixtures`).
  """

  use IntellectualClub.DataCase, async: false

  import IntellectualClub.OutletBackgroundFixtures

  import IntellectualClub.OutletRunnerHelpers,
    only: [complete_outlet_call!: 4, wait_for_pending_operations!: 2]

  import IntellectualClub.SubagentFixtures

  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.Reaper
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Outlets.Runtime
  alias IntellectualClub.Tools.Executor
  alias IntellectualClub.Tools.Drivers.Outlet

  require Ash.Query

  setup do
    Runtime.reset!()
    on_exit(&Runtime.reset!/0)
    %{user: actor} = user_fixture()
    %{actor: actor, tool_instance: create_outlet_tool_instance!(actor)}
  end

  describe "launch" do
    test "offline launch fails with a not_started outcome", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task_id = launch_background!(actor, tool_instance, "echo offline")
      task = wait_for_task_status(task_id, actor.id, :failed)

      assert task.error["code"] == "outlet_offline"
      assert task.error["outcome"] == "not_started"

      assert {:ok, snapshot} = BackgroundTasks.snapshot(task_id, nil, actor.id)
      assert snapshot["status"] == "failed"
      assert snapshot["error"]["code"] == "outlet_offline"
      assert snapshot["error"]["outcome"] == "not_started"
    end

    test "launch returns a UUID before background_start completes in the same runner session", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-immediate", "session-immediate")
      task_id = launch_background!(actor, tool_instance, "echo immediate")

      assert Ecto.UUID.cast(task_id) == {:ok, task_id}

      start_call = wait_for_control_call!(tool_instance, runner, "background_start")
      assert start_call.background_task_id == task_id
      assert start_call.function == "run_command"
      assert start_call.arguments == %{"command" => "echo immediate"}
      assert start_call.context.user_id == actor.id
      assert start_call.context.root_chat_id == start_call.context.chat_id

      complete_background_call!(tool_instance, runner, start_call, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" => [],
        "next_cursor" => "0"
      })

      wait_for_worker_exit(task_id)
      task = wait_for_task_status(task_id, actor.id, :running)

      assert task.runner_ref["runner_id"] == runner["runner_id"]
      assert task.runner_ref["runner_session_id"] == runner["runner_session_id"]
      assert task.runner_ref["start_acknowledged"] == true

      Runtime.reset!()
      reconnected = connect_runner!(tool_instance, "runner-immediate", "session-immediate")
      status_call = wait_for_control_call!(tool_instance, reconnected, "background_status")

      assert status_call.background_task_id == task_id
      assert status_call.context == start_call.context

      complete_background_call!(tool_instance, reconnected, status_call, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{"text" => "done", "raw" => %{}, "media" => [], "artifacts" => []}
      })

      _completed = wait_for_task_status(task_id, actor.id, :completed)
    end

    test "runtime restart after dispatch keeps the start unacknowledged and replays the same task",
         %{actor: actor, tool_instance: tool_instance} do
      runner = connect_runner!(tool_instance, "runner-runtime-restart", "session-runtime-restart")

      task_id = launch_background!(actor, tool_instance, "echo after runtime restart")
      accepted_start = wait_for_control_call!(tool_instance, runner, "background_start")

      assert accepted_start.background_task_id == task_id
      assert accepted_start.function == "run_command"
      assert accepted_start.arguments == %{"command" => "echo after runtime restart"}

      on_exit(&ensure_outlet_runtime_started/0)

      assert :ok =
               Supervisor.terminate_child(
                 IntellectualClub.Supervisor,
                 IntellectualClub.Outlets.Runtime
               )

      wait_for_worker_exit(task_id)
      task = wait_for_task_status(task_id, actor.id, :running)

      assert task.runner_ref["runner_id"] == runner["runner_id"]
      assert task.runner_ref["runner_session_id"] == runner["runner_session_id"]
      refute task.runner_ref["start_acknowledged"]
      refute task.error

      assert {:ok, _runtime_pid} =
               Supervisor.restart_child(
                 IntellectualClub.Supervisor,
                 IntellectualClub.Outlets.Runtime
               )

      reconnected =
        connect_runner!(
          tool_instance,
          "runner-runtime-restart",
          "session-runtime-restart"
        )

      replayed_start = wait_for_control_call!(tool_instance, reconnected, "background_start")

      assert replayed_start.call_id != accepted_start.call_id
      assert replayed_start.background_task_id == accepted_start.background_task_id
      assert replayed_start.function == accepted_start.function
      assert replayed_start.arguments == accepted_start.arguments
      assert replayed_start.context == accepted_start.context

      complete_background_call!(tool_instance, reconnected, replayed_start, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{
          "text" => "replayed after runtime restart",
          "raw" => %{},
          "media" => [],
          "artifacts" => []
        }
      })

      completed = wait_for_task_status(task_id, actor.id, :completed)
      assert completed.result["text"] == "replayed after runtime restart"
    end

    test "executor routes an enabled wrapper through stored background metadata", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      _wrapper =
        create_tool_function!(actor, tool_instance,
          name: "command_later",
          description: "Run a command in the background.",
          parameters_schema: %{"type" => "object"},
          enabled: true,
          execution_mode: :background,
          target_function_name: "run_command"
        )

      source = create_source_tool_call!(actor)

      context = tool_call_context(source, actor, root_chat_id: source.chat.id)

      runner = connect_runner!(tool_instance, "runner-metadata", "session-metadata")

      launch =
        Executor.execute_llm_tool(
          %{"outlet" => tool_instance},
          "outlet__command_later",
          %{"command" => "echo metadata"},
          context
        )

      task_id = launch.raw["background_task_id"]
      assert Ecto.UUID.cast(task_id) == {:ok, task_id}
      assert launch.raw["kind"] == "outlet_function"

      start_call = wait_for_control_call!(tool_instance, runner, "background_start")
      assert start_call.background_task_id == task_id
      assert start_call.function == "run_command"
      refute start_call.function == "command_later"

      complete_background_call!(tool_instance, runner, start_call, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{"text" => "done", "raw" => %{}, "media" => [], "artifacts" => []}
      })

      _completed = wait_for_task_status(task_id, actor.id, :completed)
    end

    test "background wrapper metadata fails closed instead of invoking the wrapper directly", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      wrapper =
        create_tool_function!(actor, tool_instance,
          name: "broken_background",
          description: "Broken background metadata.",
          parameters_schema: %{"type" => "object"},
          enabled: true,
          execution_mode: :direct
        )

      # Simulate legacy or externally corrupted metadata that predates validation.
      {1, nil} =
        IntellectualClub.Repo.update_all(
          from(function in "tool_functions", where: function.id == ^wrapper.id),
          set: [execution_mode: "background", target_function_name: nil]
        )

      source = create_source_tool_call!(actor)

      context = tool_call_context(source, actor, root_chat_id: source.chat.id)

      result =
        Executor.execute_llm_tool(
          %{"outlet" => tool_instance},
          "outlet__broken_background",
          %{"command" => "echo must-not-run"},
          context
        )

      assert result.raw["isError"] == true
      assert result.raw["code"] == "invalid_background_function_metadata"
      assert result.text =~ "no valid target function metadata"

      assert [] ==
               BackgroundTask
               |> Ash.Query.filter(source_tool_call_item_id == ^source.item.id)
               |> Ash.read!(actor: actor)
    end
  end

  describe "snapshot" do
    test "a status reply after source deletion cannot publish the runner's output", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "snapshot-runner", "snapshot-session")
      id = start_running_background!(actor, tool_instance, runner, "echo private")
      task = Ash.get!(BackgroundTask, id, actor: actor)
      snapshot = Task.async(fn -> BackgroundTasks.snapshot(id, nil, actor.id) end)
      status = wait_for_control_call!(tool_instance, runner, "background_status")

      Ash.get!(ChatMessageItem, task.source_tool_call_item_id, actor: actor)
      |> Ash.destroy!(actor: actor)

      complete_background_call!(tool_instance, runner, status, %{
        "background_task_id" => id,
        "status" => "completed",
        "progress" => [%{"text" => "private output"}],
        "result" => %{"text" => "private output"}
      })

      assert {:error, :not_found} = Task.await(snapshot)
    end

    for invalidation <- [:cancel, :delete] do
      @tag invalidation: invalidation
      test "a late task_not_found after #{invalidation} cannot replay an unacknowledged start", %{
        actor: actor,
        tool_instance: tool_instance,
        invalidation: invalidation
      } do
        runner = connect_runner!(tool_instance, "snapshot-runner", "snapshot-session")

        id = launch_background!(actor, tool_instance, "echo once")
        original_start = wait_for_control_call!(tool_instance, runner, "background_start")
        assert original_start.background_task_id == id
        task = Ash.get!(BackgroundTask, id, actor: actor)

        snapshot = Task.async(fn -> BackgroundTasks.snapshot(task.id, nil, actor.id) end)
        status = wait_for_control_call!(tool_instance, runner, "background_status")

        case invalidation do
          :cancel ->
            request_cancel!(task, actor)

          :delete ->
            Ash.get!(ChatMessageItem, task.source_tool_call_item_id, actor: actor)
            |> Ash.destroy!(actor: actor)
        end

        complete_outlet_call!(tool_instance, runner, status, %{
          "status" => "error",
          "error_text" => "background task not found: #{task.id}"
        })

        case invalidation do
          :cancel ->
            assert {:ok, %{"status" => "running", "cancel_requested" => true}} =
                     Task.await(snapshot)

          :delete ->
            assert {:error, :not_found} = Task.await(snapshot)
        end

        assert :keep = Outlet.recover_background(task)
        assert {:ok, %{tasks: []}} = Runtime.poll(tool_instance, runner)

        complete_background_call!(tool_instance, runner, original_start, %{
          "background_task_id" => id,
          "status" => "running"
        })

        wait_for_worker_exit(id)
      end
    end

    test "snapshot forwards the cursor and persists a terminal result", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-progress", "session-progress")

      task_id =
        start_running_background!(actor, tool_instance, runner, "printf progress")

      first_check = Task.async(fn -> BackgroundTasks.snapshot(task_id, nil, actor.id) end)
      first_status = wait_for_control_call!(tool_instance, runner, "background_status")
      assert first_status.background_task_id == task_id
      refute Map.has_key?(first_status, :cursor)

      complete_background_call!(tool_instance, runner, first_status, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" => [
          %{"cursor" => "1", "type" => "stdout", "text" => "first\n"}
        ],
        "next_cursor" => "1"
      })

      assert {:ok, first_snapshot} = Task.await(first_check, 5_000)
      assert first_snapshot["status"] == "running"
      assert first_snapshot["next_cursor"] == "1"

      assert first_snapshot["progress"] == [
               %{"cursor" => "1", "type" => "stdout", "text" => "first\n"}
             ]

      second_check = Task.async(fn -> BackgroundTasks.snapshot(task_id, "1", actor.id) end)
      second_status = wait_for_control_call!(tool_instance, runner, "background_status")
      assert second_status.background_task_id == task_id
      assert second_status.cursor == "1"

      result = %{
        "text" => "finished",
        "raw" => %{"exit_code" => 0},
        "media" => [],
        "artifacts" => []
      }

      complete_background_call!(tool_instance, runner, second_status, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [
          %{"cursor" => "2", "type" => "stdout", "text" => "done\n"}
        ],
        "next_cursor" => "2",
        "result" => result
      })

      assert {:ok, terminal_snapshot} = Task.await(second_check, 5_000)
      assert terminal_snapshot["status"] == "completed"
      assert terminal_snapshot["next_cursor"] == "2"

      assert terminal_snapshot["progress"] == [
               %{"cursor" => "2", "type" => "stdout", "text" => "done\n"}
             ]

      Runtime.reset!()

      assert {:ok, persisted_snapshot} = BackgroundTasks.snapshot(task_id, "2", actor.id)
      assert persisted_snapshot["status"] == "completed"
      assert persisted_snapshot["result"] == result
      assert persisted_snapshot["status_detail"] == "outlet_unavailable"
      assert persisted_snapshot["next_cursor"] == "2"
    end

    for field <- ["media", "artifacts"], layer <- [:envelope, :result] do
      path = if layer == :result, do: ["result_raw", "result", field], else: ["result_" <> field]

      test "#{field} in the #{layer} fails the task without storing the attachment", %{
        actor: actor,
        tool_instance: tool_instance
      } do
        runner = connect_runner!(tool_instance, "runner-files", "session-files")
        task_id = start_running_background!(actor, tool_instance, runner, "produce output")
        check = Task.async(fn -> BackgroundTasks.snapshot(task_id, nil, actor.id) end)
        call = wait_for_control_call!(tool_instance, runner, "background_status")

        result = %{
          "background_task_id" => task_id,
          "status" => "completed",
          "result" => %{"text" => "done"}
        }

        payload = put_in(%{"result_raw" => result}, unquote(path), [%{"file_id" => 42}])
        complete_outlet_call!(tool_instance, runner, call, payload)

        assert {:ok, snapshot} = Task.await(check, 5_000)
        assert snapshot["status"] == "failed"
        assert snapshot["error"]["code"] == "outlet_background_attachments_not_supported"
        assert is_nil(snapshot["result"])
        assert {:ok, %{status: :failed, result: nil}} = load_owned_task(task_id, actor.id)
      end
    end

    test "snapshot pages split progress and injects missing entry cursors", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-paged-progress", "session-paged-progress")

      task_id =
        start_running_background!(actor, tool_instance, runner, "printf paged-progress")

      chunk = String.duplicate("x", 12_000)
      first_check = Task.async(fn -> BackgroundTasks.snapshot(task_id, nil, actor.id) end)
      first_status = wait_for_control_call!(tool_instance, runner, "background_status")

      complete_background_call!(tool_instance, runner, first_status, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" =>
          Enum.map(1..5, fn index ->
            %{"type" => "stdout", "text" => chunk <> Integer.to_string(index)}
          end),
        "next_cursor" => "5"
      })

      assert {:ok, first_snapshot} = Task.await(first_check, 5_000)
      assert first_snapshot["next_cursor"] == "3"
      assert Enum.map(first_snapshot["progress"], & &1["cursor"]) == ["1", "2", "3"]

      second_check = Task.async(fn -> BackgroundTasks.snapshot(task_id, "3", actor.id) end)
      second_status = wait_for_control_call!(tool_instance, runner, "background_status")
      assert second_status.cursor == "3"

      complete_background_call!(tool_instance, runner, second_status, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" =>
          Enum.map(4..5, fn index ->
            %{"type" => "stdout", "text" => chunk <> Integer.to_string(index)}
          end),
        "next_cursor" => "5"
      })

      assert {:ok, second_snapshot} = Task.await(second_check, 5_000)
      assert second_snapshot["next_cursor"] == "5"
      assert Enum.map(second_snapshot["progress"], & &1["cursor"]) == ["4", "5"]
    end

    test "first check after durable completion still pages terminal outlet progress", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner =
        connect_runner!(tool_instance, "runner-terminal-progress", "session-terminal-progress")

      task_id = start_running_background!(actor, tool_instance, runner, "printf terminal")
      {:ok, task} = load_owned_task(task_id, actor.id)

      durable_result = %{
        "text" => "durable result",
        "raw" => %{"exit_code" => 0},
        "media" => [],
        "artifacts" => []
      }

      assert {:ok, %{status: :completed}} = BackgroundTasks.mark_completed(task, durable_result)

      check = Task.async(fn -> BackgroundTasks.snapshot(task_id, "0", actor.id) end)
      status_call = wait_for_control_call!(tool_instance, runner, "background_status")

      complete_background_call!(tool_instance, runner, status_call, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [
          %{"cursor" => "1", "type" => "stdout", "text" => "terminal chunk\n"}
        ],
        "next_cursor" => "1",
        "result" => %{"text" => "stale runner result", "raw" => %{}}
      })

      assert {:ok, snapshot} = Task.await(check, 5_000)
      assert snapshot["status"] == "completed"
      assert snapshot["result"] == durable_result
      assert snapshot["next_cursor"] == "1"

      assert snapshot["progress"] == [
               %{"cursor" => "1", "type" => "stdout", "text" => "terminal chunk\n"}
             ]
    end
  end

  describe "cancel" do
    test "deletion stops an unacknowledged start in its session without granting access or keeping its result",
         %{
           actor: actor,
           tool_instance: tool_instance
         } do
      runner = connect_runner!(tool_instance, "deletion-runner", "original-session")
      id = launch_background!(actor, tool_instance, "private command")
      start = wait_for_control_call!(tool_instance, runner, "background_start")
      assert start.background_task_id == id
      task = Ash.get!(BackgroundTask, id, actor: actor)
      ref = BackgroundTasks.deletion_cancel_ref(task)
      [{worker, _}] = Registry.lookup(IntellectualClub.BackgroundTasks.ProcessRegistry, id)
      %{execution_task: %{pid: execution}} = :sys.get_state(worker)
      worker_down = Process.monitor(worker)
      execution_down = Process.monitor(execution)

      Ash.get!(ChatMessageItem, task.source_tool_call_item_id, actor: actor)
      |> Ash.destroy!(actor: actor)

      assert {:error, :not_found} = BackgroundTasks.fetch_internal(id)
      cancel = Task.async(fn -> BackgroundTasks.cancel_deleted_task(ref) end)
      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")
      assert cancel_call.background_task_id == id
      assert cancel_call.arguments == %{}
      refute Map.has_key?(cancel_call, :context)
      assert_receive {:DOWN, ^execution_down, :process, ^execution, _}, 2_000
      assert_receive {:DOWN, ^worker_down, :process, ^worker, :normal}, 2_000

      complete_background_call!(tool_instance, runner, cancel_call, %{
        "background_task_id" => id,
        "status" => "completed",
        "result" => %{"text" => "private output"}
      })

      assert :ok = Task.await(cancel)
      assert_missing!(BackgroundTask, id, actor)
      assert {:error, :not_found} = BackgroundTasks.append_event(task, :stdout, "late output")
      assert {:error, :not_found} = BackgroundTasks.mark_completed(task, %{text: "late result"})

      Runtime.reset!()
      replacement = connect_runner!(tool_instance, "deletion-runner", "replacement-session")
      assert :ok = BackgroundTasks.cancel_deleted_task(ref)
      assert {:ok, %{tasks: []}} = Runtime.poll(tool_instance, replacement)
    end

    test "cancel preserves a runner completion that won the race", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner =
        connect_runner!(tool_instance, "runner-cancel-completed", "session-cancel-completed")

      task_id = start_running_background!(actor, tool_instance, runner, "echo completed")

      cancel = Task.async(fn -> BackgroundTasks.cancel(task_id, actor.id) end)
      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")

      result = %{
        "text" => "already completed",
        "raw" => %{"exit_code" => 0},
        "media" => [],
        "artifacts" => []
      }

      complete_background_call!(tool_instance, runner, cancel_call, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => result
      })

      terminal_status = wait_for_control_call!(tool_instance, runner, "background_status")

      complete_background_call!(tool_instance, runner, terminal_status, %{
        "background_task_id" => task_id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => result
      })

      assert {:ok, snapshot} = Task.await(cancel, 5_000)
      assert snapshot["status"] == "completed"
      assert snapshot["cancel_requested"] == true
      assert snapshot["result"] == result
    end

    test "unbound outlet task reports local state and can be canceled without remote status", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      _runner = connect_runner!(tool_instance, "runner-unbound", "session-unbound")

      task = create_outlet_background_task!(actor, tool_instance, %{status: :running})

      assert {:ok, snapshot} = BackgroundTasks.snapshot(task.id, "opaque", actor.id)
      assert snapshot["status"] == "running"
      assert snapshot["status_detail"] == "outlet_starting"
      assert snapshot["progress"] == []
      assert snapshot["next_cursor"] == "opaque"

      assert {:ok, canceled} = BackgroundTasks.cancel(task.id, actor.id)
      assert canceled["status"] == "canceled"
    end

    test "cancel propagates a failure to persist an expired terminal outcome", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner =
        connect_runner!(tool_instance, "runner-cancel-persist", "session-cancel-persist")

      persisted =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          started_at: DateTime.utc_now(),
          runner_ref: %{
            "runner_id" => "runner-cancel-persist",
            "runner_session_id" => "session-cancel-persist",
            "start_acknowledged" => true
          }
        })

      missing = %{persisted | id: Ecto.UUID.generate()}
      cancel = Task.async(fn -> Outlet.cancel_background(missing) end)
      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => cancel_call.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" =>
                   "outlet_task_expired: background task #{missing.id} expired and cannot be restarted in this runner session"
               })

      assert {:error, :not_found} = Task.await(cancel, 5_000)
    end

    test "queued unacknowledged cancel treats runner task_not_found as safe cancellation", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :queued,
          runner_ref: %{
            "runner_id" => "runner-cancel-before-start",
            "runner_session_id" => "session-cancel-before-start"
          }
        })
        |> request_cancel!(actor)

      runner =
        connect_runner!(
          tool_instance,
          "runner-cancel-before-start",
          "session-cancel-before-start"
        )

      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => cancel_call.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" => "background task not found: #{task.id}"
               })

      canceled = wait_for_task_status(task.id, actor.id, :canceled)
      assert canceled.cancel_requested == true
      refute canceled.error
    end

    test "offline cancel remains requested until reconnect acknowledges background_cancel", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-cancel", "session-cancel")

      task_id = start_running_background!(actor, tool_instance, runner, "sleep forever")

      Runtime.reset!()
      # The runner is offline: only the timeout outcome matters, not its production length.
      put_app_env(:outlet_background_control_timeout_ms, 200)

      assert {:ok, requested_snapshot} = BackgroundTasks.cancel(task_id, actor.id)
      assert requested_snapshot["status"] == "running"
      assert requested_snapshot["cancel_requested"] == true

      requested = wait_for_task_status(task_id, actor.id, :running)
      assert requested.cancel_requested == true

      reconnected = connect_runner!(tool_instance, "runner-cancel", "session-cancel")
      cancel_call = wait_for_control_call!(tool_instance, reconnected, "background_cancel")

      assert cancel_call.background_task_id == task_id
      assert cancel_call.cursor == "0"

      assert cancel_call.context == %{
               chat_id: requested.execution_context["chat_id"],
               root_chat_id: requested.execution_context["root_chat_id"],
               user_id: actor.id
             }

      complete_background_call!(tool_instance, reconnected, cancel_call, %{
        "background_task_id" => task_id,
        "status" => "canceled",
        "progress" => [],
        "next_cursor" => "0"
      })

      canceled = wait_for_task_status(task_id, actor.id, :canceled)
      assert canceled.cancel_requested == true

      assert {:ok, canceled_snapshot} = BackgroundTasks.snapshot(task_id, nil, actor.id)
      assert canceled_snapshot["status"] == "canceled"
      assert canceled_snapshot["cancel_requested"] == true
    end

    test "reconnect fails an acknowledged cancel when the runner lost the task", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          started_at: DateTime.utc_now(),
          runner_ref: %{
            "runner_id" => "runner-cancel-missing",
            "runner_session_id" => "session-cancel-missing",
            "start_acknowledged" => true
          }
        })
        |> request_cancel!(actor)

      runner =
        connect_runner!(tool_instance, "runner-cancel-missing", "session-cancel-missing")

      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => cancel_call.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" => "background task not found: #{task.id}"
               })

      failed = wait_for_task_status(task.id, actor.id, :failed)
      assert failed.cancel_requested == true
      assert failed.error["code"] == "outlet_task_not_found"
      assert failed.error["outcome"] == "unknown"
    end
  end

  describe "reconnect and recovery" do
    test "reconnecting the same runner session replays background_start with the same UUID", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      _runner = connect_runner!(tool_instance, "runner-replay", "session-replay")

      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          started_at: DateTime.utc_now(),
          runner_ref: %{
            "runner_id" => "runner-replay",
            "runner_session_id" => "session-replay"
          }
        })

      Runtime.reset!()
      reconnected = connect_runner!(tool_instance, "runner-replay", "session-replay")

      replay = wait_for_control_call!(tool_instance, reconnected, "background_start")
      assert replay.background_task_id == task.id
      assert replay.function == "run_command"
      assert replay.arguments == task.arguments

      assert replay.context == %{
               chat_id: task.execution_context["chat_id"],
               root_chat_id: task.execution_context["root_chat_id"],
               user_id: actor.id
             }

      complete_background_call!(tool_instance, reconnected, replay, %{
        "background_task_id" => task.id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{"text" => "replayed", "raw" => %{}, "media" => [], "artifacts" => []}
      })

      completed = wait_for_task_status(task.id, actor.id, :completed)
      assert completed.result["text"] == "replayed"
    end

    test "reconnecting with a new runner session fails the task with an unknown outcome", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-replaced", "session-original")

      task_id = start_running_background!(actor, tool_instance, runner, "echo replaced")

      Runtime.reset!()
      _reconnected = connect_runner!(tool_instance, "runner-replaced", "session-new")

      task = wait_for_task_status(task_id, actor.id, :failed)
      assert task.error["code"] == "outlet_runner_restarted"
      assert task.error["outcome"] == "unknown"

      assert {:ok, snapshot} = BackgroundTasks.snapshot(task_id, nil, actor.id)
      assert snapshot["status"] == "failed"
      assert snapshot["error"]["code"] == "outlet_runner_restarted"
      assert snapshot["error"]["outcome"] == "unknown"
    end

    test "status racing an unacknowledged start replays the start instead of failing the envelope",
         %{actor: actor, tool_instance: tool_instance} do
      runner =
        connect_runner!(tool_instance, "runner-start-status-race", "session-start-status-race")

      task_id = launch_background!(actor, tool_instance, "echo race")

      wait_for_pending_operations!(tool_instance.id, ["background_start"])
      check = Task.async(fn -> BackgroundTasks.snapshot(task_id, nil, actor.id) end)

      wait_for_pending_operations!(tool_instance.id, ["background_start", "background_status"])

      assert {:ok, %{tasks: controls}} =
               Runtime.poll(
                 tool_instance,
                 Map.merge(runner, %{"control_capacity" => 2, "max_wait_seconds" => 0})
               )

      assert Enum.sort(Enum.map(controls, & &1.operation)) == [
               "background_start",
               "background_status"
             ]

      original_start = Enum.find(controls, &(&1.operation == "background_start"))
      early_status = Enum.find(controls, &(&1.operation == "background_status"))

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => early_status.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" => "background task not found: #{task_id}"
               })

      replayed_start = wait_for_control_call!(tool_instance, runner, "background_start")
      assert replayed_start.call_id != original_start.call_id
      assert replayed_start.background_task_id == task_id
      assert replayed_start.arguments == %{"command" => "echo race"}

      complete_background_call!(tool_instance, runner, original_start, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" => [],
        "next_cursor" => "0"
      })

      complete_background_call!(tool_instance, runner, replayed_start, %{
        "background_task_id" => task_id,
        "status" => "running",
        "progress" => [],
        "next_cursor" => "0"
      })

      assert {:ok, snapshot} = Task.await(check, 5_000)
      assert snapshot["status"] == "running"
      refute snapshot["error"]

      wait_for_worker_exit(task_id)
      task = wait_for_task_status(task_id, actor.id, :running)
      assert task.runner_ref["start_acknowledged"] == true
    end

    test "queued outlet recovery waits offline and starts after a runner connects", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task = create_outlet_background_task!(actor, tool_instance, %{status: :queued})

      assert :ok = BackgroundTasks.recover()
      Process.sleep(50)

      assert {:ok, %{status: :queued}} = load_owned_task(task.id, actor.id)
      assert Registry.lookup(IntellectualClub.BackgroundTasks.ProcessRegistry, task.id) == []

      runner = connect_runner!(tool_instance, "runner-queued", "session-queued")
      start_call = wait_for_control_call!(tool_instance, runner, "background_start")

      assert start_call.background_task_id == task.id
      assert start_call.function == "run_command"

      complete_background_call!(tool_instance, runner, start_call, %{
        "background_task_id" => task.id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{"text" => "queued", "raw" => %{}, "media" => [], "artifacts" => []}
      })

      _completed = wait_for_task_status(task.id, actor.id, :completed)
    end

    test "live reaper starts a lost queued outlet worker when its runner is online", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-live-reaper", "session-live-reaper")
      task = create_outlet_background_task!(actor, tool_instance, %{status: :queued})

      assert :ok = Reaper.sweep()

      start_call = wait_for_control_call!(tool_instance, runner, "background_start")
      assert start_call.background_task_id == task.id
      assert start_call.function == "run_command"

      complete_background_call!(tool_instance, runner, start_call, %{
        "background_task_id" => task.id,
        "status" => "completed",
        "progress" => [],
        "next_cursor" => "0",
        "result" => %{"text" => "reaped", "raw" => %{}, "media" => [], "artifacts" => []}
      })

      completed = wait_for_task_status(task.id, actor.id, :completed)
      assert completed.result["text"] == "reaped"
    end

    test "checker fails an active outlet envelope after its tool instance is deleted", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          runner_ref: %{
            "runner_id" => "deleted-runner",
            "runner_session_id" => "deleted-session",
            "start_acknowledged" => true
          }
        })

      assert :ok = Ash.destroy!(tool_instance, actor: actor)

      assert {:ok, snapshot} = BackgroundTasks.snapshot(task.id, nil, actor.id)
      assert snapshot["status"] == "failed"
      assert snapshot["error"]["code"] == "tool_instance_not_found"
      assert snapshot["error"]["outcome"] == "unknown"
    end

    test "expired runner tombstone fails the durable envelope without replay", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner = connect_runner!(tool_instance, "runner-expired", "session-expired")
      task_id = start_running_background!(actor, tool_instance, runner, "echo expired")

      check = Task.async(fn -> BackgroundTasks.snapshot(task_id, nil, actor.id) end)
      status_call = wait_for_control_call!(tool_instance, runner, "background_status")

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => status_call.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" =>
                   "outlet_task_expired: background task #{task_id} expired and cannot be restarted in this runner session"
               })

      assert {:ok, snapshot} = Task.await(check, 5_000)
      assert snapshot["status"] == "failed"
      assert snapshot["error"]["code"] == "outlet_task_expired"
      assert snapshot["error"]["outcome"] == "unknown"
    end

    test "live reaper turns an expired cancel into a terminal unknown failure", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      runner =
        connect_runner!(tool_instance, "runner-cancel-expired", "session-cancel-expired")

      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          started_at: DateTime.utc_now(),
          runner_ref: %{
            "runner_id" => "runner-cancel-expired",
            "runner_session_id" => "session-cancel-expired",
            "start_acknowledged" => true
          }
        })
        |> request_cancel!(actor)

      sweep = Task.async(fn -> Reaper.sweep() end)

      cancel_call = wait_for_control_call!(tool_instance, runner, "background_cancel")

      assert :ok =
               Runtime.complete(tool_instance, %{
                 "call_id" => cancel_call.call_id,
                 "runner_id" => runner["runner_id"],
                 "runner_session_id" => runner["runner_session_id"],
                 "status" => "error",
                 "error_text" =>
                   "outlet_task_expired: background task #{task.id} expired and cannot be restarted in this runner session"
               })

      assert :ok = Task.await(sweep, 5_000)

      failed = wait_for_task_status(task.id, actor.id, :failed)
      assert failed.cancel_requested == true
      assert failed.error["code"] == "outlet_task_expired"
      assert failed.error["outcome"] == "unknown"
    end

    test "live reaper fails a canceled running task after its tool instance is deleted", %{
      actor: actor,
      tool_instance: tool_instance
    } do
      task =
        create_outlet_background_task!(actor, tool_instance, %{
          status: :running,
          started_at: DateTime.utc_now(),
          runner_ref: %{
            "runner_id" => "deleted-cancel-runner",
            "runner_session_id" => "deleted-cancel-session",
            "start_acknowledged" => true
          }
        })
        |> request_cancel!(actor)

      assert :ok = Ash.destroy!(tool_instance, actor: actor)
      assert :ok = Reaper.sweep()

      assert {:ok, failed} = load_owned_task(task.id, actor.id)
      assert failed.status == :failed
      assert failed.cancel_requested == true
      assert failed.error["code"] == "tool_instance_not_found"
      assert failed.error["outcome"] == "unknown"
    end
  end

  defp request_cancel!(%BackgroundTask{} = task, actor) do
    task
    |> Ash.Changeset.for_update(:update_state, %{cancel_requested: true}, actor: actor)
    |> Ash.update!(actor: actor)
  end
end
