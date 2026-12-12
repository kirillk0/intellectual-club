defmodule IntellectualClub.Tools.Drivers.NativeAgentManagementTest do
  use IntellectualClub.DataCase, async: false

  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.QueuedMessages
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Generation.Persistence
  alias IntellectualClub.Generation.QueueCoordinator
  alias IntellectualClub.Generation.Supervisor, as: GenerationSupervisor
  alias IntellectualClub.Tools.BackgroundTasksTool
  alias IntellectualClub.Tools.Drivers.NativeAgentManagement
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.Executor

  require Ash.Query

  describe "function catalog" do
    test "exposes fixed management functions" do
      %{user: actor} = user_fixture()
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")

      functions = NativeAgentManagement.fixed_functions(tool_instance)

      assert Enum.map(functions, & &1["name"]) == [
               "handoff",
               "fork",
               "fork_background",
               "spawn",
               "spawn_background",
               "followup_subchat",
               "followup_subchat_background",
               "steer_subchat",
               "sleep"
             ]

      assert %{"schema" => handoff_schema} =
               Enum.find(functions, &(&1["name"] == "handoff"))

      assert handoff_schema["required"] == ["summary"]
      assert Enum.find(functions, &(&1["name"] == "handoff"))["enabled_by_default"] == true

      assert %{"schema" => fork_schema} =
               fork_function = Enum.find(functions, &(&1["name"] == "fork"))

      assert fork_function["enabled"] == false
      assert fork_function["enabled_by_default"] == false
      assert fork_schema["required"] == ["brief", "prompt"]
      assert fork_schema["properties"]["prompt"]["type"] == "string"
      assert fork_schema["properties"]["brief"]["type"] == "string"
      assert fork_schema["additionalProperties"] == false
      refute Map.has_key?(fork_schema["properties"], "task")
      assert String.contains?(fork_function["description"], "exactly one task")
      assert String.contains?(fork_function["description"], "copied model becomes the subagent")
      assert String.contains?(fork_function["description"], "discard every pending intention")
      assert String.contains?(fork_function["description"], "must not continue")
      assert String.contains?(fork_function["description"], "becomes this tool call's result")

      assert String.contains?(
               fork_schema["properties"]["prompt"]["description"],
               "the only task"
             )

      optional_functions =
        Enum.filter(functions, fn function ->
          function["name"] in [
            "fork_background",
            "spawn_background",
            "followup_subchat",
            "followup_subchat_background",
            "steer_subchat"
          ]
        end)

      assert Enum.all?(optional_functions, &(&1["enabled"] == false))
      assert Enum.all?(optional_functions, &(&1["enabled_by_default"] == false))

      fork_background = Enum.find(functions, &(&1["name"] == "fork_background"))
      assert fork_background["is_background_function"] == true
      assert fork_background["schema"] == fork_schema
      assert String.contains?(fork_background["description"], "exactly one task")
      assert String.contains?(fork_background["description"], "copied model becomes the subagent")
      assert String.contains?(fork_background["description"], "discard every pending intention")
      assert String.contains?(fork_background["description"], "must not continue")
      assert String.contains?(fork_background["description"], "chat:<id>")

      for name <- ["spawn", "spawn_background"] do
        function = Enum.find(functions, &(&1["name"] == name))
        assert function["enabled"] == false
        assert function["enabled_by_default"] == false
        assert Map.get(function, "is_background_function", false) == (name == "spawn_background")
        assert function["schema"]["required"] == ["brief", "prompt"]
        assert function["schema"]["additionalProperties"] == false
      end

      for name <- ["followup_subchat", "followup_subchat_background"] do
        function = Enum.find(functions, &(&1["name"] == name))
        assert function["schema"]["required"] == ["subchat_id", "prompt"]
        assert function["schema"]["additionalProperties"] == false

        assert Map.get(function, "is_background_function", false) ==
                 (name == "followup_subchat_background")
      end

      steer = Enum.find(functions, &(&1["name"] == "steer_subchat"))
      assert steer["schema"]["required"] == ["subchat_id", "message"]
      assert steer["schema"]["additionalProperties"] == false
      assert steer["requires_background_on_instance"] == true

      assert %{"schema" => sleep_schema} =
               Enum.find(functions, &(&1["name"] == "sleep"))

      assert sleep_schema["required"] == ["seconds"]
      assert sleep_schema["properties"]["seconds"]["type"] == "number"
      assert Enum.find(functions, &(&1["name"] == "sleep"))["enabled_by_default"] == true
    end

    test "uses generic subchat configuration keys" do
      assert NativeAgentManagement.default_config() == %{
               "nested_subchats_limit" => 0,
               "allow_handoff_in_subchats" => false
             }

      schema = NativeAgentManagement.config_schema()
      properties = schema["properties"]

      assert Map.keys(properties) |> Enum.sort() ==
               ["allow_handoff_in_subchats", "nested_subchats_limit"]

      assert properties["nested_subchats_limit"]["title"] == "Nested subchats limit"
      assert properties["allow_handoff_in_subchats"]["title"] == "Allow handoff in subchats"
    end
  end

  describe "executor gating" do
    for {name, args} <- [
          {"fork", %{"brief" => "Research", "prompt" => "Check one thing."}},
          {"fork_background", %{"brief" => "Research", "prompt" => "Check one thing."}},
          {"spawn", %{"brief" => "Research", "prompt" => "Check one thing."}},
          {"spawn_background", %{"brief" => "Research", "prompt" => "Check one thing."}},
          {"followup_subchat", %{"subchat_id" => "chat:1", "prompt" => "More details."}},
          {"followup_subchat_background",
           %{"subchat_id" => "chat:1", "prompt" => "More details."}},
          {"steer_subchat", %{"subchat_id" => "chat:1", "message" => "Focus on X."}}
        ] do
      test "#{name} is rejected by the executor while disabled by default" do
        %{user: actor} = user_fixture()
        tool_instance = create_tool_instance!(actor, type: "native-agent-management")
        name = unquote(name)

        result =
          Executor.execute_llm_tool(
            %{"agent_management" => tool_instance},
            "agent_management__#{name}",
            unquote(Macro.escape(args)),
            %ExecutionContext{owner_id: actor.id}
          )

        assert result.text == "Tool function `#{name}` is disabled."
        assert result.raw["isError"] == true
        assert result.raw["code"] == "tool_function_disabled"
      end
    end

    test "background subagent launch rejects an exhausted nesting limit before queueing" do
      %{user: actor} = user_fixture()
      root = create_empty_chat!(actor)
      source = create_subchat!(actor, root, :spawn)

      tool_instance =
        create_tool_instance!(actor,
          type: "native-agent-management",
          config: %{
            "nested_subchats_limit" => 0,
            "allow_handoff_in_subchats" => true
          }
        )

      calls = [
        {"fork_background", %{"brief" => "Research", "prompt" => "Check one thing."}},
        {"spawn_background", %{"brief" => "Research", "prompt" => "Check one thing."}}
      ]

      Enum.each(calls, fn {name, args} ->
        create_tool_function!(actor, tool_instance, name: name, parameters_schema: %{})

        result =
          Executor.execute_llm_tool(
            %{"agent_management" => tool_instance},
            "agent_management__#{name}",
            args,
            %ExecutionContext{owner_id: actor.id, chat_id: source.id}
          )

        assert result.text ==
                 "Nested subchat creation is unavailable for this subagent. " <>
                   "Continue working on the task yourself without creating another subchat."

        assert result.raw["isError"] == true
      end)

      assert [] =
               BackgroundTask
               |> Ash.Query.filter(owner_id == ^actor.id)
               |> Ash.read!(actor: actor)
    end
  end

  describe "subagent arguments" do
    for name <- ["fork", "fork_background", "spawn", "spawn_background"] do
      test "#{name} requires string brief and prompt and rejects legacy or extra fields" do
        %{user: actor} = user_fixture()
        tool_instance = create_tool_instance!(actor, type: "native-agent-management")
        context = %ExecutionContext{owner_id: actor.id}
        name = unquote(name)

        unsupported =
          "#{String.replace_suffix(name, "_background", "")} arguments contain unsupported fields"

        for {args, error} <- [
              {%{"prompt" => "Do work"}, "brief is required"},
              {%{"brief" => "  ", "prompt" => "Do work"}, "brief is required"},
              {%{"brief" => "Work"}, "prompt is required"},
              {%{"brief" => "Work", "prompt" => "  "}, "prompt is required"},
              {%{"brief" => 42, "prompt" => "Do work"}, "brief must be a string"},
              {%{"brief" => "Work", "prompt" => %{}}, "prompt must be a string"},
              {%{"task" => "Do work"}, unsupported},
              {%{"brief" => "Work", "prompt" => "Do work", "extra" => true}, unsupported}
            ] do
          assert {:error, ^error} =
                   NativeAgentManagement.execute(tool_instance, name, args, context)
        end
      end
    end
  end

  describe "background_tasks status and virtual cursor" do
    test "checking or canceling a legacy outlet result never publishes its files and avoids duplicate output" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
      file = %{file_id: 42, file_external_id: Ash.UUID.generate(), filename: "out.txt"}

      task =
        create_background_task!(actor, %{
          kind: "outlet_function",
          adapter: "outlet",
          status: :running,
          source_chat_id: chat.id
        })

      assert {:ok, _} =
               BackgroundTasks.mark_completed(task, %ExecutionResult{
                 text: "done",
                 raw: %{"exit_code" => 0},
                 media: [file],
                 artifacts: [file]
               })

      ref_id = TaskRef.format_task(task.id)

      first =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert first.media == []
      assert first.artifacts == []
      assert first.file_references == []
      assert first.text =~ "[#{ref_id} | completed | exit 0 |"
      assert first.text =~ "done"

      repeated =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert repeated.text =~ "final output"
      assert repeated.text =~ "done"

      canceled =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__cancel",
          %{"id" => ref_id},
          context
        )

      assert canceled.media == []
      assert canceled.artifacts == []
      assert canceled.file_references == []
    end

    test "virtual cursor streams unread task output while running and emits only remaining output on completion" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      ref_id = TaskRef.format_task(task.id)
      assert {:ok, _} = BackgroundTasks.append_event(task, :stdout, "line 1\n")

      first =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert first.text =~ "[#{ref_id} | running | elapsed"
      assert first.text =~ "line 1"

      # Checking again with no new output reports no new output.
      idle =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert idle.text =~ "(no new output)"
      refute idle.text =~ "line 1"

      # Appending more output and completing emits only the unread tail, never duplicating line 1.
      assert {:ok, _} = BackgroundTasks.append_event(task, :stdout, "line 2\n")

      assert {:ok, _} =
               BackgroundTasks.mark_completed(task, %ExecutionResult{
                 text: "line 1\nline 2\n",
                 raw: %{"exit_code" => 0}
               })

      final =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert final.text =~ "[#{ref_id} | completed | exit 0 |"
      assert final.text =~ "line 2"
      refute final.text =~ "line 1"
    end

    test "background cancellation returns canceled status and structured failure errors are formatted concisely" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      queued =
        create_background_task!(actor, %{
          kind: "test",
          adapter: "test",
          status: :queued,
          source_chat_id: chat.id,
          function_name: "test",
          arguments: %{},
          execution_context: %{}
        })

      cancel_res =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__cancel",
          %{"id" => TaskRef.format_task(queued.id)},
          context
        )

      assert cancel_res.raw["status"] == "canceled"
      assert cancel_res.text =~ "[task:#{queued.id} | canceled"

      failed =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      assert {:ok, _} = BackgroundTasks.append_event(failed, :stderr, "diagnostic before crash\n")

      assert {:ok, _task} =
               BackgroundTasks.mark_failed(
                 failed,
                 "execution_lost",
                 %{"message" => "SSH channel disconnected", "transport" => "ssh"},
                 "unknown"
               )

      fail_res =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [TaskRef.format_task(failed.id)], "timeout_seconds" => 0},
          context
        )

      assert fail_res.text =~ "[task:#{failed.id} | failed"
      assert fail_res.text =~ "diagnostic before crash"
      assert fail_res.text =~ "SSH channel disconnected"
    end

    test "oversized terminal output paginates losslessly via the virtual read cursor" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)

      tool =
        create_tool_instance!(actor,
          type: "ssh",
          config: %{"host" => "127.0.0.1", "username" => "test"},
          max_output_tokens: 200
        )

      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          tool_instance_id: tool.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      payload = "START_" <> String.duplicate("chunk ", 250) <> "_END"
      assert {:ok, _} = BackgroundTasks.mark_completed(task, %ExecutionResult{text: payload})

      first =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [TaskRef.format_task(task.id)], "timeout_seconds" => 0},
          context
        )

      assert first.text =~ "START_"
      assert first.text =~ "output truncated"
      refute first.text =~ "Truncated because length limit"
      refute first.text =~ "_END"

      # Subsequent calls advance the virtual cursor until the remaining tail is read.
      tail =
        Enum.reduce_while(1..10, "", fn _, acc ->
          next =
            Executor.execute_llm_tool(
              bg_tools(),
              "background_tasks__wait",
              %{"ids" => [TaskRef.format_task(task.id)], "timeout_seconds" => 0},
              context
            )

          refute next.text =~ "Truncated because length limit"
          combined = acc <> next.text

          if String.contains?(next.text, "_END") do
            {:halt, combined}
          else
            {:cont, combined}
          end
        end)

      assert tail =~ "_END"
    end

    test "multi-page failed task diagnostics and tight multi-ID budgets paginate losslessly without executor truncation" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)

      tool =
        create_tool_instance!(actor,
          type: "ssh",
          config: %{"host" => "127.0.0.1", "username" => "test"},
          max_output_tokens: 220
        )

      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      # 1. Failed task with > 50 persisted events (spanning multiple DB pages).
      paged_task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      for i <- 1..115 do
        assert {:ok, _} = BackgroundTasks.append_event(paged_task, :stderr, "ev-#{i}\n")
      end

      assert {:ok, _} =
               BackgroundTasks.mark_failed(
                 paged_task,
                 "nonzero_exit",
                 %{"message" => "Command exited 1"},
                 "known"
               )

      paged_ref = TaskRef.format_task(paged_task.id)

      all_pages =
        Enum.reduce_while(1..10, "", fn _, acc ->
          res =
            Executor.execute_llm_tool(
              bg_tools(),
              "background_tasks__wait",
              %{"ids" => [paged_ref], "timeout_seconds" => 0},
              context
            )

          combined = acc <> "\n" <> res.text

          if get_in(res.raw, ["items", Access.at(0), "truncated"]) do
            {:cont, combined}
          else
            {:halt, combined}
          end
        end)

      assert all_pages =~ "ev-1\n"
      assert all_pages =~ "ev-60\n"
      assert all_pages =~ "ev-115\n"

      # 2. Three completed tasks waited together under a tight max_output_tokens limit:
      # Executor must never cut text after ReadCursor has already advanced.
      expected_bodies =
        for idx <- 1..3, into: %{} do
          t =
            create_background_task!(actor, %{
              kind: "ssh_command",
              adapter: "test",
              status: :running,
              source_chat_id: chat.id,
              tool_instance_id: tool.id,
              function_name: "run_command",
              arguments: %{},
              execution_context: %{}
            })

          body = "TASK#{idx}_BEGIN_" <> String.duplicate("x", 300) <> "_TASK#{idx}_END"
          assert {:ok, _} = BackgroundTasks.mark_completed(t, %ExecutionResult{text: body})
          {TaskRef.format_task(t.id), body}
        end

      multi_tasks = Map.keys(expected_bodies)

      # Only poll IDs that still have unread data so completed tasks don't switch into final_output re-read.
      collected_by_id =
        Enum.reduce_while(1..20, {multi_tasks, Map.new(multi_tasks, &{&1, ""})}, fn _,
                                                                                    {remaining,
                                                                                     acc} ->
          if remaining == [] do
            {:halt, acc}
          else
            res =
              Executor.execute_llm_tool(
                bg_tools(),
                "background_tasks__wait",
                %{"ids" => remaining, "timeout_seconds" => 0},
                context
              )

            refute res.text =~ "Truncated because length limit"

            blocks = String.split(res.text, "\n\n")

            {next_remaining, next_acc} =
              res.raw["items"]
              |> Enum.zip(blocks)
              |> Enum.reduce({[], acc}, fn {item, block}, {rem_acc, map_acc} ->
                id = item["id"]

                chunk =
                  block
                  |> String.split("\n")
                  |> Enum.drop(1)
                  |> Enum.reject(&String.starts_with?(&1, "[output truncated"))
                  |> Enum.join("\n")

                updated_map = Map.update!(map_acc, id, &(&1 <> chunk))
                updated_rem = if item["truncated"], do: rem_acc ++ [id], else: rem_acc
                {updated_rem, updated_map}
              end)

            {:cont, {next_remaining, next_acc}}
          end
        end)

      assert collected_by_id == expected_bodies
    end

    test "short task output fits within tight max_output_tokens budgets without reserving unused truncation hints" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)

      tool =
        create_tool_instance!(actor,
          type: "ssh",
          config: %{"host" => "127.0.0.1", "username" => "test"},
          max_output_tokens: 40
        )

      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      short_task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          tool_instance_id: tool.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      assert {:ok, _} = BackgroundTasks.mark_completed(short_task, %ExecutionResult{text: "OK"})
      short_ref = TaskRef.format_task(short_task.id)

      first =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [short_ref], "timeout_seconds" => 0},
          context
        )

      assert first.text =~ "\nOK"
      assert get_in(first.raw, ["items", Access.at(0), "truncated"]) == false
      assert get_in(first.raw, ["items", Access.at(0), "read_mode"]) == "unread"
      refute first.text =~ "output truncated"
      refute first.text =~ "Truncated because length limit"

      # Re-reading the completed output under the same 40-token budget also fits cleanly.
      reread =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [short_ref], "timeout_seconds" => 0},
          context
        )

      assert reread.text =~ "final output"
      assert reread.text =~ "\nOK"
      assert get_in(reread.raw, ["items", Access.at(0), "truncated"]) == false
      refute reread.text =~ "Truncated because length limit"

      # 175-byte output under the same 40-token (140-byte) budget must paginate forward on every
      # call (using compact truncation hint instead of stalling with 0 bytes of payload room).
      long_task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          tool_instance_id: tool.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      long_payload =
        "BEGIN_" <>
          Enum.map_join(1..23, "_", fn i ->
            "P#{String.pad_leading(Integer.to_string(i), 2, "0")}xxx"
          end) <>
          "_END_175!"

      assert byte_size(long_payload) == 175

      assert {:ok, _} =
               BackgroundTasks.mark_completed(long_task, %ExecutionResult{text: long_payload})

      long_ref = TaskRef.format_task(long_task.id)

      {reassembled, calls} =
        Enum.reduce_while(1..10, {"", 0}, fn step, {acc, _} ->
          res =
            Executor.execute_llm_tool(
              bg_tools(),
              "background_tasks__wait",
              %{"ids" => [long_ref], "timeout_seconds" => 0},
              context
            )

          refute res.text =~ "Truncated because length limit"

          chunk =
            res.text
            |> String.split("\n")
            |> Enum.drop(1)
            |> Enum.reject(&(&1 == "[truncated]" or String.starts_with?(&1, "[output truncated")))
            |> Enum.join("\n")

          assert byte_size(chunk) > 0,
                 "Expected forward progress on call #{step}, got: #{inspect(res.text)}"

          next_acc = acc <> chunk

          if get_in(res.raw, ["items", Access.at(0), "truncated"]) do
            {:cont, {next_acc, step}}
          else
            {:halt, {next_acc, step}}
          end
        end)

      assert reassembled == long_payload
      assert calls >= 2
      assert calls <= 5
    end

    test "background_tasks__cancel emits only unread task output after prior wait reads" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      ref_id = TaskRef.format_task(task.id)

      assert {:ok, _} = BackgroundTasks.append_event(task, :stdout, "line 1\n")

      first =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [ref_id], "timeout_seconds" => 0},
          context
        )

      assert first.text =~ "line 1\n"

      assert {:ok, _} = BackgroundTasks.append_event(task, :stdout, "line 2\n")

      canceled =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__cancel",
          %{"id" => ref_id},
          context
        )

      assert canceled.raw["status"] == "canceled"
      assert canceled.text =~ "line 2\n"
      assert canceled.text =~ "Task was canceled."
      refute canceled.text =~ "line 1"
    end

    test "background_tasks__cancel does not repeat already-read completed output while explicit wait still allows reread" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      context = %ExecutionContext{owner_id: actor.id, chat_id: chat.id}

      # 1. Completed background task already fully read via wait:
      task =
        create_background_task!(actor, %{
          kind: "ssh_command",
          adapter: "test",
          status: :running,
          source_chat_id: chat.id,
          function_name: "run_command",
          arguments: %{},
          execution_context: %{}
        })

      assert {:ok, _} =
               BackgroundTasks.mark_completed(task, %ExecutionResult{
                 text: "Final completed task payload"
               })

      task_ref = TaskRef.format_task(task.id)

      first_wait =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [task_ref], "timeout_seconds" => 0},
          context
        )

      assert first_wait.text =~ "Final completed task payload"

      canceled_task =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__cancel",
          %{"id" => task_ref},
          context
        )

      assert canceled_task.raw["status"] == "completed"
      assert canceled_task.raw["read_mode"] == "empty"
      assert canceled_task.text =~ "(no new output)"
      refute canceled_task.text =~ "Final completed task payload"
      refute canceled_task.text =~ "final output"

      # Explicit subsequent wait still returns the final output for reread.
      reread_wait =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [task_ref], "timeout_seconds" => 0},
          context
        )

      assert get_in(reread_wait.raw, ["items", Access.at(0), "read_mode"]) == "final_answer"
      assert reread_wait.text =~ "final output"
      assert reread_wait.text =~ "Final completed task payload"

      # 2. Completed subchat already fully read via wait:
      subchat =
        create_empty_chat!(actor,
          subagent: true,
          parent_chat_id: chat.id,
          parent_relation_kind: :spawn
        )

      {:ok, _answer} =
        Threads.add_message_to_end(subchat, :assistant, "Final completed subchat answer",
          actor: actor
        )

      subchat_ref = TaskRef.format_subchat(subchat.id)

      first_subchat_wait =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [subchat_ref], "timeout_seconds" => 0},
          context
        )

      assert first_subchat_wait.text =~ "Final completed subchat answer"

      canceled_subchat =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__cancel",
          %{"id" => subchat_ref},
          context
        )

      assert canceled_subchat.raw["status"] == "completed"
      assert canceled_subchat.raw["read_mode"] == "empty"
      assert canceled_subchat.text =~ "(no new messages)"
      refute canceled_subchat.text =~ "Final completed subchat answer"
      refute canceled_subchat.text =~ "final answer"

      reread_subchat_wait =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => [subchat_ref], "timeout_seconds" => 0},
          context
        )

      assert get_in(reread_subchat_wait.raw, ["items", Access.at(0), "read_mode"]) ==
               "final_answer"

      assert reread_subchat_wait.text =~ "final answer"
      assert reread_subchat_wait.text =~ "Final completed subchat answer"
    end
  end

  describe "handoff" do
    test "handoff returns a repeatable compaction request without creating a child chat" do
      %{user: actor} = user_fixture()
      source = create_empty_chat!(actor)
      {:ok, user_message} = Threads.add_message_to_end(source, :user, "Start", actor: actor)

      {:ok, assistant} =
        Threads.add_message(source, :assistant, "Working",
          actor: actor,
          parent_id: user_message.id
        )

      tool_call_item = create_tool_call_item!(assistant, actor)
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")

      context = %ExecutionContext{
        owner_id: actor.id,
        chat_id: source.id,
        message_id: assistant.id,
        assistant_message_id: assistant.id,
        tool_call_item_id: tool_call_item.id
      }

      summary = "Continue with the compacted context."

      for _attempt <- 1..2 do
        assert {:ok, %ExecutionResult{} = result} =
                 NativeAgentManagement.execute(
                   tool_instance,
                   "handoff",
                   %{"summary" => summary},
                   context
                 )

        assert result.raw == %{"compaction" => %{"summary" => summary}}
        assert result.text =~ "same message"
        assert result.media == []
        assert result.artifacts == []
      end

      second_context = %{context | tool_call_item_id: create_tool_call_item!(assistant, actor).id}
      second_summary = "A later checkpoint has its own summary."

      assert {:ok, %ExecutionResult{raw: %{"compaction" => %{"summary" => ^second_summary}}}} =
               NativeAgentManagement.execute(
                 tool_instance,
                 "handoff",
                 %{"summary" => second_summary},
                 second_context
               )

      assert [] ==
               Chat
               |> Ash.Query.filter(parent_chat_id == ^source.id)
               |> Ash.read!(actor: actor)

      assert [user_message.id, assistant.id] ==
               messages_for_chat!(actor, source.id) |> Enum.map(& &1.id)

      refute messages_for_chat!(actor, source.id)
             |> Enum.flat_map(& &1.steps)
             |> Enum.flat_map(& &1.items)
             |> Enum.any?(&(&1.type in [:handoff_history, :handoff_message]))
    end

    test "handoff preserves the calling message's configuration when the selector moves" do
      %{user: actor} = user_fixture()
      pinned = create_configuration!(actor)
      selected = create_configuration!(actor)
      source = create_empty_chat!(actor, llm_configuration_id: pinned.id)
      {:ok, user_message} = Threads.add_message_to_end(source, :user, "Start", actor: actor)

      {:ok, assistant} =
        Threads.add_message(source, :assistant, "Working",
          actor: actor,
          parent_id: user_message.id,
          llm_configuration_id: pinned.id
        )

      # The selector only applies to the next message; it may move mid-generation.
      source
      |> Ash.Changeset.for_update(:update, %{llm_configuration_id: selected.id}, actor: actor)
      |> Ash.update!(actor: actor)

      context = %ExecutionContext{
        owner_id: actor.id,
        chat_id: source.id,
        message_id: assistant.id,
        assistant_message_id: assistant.id,
        tool_call_item_id: create_tool_call_item!(assistant, actor).id
      }

      assert {:ok, %ExecutionResult{raw: %{"compaction" => %{"summary" => summary}}}} =
               NativeAgentManagement.execute(
                 create_tool_instance!(actor, type: "native-agent-management"),
                 "handoff",
                 %{"summary" => "Continue with the same model."},
                 context
               )

      assert summary == "Continue with the same model."
      assert Ash.get!(ChatMessage, assistant.id, actor: actor).llm_configuration_id == pinned.id
      assert Ash.get!(Chat, source.id, actor: actor).llm_configuration_id == selected.id
    end

    test "cancel after a compaction request blocks the same source queue without a child chat" do
      %{user: actor} = user_fixture()
      source = create_empty_chat!(actor)
      {:ok, user_message} = Threads.add_message_to_end(source, :user, "Start", actor: actor)
      assistant = create_generating_message!(actor, source, parent_id: user_message.id)
      assert {:ok, lease} = Lease.acquire(assistant.id)

      assert {:ok, queued} =
               QueuedMessages.enqueue_follow_up(
                 source.id,
                 %{content: "Must remain paused"},
                 actor
               )

      context = %ExecutionContext{
        owner_id: actor.id,
        chat_id: source.id,
        message_id: assistant.id,
        assistant_message_id: assistant.id,
        tool_call_item_id: create_tool_call_item!(assistant, actor).id,
        generation_fence_token: lease.fence_token
      }

      assert {:ok, %ExecutionResult{raw: %{"compaction" => _}}} =
               NativeAgentManagement.execute(
                 create_tool_instance!(actor, type: "native-agent-management"),
                 "handoff",
                 %{"summary" => "This result loses the cancel race."},
                 context
               )

      assert :canceled = QueueCoordinator.cancel_generation(assistant.id)
      assert :ok = Lease.release(lease)
      assert :ok = GenerationSupervisor.recover_orphaned_generations()

      assert {:ok, blocked} = QueuedMessages.get(queued.id, actor)
      assert blocked.chat_id == source.id
      assert blocked.anchor_message_id == assistant.id
      assert blocked.status == :blocked
      assert blocked.blocked_reason == "generation_canceled"
      assert Ash.get!(ChatMessage, assistant.id, actor: actor).status == :canceled

      assert [] ==
               Chat
               |> Ash.Query.filter(parent_chat_id == ^source.id)
               |> Ash.read!(actor: actor)
    end

    test "handoff requires summary and execution context" do
      %{user: actor} = user_fixture()
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")

      assert {:error, message} =
               NativeAgentManagement.execute(tool_instance, "handoff", %{}, %ExecutionContext{})

      assert String.contains?(message, "summary")

      assert {:error, "Handoff requires generation execution context."} =
               NativeAgentManagement.execute(tool_instance, "handoff", %{"summary" => "ok"}, nil)
    end

    test "handoff cannot request compaction from a stale generation epoch" do
      %{user: actor} = user_fixture()
      source = create_empty_chat!(actor)
      {:ok, user_message} = Threads.add_message_to_end(source, :user, "Start", actor: actor)

      assistant = create_generating_message!(actor, source, parent_id: user_message.id)

      assert {:ok, lease} = Lease.acquire(assistant.id)
      tool_call_item = create_tool_call_item!(assistant, actor)

      context = %ExecutionContext{
        owner_id: actor.id,
        chat_id: source.id,
        message_id: assistant.id,
        assistant_message_id: assistant.id,
        tool_call_item_id: tool_call_item.id,
        generation_fence_token: lease.fence_token
      }

      assert :canceled = Persistence.cancel_generating_message!(assistant.id, error_detail: nil)
      assert :ok = Lease.release(lease)

      assert {:error, "parent_generation_stale"} =
               NativeAgentManagement.execute(
                 create_tool_instance!(actor, type: "native-agent-management"),
                 "handoff",
                 %{"summary" => "Must not continue."},
                 context
               )

      assert [] =
               Chat
               |> Ash.Query.filter(
                 parent_chat_id == ^source.id and parent_relation_kind == :handoff
               )
               |> Ash.read!(actor: actor)
    end
  end

  describe "background_tasks__wait" do
    test "background wait returns terminal results directly in requested unique order" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      failed = create_test_task!(actor, :failed, chat.id)
      completed = create_test_task!(actor, :running, chat.id)

      assert {:ok, _} =
               BackgroundTasks.mark_completed(completed, %ExecutionResult{text: "All green"})

      canceled = create_test_task!(actor, :canceled, chat.id)
      tasks = [failed, completed, canceled]
      ids = Enum.map(tasks, &TaskRef.format_task(&1.id))

      result =
        Executor.execute_llm_tool(
          bg_tools(),
          "background_tasks__wait",
          %{"ids" => ids ++ [hd(ids)]},
          %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
        )

      assert result.raw["timed_out"] == false
      assert Enum.map(result.raw["items"], & &1["id"]) == ids
      assert Enum.map(result.raw["items"], & &1["status"]) == ["failed", "completed", "canceled"]
      assert result.text =~ "All green"
    end

    test "background wait without timeout waits for every task, including failures and cancellations" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      first = create_test_task!(actor, :running, chat.id)
      second = create_test_task!(actor, :queued, chat.id)
      third = create_test_task!(actor, :running, chat.id)
      ids = Enum.map([first, second, third], &TaskRef.format_task(&1.id))

      waiter = start_background_wait(ids, actor, chat.id)
      acknowledge_wait_phase(waiter, :protected)

      assert_receive {:"$gen_call", from, {:tool_execution_phase, pid, :interruptible}}, 1_000
      assert pid == waiter.pid
      assert {:ok, _} = BackgroundTasks.mark_completed(first, %ExecutionResult{text: "Done"})
      GenServer.reply(from, :ok)
      acknowledge_wait_phase(waiter, :protected)

      # Reaching another wait proves that the first completion did not finish the call.
      assert_receive {:"$gen_call", from, {:tool_execution_phase, ^pid, :interruptible}}, 1_000
      assert {:ok, _} = BackgroundTasks.mark_failed(second, "test_failure", %{}, "known")
      assert {:ok, _} = BackgroundTasks.mark_canceled(third)
      GenServer.reply(from, :ok)
      acknowledge_wait_phase(waiter, :protected)

      assert {:completed, {:ok, result, _max_tokens}} = Task.await(waiter, 1_000)
      assert result.raw["timed_out"] == false
      assert result.text =~ "Done"

      assert Enum.map(result.raw["items"], & &1["status"]) ==
               ["completed", "failed", "canceled"]
    end

    for terminal_status <- [:completed, :failed, :canceled] do
      @tag terminal_status: terminal_status
      test "any mode returns immediately with results when a task becomes #{terminal_status} while others remain active",
           %{
             terminal_status: terminal_status
           } do
        %{user: actor} = user_fixture()
        chat = create_empty_chat!(actor)
        first = create_test_task!(actor, :running, chat.id)
        second = create_test_task!(actor, :running, chat.id)
        third = create_test_task!(actor, :queued, chat.id)
        ids = Enum.map([first, second, third], &TaskRef.format_task(&1.id))

        waiter = start_background_wait(ids, actor, chat.id, %{"wait_mode" => "any"})
        acknowledge_wait_phase(waiter, :protected)

        assert_receive {:"$gen_call", from, {:tool_execution_phase, pid, :interruptible}}, 1_000
        assert pid == waiter.pid

        transition =
          case terminal_status do
            :completed -> BackgroundTasks.mark_completed(second, %ExecutionResult{text: "Done"})
            :failed -> BackgroundTasks.mark_failed(second, "test_failure", %{}, "known")
            :canceled -> BackgroundTasks.mark_canceled(second)
          end

        assert {:ok, _} = transition

        GenServer.reply(from, :ok)
        acknowledge_wait_phase(waiter, :protected)

        assert {:completed, {:ok, result, _max_tokens}} = Task.await(waiter, 1_000)
        assert result.raw["timed_out"] == false
        assert Enum.map(result.raw["items"], & &1["id"]) == ids

        assert Enum.map(result.raw["items"], & &1["status"]) ==
                 ["running", Atom.to_string(terminal_status), "queued"]

        for task <- [first, third] do
          current = Ash.get!(BackgroundTask, task.id, actor: actor)
          assert current.status == task.status
          refute current.cancel_requested
        end
      end
    end

    test "any mode recognizes already finished tasks before timeout and returns unique ordered items" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      active = create_test_task!(actor, :running, chat.id)

      for status <- [:completed, :failed, :canceled] do
        finished = create_test_task!(actor, status, chat.id)
        active_ref = TaskRef.format_task(active.id)
        finished_ref = TaskRef.format_task(finished.id)

        assert {:ok, result, _max_tokens} =
                 BackgroundTasksTool.execute(
                   "wait",
                   %{
                     "ids" => [active_ref, finished_ref, active_ref],
                     "wait_mode" => "any",
                     "timeout_seconds" => 0
                   },
                   %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
                 )

        assert result.raw["timed_out"] == false

        assert Enum.map(result.raw["items"], &{&1["id"], &1["status"]}) == [
                 {active_ref, "running"},
                 {finished_ref, Atom.to_string(status)}
               ]
      end
    end

    test "background wait returns current statuses at a fractional timeout without canceling tasks" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      active_tasks = Enum.map([:queued, :running], &create_test_task!(actor, &1, chat.id))
      completed = create_test_task!(actor, :completed, chat.id)

      for wait_mode <- [nil, "all", "any"] do
        tasks = if wait_mode == "any", do: active_tasks, else: active_tasks ++ [completed]
        started_at = System.monotonic_time(:millisecond)

        assert {:ok, result, _max_tokens} =
                 BackgroundTasksTool.execute(
                   "wait",
                   %{
                     "ids" => Enum.map(tasks, &TaskRef.format_task(&1.id)),
                     "wait_mode" => wait_mode,
                     "timeout_seconds" => 0.03
                   },
                   %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
                 )

        elapsed_ms = System.monotonic_time(:millisecond) - started_at
        assert elapsed_ms >= 30
        assert elapsed_ms < 1_000
        assert result.raw["timed_out"] == true

        assert Enum.map(result.raw["items"], & &1["status"]) ==
                 Enum.map(tasks, &Atom.to_string(&1.status))
      end

      for task <- active_tasks ++ [completed] do
        assert {:ok, current} = Ash.get(BackgroundTask, task.id, actor: actor)
        assert current.cancel_requested == false
        assert current.status == task.status
      end
    end

    test "background wait returns immediately for zero or already elapsed timeouts" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      task = create_test_task!(actor, :running, chat.id)
      ref_id = TaskRef.format_task(task.id)

      for {timeout, created_at} <- [
            {0, nil},
            {10, DateTime.add(DateTime.utc_now(), -20, :second)}
          ] do
        assert {:ok, result, _max_tokens} =
                 BackgroundTasksTool.execute(
                   "wait",
                   %{"ids" => [ref_id], "timeout_seconds" => timeout},
                   %ExecutionContext{
                     owner_id: actor.id,
                     chat_id: chat.id,
                     tool_call_created_at: created_at
                   }
                 )

        assert result.raw["timed_out"] == true
        assert Enum.map(result.raw["items"], &{&1["id"], &1["status"]}) == [{ref_id, "running"}]
        assert String.ends_with?(result.text, "(no new output)")
      end
    end

    test "background wait rejects missing, foreign, and cross-chat tasks and subchats before waiting" do
      %{user: actor} = user_fixture()
      %{user: other} = user_fixture()
      chat = create_empty_chat!(actor)
      other_chat = create_empty_chat!(actor)
      own = create_test_task!(actor, :completed, chat.id)
      cross_chat = create_test_task!(actor, :completed, other_chat.id)
      foreign = create_test_task!(other, :completed)
      detached = create_test_task!(actor, :completed)

      for bad_id <- [
            TaskRef.format_task(Ash.UUID.generate()),
            TaskRef.format_task(foreign.id),
            TaskRef.format_task(cross_chat.id),
            TaskRef.format_task(detached.id),
            "chat:#{other_chat.id}"
          ],
          wait_mode <- ["all", "any"] do
        assert {:error, message} =
                 BackgroundTasksTool.execute(
                   "wait",
                   %{"ids" => [TaskRef.format_task(own.id), bad_id], "wait_mode" => wait_mode},
                   %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
                 )

        assert message =~ "not found"
      end
    end

    test "background wait can be canceled at its interruption boundary" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor)
      task = create_test_task!(actor, :running, chat.id)

      waiter = start_background_wait([TaskRef.format_task(task.id)], actor, chat.id)

      acknowledge_wait_phase(waiter, :protected)
      acknowledge_wait_phase(waiter, :interruptible, :canceled)
      assert Task.await(waiter, 1_000) == :canceled
    end

    test "background wait validates typed ids, wait mode, timeout and execution context" do
      context = %ExecutionContext{owner_id: 1, chat_id: 10}

      for value <- [
            nil,
            [],
            "invalid",
            [123],
            [nil],
            [%{}],
            ["invalid"],
            ["chat:0"],
            ["chat:-1"],
            ["task:nope"]
          ] do
        assert {:error, message} =
                 BackgroundTasksTool.execute("wait", %{"ids" => value}, context)

        assert message =~ "ids"
      end

      for value <- [-1, "1", true, [], %{}] do
        assert {:error, "timeout_seconds must be a non-negative number"} =
                 BackgroundTasksTool.execute(
                   "wait",
                   %{"ids" => ["chat:1"], "timeout_seconds" => value},
                   context
                 )
      end

      args = %{"ids" => ["chat:1"]}

      for value <- ["invalid", "ALL", "", true, false, 1, [], %{}] do
        assert {:error, "wait_mode must be \"all\" or \"any\""} =
                 BackgroundTasksTool.execute("wait", Map.put(args, "wait_mode", value), context)
      end

      assert {:error, "owner_id is required"} =
               BackgroundTasksTool.execute("wait", args, %ExecutionContext{chat_id: 10})

      assert {:error, "chat_id is required"} =
               BackgroundTasksTool.execute("wait", args, %ExecutionContext{owner_id: 1})

      assert {:error, "Waiting for background tasks requires generation execution context."} =
               BackgroundTasksTool.execute("wait", args, nil)
    end
  end

  describe "sleep" do
    test "sleep pauses without execution context" do
      %{user: actor} = user_fixture()
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")
      started_at = System.monotonic_time(:millisecond)

      assert {:ok, %ExecutionResult{} = result} =
               NativeAgentManagement.execute(tool_instance, "sleep", %{"seconds" => 0.02}, nil)

      elapsed_ms = System.monotonic_time(:millisecond) - started_at

      assert elapsed_ms >= 15
      assert result.text == "Paused for 0.02 seconds."
      assert result.raw["sleep"]["seconds"] == 0.02
      assert result.raw["sleep"]["milliseconds"] == 20
      assert result.raw["sleep"]["elapsed_milliseconds"] == 0
      assert result.raw["sleep"]["remaining_milliseconds"] == 20
    end

    test "sleep skips already elapsed persisted duration" do
      %{user: actor} = user_fixture()
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")

      context = %ExecutionContext{
        tool_call_created_at: DateTime.add(DateTime.utc_now(), -1, :second)
      }

      started_at = System.monotonic_time(:millisecond)

      assert {:ok, %ExecutionResult{} = result} =
               NativeAgentManagement.execute(tool_instance, "sleep", %{"seconds" => 0.2}, context)

      elapsed_ms = System.monotonic_time(:millisecond) - started_at

      assert elapsed_ms < 80
      assert result.raw["sleep"]["seconds"] == 0.2
      assert result.raw["sleep"]["milliseconds"] == 200
      assert result.raw["sleep"]["elapsed_milliseconds"] == 200
      assert result.raw["sleep"]["remaining_milliseconds"] == 0
    end

    test "sleep validates duration" do
      %{user: actor} = user_fixture()
      tool_instance = create_tool_instance!(actor, type: "native-agent-management")

      assert {:error, message} =
               NativeAgentManagement.execute(tool_instance, "sleep", %{"seconds" => -1}, nil)

      assert String.contains?(message, "seconds")

      assert {:error, message} =
               NativeAgentManagement.execute(tool_instance, "sleep", %{}, nil)

      assert String.contains?(message, "seconds")
    end
  end

  defp create_test_task!(actor, status, source_chat_id \\ nil) do
    attrs = [
      kind: "test",
      adapter: "test",
      status: status,
      function_name: "test",
      arguments: %{},
      execution_context: %{}
    ]

    attrs =
      if is_integer(source_chat_id),
        do: Keyword.put(attrs, :source_chat_id, source_chat_id),
        else: attrs

    create_background_task!(actor, attrs)
  end

  defp start_background_wait(ids, actor, chat_id, args \\ %{}) do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    Task.Supervisor.async_nolink(supervisor, fn ->
      IntellectualClub.Generation.ToolExecution.run(owner, fn ->
        BackgroundTasksTool.execute(
          "wait",
          Map.put(args, "ids", ids),
          %ExecutionContext{owner_id: actor.id, chat_id: chat_id}
        )
      end)
    end)
  end

  defp acknowledge_wait_phase(waiter, phase, reply \\ :ok) do
    assert_receive {:"$gen_call", from, {:tool_execution_phase, pid, ^phase}}, 1_000
    assert pid == waiter.pid
    GenServer.reply(from, reply)
  end

  defp create_tool_call_item!(assistant, actor) do
    step =
      ChatMessageStep
      |> Ash.Query.filter(chat_message_id == ^assistant.id)
      |> Ash.Query.sort(sequence: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)
      |> case do
        %ChatMessageStep{} = step ->
          step

        nil ->
          step_id = Persistence.ensure_step_started!(assistant.id, %{})
          Ash.get!(ChatMessageStep, step_id, actor: actor)
      end

    next_sequence =
      ChatMessageItem
      |> Ash.Query.filter(chat_message_step_id == ^step.id)
      |> Ash.read!(actor: actor)
      |> Enum.map(& &1.sequence)
      |> Enum.max(fn -> 0 end)
      |> Kernel.+(1)

    ChatMessageItem
    |> Ash.Changeset.for_create(
      :create,
      %{chat_message_step_id: step.id, sequence: next_sequence, type: :tool_call},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp bg_tools do
    %{BackgroundTasksTool.alias_name() => BackgroundTasksTool.builtin_marker()}
  end
end
