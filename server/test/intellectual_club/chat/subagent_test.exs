defmodule IntellectualClub.Chat.SubagentTest do
  use IntellectualClub.DataCase, async: false

  alias IntellectualClub.BackgroundTasks.ReadCursor
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Generation.Worker, as: GenerationWorker
  alias IntellectualClub.Tools.ExecutionContext

  describe "lifecycle cancellation" do
    test "foreign lifecycle and call links do not authorize cancellation, including on recovery" do
      %{user: owner} = user_fixture()
      %{user: other} = user_fixture()
      source = create_tool_call_anchor!(owner)
      child = create_subchat!(owner, source.chat, :spawn)

      owned =
        create_generating_message!(owner, child, lifecycle_parent_message_id: source.message.id)

      foreign =
        for link <- [
              [lifecycle_parent_message_id: source.message.id],
              [source_tool_call_item_id: source.item.id]
            ] do
          create_generating_message!(other, create_empty_chat!(other), link)
        end

      assert :ok = Subagent.cancel_for_lifecycle_message(source.message.id)

      assert Ash.get!(ChatMessage, owned.id, actor: owner).status ==
               :canceled

      assert :ok = Subagent.reconcile_inactive_lifecycle_subchats()

      for msg <- foreign do
        assert Ash.get!(ChatMessage, msg.id, actor: other).status ==
                 :generating
      end
    end
  end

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

    test "running subchat snapshots map worker phases to readable status labels" do
      %{user: actor} = user_fixture()
      parent_chat = create_empty_chat!(actor, subagent: false)
      child_chat = create_subchat!(actor, parent_chat, :spawn)

      child_message =
        create_generating_message!(actor, child_chat, user_text: "Work", step: :waiting_provider)

      [persisted_step] = Ash.load!(child_message, [:steps], actor: actor).steps
      ref_id = TaskRef.format_subchat(child_chat.id)
      now = DateTime.utc_now()

      base_step = RuntimeTrace.new_step(id: persisted_step.id, sequence: 1, started_at: now)

      stub =
        start_supervised!(
          {__MODULE__.SnapshotWorkerStub,
           {child_message.id,
            %{
              status: :generating,
              phase: :provider,
              first_token_at: nil,
              last_activity_at: now,
              step: RuntimeTrace.snapshot(base_step)
            }}}
        )

      assert {:ok, waiting_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert waiting_snap.text =~ "[#{ref_id} | running (waiting for model) | step 1 |"

      # Chat Completions reserves an empty answer item while streaming reasoning; phase stays thinking.
      thinking_step =
        base_step
        |> RuntimeTrace.apply_event({:ensure_item, "reasoning", :reasoning, 1})
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 2})
        |> RuntimeTrace.apply_event({:append_text, "reasoning", :reasoning, 1, "Analyzing..."})

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :provider,
           first_token_at: thinking_step.first_token_at,
           last_activity_at: thinking_step.last_token_at,
           step: RuntimeTrace.snapshot(thinking_step)
         }}
      )

      assert {:ok, thinking_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert thinking_snap.text =~ "[#{ref_id} | running (thinking) | step 1 |"

      writing_step =
        thinking_step
        |> RuntimeTrace.apply_event({:append_text, "answer", :answer, 1, "Drafting reply."})

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :provider,
           first_token_at: writing_step.first_token_at,
           last_activity_at: writing_step.last_token_at,
           step: RuntimeTrace.snapshot(writing_step)
         }}
      )

      assert {:ok, writing_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert writing_snap.text =~ "[#{ref_id} | running (writing) | step 1 |"
      assert writing_snap.text =~ "Drafting reply."

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :tools,
           first_token_at: writing_step.first_token_at,
           last_activity_at: writing_step.last_token_at,
           step: RuntimeTrace.snapshot(%{writing_step | status: :waiting_tools})
         }}
      )

      assert {:ok, tools_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert tools_snap.text =~ "[#{ref_id} | running (running tools) | step 1 |"

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :backoff,
           first_token_at: nil,
           last_activity_at: now,
           step: RuntimeTrace.snapshot(base_step)
         }}
      )

      assert {:ok, backoff_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert backoff_snap.text =~ "[#{ref_id} | running (retrying) | step 1 |"

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :initializing,
           first_token_at: nil,
           last_activity_at: now,
           step: RuntimeTrace.snapshot(base_step)
         }}
      )

      assert {:ok, init_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert init_snap.text =~ "[#{ref_id} | running | step 1 |"
    end

    test "running subchat last activity reflects runtime streaming and persisted active-step items" do
      %{user: actor} = user_fixture()
      parent_chat = create_empty_chat!(actor, subagent: false)
      child_chat = create_subchat!(actor, parent_chat, :spawn)

      child_message =
        create_generating_message!(actor, child_chat, user_text: "Work", step: :waiting_provider)

      [persisted_step] = Ash.load!(child_message, [:steps], actor: actor).steps
      now = DateTime.utc_now()
      stale_ts = DateTime.add(now, -120, :second)

      child_message
      |> Ash.Changeset.for_update(:set_generation_state, %{}, actor: actor)
      |> Ash.Changeset.force_change_attributes(%{created_at: stale_ts, updated_at: stale_ts})
      |> Ash.update!(actor: actor)

      persisted_step
      |> Ash.Changeset.for_update(:update, %{}, actor: actor)
      |> Ash.Changeset.force_change_attributes(%{created_at: stale_ts, updated_at: stale_ts})
      |> Ash.update!(actor: actor)

      stale_runtime_step =
        RuntimeTrace.new_step(id: persisted_step.id, sequence: 1, started_at: stale_ts)
        |> RuntimeTrace.apply_event({:append_text, "answer", :answer, 1, "Streaming"})

      recent_token_ts = DateTime.add(now, -2, :second)

      stub =
        start_supervised!(
          {__MODULE__.SnapshotWorkerStub,
           {child_message.id,
            %{
              status: :generating,
              phase: :provider,
              first_token_at: recent_token_ts,
              last_activity_at: recent_token_ts,
              step: RuntimeTrace.snapshot(stale_runtime_step)
            }}}
        )

      # Active token stream refreshes last activity even when the persisted step started 2 minutes ago.
      assert {:ok, streaming_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert streaming_snap.text =~ ~r/elapsed 2m\d+s/
      assert streaming_snap.text =~ ~r/last activity [0-5]s ago/

      # When last_activity_at is absent, ISO8601 timestamps on runtime_step are still parsed.
      recent_iso_step =
        RuntimeTrace.new_step(
          id: persisted_step.id,
          sequence: 1,
          started_at: DateTime.add(now, -3, :second)
        )

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :provider,
           step: RuntimeTrace.snapshot(recent_iso_step)
         }}
      )

      assert {:ok, iso_snap} = Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)
      assert iso_snap.text =~ ~r/last activity [0-6]s ago/

      # Persisted tool results on the active step refresh last activity during tool execution.
      tool_step =
        RuntimeTrace.new_step(
          id: persisted_step.id,
          sequence: 1,
          started_at: stale_ts,
          status: :waiting_tools
        )

      GenServer.call(
        stub,
        {:set_snapshot,
         %{
           status: :generating,
           phase: :tools,
           last_activity_at: stale_ts,
           step: RuntimeTrace.snapshot(tool_step)
         }}
      )

      tool_call_item =
        create_item!(actor, persisted_step, sequence: 9, type: :tool_call)
        |> Ash.Changeset.for_update(:update, %{}, actor: actor)
        |> Ash.Changeset.force_change_attributes(%{created_at: stale_ts, updated_at: stale_ts})
        |> Ash.update!(actor: actor)

      create_item!(actor, persisted_step,
        sequence: 10,
        type: :tool_result,
        tool_call_item_id: tool_call_item.id
      )

      # Re-stale the step updated_at so only the newly persisted tool_result item is recent.
      persisted_step
      |> then(&Ash.get!(ChatMessageStep, &1.id, actor: actor))
      |> Ash.Changeset.for_update(:update, %{}, actor: actor)
      |> Ash.Changeset.force_change_attributes(%{updated_at: stale_ts})
      |> Ash.update!(actor: actor)

      assert {:ok, tools_snap} =
               Subagent.read_unread_snapshot(child_chat.id, parent_chat.id, actor)

      assert tools_snap.text =~ "running (running tools)"
      assert tools_snap.text =~ ~r/last activity [0-5]s ago/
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
               ReadCursor.read_subchat(
                 parent_chat_id,
                 child_message_id,
                 "12345678",
                 "12345678",
                 :completed
               )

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

      assert {"ABCDEFGH", :unread, false} =
               ReadCursor.read_task(parent_chat_id, task_id, snapshot)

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

      assert {"stderr page 1\n", :unread, true} =
               ReadCursor.read_task(parent_chat_id, task_id, page1)

      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "10"

      assert {"stderr page 2\n", :unread, true} =
               ReadCursor.read_task(parent_chat_id, task_id, page2)

      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "20"

      assert {"stderr page 3\n", :unread, false} =
               ReadCursor.read_task(parent_chat_id, task_id, page3)

      assert ReadCursor.task_backend_cursor(parent_chat_id, task_id) == "30"
    end

    test "reconcile_inactive_lifecycle_subchats cancels generating children whose parent message is terminal" do
      %{user: actor} = user_fixture()
      parent_chat = create_empty_chat!(actor, subagent: false)

      done_parent =
        create_generating_message!(actor, parent_chat,
          user_text: "Finished",
          step: :waiting_provider
        )

      set_message_status!(actor, done_parent, :done)

      active_parent =
        create_generating_message!(actor, parent_chat,
          user_text: "Running",
          step: :waiting_provider
        )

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

  defmodule SnapshotWorkerStub do
    @moduledoc false
    use GenServer

    def start_link({message_id, snapshot}),
      do: GenServer.start_link(__MODULE__, {message_id, snapshot})

    @impl true
    def init({message_id, snapshot}) do
      Registry.register(IntellectualClub.Generation.Registry, {:message, message_id}, %{})
      {:ok, snapshot}
    end

    @impl true
    def handle_call({:set_snapshot, snapshot}, _from, _state),
      do: {:reply, :ok, snapshot}

    def handle_call({:poll, _cursor, _opts}, _from, state),
      do: {:reply, state, state}
  end
end
