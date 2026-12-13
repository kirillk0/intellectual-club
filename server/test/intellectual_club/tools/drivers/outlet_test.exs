defmodule IntellectualClub.Tools.Drivers.OutletTest do
  use IntellectualClub.DataCase, async: false

  import IntellectualClub.OutletRunnerHelpers

  alias IntellectualClub.Files
  alias IntellectualClub.Outlets.Runtime
  alias IntellectualClub.Tools.BindingResolver
  alias IntellectualClub.Tools.Drivers.Outlet
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult

  setup do
    Runtime.reset!()
    on_exit(&Runtime.reset!/0)
    :ok
  end

  test "discover accepts execution result payload returned by outlet runtime" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Shell2 outlet",
        secrets: %{"token" => "runner-token"}
      )

    runner_payload = %{
      "runner_id" => "runner-discovery",
      "runner_session_id" => "runner-discovery",
      "capacity" => 1,
      "max_wait_seconds" => 0
    }

    assert {:ok, %{status: "ok", tasks: [initial_task]}} =
             Runtime.poll(tool_instance, runner_payload)

    assert initial_task.function == "outlet.list_tools"
    refute Map.has_key?(initial_task, :context)

    assert :ok =
             Runtime.complete(tool_instance, %{
               "call_id" => initial_task.call_id,
               "runner_id" => "runner-discovery",
               "runner_session_id" => "runner-discovery",
               "status" => "done",
               "result_text" => "{\"tools\":[]}",
               "result_raw" => %{
                 "tools" => [
                   %{
                     "name" => "bootstrap_tool",
                     "description" => "Bootstrap tool.",
                     "input_schema" => %{
                       "type" => "object",
                       "properties" => %{}
                     }
                   }
                 ]
               },
               "result_media" => [],
               "result_artifacts" => []
             })

    discover_task = Task.async(fn -> Outlet.discover(tool_instance) end)

    task =
      wait_for_task(tool_instance, runner_payload, fn task ->
        Map.get(task, :function, Map.get(task, "function")) == "outlet.list_tools"
      end)

    assert :ok =
             Runtime.complete(tool_instance, %{
               "call_id" => Map.get(task, :call_id, Map.get(task, "call_id")),
               "runner_id" => "runner-discovery",
               "runner_session_id" => "runner-discovery",
               "status" => "done",
               "result_text" => "{\"tools\":[]}",
               "result_raw" => %{
                 "tools" => [
                   %{
                     "name" => "read_image",
                     "description" => "Read an image file.",
                     "input_schema" => %{
                       "type" => "object",
                       "properties" => %{
                         "local_path" => %{"type" => "string"}
                       },
                       "required" => ["local_path"],
                       "additionalProperties" => false
                     }
                   }
                 ]
               },
               "result_media" => [],
               "result_artifacts" => []
             })

    assert {:ok,
            [
              %{
                "name" => "read_image",
                "description" => "Read an image file.",
                "schema" => %{
                  "type" => "object",
                  "description" => "Read an image file.",
                  "properties" => %{"local_path" => %{"type" => "string"}},
                  "required" => ["local_path"],
                  "additionalProperties" => false
                }
              }
            ]} = Task.await(discover_task, 5_000)
  end

  test "poll exposes only server-issued routing context and uses the executing user" do
    %{user: tool_owner} = user_fixture()
    %{user: executing_user} = user_fixture()

    tool_instance =
      create_tool_instance!(tool_owner, type: "outlet", name: "Shared routing outlet")

    runner = connect_outlet_runner!(tool_instance, "routing-runner", "routing-session")
    supervisor = start_supervised!({Task.Supervisor, []})

    context = %ExecutionContext{
      owner_id: executing_user.id,
      chat_id: 201,
      root_chat_id: 101,
      message_id: 301,
      generation_fence_token: "private-fence",
      available_file_external_ids: ["private-file"],
      available_secret_binding_external_ids: ["private-secret"]
    }

    arguments = %{"command" => "pwd", "context" => %{"root_chat_id" => 999}}

    execute =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Outlet.execute(tool_instance, "run_command", arguments, context)
      end)

    task = wait_for_task(tool_instance, runner, &(&1.function == "run_command"))
    assert task.context == %{chat_id: 201, root_chat_id: 101, user_id: executing_user.id}
    refute task.context.user_id == tool_owner.id
    assert task.arguments == arguments
    refute Jason.encode!(task.context) =~ "private"

    complete_task!(tool_instance, runner, task)
    assert {:ok, %ExecutionResult{}} = Task.await(execute, 5_000)
  end

  test "legacy execution contexts do not guess a routing root" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor, type: "outlet", name: "Legacy routing outlet")

    runner =
      connect_outlet_runner!(tool_instance, "legacy-routing-runner", "legacy-routing-session")

    supervisor = start_supervised!({Task.Supervisor, []})

    execute =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Outlet.execute(tool_instance, "run_command", %{}, %ExecutionContext{
          owner_id: actor.id,
          chat_id: 201
        })
      end)

    task = wait_for_task(tool_instance, runner, &(&1.function == "run_command"))
    assert task.context == %{chat_id: 201, root_chat_id: nil, user_id: actor.id}
    complete_task!(tool_instance, runner, task)
    assert {:ok, %ExecutionResult{}} = Task.await(execute, 5_000)
  end

  test "discovery adds a disabled background wrapper only for capable functions" do
    raw = %{
      "tools" => [
        %{
          "name" => "run_command",
          "description" => "Run a command.",
          "input_schema" => %{
            "type" => "object",
            "properties" => %{"command" => %{"type" => "string"}}
          },
          "supports_background" => true
        },
        %{
          "name" => "read_image",
          "description" => "Read an image.",
          "input_schema" => %{"type" => "object", "properties" => %{}}
        }
      ]
    }

    assert {:ok, discovered} = Outlet.discovered_tools_from_raw(raw)

    assert Enum.map(discovered, & &1["name"]) == [
             "run_command",
             "read_image",
             "run_command_background"
           ]

    wrapper = Enum.find(discovered, &(&1["name"] == "run_command_background"))
    assert wrapper["enabled_by_default"] == false
    assert wrapper["execution_mode"] == "background"
    assert wrapper["target_function_name"] == "run_command"
    assert wrapper["schema"] == Enum.find(discovered, &(&1["name"] == "run_command"))["schema"]
  end

  test "execute canonicalizes known attachment fields from runner JSON" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Attachment outlet",
        secrets: %{"token" => "attachment-token"}
      )

    runner_payload =
      connect_outlet_runner!(tool_instance, "attachment-runner", "attachment-session")

    execute = Task.async(fn -> Outlet.execute(tool_instance, "read_image", %{}) end)

    task =
      wait_for_task(tool_instance, runner_payload, fn task ->
        task.operation == "execute" and task.function == "read_image"
      end)

    assert :ok =
             Runtime.complete(tool_instance, %{
               "call_id" => task.call_id,
               "runner_id" => runner_payload["runner_id"],
               "runner_session_id" => runner_payload["runner_session_id"],
               "status" => "done",
               "result_text" => "attached",
               "result_raw" => %{"file_id" => "opaque-raw-value"},
               "result_media" => [
                 %{
                   "file_id" => 41,
                   "file_external_id" => "media-file",
                   "filename" => "image.png",
                   "mime_type" => "image/png",
                   "size_bytes" => 128,
                   "sha256" => "digest",
                   "is_image" => true,
                   "provider" => %{"file_id" => "nested-value"}
                 }
               ],
               "result_artifacts" => [
                 %{"file_id" => 42, "filename" => "result.txt"}
               ]
             })

    assert {:ok, %ExecutionResult{} = result} = Task.await(execute, 5_000)
    assert result.raw == %{"file_id" => "opaque-raw-value"}

    assert result.media == [
             %{
               "provider" => %{"file_id" => "nested-value"},
               file_id: 41,
               file_external_id: "media-file",
               filename: "image.png",
               mime_type: "image/png",
               size_bytes: 128,
               sha256: "digest",
               is_image: true
             }
           ]

    assert result.artifacts == [%{file_id: 42, filename: "result.txt"}]
  end

  test "only built-in shell and task-container readers are hidden by model capabilities" do
    %{user: actor} = user_fixture()
    tool = create_tool_instance!(actor, type: "outlet", alias: "remote")
    chat = create_generation_chat!(actor)
    create_chat_tool_binding!(actor, chat, tool)
    create_tool_function!(actor, tool, name: "read_audio")
    create_tool_function!(actor, tool, name: "read_image")
    create_tool_function!(actor, tool, name: "run_command")
    runner = connect_outlet_runner!(tool, "audio-runner", "audio-session")

    for kind <- ["shell-outlet", "task-container", "other"] do
      Runtime.poll(tool, Map.put(runner, "metadata", %{"runner_kind" => kind}))
      resolution = BindingResolver.resolve_for_chat(chat, actor)
      assert resolution.tool_context =~ "remote__run_command"

      for name <- ["remote__read_audio", "remote__read_image"] do
        assert String.contains?(resolution.tool_context, name) == (kind == "other")
      end
    end
  end

  test "model media must belong to its call and audio bytes must match the declared modality" do
    %{user: actor} = user_fixture()
    tool = create_tool_instance!(actor, type: "outlet", alias: "remote")
    context = %ExecutionContext{owner_id: actor.id, supports_audio_input: true}
    runner = connect_outlet_runner!(tool, "audio-runner", "audio-session")

    for scenario <- [:unrelated, :invalid, :valid] do
      task = Task.async(fn -> Outlet.execute(tool, "inspect", %{}, context) end)
      call = wait_for_task(tool, runner, &(&1.function == "inspect"))

      bytes =
        if scenario == :valid, do: <<0xFF, 0xFB, 0x90, 0, 0::size(413 * 8)>>, else: "not audio"

      {:ok, file} = Files.create_from_binary("sample.mp3", "audio/mpeg", bytes)

      if scenario != :unrelated,
        do: assert(:ok == Runtime.register_uploaded_file(tool, call.call_id, file))

      descriptor = %{
        "file_id" => file.id,
        "file_external_id" => file.external_id,
        "filename" => file.filename,
        "mime_type" => file.mime_type,
        "size_bytes" => file.size_bytes,
        "sha256" => file.sha256
      }

      complete_outlet_call!(tool, runner, call, %{"result_media" => [descriptor]})

      case scenario do
        :unrelated ->
          assert {:error, "Media file was not uploaded by this tool call."} = Task.await(task)
          assert {:ok, _} = Files.load_payload(file.id)

        :invalid ->
          assert {:error, message} = Task.await(task)
          assert message =~ "audio"
          assert {:error, _} = Files.load_payload(file.id)

        :valid ->
          assert {:ok, %ExecutionResult{media: [%{mime_type: "audio/mpeg"}], artifacts: []}} =
                   Task.await(task)
      end
    end
  end

  test "discovery rejects provider functions colliding with a background wrapper" do
    raw = %{
      "tools" => [
        %{
          "name" => "run_command",
          "description" => "Run.",
          "input_schema" => %{"type" => "object"},
          "supports_background" => true
        },
        %{
          "name" => "run_command_background",
          "description" => "Provider collision.",
          "input_schema" => %{"type" => "object"}
        }
      ]
    }

    assert {:error, message} = Outlet.discovered_tools_from_raw(raw)
    assert message =~ "conflicts"
  end

  test "runtime transports background control operations" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Background control outlet",
        secrets: %{"token" => "background-control-token"}
      )

    runner_payload = %{
      "runner_id" => "runner-background-control",
      "runner_session_id" => "runner-background-control-session",
      "capacity" => 1,
      "control_capacity" => 1,
      "max_wait_seconds" => 0
    }

    assert {:ok, %{tasks: [discovery]}} = Runtime.poll(tool_instance, runner_payload)

    assert :ok =
             Runtime.complete(tool_instance, %{
               "call_id" => discovery.call_id,
               "runner_id" => runner_payload["runner_id"],
               "runner_session_id" => runner_payload["runner_session_id"],
               "status" => "done",
               "result_raw" => %{"tools" => []}
             })

    control =
      Task.async(fn ->
        Runtime.background_control_and_wait(
          tool_instance,
          "background_start",
          "6feee675-1795-4de6-8b87-f2f11fd75ab0",
          "run_command",
          %{"command" => "echo ready"},
          nil,
          %{owner_id: actor.id}
        )
      end)

    task = wait_for_task(tool_instance, runner_payload, &(&1.operation == "background_start"))
    assert task.background_task_id == "6feee675-1795-4de6-8b87-f2f11fd75ab0"
    assert task.function == "run_command"
    assert task.arguments == %{"command" => "echo ready"}

    assert :ok =
             Runtime.complete(tool_instance, %{
               "call_id" => task.call_id,
               "runner_id" => runner_payload["runner_id"],
               "runner_session_id" => runner_payload["runner_session_id"],
               "status" => "done",
               "result_raw" => %{
                 "background_task_id" => task.background_task_id,
                 "status" => "running",
                 "progress" => [],
                 "next_cursor" => "0"
               }
             })

    assert {:ok, result} = Task.await(control, 5_000)
    assert result.raw["background_task_id"] == task.background_task_id
    assert result.raw["status"] == "running"
  end

  test "session-bound background control is rejected instead of moving to a replacement runner" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Session-bound control outlet",
        secrets: %{"token" => "session-bound-control-token"}
      )

    original = connect_outlet_runner!(tool_instance, "session-bound-runner", "session-original")

    control =
      Task.async(fn ->
        Runtime.background_control_and_wait(
          tool_instance,
          "background_start",
          "c583f874-94fe-4bb1-a79e-36c2cecbcc63",
          "run_command",
          %{"command" => "echo once"},
          nil,
          nil,
          %{
            "runner_id" => original["runner_id"],
            "runner_session_id" => original["runner_session_id"]
          }
        )
      end)

    wait_for_pending_operations!(tool_instance.id, ["background_start"])

    replacement = %{
      "runner_id" => original["runner_id"],
      "runner_session_id" => "session-replacement",
      "capacity" => 0,
      "control_capacity" => 0,
      "max_wait_seconds" => 0
    }

    assert {:ok, %{status: "idle", tasks: []}} = Runtime.poll(tool_instance, replacement)
    assert {:error, message} = Task.await(control, 5_000)
    assert message =~ "session replaced"

    assert {:ok, %{status: "idle", tasks: []}} =
             Runtime.poll(
               tool_instance,
               Map.merge(replacement, %{"control_capacity" => 1})
             )
  end

  test "control capacity bypasses a pending execute call" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Control lane outlet",
        config: %{"max_concurrency" => 1},
        secrets: %{"token" => "control-lane-token"}
      )

    runner_payload =
      connect_outlet_runner!(tool_instance, "control-lane-runner", "control-lane-session")

    execute_waiter = enqueue_execute(tool_instance, "first")
    wait_for_pending_operations!(tool_instance.id, ["execute"])

    status_waiter = enqueue_control(tool_instance, "background_status", "status-task")
    cancel_waiter = enqueue_control(tool_instance, "background_cancel", "cancel-task")

    wait_for_pending_operations!(tool_instance.id, [
      "execute",
      "background_status",
      "background_cancel"
    ])

    assert {:ok, %{status: "ok", tasks: control_tasks}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 0, "control_capacity" => 2})
             )

    assert control_tasks
           |> Enum.map(& &1.operation)
           |> Enum.sort() == ["background_cancel", "background_status"]

    Enum.each(control_tasks, &complete_task!(tool_instance, runner_payload, &1))
    assert {:ok, _result} = Task.await(status_waiter, 5_000)
    assert {:ok, _result} = Task.await(cancel_waiter, 5_000)

    assert {:ok, %{status: "ok", tasks: [execute_task]}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 1, "control_capacity" => 0})
             )

    assert execute_task.operation == "execute"
    complete_task!(tool_instance, runner_payload, execute_task)
    assert {:ok, _result} = Task.await(execute_waiter, 5_000)
  end

  test "legacy runner without control capacity does not claim background controls" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Legacy control outlet",
        secrets: %{"token" => "legacy-control-token"}
      )

    runner_payload = connect_outlet_runner!(tool_instance, "legacy-runner", "legacy-session")
    control_waiter = enqueue_control(tool_instance, "background_status", "legacy-status-task")
    wait_for_pending_operations!(tool_instance.id, ["background_status"])

    assert {:ok, %{status: "idle", tasks: []}} =
             Runtime.poll(tool_instance, Map.put(runner_payload, "capacity", 1))

    assert {:ok, %{status: "ok", tasks: [control_task]}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 0, "control_capacity" => 1})
             )

    assert control_task.operation == "background_status"
    complete_task!(tool_instance, runner_payload, control_task)
    assert {:ok, _result} = Task.await(control_waiter, 5_000)
  end

  test "active execute and control calls use separate capacity lanes" do
    %{user: actor} = user_fixture()

    tool_instance =
      create_tool_instance!(actor,
        type: "outlet",
        name: "Separate capacity outlet",
        config: %{"max_concurrency" => 1},
        secrets: %{"token" => "separate-capacity-token"}
      )

    runner_payload =
      connect_outlet_runner!(
        tool_instance,
        "separate-capacity-runner",
        "separate-capacity-session"
      )

    first_execute_waiter = enqueue_execute(tool_instance, "first")
    wait_for_pending_operations!(tool_instance.id, ["execute"])

    assert {:ok, %{tasks: [first_execute]}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 1, "control_capacity" => 0})
             )

    control_waiter = enqueue_control(tool_instance, "background_status", "separate-status-task")
    wait_for_pending_operations!(tool_instance.id, ["background_status"])

    assert {:ok, %{tasks: [control_task]}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 0, "control_capacity" => 1})
             )

    assert first_execute.operation == "execute"
    assert control_task.operation == "background_status"

    complete_task!(tool_instance, runner_payload, first_execute)
    assert {:ok, _result} = Task.await(first_execute_waiter, 5_000)

    second_execute_waiter = enqueue_execute(tool_instance, "second")
    wait_for_pending_operations!(tool_instance.id, ["execute"])

    assert {:ok, %{tasks: [second_execute]}} =
             Runtime.poll(
               tool_instance,
               Map.merge(runner_payload, %{"capacity" => 1, "control_capacity" => 0})
             )

    assert second_execute.operation == "execute"
    complete_task!(tool_instance, runner_payload, second_execute)
    complete_task!(tool_instance, runner_payload, control_task)
    assert {:ok, _result} = Task.await(second_execute_waiter, 5_000)
    assert {:ok, _result} = Task.await(control_waiter, 5_000)
  end

  defp wait_for_task(tool_instance, runner_payload, predicate, attempts \\ 20)

  defp wait_for_task(_tool_instance, _runner_payload, _predicate, 0) do
    flunk("Timed out waiting for outlet discovery task")
  end

  defp wait_for_task(tool_instance, runner_payload, predicate, attempts) do
    case Runtime.poll(tool_instance, runner_payload) do
      {:ok, %{tasks: tasks}} ->
        case Enum.find(tasks, predicate) do
          nil ->
            Process.sleep(25)
            wait_for_task(tool_instance, runner_payload, predicate, attempts - 1)

          task ->
            task
        end

      other ->
        flunk("Unexpected poll result: #{inspect(other)}")
    end
  end

  defp enqueue_execute(tool_instance, label) do
    Task.async(fn ->
      Runtime.enqueue_and_wait(tool_instance, "run_command", %{
        "command" => "echo #{label}"
      })
    end)
  end

  defp enqueue_control(tool_instance, operation, background_task_id) do
    Task.async(fn ->
      Runtime.background_control_and_wait(
        tool_instance,
        operation,
        background_task_id,
        nil,
        %{},
        nil,
        nil
      )
    end)
  end

  defp complete_task!(tool_instance, runner_payload, task) do
    complete_outlet_call!(tool_instance, runner_payload, task, %{
      "result_text" => "ok",
      "result_raw" => %{
        "background_task_id" => Map.get(task, :background_task_id),
        "status" => "running",
        "progress" => [],
        "next_cursor" => "0"
      }
    })
  end
end
