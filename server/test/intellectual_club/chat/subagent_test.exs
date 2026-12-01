defmodule IntellectualClub.Chat.SubagentTest do
  use IntellectualClub.DataCase, async: false

  alias IntellectualClub.BackgroundTasks.ReadCursor
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Generation.Worker, as: GenerationWorker
  alias IntellectualClub.Tools.ExecutionContext

  describe "start_invocation/5" do
    test "start invocation commits the reference before provider start and cancels start failures" do
      test_process = self()
      reference = %{chat_id: 11, generation_message_id: 22}

      assert {:error, :provider_failed} =
               Subagent.start_invocation(
                 %ExecutionContext{},
                 reference,
                 [
                   on_reference: fn persisted_reference ->
                     send(test_process, {:phase, :reference, persisted_reference})
                     :ok
                   end
                 ],
                 fn canceled_reference ->
                   send(test_process, {:phase, :cancel, canceled_reference})
                 end,
                 fn ->
                   send(test_process, {:phase, :provider, reference})
                   {:error, :provider_failed}
                 end
               )

      assert_receive {:phase, :reference, ^reference}
      assert_receive {:phase, :provider, ^reference}
      assert_receive {:phase, :cancel, ^reference}
    end

    test "start invocation cancels a failed reference commit without starting the provider" do
      test_process = self()
      reference = %{chat_id: 33, generation_message_id: 44}

      assert {:error, :reference_failed} =
               Subagent.start_invocation(
                 %ExecutionContext{},
                 reference,
                 [
                   on_reference: fn persisted_reference ->
                     send(test_process, {:phase, :reference, persisted_reference})
                     {:error, :reference_failed}
                   end
                 ],
                 fn canceled_reference ->
                   send(test_process, {:phase, :cancel, canceled_reference})
                 end,
                 fn ->
                   send(test_process, {:phase, :provider, reference})
                   {:ok, reference}
                 end
               )

      assert_receive {:phase, :reference, ^reference}
      assert_receive {:phase, :cancel, ^reference}
      refute_receive {:phase, :provider, ^reference}, 10
    end
  end

  describe "background waits" do
    test "await snapshot does not materialize snapshots while the generation process is alive" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor, subagent: true)

      message =
        create_generating_message!(actor, chat, user_text: "Work", step: :waiting_provider)

      test_process = self()

      generation_pid =
        spawn(fn ->
          :yes = :global.register_name(GenerationWorker.global_name(message.id), self())
          send(test_process, {:generation_registered, self()})

          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(generation_pid), do: Process.exit(generation_pid, :kill)
      end)

      assert_receive {:generation_registered, ^generation_pid}

      reference = %{
        primitive: :spawn,
        chat_id: chat.id,
        message_id: message.id,
        generation_message_id: message.id,
        url: "/chats/#{chat.id}"
      }

      snapshot_fun = fn ^reference, ^actor, nil ->
        send(test_process, :snapshot_materialized)
        {:ok, %{status: :completed, result: %{text: "done", raw: %{}}}}
      end

      waiter = Task.async(fn -> Subagent.await_snapshot(reference, actor, snapshot_fun) end)

      refute_receive :snapshot_materialized, 250
      set_message_status!(actor, message, :done)
      send(generation_pid, :stop)

      assert {:ok, %{status: :completed}} = Task.await(waiter, 2_000)
      assert_receive :snapshot_materialized
      refute_receive :snapshot_materialized, 50
    end

    test "read-only background reconciliation never resumes an orphaned generation" do
      %{user: actor} = user_fixture()
      chat = create_empty_chat!(actor, subagent: true)

      message =
        create_generating_message!(actor, chat, user_text: "Work", step: :waiting_provider)

      reference = %{
        primitive: :spawn,
        chat_id: chat.id,
        message_id: message.id,
        generation_message_id: message.id,
        url: "/chats/#{chat.id}"
      }

      snapshot_fun = fn _reference, _actor, _cursor ->
        flunk("a non-terminal read-only reconciliation must not materialize a snapshot")
      end

      assert {:retry, {:generation_worker_not_ready, message_id}} =
               Subagent.reconcile_background_wait_read_only(reference, actor, snapshot_fun)

      assert message_id == message.id
      assert :not_found == IntellectualClub.Generation.Supervisor.get_generation_state(message.id)
      assert {:ok, %{status: :generating}} = Ash.get(ChatMessage, message.id, actor: actor)
    end
  end

  describe "creation policy" do
    test "nested limit counts mixed spawn and fork creation edges" do
      %{user: actor} = user_fixture()
      root = create_empty_chat!(actor, subagent: false)

      fork_child =
        create_subchat!(actor, root, :fork)

      spawn_child =
        create_subchat!(actor, root, :spawn)

      fork_after_spawn =
        create_subchat!(actor, spawn_child, :fork)

      spawn_after_fork =
        create_subchat!(actor, fork_child, :spawn)

      disabled =
        create_agent_tool!(actor, %{"nested_subchats_limit" => 0})

      for source <- [fork_child, spawn_child] do
        assert {:error, message} = Subagent.ensure_creation_allowed(disabled, source, actor)

        assert message ==
                 "Nested subchat creation is unavailable for this subagent. " <>
                   "Continue working on the task yourself without creating another subchat."
      end

      one_level =
        create_agent_tool!(actor, %{"nested_subchats_limit" => 1})

      for source <- [fork_child, spawn_child] do
        assert :ok = Subagent.ensure_creation_allowed(one_level, source, actor)
      end

      for source <- [fork_after_spawn, spawn_after_fork] do
        assert {:error, message} = Subagent.ensure_creation_allowed(one_level, source, actor)

        assert message ==
                 "Nested subchat creation is unavailable for this subagent. " <>
                   "Continue working on the task yourself without creating another subchat."
      end

      two_levels =
        create_agent_tool!(actor, %{"nested_subchats_limit" => 2})

      for source <- [fork_after_spawn, spawn_after_fork] do
        assert :ok = Subagent.ensure_creation_allowed(two_levels, source, actor)
      end
    end

    test "nested limit does not truncate creation depth after 64 ancestors" do
      %{user: actor} = user_fixture()
      root = create_empty_chat!(actor, subagent: false)

      source =
        Enum.reduce(1..65, root, fn _index, parent ->
          create_subchat!(actor, parent, :spawn)
        end)

      limit =
        create_agent_tool!(actor, %{"nested_subchats_limit" => 64})

      assert {:error, message} = Subagent.ensure_creation_allowed(limit, source, actor)

      assert message ==
               "Nested subchat creation is unavailable for this subagent. " <>
                 "Continue working on the task yourself without creating another subchat."
    end

    test "unavailable functions follow the nested limit and handoff policy" do
      %{user: actor} = user_fixture()
      root = create_empty_chat!(actor, subagent: false)

      spawn_child =
        create_subchat!(actor, root, :spawn)

      creation = [
        "fork",
        "fork_background",
        "spawn",
        "spawn_background",
        "followup_subchat",
        "followup_subchat_background",
        "steer_subchat"
      ]

      disabled =
        create_agent_tool!(actor, %{"nested_subchats_limit" => 0})

      assert Subagent.unavailable_functions(disabled, root, actor) == []

      assert Subagent.unavailable_functions(disabled, spawn_child, actor) == [
               "handoff" | creation
             ]

      one_level =
        create_agent_tool!(actor, %{
          "nested_subchats_limit" => 1,
          "allow_handoff_in_subchats" => true
        })

      assert Subagent.unavailable_functions(one_level, spawn_child, actor) == []

      unsaved_fork = %Chat{
        owner_id: actor.id,
        parent_chat_id: spawn_child.id,
        parent_relation_kind: :fork,
        subagent: true
      }

      assert Subagent.unavailable_functions(one_level, unsaved_fork, actor) == creation
    end

    test "handoff policy follows the tool instance that created the subagent lineage" do
      %{user: actor} = user_fixture()
      bot = create_bot!(actor)
      root = create_empty_chat!(actor, subagent: false)

      permissive_creator =
        create_bot_subagent_tool!(actor, bot, %{"allow_handoff_in_subchats" => true})

      restrictive_creator =
        create_bot_subagent_tool!(actor, bot, %{"allow_handoff_in_subchats" => false})

      disabled = create_agent_tool!(actor, %{"allow_handoff_in_subchats" => false})
      enabled = create_agent_tool!(actor, %{"allow_handoff_in_subchats" => true})

      permitted_child =
        create_subchat!(actor, root, :spawn, parent_tool_instance_id: permissive_creator.id)

      restricted_child =
        create_subchat!(actor, root, :spawn, parent_tool_instance_id: restrictive_creator.id)

      assert :ok = Subagent.ensure_handoff_allowed(disabled, context(permitted_child, actor))
      refute "handoff" in Subagent.unavailable_functions(disabled, permitted_child, actor)

      for chat <- [restricted_child] do
        assert {:error, "Handoff is disabled inside subagent chats."} =
                 Subagent.ensure_handoff_allowed(enabled, context(chat, actor))

        assert "handoff" in Subagent.unavailable_functions(enabled, chat, actor)
      end

      # Deleting the creating tool instance clears the lineage, so the
      # executing tool instance decides again.
      Ash.destroy!(restrictive_creator, actor: actor)
      assert Ash.get!(Chat, restricted_child.id, actor: actor).parent_tool_instance_id == nil
      assert :ok = Subagent.ensure_handoff_allowed(enabled, context(restricted_child, actor))

      assert {:error, "Handoff is disabled inside subagent chats."} =
               Subagent.ensure_handoff_allowed(disabled, context(restricted_child, actor))
    end

    test "handoff setting applies to every subagent relation kind" do
      %{user: actor} = user_fixture()
      root = create_empty_chat!(actor, subagent: false)

      fork_child =
        create_subchat!(actor, root, :fork)

      spawn_child =
        create_subchat!(actor, root, :spawn)

      disabled =
        create_agent_tool!(actor, %{"allow_handoff_in_subchats" => false})

      enabled =
        create_agent_tool!(actor, %{"allow_handoff_in_subchats" => true})

      assert :ok = Subagent.ensure_handoff_allowed(disabled, context(root, actor))

      for source <- [fork_child, spawn_child] do
        assert {:error, "Handoff is disabled inside subagent chats."} =
                 Subagent.ensure_handoff_allowed(disabled, context(source, actor))

        assert :ok = Subagent.ensure_handoff_allowed(enabled, context(source, actor))
      end
    end
  end

  describe "lifecycle_states/2" do
    test "lifecycle states expose direct generation and terminal statuses" do
      %{user: actor} = user_fixture()
      parent = create_empty_chat!(actor, subagent: false)

      roots =
        for status <- [:generating, :done, :error, :canceled] do
          root =
            create_subchat!(actor, parent, :fork)

          message =
            create_generating_message!(actor, root, user_text: "Work", step: :waiting_provider)

          if status != :generating do
            set_message_status!(actor, message, status,
              error_detail: if(status == :error, do: "Failed")
            )
          end

          {status, root, message}
        end

      states =
        roots
        |> Enum.map(fn {_status, root, _message} -> root end)
        |> Ash.load!([:last_message], actor: actor)
        |> Subagent.lifecycle_states(actor)

      for {status, root, message} <- roots do
        expected_active_id = if status == :generating, do: message.id, else: nil

        assert %{
                 active_generation_message_id: ^expected_active_id,
                 last_message_status: ^status,
                 message_id: message_id
               } = states[root.id]

        assert message_id == message.id
      end
    end

    test "lifecycle and snapshots ignore unrelated generations even with obsolete continuation payloads" do
      %{user: actor} = user_fixture()
      parent = create_empty_chat!(actor, subagent: false)

      root =
        create_subchat!(actor, parent, :spawn)

      root_message =
        create_generating_message!(actor, root, user_text: "Work", step: :waiting_provider)

      set_message_status!(actor, root_message, :done)

      unrelated = create_empty_chat!(actor)

      unrelated_message =
        create_generating_message!(actor, unrelated,
          user_text: "Work",
          step: :waiting_provider
        )

      create_handoff_result!(actor, root_message, unrelated, unrelated_message)

      reference = %{primitive: :spawn, chat_id: root.id, generation_message_id: root_message.id}
      assert {:ok, snapshot} = Subagent.await_snapshot(reference, actor)
      assert snapshot.status == :completed
      assert snapshot.result.raw["spawn"]["final_message_id"] == root_message.id

      assert :not_found ==
               IntellectualClub.Generation.Supervisor.get_generation_state(unrelated_message.id)

      assert {:ok, %{status: :generating}} =
               Ash.get(ChatMessage, unrelated_message.id, actor: actor)

      root = Ash.load!(root, [:last_message], actor: actor)
      root_id = root.id
      root_message_id = root_message.id

      assert %{
               active_generation_message_id: nil,
               chat_id: ^root_id,
               last_message_status: :done,
               message_id: ^root_message_id
             } = Subagent.lifecycle_states([root], actor)[root.id]
    end
  end

  describe "typed references and virtual read cursor" do
    test "TaskRef formats and parses typed subchat and task identifiers strictly" do
      uuid = Ash.UUID.generate()
      assert TaskRef.format_subchat(6621) == "chat:6621"
      assert TaskRef.format_task(uuid) == "task:#{uuid}"
      assert TaskRef.parse("chat:6621") == {:ok, {:subchat, 6621}}
      assert TaskRef.parse("  task:#{uuid}  ") == {:ok, {:task, uuid}}
      assert TaskRef.parse_subchat("chat:6621") == {:ok, 6621}
      assert TaskRef.parse_subchat("task:#{uuid}") == :error
      assert TaskRef.parse("6621") == :error
      assert TaskRef.parse("chat:0") == :error
      assert TaskRef.parse("chat:abc") == :error
      assert TaskRef.parse("task:not-a-uuid") == :error
      assert TaskRef.parse("") == :error
    end

    test "virtual subchat cursor streams unread steps without duplication, returns final answer on re-read, and resets on retry" do
      parent_chat_id = 1001
      child_message_id = 2002

      # Step 1 intermediate answer while running.
      assert {"Step 1 note", :unread, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "Step 1 note",
                 "Step 1 note",
                 :running
               )

      # Second running poll with no new output returns empty.
      assert {"", :empty, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "Step 1 note",
                 "Step 1 note",
                 :running
               )

      # Completion adds step 2; only the unread delta is returned.
      full = "Step 1 note\n\nFinal synthesis"

      assert {"\n\nFinal synthesis", :unread, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 full,
                 "Final synthesis",
                 :completed
               )

      # Re-reading after completion (e.g. after parent compaction) returns only the final step.
      assert {"Final synthesis", :final_answer, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 full,
                 "Final synthesis",
                 :completed
               )

      # If the prefix diverges (e.g. step auto-retry replaced text), the cursor resets safely.
      assert {"Retried output", :unread, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "Retried output",
                 "Retried output",
                 :running
               )
    end

    test "virtual cursor paginates long final re-reads without looping for both subchats and tasks" do
      parent_chat_id = 3001
      child_message_id = 4002
      task_id = Ash.UUID.generate()

      # Subchat: read once completely, then re-read with a 4-byte limit.
      assert {"12345678", :unread, false} =
               ReadCursor.read_subchat(parent_chat_id, child_message_id, "12345678", "12345678", :completed)

      assert {"1234", :final_answer, true} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "12345678",
                 "12345678",
                 :completed,
                 max_bytes: 4
               )

      assert {"5678", :final_answer, false} =
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "12345678",
                 "12345678",
                 :completed,
                 max_bytes: 4
               )

      # Background task: read once completely, then re-read with a 4-byte limit.
      snapshot = %{"status" => "completed", "result" => %{"text" => "ABCDEFGH"}}
      assert {"ABCDEFGH", :unread, false} = ReadCursor.read_task(parent_chat_id, task_id, snapshot)

      assert {"ABCD", :final_answer, true} =
               ReadCursor.read_task(parent_chat_id, task_id, snapshot, max_bytes: 4)

      assert {"EFGH", :final_answer, false} =
               ReadCursor.read_task(parent_chat_id, task_id, snapshot, max_bytes: 4)
    end

    test "virtual task cursor drains persisted progress across pages on first read after failure" do
      parent_chat_id = 3002
      task_id = Ash.UUID.generate()

      page1 = %{
        "status" => "failed",
        "progress" => [%{"text" => "stderr page 1\n"}],
        "next_cursor" => "10",
        "has_more_progress" => true,
        "result" => nil
      }

      page2 = %{
        "status" => "failed",
        "progress" => [%{"text" => "stderr page 2\n"}],
        "next_cursor" => "20",
        "has_more_progress" => true,
        "result" => nil
      }

      page3 = %{
        "status" => "failed",
        "progress" => [%{"text" => "stderr page 3\n"}],
        "next_cursor" => "30",
        "has_more_progress" => false,
        "result" => nil
      }

      assert {"stderr page 1\n", :unread, true} = ReadCursor.read_task(parent_chat_id, task_id, page1)
      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "10"

      assert {"stderr page 2\n", :unread, true} = ReadCursor.read_task(parent_chat_id, task_id, page2)
      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "20"

      assert {"stderr page 3\n", :unread, false} = ReadCursor.read_task(parent_chat_id, task_id, page3)
      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "30"
    end

    test "reconcile_inactive_lifecycle_subchats cancels generating children whose parent message is terminal" do
      %{user: actor} = user_fixture()
      parent_chat = create_empty_chat!(actor, subagent: false)

      done_parent =
        create_generating_message!(actor, parent_chat, user_text: "Finished", step: :waiting_provider)

      set_message_status!(actor, done_parent, :done)

      active_parent =
        create_generating_message!(actor, parent_chat, user_text: "Running", step: :waiting_provider)

      orphan_child_chat = create_subchat!(actor, parent_chat, :spawn)
      live_child_chat = create_subchat!(actor, parent_chat, :spawn)

      orphan_child_msg =
        create_generating_message!(actor, orphan_child_chat,
          user_text: "Orphan work",
          step: :waiting_provider,
          lifecycle_parent_message_id: done_parent.id
        )

      live_child_msg =
        create_generating_message!(actor, live_child_chat,
          user_text: "Live work",
          step: :waiting_provider,
          lifecycle_parent_message_id: active_parent.id
        )

      assert :ok = Subagent.reconcile_inactive_lifecycle_subchats()

      assert Ash.get!(ChatMessage, orphan_child_msg.id, actor: actor).status == :canceled
      assert Ash.get!(ChatMessage, live_child_msg.id, actor: actor).status == :generating
    end
  end

  defp context(chat, actor) do
    %ExecutionContext{owner_id: actor.id, chat_id: chat.id}
  end

  defp create_agent_tool!(actor, config) do
    create_tool_instance!(actor,
      type: "native-agent-management",
      name: unique_name("Agent management"),
      alias: "agent_management_#{System.unique_integer([:positive])}",
      config: config
    )
  end

  defp create_bot_subagent_tool!(actor, bot, config) do
    create_tool_instance!(actor,
      type: "native-bot-subagent",
      name: unique_name("Bot subagent"),
      alias: "bot_subagent_#{System.unique_integer([:positive])}",
      config: Map.put(config, "bot_id", bot.id)
    )
  end
end
