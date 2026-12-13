defmodule IntellectualClub.Generation.PersistenceTest do
  use IntellectualClub.DataCase, async: false

  import IntellectualClub.Test.GenerationRuntime, only: [with_generation_lease: 2]

  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageContent
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Handoff
  alias IntellectualClub.Chat.LinkedForkCleanup
  alias IntellectualClub.Chat.QueuedMessages
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Generation.Persistence
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Generation.StepRequests
  alias IntellectualClub.Generation.Supervisor, as: GenerationSupervisor
  alias IntellectualClub.Llm.LlmUsageRecord
  alias IntellectualClub.Files.File, as: StoredFile

  require Ash.Query

  describe "provider completion" do
    test "persisted intermediate steps get finished_at while the next step remains open" do
      %{user: actor} = user_fixture()

      chat =
        create_chat!(actor)

      {:ok, user_message} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      assistant_message =
        create!(
          ChatMessage,
          :create_generating_assistant,
          %{chat_id: chat.id, parent_id: user_message.id, token_count: 0},
          actor
        )

      assert assistant_message.finished_at == nil

      step_1_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{
            "model" => "demo-model",
            "messages" => [%{"role" => "user", "content" => "Hello"}]
          },
          []
        )

      step_1 =
        RuntimeTrace.new_step(
          id: step_1_id,
          sequence: 1,
          raw_request: StepRequests.request_for_step!(step_1_id, actor: actor)
        )
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 1})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Step one"})

      :ok = Persistence.persist_step_trace_only!(assistant_message.id, step_1)

      step_2_id =
        with_generation_lease(assistant_message.id, fn lease ->
          Persistence.ensure_step_started!(
            assistant_message.id,
            2,
            %{
              "model" => "demo-model",
              "messages" => [%{"role" => "assistant", "content" => "Step one"}]
            },
            lease: lease
          )
        end)

      step_2 =
        RuntimeTrace.new_step(
          id: step_2_id,
          sequence: 2,
          raw_request: StepRequests.request_for_step!(step_2_id, actor: actor)
        )
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 1})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Final answer"})

      interim_message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:finished_at]]
        )

      assert interim_message.finished_at == nil

      [persisted_step_1, open_step_2] = Enum.sort_by(interim_message.steps || [], & &1.sequence)
      assert persisted_step_1.sequence == 1
      assert %DateTime{} = persisted_step_1.finished_at
      assert open_step_2.sequence == 2
      assert open_step_2.finished_at == nil

      Persistence.persist_completed!(assistant_message.id, step_2)

      final_message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:finished_at]]
        )

      assert final_message.status == :done
      assert %DateTime{} = final_message.finished_at

      finished_steps = Enum.sort_by(final_message.steps || [], & &1.sequence)
      assert Enum.map(finished_steps, & &1.sequence) == [1, 2]
      assert Enum.all?(finished_steps, &match?(%DateTime{}, &1.finished_at))
    end

    test "persist_completed! stores provider token boundaries for the step" do
      %{user: actor} = user_fixture()

      chat =
        create_chat!(actor)

      {:ok, user_message} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      assistant_message =
        create!(
          ChatMessage,
          :create_generating_assistant,
          %{chat_id: chat.id, parent_id: user_message.id, token_count: 0},
          actor
        )

      started_at = ~U[2026-04-16 10:00:00.000000Z]
      first_token_at = ~U[2026-04-16 10:00:00.250000Z]
      last_token_at = ~U[2026-04-16 10:00:02.250000Z]

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{
            "model" => "demo-model",
            "messages" => [%{"role" => "user", "content" => "Hello"}]
          },
          started_at: started_at
        )

      runtime_step =
        RuntimeTrace.new_step(
          id: step_id,
          sequence: 1,
          started_at: started_at,
          raw_request: StepRequests.request_for_step!(step_id, actor: actor),
          output_tokens: 12
        )
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 1})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Final answer"})

      runtime_step = %{
        runtime_step
        | first_token_at: first_token_at,
          last_token_at: last_token_at
      }

      :ok = Persistence.persist_completed!(assistant_message.id, runtime_step)

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:first_token_at, :last_token_at, :finished_at]]
        )

      [step] = Enum.sort_by(message.steps || [], & &1.sequence)
      assert step.first_token_at == first_token_at
      assert step.last_token_at == last_token_at
      assert %DateTime{} = step.finished_at
    end

    test "persist_completed! keeps mixed answer types and counts handoff summary text" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model"},
          []
        )

      runtime_step =
        RuntimeTrace.new_step(id: step_id, sequence: 1, raw_request: %{"model" => "demo-model"})
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 1})
        |> RuntimeTrace.apply_event({:ensure_item, "handoff-summary", :handoff_summary, 2})
        |> RuntimeTrace.apply_event(
          {:set_text, "handoff-summary", :handoff_summary, 1, "Transfer summary text"}
        )
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Ordinary answer"})

      assert %DateTime{} = runtime_step.first_token_at
      :ok = Persistence.persist_completed!(assistant_message.id, runtime_step)

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert message.token_count > 0
      assert [step] = message.steps

      assert Enum.map(Enum.sort_by(step.items, & &1.sequence), & &1.type) == [
               :answer,
               :handoff_summary
             ]
    end

    test "persist_completed! records durable usage for assistant steps" do
      %{user: actor} = user_fixture()
      provider = create_provider!(actor, name: "Usage provider")
      configuration = create_configuration!(actor, provider: provider, model_name: "usage-model")

      chat =
        create!(
          Chat,
          :create,
          %{
            llm_configuration_id: configuration.id,
            note: ""
          },
          actor
        )

      {:ok, user_message} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      assistant_message =
        create!(
          ChatMessage,
          :create_generating_assistant,
          %{
            chat_id: chat.id,
            parent_id: user_message.id,
            llm_configuration_id: configuration.id,
            token_count: 0
          },
          actor
        )

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "usage-model"},
          []
        )

      runtime_step =
        RuntimeTrace.new_step(id: step_id, sequence: 1, raw_request: %{"model" => "usage-model"})
        |> RuntimeTrace.apply_event(
          {:set_step_usage,
           %{
             input_tokens: 11,
             output_tokens: 7,
             cost: 0.015,
             responses: %{"total_tokens" => 18}
           }}
        )
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 1})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Final answer"})

      :ok = Persistence.persist_completed!(assistant_message.id, runtime_step)

      [usage] =
        LlmUsageRecord
        |> Ash.Query.filter(chat_message_step_id_snapshot == ^step_id)
        |> Ash.read!(actor: actor)

      assert usage.usage_user_id_snapshot == actor.id
      assert usage.configuration_owner_id_snapshot == actor.id
      assert usage.llm_configuration_id_snapshot == configuration.id
      assert usage.chat_message_id_snapshot == assistant_message.id
      assert usage.step_sequence == 1
      assert usage.input_tokens == 11
      assert usage.output_tokens == 7
      assert usage.cost == 0.015
      assert usage.raw_usage["responses"] == %{"total_tokens" => 18}

      changed_runtime_step =
        RuntimeTrace.apply_event(
          runtime_step,
          {:set_step_usage, %{input_tokens: 999, output_tokens: 999, cost: 999.0}}
        )

      :ok = Persistence.persist_completed!(assistant_message.id, changed_runtime_step)
      fields = Enum.map(Ash.Resource.Info.attributes(LlmUsageRecord), & &1.name)
      persisted_usage = Ash.get!(LlmUsageRecord, usage.id, actor: actor)
      assert Map.take(persisted_usage, fields) == Map.take(usage, fields)
    end

    test "status-only transitions preserve immutable provider usage without accounting copied steps" do
      %{user: actor} = user_fixture()
      provider = create_provider!(actor, name: "Usage lifecycle provider")

      configuration =
        create_configuration!(actor, provider: provider, model_name: "usage-lifecycle-model")

      chat =
        create!(Chat, :create, %{llm_configuration_id: configuration.id, note: ""}, actor)

      {:ok, user_message} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      assistant_message =
        create!(
          ChatMessage,
          :create_generating_assistant,
          %{
            chat_id: chat.id,
            parent_id: user_message.id,
            llm_configuration_id: configuration.id,
            token_count: 0
          },
          actor
        )

      copied_step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "usage-lifecycle-model"},
          []
        )

      ChatMessageStep
      |> Ash.get!(copied_step_id, actor: actor)
      |> Ash.Changeset.for_update(
        :update,
        %{input_tokens: 10, output_tokens: 5, cost: 0.02, status: :waiting_tools},
        actor: actor
      )
      |> Ash.update!(actor: actor)

      :ok = Persistence.mark_step_done!(copied_step_id)

      assert [] ==
               LlmUsageRecord
               |> Ash.Query.filter(chat_message_step_id_snapshot == ^copied_step_id)
               |> Ash.read!(actor: actor)

      provider_step_id =
        with_generation_lease(assistant_message.id, fn lease ->
          Persistence.ensure_step_started!(
            assistant_message.id,
            2,
            %{"model" => "usage-lifecycle-model"},
            lease: lease
          )
        end)

      runtime_step =
        RuntimeTrace.new_step(
          id: provider_step_id,
          sequence: 2,
          raw_request: %{"model" => "usage-lifecycle-model"}
        )
        |> RuntimeTrace.apply_event(
          {:set_step_usage, %{input_tokens: 12, output_tokens: 6, cost: 0.03}}
        )
        |> add_tool_call_to_runtime_step("usage_call", "demo__echo", %{"value" => "ok"}, 1)

      %{tool_calls: [_call]} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      [waiting_usage] =
        LlmUsageRecord
        |> Ash.Query.filter(chat_message_step_id_snapshot == ^provider_step_id)
        |> Ash.read!(actor: actor)

      assert waiting_usage.status == :waiting_tools
      assert waiting_usage.cost == 0.03

      :ok = Persistence.mark_step_done!(provider_step_id)

      [done_usage] =
        LlmUsageRecord
        |> Ash.Query.filter(chat_message_step_id_snapshot == ^provider_step_id)
        |> Ash.read!(actor: actor)

      assert done_usage.id == waiting_usage.id
      fields = Enum.map(Ash.Resource.Info.attributes(LlmUsageRecord), & &1.name)
      assert Map.take(done_usage, fields) == Map.take(waiting_usage, fields)
    end

    test "persist_step_trace_only! does not create usage records for user messages" do
      %{user: actor} = user_fixture()
      provider = create_provider!(actor, name: "User usage provider")

      configuration =
        create_configuration!(actor, provider: provider, model_name: "user-usage-model")

      chat =
        create!(Chat, :create, %{llm_configuration_id: configuration.id, note: ""}, actor)

      user_message =
        create!(
          ChatMessage,
          :add_message,
          %{
            chat_id: chat.id,
            role: :user,
            status: :done,
            llm_configuration_id: configuration.id,
            token_count: 0
          },
          actor
        )

      step_id =
        Persistence.ensure_step_started!(
          user_message.id,
          1,
          %{"model" => "user-usage-model"},
          []
        )

      runtime_step =
        RuntimeTrace.new_step(
          id: step_id,
          sequence: 1,
          raw_request: %{"model" => "user-usage-model"}
        )
        |> RuntimeTrace.apply_event(
          {:set_step_usage, %{input_tokens: 3, output_tokens: 0, cost: 0.001}}
        )

      :ok = Persistence.persist_step_trace_only!(user_message.id, runtime_step)

      usage_records =
        LlmUsageRecord
        |> Ash.Query.filter(chat_message_step_id_snapshot == ^step_id)
        |> Ash.read!(actor: actor)

      assert usage_records == []
    end

    test "persist_provider_completed! stores provider rows and replaces stale step items" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      first_runtime_step =
        tool_call_runtime_step(step_id, "call_1", "demo__first", %{"value" => 1})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_1"}})

      first = Persistence.persist_provider_completed!(assistant_message.id, first_runtime_step)
      [first_call] = first.tool_calls

      assert first.step.status == :waiting_tools
      assert first.step.raw_response == %{"id" => "resp_1"}
      assert first_call.call_id == "call_1"
      assert is_integer(first_call.item_id)

      second_runtime_step =
        tool_call_runtime_step(step_id, "call_2", "demo__second", %{"value" => 2})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_2"}})

      second = Persistence.persist_provider_completed!(assistant_message.id, second_runtime_step)
      [second_call] = second.tool_calls

      assert second.step.raw_response == %{"id" => "resp_2"}
      assert second_call.call_id == "call_2"
      assert second_call.item_id != first_call.item_id
      assert {:error, _error} = Ash.get(ChatMessageItem, first_call.item_id, actor: actor)
    end

    test "queued image steering is pinned, transferred and retained when its step is retried" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      provider = IntellectualClub.Llm.Providers.Responses
      images = IntellectualClub.Generation.RequestImages
      context = %{adapter_module: provider, supports_image_input: true}
      original = %{"model" => "test-model", "input" => []}
      step_id = Persistence.ensure_step_started!(message.id, 1, original, [])
      file = create_file!(filename: "steer.png", mime_type: "image/png", payload: png_1x1())

      assert {:ok, queued} =
               QueuedMessages.enqueue_steer(message.id, %{file_ids: [file.id]}, actor)

      spec = QueuedMessages.steering_spec(queued)
      request = provider.inject_steering(original, [spec], context).raw_request

      delivered =
        with_generation_lease(message.id, fn lease ->
          Persistence.persist_queued_steering_before_provider!(
            message.id,
            step_id,
            [spec],
            request,
            lease: lease,
            request_context: context
          )
        end)

      assert {:ok, %{status: :delivered, contents: []}} = QueuedMessages.get(queued.id, actor)

      assert {:ok, wire} =
               images.hydrate(delivered.raw_request, delivered.step_id,
                 mapper: images.mapper(provider)
               )

      assert Enum.any?(hd(wire["input"])["content"], fn block ->
               block["type"] == "input_image" and
                 String.starts_with?(block["image_url"], "data:image/png;base64,")
             end)

      specs = Persistence.steering_specs_for_step!(delivered.step_id)
      assert [media] = hd(specs).contents |> Enum.filter(&(&1.kind == :media))
      assert media.file_id == file.id

      # The retry must keep the original file UUID as well as the pinned request bytes.
      replacement =
        with_generation_lease(message.id, fn lease ->
          Persistence.replace_steps_for_retry!(message.id, 2, delivered.raw_request, specs, nil,
            lease: lease,
            request_context: context,
            return_request?: true
          )
        end)

      restored = Persistence.steering_specs_for_step!(replacement.step.id)
      assert [restored_media] = hd(restored).contents |> Enum.filter(&(&1.kind == :media))
      assert restored_media.file_id == file.id
      assert {:ok, {retained, payload}} = IntellectualClub.Files.load_payload(file.id)
      assert retained.external_id == file.external_id
      assert payload == png_1x1()

      assert {:ok, ^wire} =
               images.hydrate(replacement.request, replacement.step.id,
                 mapper: images.mapper(provider)
               )
    end

    test "changed steering attachments reject an obsolete delivery snapshot" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      original = %{"model" => "demo-model", "messages" => []}
      step_id = Persistence.ensure_step_started!(message.id, 1, original, [])
      file = create_file!()
      other = create_file!(filename: "replacement.txt")

      assert {:ok, queued} =
               QueuedMessages.enqueue_steer(
                 message.id,
                 %{content: "Read", file_ids: [file.id]},
                 actor
               )

      spec = QueuedMessages.steering_spec(queued)
      media = Enum.find(queued.contents, &(&1.kind == :media))

      assert {:ok, _updated} =
               QueuedMessages.update(
                 queued.id,
                 %{remove_content_ids: [media.id], file_ids: [other.id]},
                 actor
               )

      with_generation_lease(message.id, fn lease ->
        assert {:error, :queued_steering_changed} =
                 Persistence.persist_queued_steering_before_provider!(
                   message.id,
                   step_id,
                   [spec],
                   original,
                   lease: lease
                 )
      end)

      assert {:ok, %{status: :pending}} = QueuedMessages.get(queued.id, actor)
      assert {:ok, {_file, _payload}} = IntellectualClub.Files.load_payload(other.id)
    end

    test "provider trace sequences are shifted past every leading steering item" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      %{runtime_step: runtime_step} =
        persist_queued_steering!(
          assistant_message,
          step_id,
          "Change direction",
          %{
            "model" => "demo-model",
            "messages" => [%{"role" => "user", "content" => "Change direction"}]
          },
          actor
        )

      runtime_step =
        runtime_step
        |> RuntimeTrace.apply_event({:ensure_item, "reasoning", :reasoning, 1})
        |> RuntimeTrace.apply_event({:set_text, "reasoning", :reasoning, 1, "Private reasoning"})
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 2})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 2, "Final answer"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_steered"}})

      %{step: persisted_step} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      items = Enum.sort_by(persisted_step.items, & &1.sequence)

      assert Enum.map(items, &{&1.sequence, &1.type}) == [
               {1, :steering},
               {2, :reasoning},
               {3, :answer}
             ]
    end
  end

  describe "terminal partial output" do
    test "cancel keeps durable steering, partial provider output, and usage" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      %{runtime_step: runtime_step} =
        persist_queued_steering!(
          assistant_message,
          step_id,
          "Do not continue",
          %{
            "model" => "demo-model",
            "messages" => [%{"role" => "user", "content" => "Do not continue"}]
          },
          actor
        )

      runtime_step =
        runtime_step
        |> RuntimeTrace.apply_event({:ensure_item, "reasoning", :reasoning, 1})
        |> RuntimeTrace.apply_event({:set_text, "reasoning", :reasoning, 1, "Partial reasoning"})
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 2})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Partial answer"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "partial"}})
        |> RuntimeTrace.apply_event({:set_step_usage, %{input_tokens: 20, output_tokens: 5}})

      :ok = Persistence.persist_canceled!(assistant_message.id, runtime_step)

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert message.status == :canceled
      assert message.token_count > 0
      assert [interrupted, step] = Enum.sort_by(message.steps, & &1.sequence)
      assert interrupted.id == step_id
      assert interrupted.status == :canceled
      refute Enum.any?(interrupted.items, &(&1.type == :answer))
      assert step.id == runtime_step.id
      assert step.id != step_id
      assert step.status == :canceled
      assert step.raw_response == %{"id" => "partial"}
      assert step.input_tokens == 20
      assert step.output_tokens == 5
      assert %DateTime{} = step.first_token_at

      items = Enum.sort_by(step.items, & &1.sequence)
      assert Enum.map(items, & &1.type) == [:steering, :reasoning, :answer]

      assert persisted_item_text(Enum.find(items, &(&1.type == :reasoning))) ==
               "Partial reasoning"

      assert persisted_item_text(Enum.find(items, &(&1.type == :answer))) == "Partial answer"
    end

    test "terminal error keeps partial provider output and usage" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      runtime_step =
        RuntimeTrace.new_step(
          id: step_id,
          sequence: 1,
          raw_request: %{"model" => "demo-model", "messages" => []}
        )
        |> RuntimeTrace.apply_event({:ensure_item, "reasoning", :reasoning, 1})
        |> RuntimeTrace.apply_event({:set_text, "reasoning", :reasoning, 1, "Partial reasoning"})
        |> RuntimeTrace.apply_event({:ensure_item, "answer", :answer, 2})
        |> RuntimeTrace.apply_event({:set_text, "answer", :answer, 1, "Partial answer"})
        |> RuntimeTrace.apply_event({:ensure_item, "error", :error, 3})
        |> RuntimeTrace.apply_event({:set_text, "error", :error, 1, "Stream failed"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "partial-error"}})
        |> RuntimeTrace.apply_event({:set_step_usage, %{input_tokens: 30, output_tokens: 7}})

      :ok = Persistence.persist_error!(assistant_message.id, runtime_step, "Stream failed")

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert message.status == :error
      assert message.error_detail == "Stream failed"
      assert message.token_count > 0
      assert [step] = message.steps
      assert step.status == :error
      assert step.raw_response == %{"id" => "partial-error"}
      assert step.input_tokens == 30
      assert step.output_tokens == 7
      assert %DateTime{} = step.first_token_at

      items = Enum.sort_by(step.items, & &1.sequence)
      assert Enum.map(items, & &1.type) == [:reasoning, :answer, :error]

      assert persisted_item_text(Enum.find(items, &(&1.type == :reasoning))) ==
               "Partial reasoning"

      assert persisted_item_text(Enum.find(items, &(&1.type == :answer))) == "Partial answer"
      assert persisted_item_text(Enum.find(items, &(&1.type == :error))) == "Stream failed"
    end

    test "canceling while tools run keeps the durable provider trace and tool results" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      runtime_step =
        tool_call_runtime_step(step_id, "call_1", "demo__echo", %{"value" => "one"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_1"}})

      %{step: provider_step, tool_calls: [call]} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      steering_item_id =
        create_archived_steering_item!(step_id, "Keep the completed work", :after_response, actor).id

      result = %{
        text: "tool output",
        result_raw: %{"ok" => true},
        media_contents: [],
        artifact_contents: []
      }

      persisted_result =
        Persistence.persist_tool_result!(assistant_message.id, step_id, call, result)

      :ok = Persistence.persist_canceled_from_step!(assistant_message.id, step_id)

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert message.status == :canceled
      assert [step] = message.steps
      assert step.status == :canceled
      assert step.raw_response == provider_step.raw_response

      items_by_id = Map.new(step.items, &{&1.id, &1})
      assert Map.has_key?(items_by_id, call.item_id)
      assert Map.has_key?(items_by_id, persisted_result.item_id)
      assert Map.has_key?(items_by_id, steering_item_id)

      assert step.items |> Enum.map(& &1.type) |> Enum.sort() == [
               :steering,
               :tool_call,
               :tool_result
             ]
    end
  end

  describe "tool results" do
    test "ChatMessageItem requires a canonical tool call link for new tool result items" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)
      step = create_demo_step!(actor, assistant_message.id, 1)
      answer_item = create_item!(actor, step.id, sequence: 1, type: :answer)
      tool_call_item = create_item!(actor, step.id, sequence: 2, type: :tool_call)

      assert {:error, _error} =
               ChatMessageItem
               |> Ash.Changeset.for_create(
                 :create,
                 %{chat_message_step_id: step.id, sequence: 3, type: :tool_result},
                 actor: actor
               )
               |> Ash.create(actor: actor)

      assert {:error, _error} =
               ChatMessageItem
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   chat_message_step_id: step.id,
                   sequence: 3,
                   type: :tool_result,
                   tool_call_item_id: answer_item.id
                 },
                 actor: actor
               )
               |> Ash.create(actor: actor)

      assert {:ok, result_item} =
               ChatMessageItem
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   chat_message_step_id: step.id,
                   sequence: 3,
                   type: :tool_result,
                   tool_call_item_id: tool_call_item.id
                 },
                 actor: actor
               )
               |> Ash.create(actor: actor)

      assert result_item.tool_call_item_id == tool_call_item.id
    end

    test "ChatMessageItem rejects tool result links to another step" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)
      step_1 = create_demo_step!(actor, assistant_message.id, 1)
      step_2 = create_demo_step!(actor, assistant_message.id, 2)
      other_step_call = create_item!(actor, step_2.id, sequence: 1, type: :tool_call)

      assert {:error, _error} =
               ChatMessageItem
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   chat_message_step_id: step_1.id,
                   sequence: 1,
                   type: :tool_result,
                   tool_call_item_id: other_step_call.id
                 },
                 actor: actor
               )
               |> Ash.create(actor: actor)
    end

    test "persist_tool_result! links results idempotently and list_missing_tool_calls! uses persisted links" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      runtime_step =
        tool_call_runtime_step(step_id, "call_1", "demo__echo", %{"value" => "one"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_1"}})

      %{tool_calls: [call]} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      assert %DateTime{} = call.created_at
      assert [missing] = Persistence.list_missing_tool_calls!(step_id)
      assert missing.item_id == call.item_id
      assert missing.created_at == call.created_at

      result = %{
        text: "tool output",
        result_raw: %{"ok" => true},
        media_contents: [],
        artifact_contents: []
      }

      persisted_result =
        Persistence.persist_tool_result!(assistant_message.id, step_id, call, result)

      retry_result = Persistence.persist_tool_result!(assistant_message.id, step_id, call, result)

      assert persisted_result.item_id == retry_result.item_id
      assert persisted_result.tool_call_item_id == call.item_id
      assert persisted_result.responses_item["id"] == retry_result.responses_item["id"]
      assert Persistence.list_missing_tool_calls!(step_id) == []
    end

    test "interruption receipts retain real results and close only missing calls idempotently" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(message.id, %{"model" => "demo-model", "messages" => []})

      runtime_step =
        RuntimeTrace.new_step(
          id: step_id,
          sequence: 1,
          raw_request: %{"model" => "demo-model", "messages" => []}
        )
        |> add_tool_call_to_runtime_step("call_1", "tool__safe", %{}, 1)
        |> add_tool_call_to_runtime_step("call_2", "tool__unsafe", %{}, 2)
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "response"}})

      %{tool_calls: [first, second]} =
        Persistence.persist_provider_completed!(message.id, runtime_step)

      {:ok, queued} =
        IntellectualClub.Chat.QueuedMessages.enqueue_steer(message.id, "Change", actor)

      assert Persistence.request_tool_interruptions!(
               message.id,
               step_id,
               &(&1.name == "tool__safe")
             ) == [first.item_id]

      assert {:ok, _} = IntellectualClub.Chat.QueuedMessages.deliver_now(queued.id, actor)

      assert Enum.sort(
               Persistence.request_tool_interruptions!(
                 message.id,
                 step_id,
                 &(&1.name == "tool__safe")
               )
             ) ==
               Enum.sort([first.item_id, second.item_id])

      # A protected result writer wins before the batch has drained.
      original =
        Persistence.persist_tool_result!(message.id, step_id, first, %{
          text: "Already completed",
          result_raw: %{"ok" => true}
        })

      assert :ok = Persistence.finish_tool_interruptions!(message.id, step_id)
      results = Persistence.load_step_for_followup!(step_id).results
      assert [real, interrupted] = results
      assert real.item_id == original.item_id
      assert real.text == "Already completed"

      assert interrupted.result_raw == %{
               "isError" => true,
               "code" => "interrupted_by_steering",
               "outcome" => "unknown"
             }

      assert :ok = Persistence.finish_tool_interruptions!(message.id, step_id)

      assert Enum.map(Persistence.load_step_for_followup!(step_id).results, & &1.item_id) ==
               Enum.map(results, & &1.item_id)

      assert [] == Persistence.list_missing_tool_calls!(step_id)
    end

    test "persist_tool_result! gives parallel tool results non-conflicting stable sequences" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      runtime_step =
        RuntimeTrace.new_step(
          id: step_id,
          sequence: 1,
          raw_request: %{"model" => "demo-model", "messages" => []}
        )
        |> add_tool_call_to_runtime_step("call_1", "demo__one", %{"value" => 1}, 1)
        |> add_tool_call_to_runtime_step("call_2", "demo__two", %{"value" => 2}, 2)
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_1"}})

      %{tool_calls: tool_calls} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      results =
        tool_calls
        |> Task.async_stream(
          fn call ->
            Persistence.persist_tool_result!(assistant_message.id, step_id, call, %{
              text: "tool output #{call.call_id}",
              result_raw: %{"ok" => true},
              media_contents: [],
              artifact_contents: []
            })
          end,
          max_concurrency: 2,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.map(results, & &1.tool_call_item_id) |> Enum.sort() ==
               Enum.map(tool_calls, & &1.item_id) |> Enum.sort()

      assert results |> Enum.map(& &1.sequence) |> Enum.uniq() |> length() == 2
      assert Persistence.list_missing_tool_calls!(step_id) == []
    end

    test "recovered tool steps expose artifacts separately from tool media" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      file = create_file!(filename: "plot.png", mime_type: "image/png", payload: png_1x1())
      req = %{"model" => "demo-model", "messages" => []}
      step_id = Persistence.ensure_step_started!(message.id, 1, req, [])
      step = tool_call_runtime_step(step_id, "call_upload", "demo__upload_file", %{})
      %{tool_calls: [call]} = Persistence.persist_provider_completed!(message.id, step)

      Persistence.persist_tool_result!(message.id, step_id, call, %{
        text: "Uploaded",
        media_contents: [],
        artifact_contents: [%{file_id: file.id}]
      })

      assert %{
               artifacts: [%{type: :artifact, contents: [content]}],
               results: [%{media_contents: []}]
             } =
               Persistence.load_step_for_followup!(step_id)

      assert content.file.external_id == file.external_id
      assert content.file.sha256 == file.sha256
    end

    test "after-response steering survives tool recovery and the next-step transition" do
      %{user: actor} = user_fixture()
      assistant_message = create_generating_assistant_message!(actor)

      step_id =
        Persistence.ensure_step_started!(
          assistant_message.id,
          1,
          %{"model" => "demo-model", "messages" => []},
          []
        )

      runtime_step =
        tool_call_runtime_step(step_id, "call_steer", "demo__echo", %{"value" => "one"})
        |> RuntimeTrace.apply_event({:set_step_raw_response, %{"id" => "resp_steer"}})

      %{tool_calls: [call]} =
        Persistence.persist_provider_completed!(assistant_message.id, runtime_step)

      steering_item_id =
        create_archived_steering_item!(
          step_id,
          "Use the tool result differently",
          :after_response,
          actor
        ).id

      Persistence.persist_tool_result!(assistant_message.id, step_id, call, %{
        text: "tool output",
        result_raw: %{"ok" => true},
        media_contents: [],
        artifact_contents: []
      })

      followup = Persistence.load_step_for_followup!(step_id)

      assert [%{item_id: ^steering_item_id, text: "Use the tool result differently"}] =
               followup.steering_items

      next_request = %{
        "model" => "demo-model",
        "messages" => [%{"role" => "user", "content" => "Use the tool result differently"}]
      }

      transition =
        with_generation_lease(assistant_message.id, fn lease ->
          Persistence.complete_step_and_start_next!(
            assistant_message.id,
            step_id,
            2,
            next_request,
            lease: lease
          )
        end)

      assert transition.step_sequence == 2
      assert transition.raw_request == next_request

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      [source_step, next_step] = Enum.sort_by(message.steps, & &1.sequence)
      assert source_step.status == :done
      assert next_step.status == :waiting_provider
      assert StepRequests.request_for_step!(next_step.id, actor: actor) == next_request
      assert Enum.any?(source_step.items, &(&1.id == steering_item_id and &1.type == :steering))
    end
  end

  describe "compaction transitions" do
    test "a preparation refusal replaces one receipt idempotently and cannot rewrite a published step" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      request = %{"model" => "demo-model", "messages" => []}
      step_id = Persistence.ensure_step_started!(message.id, request)

      runtime =
        RuntimeTrace.new_step(id: step_id, sequence: 1, raw_request: request)
        |> add_tool_call_to_runtime_step("handoff", "agent_management__handoff", %{}, 1)
        |> add_tool_call_to_runtime_step("other", "other__tool", %{}, 2)

      %{tool_calls: [call, other]} = Persistence.persist_provider_completed!(message.id, runtime)

      original =
        Persistence.persist_tool_result!(message.id, step_id, call, %{
          text: "Context compaction requested.",
          result_raw: %{"compaction" => %{"summary" => "Checkpoint"}}
        })

      other_result =
        Persistence.persist_tool_result!(message.id, step_id, other, %{text: "Other result"})

      refusal = %{
        text: "[tool error] Context compaction could not be prepared.",
        result_raw: %{"error" => "compaction_preparation_failed"}
      }

      refused =
        Persistence.refuse_compaction_tool_result!(message.id, step_id, call.item_id, refusal)

      assert refused.item_id == original.item_id
      assert refused.tool_call_item_id == original.tool_call_item_id
      assert refused.sequence == original.sequence
      assert refused.responses_item["id"] == original.responses_item["id"]
      assert refused.responses_item["output"] == refusal.text
      assert refused.result_raw == refusal.result_raw
      assert refused.text == refusal.text

      assert Persistence.refuse_compaction_tool_result!(
               message.id,
               step_id,
               call.item_id,
               refusal
             ) == refused

      assert Persistence.persist_tool_result!(message.id, step_id, call, original) == refused
      assert Persistence.load_step_for_followup!(step_id).results == [refused, other_result]
      assert Persistence.list_missing_tool_calls!(step_id) == []

      assert_raise ArgumentError, "Tool result is not a pending compaction receipt", fn ->
        Persistence.refuse_compaction_tool_result!(message.id, step_id, other.item_id, refusal)
      end

      with_generation_lease(message.id, fn lease ->
        Persistence.complete_step_and_start_next!(message.id, step_id, 2, request, lease: lease)
      end)

      assert_raise ArgumentError, "Cannot refuse compaction after its step transition", fn ->
        Persistence.refuse_compaction_tool_result!(message.id, step_id, call.item_id, refusal)
      end

      assert Persistence.load_step_for_followup!(step_id).results == [refused, other_result]
    end

    test "a checkpoint without queued steers keeps the message alive and forces a full receiving request" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)

      request = %{
        "model" => "demo-model",
        "messages" => [
          %{"role" => "user", "content" => String.duplicate("Original history ", 400)}
        ]
      }

      step_id = Persistence.ensure_step_started!(message.id, 1, request, [])
      summary = "Checkpoint summary"

      runtime =
        RuntimeTrace.new_step(id: step_id, sequence: 1, raw_request: request)
        |> add_tool_call_to_runtime_step(
          "handoff_checkpoint",
          "agent_management__handoff",
          %{
            "summary" => summary
          },
          1
        )

      %{tool_calls: [call]} = Persistence.persist_provider_completed!(message.id, runtime)

      result =
        Persistence.persist_tool_result!(message.id, step_id, call, %{
          text: "Compact",
          result_raw: %{"compaction" => %{"summary" => summary}}
        })

      assert {:ok, rolloff} = Handoff.prepare_compaction(message.id, actor, summary)
      next_request = Map.put(request, "checkpoint", true)

      with_generation_lease(message.id, fn lease ->
        next =
          Handoff.with_compaction_items(rolloff, fn items ->
            Persistence.complete_step_and_start_next_with_compaction!(
              message.id,
              step_id,
              2,
              next_request,
              items,
              [],
              lease: lease
            )
          end)

        assert %{compacted?: true} = next
        assert next.step_sequence == 2
        assert next.raw_request == next_request

        persisted =
          Ash.get!(ChatMessage, message.id, actor: actor, load: [steps: [items: [:contents]]])

        assert persisted.status == :generating
        assert persisted.finished_at == nil
        assert persisted.generation_fence_token == lease.fence_token
        [source, receiving] = Enum.sort_by(persisted.steps, & &1.sequence)
        assert source.id == step_id
        assert source.status == :done
        assert %DateTime{} = source.finished_at
        assert receiving.id == next.step_id
        assert receiving.status == :waiting_provider
        assert receiving.finished_at == nil
        assert receiving.request_mode == :full
        assert receiving.request_base_sequence == nil
        assert receiving.request_base_hash == nil
        assert receiving.request_checkpoint_distance == 0
        assert StepRequests.request_for_step!(source.id, actor: actor) == request
        assert StepRequests.request_for_step!(receiving.id, actor: actor) == next_request
        items = Enum.sort_by(source.items, & &1.sequence)

        assert Enum.map(items, & &1.type) == [
                 :tool_call,
                 :tool_result,
                 :handoff_history,
                 :handoff_message
               ]

        assert Enum.at(items, 1).id == result.item_id
        assert item_text(List.last(items)) == summary
        [archive] = Enum.at(items, 2).contents |> Enum.filter(&(&1.kind == :media))
        assert is_integer(archive.file_id)

        file_ids = StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort()

        assert_raise ArgumentError, ~r/successor already exists/, fn ->
          Handoff.with_compaction_items(rolloff, fn duplicate_items ->
            Persistence.complete_step_and_start_next_with_compaction!(
              message.id,
              step_id,
              2,
              next_request,
              duplicate_items,
              [],
              lease: lease
            )
          end)
        end

        assert StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort() ==
                 file_ids

        unchanged = Ash.get!(ChatMessageStep, source.id, actor: actor, load: [:items])

        assert Enum.sort(Enum.map(unchanged.items, & &1.id)) ==
                 Enum.sort(Enum.map(items, & &1.id))
      end)
    end

    test "checkpoint publication rolls back archive, pair, receiving request and steering delivery together" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      request = %{"model" => "demo-model", "messages" => []}
      step_id = Persistence.ensure_step_started!(message.id, 1, request, [])

      runtime =
        tool_call_runtime_step(step_id, "atomic_handoff", "agent_management__handoff", %{
          "summary" => "Atomic checkpoint"
        })

      %{tool_calls: [call]} = Persistence.persist_provider_completed!(message.id, runtime)

      Persistence.persist_tool_result!(message.id, step_id, call, %{
        text: "Compact",
        result_raw: %{"compaction" => %{"summary" => "Atomic checkpoint"}}
      })

      trailing =
        create_archived_steering_item!(
          step_id,
          "Steering already committed during the old response",
          :after_response,
          actor
        )

      assert {:ok, queued} =
               QueuedMessages.enqueue_steer(message.id, "Still pending steering", actor)

      queued_specs = [
        %{id: queued.id, text: "Still pending steering", updated_at: queued.updated_at}
      ]

      durable_steering = Persistence.load_step_for_followup!(step_id).steering_items
      assert Enum.map(durable_steering, & &1.item_id) == [trailing.id]

      next_request = %{
        request
        | "messages" =>
            Enum.map(durable_steering ++ queued_specs, &%{"role" => "user", "content" => &1.text})
      }

      assert {:ok, rolloff} = Handoff.prepare_compaction(message.id, actor, "Atomic checkpoint")
      original = Ash.get!(ChatMessageStep, step_id, actor: actor, load: [:items])
      file_ids = StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort()

      with_generation_lease(message.id, fn lease ->
        publish = fn items ->
          Persistence.complete_step_and_start_next_with_compaction!(
            message.id,
            step_id,
            2,
            next_request,
            items,
            queued_specs,
            lease: lease
          )
        end

        assert {:error, :publication_failed} =
                 Handoff.with_compaction_items(rolloff, fn items ->
                   assert %{compacted?: true} = publish.(items)
                   {:error, :publication_failed}
                 end)

        assert StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort() ==
                 file_ids

        unchanged = Ash.get!(ChatMessage, message.id, actor: actor, load: [steps: [:items]])
        assert unchanged.status == :generating
        assert [source] = unchanged.steps
        assert source.id == step_id
        assert source.status == :waiting_tools

        assert Enum.sort(Enum.map(source.items, & &1.id)) ==
                 Enum.sort(Enum.map(original.items, & &1.id))

        assert {:ok, still_pending} = QueuedMessages.get(queued.id, actor)
        assert still_pending.status == :pending
        assert still_pending.steering_item_id == nil

        next = Handoff.with_compaction_items(rolloff, publish)

        receiving =
          Ash.get!(ChatMessageStep, next.step_id, actor: actor, load: [items: [:contents]])

        steering =
          receiving.items |> Enum.filter(&(&1.type == :steering)) |> Enum.sort_by(& &1.sequence)

        assert Enum.map(steering, &item_text/1) == ["Still pending steering"]

        assert Enum.count(
                 Ash.get!(ChatMessage, message.id,
                   actor: actor,
                   load: [steps: [items: [:contents]]]
                 ).steps
                 |> Enum.flat_map(& &1.items),
                 fn item ->
                   item.type == :steering and
                     item_text(item) == "Steering already committed during the old response"
                 end
               ) == 1

        assert {:ok, delivered} = QueuedMessages.get(queued.id, actor)
        assert delivered.status == :delivered
        assert delivered.steering_item_id == List.last(steering).id
        assert delivered.target_generation_message_id == message.id
        assert StepRequests.request_for_step!(receiving.id, actor: actor) == next_request
        checkpoint_source = Ash.get!(ChatMessageStep, step_id, actor: actor, load: [:items])
        assert Enum.count(checkpoint_source.items, &(&1.type == :handoff_history)) == 1
        assert Enum.count(checkpoint_source.items, &(&1.type == :handoff_message)) == 1

        assert Ash.get!(ChatMessageItem, trailing.id, actor: actor).chat_message_step_id ==
                 step_id
      end)
    end

    test "changed steering rejects the whole checkpoint and can be retried with the current snapshot" do
      %{user: actor} = user_fixture()
      message = create_generating_assistant_message!(actor)
      request = %{"model" => "demo-model", "messages" => []}
      step_id = Persistence.ensure_step_started!(message.id, 1, request, [])

      runtime =
        tool_call_runtime_step(step_id, "edited_steer_handoff", "agent_management__handoff", %{
          "summary" => "Retry the checkpoint"
        })

      %{tool_calls: [call]} = Persistence.persist_provider_completed!(message.id, runtime)

      Persistence.persist_tool_result!(message.id, step_id, call, %{
        text: "Compact",
        result_raw: %{"compaction" => %{"summary" => "Retry the checkpoint"}}
      })

      assert {:ok, queued} = QueuedMessages.enqueue_steer(message.id, "Old steer", actor)
      stale_specs = [%{id: queued.id, text: "Old steer", updated_at: queued.updated_at}]
      assert {:ok, edited} = QueuedMessages.update(queued.id, %{content: "Edited steer"}, actor)

      assert {:ok, rolloff} =
               Handoff.prepare_compaction(message.id, actor, "Retry the checkpoint")

      file_ids = StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort()

      with_generation_lease(message.id, fn lease ->
        assert {:error, :queued_steering_changed} =
                 Handoff.with_compaction_items(rolloff, fn items ->
                   Persistence.complete_step_and_start_next_with_compaction!(
                     message.id,
                     step_id,
                     2,
                     request,
                     items,
                     stale_specs,
                     lease: lease
                   )
                 end)

        unchanged = Ash.get!(ChatMessage, message.id, actor: actor, load: [steps: [:items]])
        assert unchanged.status == :generating
        assert [source] = unchanged.steps
        assert source.id == step_id
        assert source.status == :waiting_tools
        refute Enum.any?(source.items, &(&1.type in [:handoff_history, :handoff_message]))

        assert StoredFile |> Ash.read!(authorize?: false) |> Enum.map(& &1.id) |> Enum.sort() ==
                 file_ids

        assert {:ok, pending} = QueuedMessages.get(queued.id, actor)
        assert pending.status == :pending
        assert pending.steering_item_id == nil

        current_specs = [%{id: edited.id, text: "Edited steer", updated_at: edited.updated_at}]

        current_request = %{
          request
          | "messages" => [%{"role" => "user", "content" => "Edited steer"}]
        }

        next =
          Handoff.with_compaction_items(rolloff, fn items ->
            Persistence.complete_step_and_start_next_with_compaction!(
              message.id,
              step_id,
              2,
              current_request,
              items,
              current_specs,
              lease: lease
            )
          end)

        assert %{compacted?: true} = next
        assert StepRequests.request_for_step!(next.step_id, actor: actor) == current_request

        receiving =
          Ash.get!(ChatMessageStep, next.step_id, actor: actor, load: [items: [:contents]])

        assert [steer] = Enum.filter(receiving.items, &(&1.type == :steering))
        assert item_text(steer) == "Edited steer"
        assert {:ok, delivered} = QueuedMessages.get(queued.id, actor)
        assert delivered.status == :delivered
        assert delivered.steering_item_id == steer.id
        completed_source = Ash.get!(ChatMessageStep, step_id, actor: actor, load: [:items])
        assert Enum.count(completed_source.items, &(&1.type == :handoff_history)) == 1
        assert Enum.count(completed_source.items, &(&1.type == :handoff_message)) == 1
      end)
    end
  end

  describe "retry replacement" do
    test "replace_steps_for_retry! removes the selected step range and resets the message" do
      %{user: actor} = user_fixture()

      chat =
        create_chat!(actor)

      {:ok, user_message} = Threads.add_message_to_end(chat, :user, "Hello", actor: actor)

      assistant_message =
        create!(
          ChatMessage,
          :add_message,
          %{
            chat_id: chat.id,
            role: :assistant,
            parent_id: user_message.id,
            status: :error,
            error_detail: "boom",
            token_count: 123
          },
          actor
        )

      step_1 = create_demo_step!(actor, assistant_message.id, 1)
      {item_1, content_1} = create_answer_with_content!(actor, step_1.id, 1, "step 1")

      step_2 = create_demo_step!(actor, assistant_message.id, 2)
      {item_2, content_2} = create_answer_with_content!(actor, step_2.id, 1, "step 2")

      step_3 = create_demo_step!(actor, assistant_message.id, 3)
      {item_3, content_3} = create_answer_with_content!(actor, step_3.id, 1, "step 3")

      assert {:ok, reservation} = Lease.reserve(assistant_message.id)

      assert {:ok, {fenced, replacement_id}} =
               Lease.claim_and_run_with_chat(
                 reservation,
                 chat.id,
                 [:error],
                 fn operation, fenced ->
                   Persistence.replace_steps_for_retry!(
                     assistant_message.id,
                     2,
                     %{"retry" => true},
                     [],
                     operation,
                     lease: fenced
                   )
                 end,
                 with_lock_scope: fn callback ->
                   LinkedForkCleanup.with_scope(
                     {:steps, assistant_message.id, 2},
                     actor,
                     callback
                   )
                 end
               )

      assert :ok = Lease.release(fenced)

      assert is_integer(replacement_id)
      assert {:ok, _step} = Ash.get(ChatMessageStep, step_1.id, actor: actor)
      assert {:ok, _item} = Ash.get(ChatMessageItem, item_1.id, actor: actor)
      assert {:ok, _content} = Ash.get(ChatMessageContent, content_1.id, actor: actor)

      assert {:error, _error} = Ash.get(ChatMessageStep, step_2.id, actor: actor)
      assert {:error, _error} = Ash.get(ChatMessageStep, step_3.id, actor: actor)
      assert {:error, _error} = Ash.get(ChatMessageItem, item_2.id, actor: actor)
      assert {:error, _error} = Ash.get(ChatMessageItem, item_3.id, actor: actor)
      assert {:error, _error} = Ash.get(ChatMessageContent, content_2.id, actor: actor)
      assert {:error, _error} = Ash.get(ChatMessageContent, content_3.id, actor: actor)

      message =
        Ash.get!(ChatMessage, assistant_message.id,
          actor: actor,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert message.status == :generating
      assert message.error_detail == nil
      assert message.token_count == 0
      assert message.finished_at == nil
      assert Enum.sort(Enum.map(message.steps || [], & &1.sequence)) == [1, 2]

      replacement = Enum.find(message.steps, &(&1.sequence == 2))
      assert replacement.id == replacement_id
      assert replacement.status == :waiting_provider
      assert replacement.raw_request == %{"retry" => true}
      assert replacement.items == []
    end

    test "retrying a step promotes trailing steering into the retried provider request" do
      %{user: actor} = user_fixture()

      assistant_message =
        create_generating_message!(actor, create_generation_chat!(actor), token_count: 0)

      raw_request = %{
        "messages" => [%{"role" => "user", "content" => "Original request"}]
      }

      step_id = Persistence.ensure_step_started!(assistant_message.id, 1, raw_request, [])

      trailing_item_id =
        create_archived_steering_item!(step_id, "Apply this on retry", :after_response, actor).id

      step = Ash.get!(ChatMessageStep, step_id, actor: actor)

      _step =
        step
        |> Ash.Changeset.for_update(:update, %{status: :error}, actor: actor)
        |> Ash.update!(actor: actor)

      _message =
        assistant_message
        |> Ash.Changeset.for_update(
          :set_generation_state,
          %{status: :error, error_detail: "retry", token_count: 0},
          actor: actor
        )
        |> Ash.update!(actor: actor)

      assert {:ok, _context} =
               GenerationSupervisor.retry_from_step(assistant_message.id, step_id,
                 actor: actor,
                 chunk_delay_ms: 0
               )

      message =
        wait_for_message_status!(assistant_message.id, actor, :done,
          timeout: 4_000,
          load: [steps: [:raw_request, :raw_response, items: [:contents]]]
        )

      assert [retried_step] = message.steps
      refute Enum.any?(retried_step.items, &(&1.id == trailing_item_id))

      assert List.last(retried_step.raw_request["messages"]) == %{
               "role" => "user",
               "content" => "Apply this on retry"
             }

      steering = Enum.find(retried_step.items, &(&1.type == :steering))

      assert Enum.any?(steering.contents, fn content ->
               content.kind == :opaque and
                 content.content_json == %{"placement" => "before_response"}
             end)
    end
  end

  defp persist_queued_steering!(message, step_id, text, request, actor) do
    assert {:ok, queued} = QueuedMessages.enqueue_steer(message.id, text, actor)
    specs = [%{id: queued.id, text: text, updated_at: queued.updated_at}]

    with_generation_lease(message.id, fn lease ->
      Persistence.persist_queued_steering_before_provider!(
        message.id,
        step_id,
        specs,
        request,
        lease: lease
      )
    end)
  end

  defp create_archived_steering_item!(step_id, text, placement, actor) do
    sequence = if placement == :after_response, do: 2_000_000_000, else: 1
    item = create_item!(actor, step_id, sequence: sequence, type: :steering)

    for attrs <- [
          %{sequence: 1, kind: :text, content_text: text},
          %{
            sequence: 1_000_000,
            kind: :opaque,
            content_text: "",
            content_json: %{"placement" => Atom.to_string(placement)}
          }
        ] do
      ChatMessageContent
      |> Ash.Changeset.for_create(:create, Map.put(attrs, :chat_message_item_id, item.id),
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end

    Ash.get!(ChatMessageItem, item.id, actor: actor, load: [:contents])
  end

  defp create_demo_step!(actor, message_id, sequence) do
    create_step!(actor, message_id,
      sequence: sequence,
      raw_request: %{
        "model" => "demo-model",
        "messages" => [%{"role" => "user", "content" => "Hello"}],
        "stream" => true
      },
      raw_response: %{},
      response_final: false
    )
  end

  defp create_answer_with_content!(actor, step_id, sequence, text) do
    item = create_item!(actor, step_id, sequence: sequence)
    {item, create_content!(actor, item, content_text: text)}
  end

  defp create_generating_assistant_message!(actor) do
    create_generating_message!(actor, create_chat!(actor), %{token_count: 0})
  end

  defp persisted_item_text(nil), do: ""

  defp persisted_item_text(item) do
    item.contents
    |> Enum.sort_by(& &1.sequence)
    |> Enum.filter(&(&1.kind == :text))
    |> Enum.map_join("", &to_string(&1.content_text || ""))
  end

  defp tool_call_runtime_step(step_id, call_id, name, args) do
    RuntimeTrace.new_step(
      id: step_id,
      sequence: 1,
      raw_request: %{"model" => "demo-model", "messages" => []}
    )
    |> add_tool_call_to_runtime_step(call_id, name, args, 1)
  end

  defp add_tool_call_to_runtime_step(runtime_step, call_id, name, args, sequence) do
    args_json = Jason.encode!(args)

    runtime_step
    |> RuntimeTrace.apply_event({:ensure_item, "tc:" <> call_id, :tool_call, sequence})
    |> RuntimeTrace.apply_event(
      {:set_opaque, "tc:" <> call_id, :tool_call, 10_000,
       %{
         "tool_call_id" => call_id,
         "call_id" => call_id,
         "name" => name,
         "raw" => %{
           "id" => call_id,
           "type" => "function",
           "function" => %{"name" => name, "arguments" => args_json}
         }
       }}
    )
  end
end
