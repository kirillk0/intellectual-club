defmodule IntellectualClub.Generation.Persistence do
  @moduledoc """
  Persists generation state through Ash resources in staged durable commits.

  Provider chunks remain an in-memory UI concern until the provider response is
  complete. After that point, persisted step items and raw provider output are
  the source of truth for tool execution, recovery, history, and finalization.
  """

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageContent
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.ChatMessageStepRequestFile
  alias IntellectualClub.Chat.QueuedMessage
  alias IntellectualClub.Chat.QueuedMessageContent
  alias IntellectualClub.Chat.QueuedMessages
  alias IntellectualClub.Files.File, as: StoredFile
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Generation.PersistenceFailure
  alias IntellectualClub.Generation.PreparedRequests
  alias IntellectualClub.Generation.RequestImages
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Generation.StepRequests
  alias IntellectualClub.Generation.ToolCall
  alias IntellectualClub.Generation.ToolResult
  alias IntellectualClub.Llm.LlmUsageRecord
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.TokenCounter

  require Ash.Query

  @opaque_sequence 10_000
  @assistant_answer_item_types [:answer, :handoff_summary]
  @tool_result_sequence_base 1_000_000
  @tool_result_sequence_stride 1_000
  @steering_sequence_base 2_000_000_000
  @transaction_resources [
    ChatMessage,
    ChatMessageStep,
    ChatMessageStepRequestFile,
    ChatMessageItem,
    ChatMessageContent,
    QueuedMessage,
    QueuedMessageContent,
    StoredFile,
    LlmUsageRecord
  ]

  def ensure_step_started!(message_id, raw_request, opts \\ [])
      when is_integer(message_id) and is_list(opts) do
    ensure_step_started!(message_id, 1, raw_request, opts)
  end

  def ensure_step_started!(message_id, sequence, raw_request, opts)
      when is_integer(message_id) and is_integer(sequence) and is_list(opts) do
    create_request_step!(message_id, sequence, raw_request, opts).step.id
  end

  @doc "Creates a step with its final immutable compact request and image bindings."
  def create_request_step!(message, sequence, raw_request, opts \\ [])

  def create_request_step!(%ChatMessage{id: message_id}, sequence, raw_request, opts) do
    create_request_step!(message_id, sequence, raw_request, opts)
  end

  def create_request_step!(message_id, sequence, raw_request, opts)
      when is_integer(message_id) and is_integer(sequence) and sequence > 0 and is_list(opts) do
    actor = actor_for_message!(message_id)
    message = load_message!(message_id, actor)
    ensure_request_step_creation_allowed!(message, sequence, opts)

    PreparedRequests.with_prepared!(message, raw_request, opts, fn prepared ->
      prepared = prepare_request_step!(message_id, sequence, prepared, actor, opts)

      request_transaction!(message_id, opts, fn ->
        _message = lock_message!(message_id, actor)

        if get_step_by_sequence(message_id, sequence, actor) do
          raise ArgumentError,
                "Step already exists and cannot be reset"
        end

        step = insert_request_step!(prepared, actor)
        prepared_result(prepared) |> Map.put(:step, step)
      end)
    end)
  end

  @doc """
  Persists the completed provider step and returns the persisted tool calls.
  """
  def persist_provider_completed!(message_id, %RuntimeTrace.Step{} = runtime_step)
      when is_integer(message_id) do
    status =
      if runtime_step_has_tool_calls?(runtime_step) do
        :waiting_tools
      else
        :done
      end

    step = persist_step_snapshot!(message_id, runtime_step, status, replace_items?: true)

    tool_calls =
      step |> persisted_tool_calls_by_item_id() |> Map.values() |> Enum.sort_by(& &1.sequence)

    %{step: step, tool_calls: tool_calls}
  end

  @doc """
  Accounts for a provider response received before steering replaced its step.

  Only the canceled source's raw response and usage are updated. Its immutable
  request, items, response-final flag and successor are never rewritten or revived.
  Callers must hold the generation fence, just as for provider completion.
  """
  def persist_interrupted_provider_response!(
        message_id,
        %RuntimeTrace.Step{} = runtime_step,
        receiving_step_id
      )
      when is_integer(message_id) and is_integer(receiving_step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      _message = lock_message!(message_id, actor)
      step = load_step!(runtime_step.id, actor)
      ensure_step_belongs_to_message!(step, message_id)
      ensure_runtime_request_matches!(step, runtime_step.raw_request, actor)

      unless step.status == :canceled and step.sequence == runtime_step.sequence do
        raise ArgumentError, "Interrupted response requires its canceled source step"
      end

      case get_step_by_sequence(message_id, step.sequence + 1, actor) do
        %ChatMessageStep{id: ^receiving_step_id} -> :ok
        _other -> raise ArgumentError, "Interrupted response successor does not match"
      end

      attrs =
        runtime_step
        |> Map.take([
          :input_tokens,
          :output_tokens,
          :cached_input_tokens,
          :reasoning_tokens,
          :cost,
          :first_token_at,
          :last_token_at
        ])
        |> Map.put(:raw_response, normalize_optional_json(runtime_step.raw_response))

      step = update_step!(step, attrs, actor)
      persist_usage_record!(step, runtime_step.usage, step.status, step.finished_at, actor)
      :ok
    end)
  end

  def persist_step_waiting_tools!(message_id, %RuntimeTrace.Step{} = runtime_step)
      when is_integer(message_id) do
    _ = persist_step_snapshot!(message_id, runtime_step, :waiting_tools, replace_items?: true)
    :ok
  end

  def persist_step_trace_only!(message_id, %RuntimeTrace.Step{} = runtime_step)
      when is_integer(message_id) do
    _ = persist_step_snapshot!(message_id, runtime_step, :done, replace_items?: true)
    :ok
  end

  def persist_completed!(message_id, %RuntimeTrace.Step{} = runtime_step) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      persist_step_snapshot_in_transaction!(message_id, runtime_step, :done, actor)
      answer_text = RuntimeTrace.text_for_item_types(runtime_step, @assistant_answer_item_types)
      now = DateTime.utc_now()

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :done,
          error_detail: nil,
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )
    end)

    :ok
  end

  def persist_completed_from_step!(message_id, step_id)
      when is_integer(message_id) and is_integer(step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)
      answer_text = text_for_item_types(step, @assistant_answer_item_types)
      now = DateTime.utc_now()

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :done,
          error_detail: nil,
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )

      update_step!(step, %{status: :done, finished_at: now}, actor)
      persist_usage_record!(step, nil, :done, now, actor, create_if_missing?: false)
    end)

    :ok
  end

  def persist_canceled!(message_id, %RuntimeTrace.Step{} = runtime_step) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      persist_step_snapshot_in_transaction!(message_id, runtime_step, :canceled, actor)
      answer_text = RuntimeTrace.text_for_item_types(runtime_step, @assistant_answer_item_types)
      now = DateTime.utc_now()

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :canceled,
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )
    end)

    :ok
  end

  def persist_canceled_from_step!(message_id, step_id)
      when is_integer(message_id) and is_integer(step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)

      now = DateTime.utc_now()
      answer_text = text_for_item_types(step, @assistant_answer_item_types)

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :canceled,
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )

      update_step!(step, %{status: :canceled, finished_at: now}, actor)
      persist_usage_record!(step, nil, :canceled, now, actor, create_if_missing?: false)
    end)

    :ok
  end

  def persist_error!(message_id, %RuntimeTrace.Step{} = runtime_step, error_text) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      persist_step_snapshot_in_transaction!(message_id, runtime_step, :error, actor)
      answer_text = RuntimeTrace.text_for_item_types(runtime_step, @assistant_answer_item_types)
      now = DateTime.utc_now()

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :error,
          error_detail: to_string(error_text || ""),
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )
    end)

    :ok
  end

  @doc "Fails the message without rewriting its completed, output-limited provider step."
  def persist_continuation_exhausted!(message_id, step_id, error_text) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      message = lock_message!(message_id, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)

      unless message.status == :generating and step.status == :done and
               step.stop_reason == :max_tokens and
               is_nil(get_step_by_sequence(message_id, step.sequence + 1, actor)) do
        raise ArgumentError, "Expected the current completed output-limited step"
      end

      update_message!(
        message,
        %{
          status: :error,
          error_detail: error_text,
          token_count:
            TokenCounter.estimate(text_for_item_types(step, @assistant_answer_item_types)),
          generation_fence_token: nil,
          finished_at: DateTime.utc_now()
        },
        actor
      )
    end)

    :ok
  end

  def persist_error_from_step!(message_id, step_id, error_text)
      when is_integer(message_id) and is_integer(step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      step = load_step_with_items!(step_id, actor)

      if step.chat_message_id != message_id do
        raise ArgumentError, "Step does not belong to message"
      end

      now = DateTime.utc_now()

      maybe_create_error_item!(step, error_text, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)
      answer_text = text_for_item_types(step, @assistant_answer_item_types)

      message_id
      |> load_message!(actor)
      |> update_message!(
        %{
          status: :error,
          error_detail: to_string(error_text || ""),
          token_count: TokenCounter.estimate(answer_text),
          generation_fence_token: nil,
          finished_at: now
        },
        actor
      )

      update_step!(step, %{status: :error, finished_at: now}, actor)
      persist_usage_record!(step, nil, :error, now, actor, create_if_missing?: false)
    end)

    :ok
  end

  def persist_retry_error_and_start_next_step!(
        message_id,
        step_id,
        raw_request,
        error_text,
        opts \\ []
      )
      when is_integer(message_id) and is_integer(step_id) and is_list(opts) do
    transition_request!(message_id, step_id, raw_request, :retry, [], opts, fn step, actor ->
      now = DateTime.utc_now()
      replace_step_items!(step, [], actor)

      step =
        update_step!(
          step,
          %{
            status: :error,
            raw_response: normalize_optional_json(Keyword.get(opts, :raw_response)),
            response_final: false,
            finished_at: now
          },
          actor
        )

      create_retry_error_item!(
        step,
        retry_error_text(error_text, opts),
        retry_error_metadata(opts),
        actor
      )

      persist_usage_record!(step, nil, :error, now, actor, create_if_missing?: false)
    end)
  end

  @doc "Resume the immediately preceding retry chain, not retries of earlier tool rounds."
  def retry_state_before_step!(message_id, step_sequence) do
    actor = actor_for_message!(message_id)

    with %ChatMessageStep{} = step <- get_step_by_sequence(message_id, step_sequence - 1, actor),
         %{"attempt" => attempt} = meta <-
           step |> load_step_with_items!(actor) |> retry_metadata_from_step() do
      used? =
        Map.get_lazy(meta, "media_retry_used", fn ->
          legacy_media_retry?(message_id, step_sequence, attempt)
        end)

      {attempt, used? == true}
    else
      _ -> {0, false}
    end
  end

  # Old snapshots don't have an explicit flag. Only inspect the predecessor's chain.
  defp legacy_media_retry?(message_id, step_sequence, attempts) do
    actor = actor_for_message!(message_id)
    first = max(step_sequence - attempts, 1)

    ChatMessageContent
    |> Ash.Query.filter(
      kind == :opaque and chat_message_item.type == :error and
        chat_message_item.chat_message_step.chat_message_id == ^message_id and
        chat_message_item.chat_message_step.sequence >= ^first and
        chat_message_item.chat_message_step.sequence < ^step_sequence and
        fragment("(? ->> 'retry_reason') IN ('image_rejected', 'media_rejected')", content_json)
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: actor)
    |> is_struct(ChatMessageContent)
  end

  def mark_step_done!(step_id) when is_integer(step_id) do
    actor = actor_for_step!(step_id)
    now = DateTime.utc_now()

    transaction!(fn ->
      step = load_step!(step_id, actor)
      update_step!(step, %{status: :done, finished_at: now}, actor)
      persist_usage_record!(step, nil, :done, now, actor, create_if_missing?: false)
    end)

    :ok
  end

  @doc "Atomically delivers queued steering into a new receiving provider step."
  def persist_queued_steering_before_provider!(
        message_id,
        step_id,
        specs,
        raw_request,
        opts \\ []
      )
      when is_integer(message_id) and is_integer(step_id) and is_list(specs) and
             is_map(raw_request) do
    transition_request!(
      message_id,
      step_id,
      raw_request,
      :queued_steering,
      specs,
      opts,
      &interrupt_step_for_steering!/2
    )
  end

  @doc "Completes a tool step and commits queued steering into its receiving next step."
  def complete_step_and_start_next_with_queued_steering!(
        message_id,
        step_id,
        next_sequence,
        raw_request,
        specs,
        opts \\ []
      )
      when is_integer(message_id) and is_integer(step_id) and is_integer(next_sequence) and
             next_sequence > 0 and is_map(raw_request) and is_list(specs) do
    transition_request!(
      message_id,
      step_id,
      raw_request,
      :queued_followup,
      specs,
      Keyword.put(opts, :next_sequence, next_sequence),
      &complete_transition_step!/2
    )
  end

  def complete_step_and_start_next!(message_id, step_id, next_sequence, raw_request, opts \\ [])
      when is_integer(message_id) and is_integer(step_id) and is_integer(next_sequence) and
             next_sequence > 0 and is_map(raw_request) do
    transition_request!(
      message_id,
      step_id,
      raw_request,
      :followup,
      [],
      Keyword.put(opts, :next_sequence, next_sequence),
      &complete_transition_step!/2
    )
  end

  @doc "Atomically publishes a context checkpoint and its fresh receiving provider step."
  def complete_step_and_start_next_with_compaction!(
        message_id,
        step_id,
        next_sequence,
        raw_request,
        checkpoint_items,
        queued_specs,
        opts \\ []
      ) do
    unless Enum.map(checkpoint_items, & &1.type) == [:handoff_history, :handoff_message] do
      raise ArgumentError, "A context checkpoint requires history and summary items"
    end

    opts = opts |> Keyword.put(:next_sequence, next_sequence) |> Keyword.put(:force_full, true)

    transition_request!(
      message_id,
      step_id,
      raw_request,
      if(queued_specs == [], do: :followup, else: :queued_followup),
      queued_specs,
      opts,
      fn step, actor ->
        first_sequence =
          step |> ordered_items() |> Enum.map(& &1.sequence) |> Enum.max(fn -> 0 end)

        checkpoint_items
        |> Enum.with_index(first_sequence + 1)
        |> Enum.each(fn {spec, sequence} ->
          item =
            create_item!(
              %{chat_message_step_id: step.id, sequence: sequence, type: spec.type},
              actor
            )

          create_contents!(item, spec.contents, actor)
        end)

        complete_transition_step!(step, actor)
      end
    )
    |> case do
      %{} = result -> Map.put(result, :compacted?, true)
      other -> other
    end
  end

  defp transition_request!(message_id, step_id, raw_request, kind, specs, opts, finish_previous!) do
    require_generation_lease!(message_id, opts)
    actor = actor_for_message!(message_id)
    message = load_message!(message_id, actor)
    previous_step = load_step!(step_id, actor)
    ensure_step_belongs_to_message!(previous_step, message_id)
    next_sequence = previous_step.sequence + 1

    if Keyword.get(opts, :next_sequence, next_sequence) != next_sequence do
      raise ArgumentError, "A transition must create the immediately following step"
    end

    previous_request =
      Keyword.get_lazy(opts, :previous_request, fn ->
        StepRequests.request_for_step!(step_id, actor: actor)
      end)

    opts =
      opts
      |> Keyword.put(:previous_step, previous_step)
      |> Keyword.put(:previous_request, previous_request)
      |> Keyword.put_new(:source_step_id, step_id)

    raw_request = if is_map(raw_request), do: raw_request, else: previous_request

    opts =
      if kind in [:queued_steering, :queued_followup],
        do: queued_steering_image_scope(message, specs, actor, opts),
        else: opts

    PreparedRequests.with_prepared!(message, raw_request, opts, fn prepared ->
      prepared = prepare_request_step!(message_id, next_sequence, prepared, actor, opts)

      request_transaction!(message_id, opts, fn ->
        _message = lock_message!(message_id, actor)
        step = load_step_with_items!(step_id, actor)
        ensure_step_belongs_to_message!(step, message_id)

        case get_step_by_sequence(message_id, next_sequence, actor) do
          %ChatMessageStep{} ->
            raise ArgumentError, "Generation step successor already exists"

          nil ->
            ensure_transition_allowed!(step, kind)
            queued? = kind in [:queued_steering, :queued_followup]
            queued_messages = if queued?, do: lock_queued_steers!(message_id, specs), else: []

            with :ok <-
                   if(queued?,
                     do: validate_queued_steering_specs(queued_messages, specs),
                     else: :ok
                   ) do
              finish_previous!.(step, actor)
              next_step = insert_request_step!(prepared, actor)

              if queued? do
                Enum.each(queued_messages, fn queued_message ->
                  steering =
                    create_steering_item!(
                      next_step,
                      %{contents: QueuedMessages.content_specs(queued_message)},
                      :before_response,
                      actor
                    )

                  mark_queued_steering_delivered!(queued_message, steering.id, actor)
                end)
              else
                Enum.each(specs, fn spec ->
                  create_steering_item!(
                    next_step,
                    spec,
                    :before_response,
                    actor
                  )
                end)
              end

              transition_result(next_step, prepared.request, actor)
              |> Map.merge(prepared_result(prepared))
            end
        end
      end)
    end)
  end

  defp ensure_transition_allowed!(step, kind) do
    allowed =
      if kind in [:followup, :queued_followup],
        do: [:waiting_tools, :done],
        else: [:waiting_provider]

    unless step.status in allowed do
      raise ArgumentError, "Cannot transition #{inspect(step.status)} step via #{kind}"
    end
  end

  defp transition_result(step, request, actor) do
    step =
      load_step_for_runtime!(step.id, actor,
        raw_request: request,
        response?: step.status != :waiting_provider
      )

    steering_items = Enum.filter(ordered_items(step), &(&1.type == :steering))
    item = List.first(steering_items)

    deliveries =
      if steering_items == [] do
        []
      else
        item_ids = Enum.map(steering_items, & &1.id)

        QueuedMessage
        |> Ash.Query.filter(steering_item_id in ^item_ids and status == :delivered)
        |> Ash.Query.sort(id: :asc)
        |> Ash.read!(actor: actor)
        |> Enum.map(&%{queued_message_id: &1.id, item_id: &1.steering_item_id})
      end

    %{
      step: step,
      step_id: step.id,
      step_sequence: step.sequence,
      started_at: step.created_at,
      raw_request: request,
      item_id: item && item.id,
      deliveries: deliveries,
      runtime_step: runtime_step_from_persisted_step(step, &(&1.type == :steering))
    }
  end

  @doc "Reads the canonical outcome of one generation step transition without replaying it."
  def reconcile_step_transition!(message_id, step_id, placement, opts \\ [])
      when is_integer(message_id) and is_integer(step_id) and
             placement in [:before_response, :followup] and is_list(opts) do
    actor = actor_for_message!(message_id)

    require_generation_lease!(message_id, opts)

    request_transaction!(message_id, opts, fn ->
      _message = lock_message!(message_id, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)
      successor = get_step_by_sequence(message_id, step.sequence + 1, actor)

      terminal_status = if placement == :followup, do: :done, else: :canceled
      source_status = if placement == :followup, do: :waiting_tools, else: :waiting_provider

      case {successor, step.status} do
        {%ChatMessageStep{} = next_step, ^terminal_status} ->
          request = StepRequests.request_for_step!(next_step.id, actor: actor)
          result = transition_result(next_step, request, actor)
          compacted? = Enum.any?(ordered_items(step), &(&1.type == :handoff_message))
          {:applied, Map.put(result, :compacted?, compacted?)}

        {nil, ^source_status} ->
          :not_applied

        {nil, :done} when placement == :followup ->
          :not_applied

        _other ->
          raise ArgumentError, "Generation step transition conflicts with canonical state"
      end
    end)
  end

  defp interrupt_step_for_steering!(step, actor) do
    replace_step_items!(step, [], actor)
    now = DateTime.utc_now()

    step =
      update_step!(step, %{status: :canceled, response_final: false, finished_at: now}, actor)

    maybe_create_error_item!(step, "Provider attempt interrupted by steering", actor)
    persist_usage_record!(step, nil, :canceled, now, actor, create_if_missing?: false)
  end

  defp complete_transition_step!(step, actor) do
    now = DateTime.utc_now()
    step = update_step!(step, %{status: :done, finished_at: now}, actor)
    persist_usage_record!(step, nil, :done, now, actor, create_if_missing?: false)
  end

  def load_step_for_provider_restart!(step_id, opts \\ []) when is_integer(step_id) do
    actor = actor_for_step!(step_id)
    step = load_step_for_runtime!(step_id, actor, Keyword.put(opts, :response?, false))

    %{
      step: step,
      runtime_step: runtime_step_from_persisted_step(step, &(&1.type == :steering))
    }
  end

  def step_steering_state!(step_id) when is_integer(step_id) do
    actor = actor_for_step!(step_id)
    step = load_step_with_items!(step_id, actor)

    placements =
      step
      |> ordered_items()
      |> Enum.filter(&(&1.type == :steering))
      |> Enum.map(&steering_item_placement/1)

    %{
      before_response_count: Enum.count(placements, &(&1 == :before_response)),
      after_response_count: Enum.count(placements, &(&1 == :after_response))
    }
  end

  def steering_specs_for_step!(step_id) when is_integer(step_id) do
    actor = actor_for_step!(step_id)

    step_id
    |> load_step_with_items!(actor)
    |> ordered_items()
    |> Enum.filter(&(&1.type == :steering))
    |> Enum.map(&steering_item_payload/1)
  end

  def persist_tool_result!(message_id, step_id, %ToolCall{} = call, result)
      when is_integer(message_id) and is_integer(step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)
      persist_tool_result_for_step_in_transaction!(step, call, result, actor)
    end)
  end

  @doc "Replaces an unpublished compaction receipt with a durable preparation refusal."
  def refuse_compaction_tool_result!(message_id, step_id, tool_call_item_id, refusal) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      message = lock_message!(message_id, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)

      unless message.status == :generating and step.status in [:waiting_tools, :done] and
               is_nil(get_step_by_sequence(message_id, step.sequence + 1, actor)) and
               not Enum.any?(step.items, &(&1.type in [:handoff_history, :handoff_message])) do
        raise ArgumentError, "Cannot refuse compaction after its step transition"
      end

      calls = persisted_tool_calls_by_item_id(step)
      call = Map.fetch!(calls, tool_call_item_id)
      item = existing_tool_result_item(step, tool_call_item_id)
      persisted = tool_result_from_item(item, calls)
      replacement = normalize_tool_execution_result(call, refusal)

      cond do
        persisted.text == replacement.text and persisted.result_raw == replacement.result_raw ->
          persisted

        match?(%{"compaction" => %{"summary" => _}}, persisted.result_raw) ->
          # Keep the call/result identity and order, but replace both text and
          # provider-specific output so recovery cannot replay a success receipt.
          Enum.each(item.contents, &Ash.destroy!(&1, actor: actor))

          responses_item =
            %{replacement | responses_item: persisted.responses_item}
            |> responses_item_for_result()
            |> Map.put("output", replacement.text)

          create_tool_result_contents!(item, replacement, responses_item, actor)

          item
          |> load_item_with_contents!(actor)
          |> tool_result_from_item(calls)

        true ->
          raise ArgumentError, "Tool result is not a pending compaction receipt"
      end
    end)
  end

  defp persist_tool_result_for_step_in_transaction!(
         %ChatMessageStep{} = step,
         %ToolCall{} = call,
         result,
         actor
       ) do
    calls_by_item_id = persisted_tool_calls_by_item_id(step)

    call =
      case Map.get(calls_by_item_id, call.item_id) do
        %ToolCall{} = persisted -> persisted
        _other -> call
      end

    case existing_tool_result_item(step, call.item_id) do
      %ChatMessageItem{} = item ->
        item
        |> load_item_with_contents!(actor)
        |> tool_result_from_item(calls_by_item_id)

      nil ->
        result = normalize_tool_execution_result(call, result)
        sequence = tool_result_sequence(step.items || [], call)
        responses_item = responses_item_for_result(result)

        item =
          create_item!(
            %{
              chat_message_step_id: step.id,
              sequence: sequence,
              type: :tool_result,
              tool_call_item_id: call.item_id
            },
            actor
          )

        create_tool_result_contents!(item, result, responses_item, actor)
        create_artifact_items!(step.id, result, sequence + 1, actor)

        item
        |> load_item_with_contents!(actor)
        |> tool_result_from_item(calls_by_item_id)
    end
  end

  @doc "Durably selects unfinished calls to interrupt before their processes are stopped."
  def request_tool_interruptions!(message_id, step_id, safe_call?)
      when is_function(safe_call?, 1) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      message = lock_message!(message_id, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)

      queue =
        QueuedMessage
        |> Ash.Query.filter(
          kind == :steer and status == :pending and target_generation_message_id == ^message_id
        )
        |> Ash.Query.sort(id: :asc)
        |> Ash.Query.lock("FOR NO KEY UPDATE")
        |> Ash.read!(actor: actor)

      immediate? = Enum.any?(queue, &(&1.delivery_mode == :immediate))
      eligible? = message.status == :generating and step.status == :waiting_tools and queue != []

      step
      |> missing_tool_calls()
      |> Enum.reduce([], fn call, interrupted ->
        cond do
          not is_nil(call.steering_interruption) ->
            [call.item_id | interrupted]

          eligible? ->
            safe? = safe_call?.(call)

            if immediate? or safe? do
              item = Enum.find(step.items, &(&1.id == call.item_id))

              item
              |> Ash.Changeset.for_update(
                :request_steering_interruption,
                %{steering_interruption: if(safe?, do: :safe, else: :unknown)},
                actor: actor
              )
              |> Ash.update!(actor: actor)

              [call.item_id | interrupted]
            else
              interrupted
            end

          true ->
            interrupted
        end
      end)
    end)
  end

  @doc "Closes interrupted calls after their execution tasks have drained."
  def finish_tool_interruptions!(message_id, step_id) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      _message = lock_message!(message_id, actor)
      step = load_step_with_items!(step_id, actor)
      ensure_step_belongs_to_message!(step, message_id)

      step
      |> missing_tool_calls()
      |> Enum.filter(&(not is_nil(&1.steering_interruption)))
      |> Enum.each(fn call ->
        # A protected writer that completed first keeps its real result.
        current_step = load_step_with_items!(step_id, actor)
        safe? = call.steering_interruption == :safe

        text =
          if safe? do
            "Tool call interrupted to deliver a new user instruction. " <>
              "Continue with the instruction; repeat the call only if it is still needed."
          else
            "Stopped waiting for this tool call to deliver a new user instruction. " <>
              "Its outcome is unknown: external work may still be running or may have completed. " <>
              "Do not assume it was undone or automatically retry it."
          end

        persist_tool_result_for_step_in_transaction!(
          current_step,
          call,
          %{
            text: text,
            result_raw: %{
              "isError" => true,
              "code" => "interrupted_by_steering",
              "outcome" => if(safe?, do: "interrupted", else: "unknown")
            }
          },
          actor
        )
      end)

      :ok
    end)
  end

  def list_missing_tool_calls!(step_id) when is_integer(step_id) do
    actor = actor_for_step!(step_id)

    step_id
    |> load_step_with_items!(actor)
    |> missing_tool_calls()
  end

  def load_step_for_followup!(step_id, opts \\ []) when is_integer(step_id) do
    actor = actor_for_step!(step_id)
    step = load_step_for_runtime!(step_id, actor, opts)
    calls_by_item_id = persisted_tool_calls_by_item_id(step)

    %{
      step: step,
      runtime_step:
        runtime_step_from_persisted_step(step, &(&1.type not in [:tool_result, :artifact])),
      tool_calls: calls_by_item_id |> Map.values() |> Enum.sort_by(& &1.sequence),
      artifacts: step |> ordered_items() |> Enum.filter(&(&1.type == :artifact)),
      results:
        step
        |> ordered_items()
        |> Enum.filter(&(&1.type == :tool_result))
        |> Enum.map(&tool_result_from_item(&1, calls_by_item_id)),
      steering_items:
        step
        |> ordered_items()
        |> Enum.filter(&(&1.type == :steering and steering_item_placement(&1) == :after_response))
        |> Enum.map(&steering_item_payload/1)
    }
  end

  @doc "Counts consecutive output-limited steps preceding the step being recovered."
  def continuation_round_before!(_message_id, 1), do: 0

  def continuation_round_before!(message_id, sequence)
      when is_integer(sequence) and sequence > 1 do
    actor = actor_for_message!(message_id)

    ChatMessageStep
    |> Ash.Query.filter(chat_message_id == ^message_id and sequence < ^sequence)
    |> Ash.Query.select([:stop_reason])
    |> Ash.Query.sort(sequence: :desc)
    |> Ash.read!(actor: actor)
    |> Enum.take_while(&(&1.stop_reason == :max_tokens))
    |> length()
  end

  def step_tool_resume_state!(step_id) when is_integer(step_id) do
    actor = actor_for_step!(step_id)
    step = load_step_with_items!(step_id, actor)
    tool_calls = persisted_tool_calls_by_item_id(step) |> Map.values()
    missing_tool_calls = missing_tool_calls(step)

    %{
      stop_reason: step.stop_reason,
      tool_call_count: length(tool_calls),
      missing_tool_call_count: length(missing_tool_calls)
    }
  end

  @doc "Returns whether `message_id` has a durable lifecycle cancellation request pending."
  @spec lifecycle_cancel_requested?(pos_integer()) :: boolean()
  def lifecycle_cancel_requested?(message_id) when is_integer(message_id) and message_id > 0 do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.select([:id, :lifecycle_cancel_requested])
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
    |> case do
      %ChatMessage{lifecycle_cancel_requested: true} -> true
      _other -> false
    end
  end

  def list_generating_messages_for_resume! do
    ChatMessage
    |> Ash.Query.filter(status == :generating)
    |> Ash.Query.select([:id, :owner_id])
    |> Ash.read!(authorize?: false)
    |> Enum.map(&%{id: &1.id, owner_id: &1.owner_id})
  end

  def cancel_generating_message!(message_id, opts \\ [])

  def cancel_generating_message!(message_id, opts)
      when is_integer(message_id) and is_list(opts) do
    terminate_generating_message!(message_id, :canceled, opts)
  end

  @doc "Marks a generation that can no longer run as failed."
  def fail_generating_message!(message_id, opts \\ [])

  def fail_generating_message!(message_id, opts)
      when is_integer(message_id) and is_list(opts) do
    terminate_generating_message!(message_id, :error, opts)
  end

  defp terminate_generating_message!(message_id, status, opts)
       when status in [:canceled, :error] do
    case Ash.get(ChatMessage, message_id, authorize?: false) do
      {:ok, %ChatMessage{owner_id: owner_id}} when is_integer(owner_id) ->
        actor = %User{id: owner_id}
        now = DateTime.utc_now()
        expected_fence_token = Keyword.get(opts, :expected_fence_token, :any)
        error_detail = Keyword.get(opts, :error_detail)

        transaction!(fn ->
          message = lock_message!(message_id, actor)

          if message.status == :generating and
               fence_token_matches?(message.generation_fence_token, expected_fence_token) do
            message_id
            |> steps_for_message(actor, statuses: [:waiting_provider, :waiting_tools])
            |> Enum.each(fn step ->
              update_step!(step, %{status: status, finished_at: now}, actor)
            end)

            update_message!(
              message,
              %{
                status: status,
                error_detail: error_detail,
                generation_fence_token: nil,
                finished_at: now
              },
              actor
            )

            terminated_result(status)
          else
            :not_generating
          end
        end)

      _other ->
        :not_found
    end
  end

  defp terminated_result(:canceled), do: :canceled
  defp terminated_result(:error), do: :failed

  defp fence_token_matches?(_actual, :any), do: true
  defp fence_token_matches?(actual, {:expected, expected}), do: actual == expected

  @doc """
  Replaces a retry step range while preserving step-owned request files.
  """
  def replace_steps_for_retry!(message_id, from_sequence, raw_request, steering_specs \\ []) do
    replace_steps_for_retry!(message_id, from_sequence, raw_request, steering_specs, nil)
  end

  @doc false
  def replace_steps_for_retry!(message_id, from_sequence, raw_request, steering_specs, operation) do
    replace_steps_for_retry!(
      message_id,
      from_sequence,
      raw_request,
      steering_specs,
      operation,
      []
    )
  end

  @doc false
  def replace_steps_for_retry!(
        message_id,
        from_sequence,
        raw_request,
        steering_specs,
        operation,
        opts
      )
      when is_integer(message_id) and is_integer(from_sequence) and from_sequence > 0 and
             is_map(raw_request) and is_list(steering_specs) and is_list(opts) do
    actor = actor_for_message!(message_id)
    message = load_message!(message_id, actor)

    source_step =
      get_step_by_sequence(message_id, from_sequence, actor) ||
        raise ArgumentError, "Retry step not found"

    opts = opts |> Keyword.put(:source_step_id, source_step.id) |> Keyword.put(:force_full, true)

    result =
      PreparedRequests.with_prepared!(message, raw_request, opts, fn prepared ->
        prepared = prepare_request_step!(message_id, from_sequence, prepared, actor, opts)

        request_transaction!(message_id, opts, fn ->
          replace = fn cleanup ->
            replace_steps_for_retry_in_operation!(
              message_id,
              from_sequence,
              prepared,
              source_step.id,
              steering_specs,
              actor,
              cleanup
            )
          end

          if is_nil(operation) do
            IntellectualClub.Chat.LinkedForkCleanup.with_scope(
              {:steps, message_id, from_sequence},
              actor,
              replace
            )
          else
            replace.(operation)
          end
        end)
      end)

    if Keyword.get(opts, :return_request?, false), do: result, else: result.step.id
  end

  defp replace_steps_for_retry_in_operation!(
         message_id,
         from_sequence,
         prepared,
         source_step_id,
         steering_specs,
         actor,
         operation
       ) do
    steps =
      IntellectualClub.Chat.LinkedForkCleanup.retry_steps!(
        operation,
        message_id,
        from_sequence,
        actor
      )

    source_step = Enum.find(steps, &(&1.sequence == from_sequence))

    unless source_step && source_step.id == source_step_id do
      raise ArgumentError, "Retry source changed during request preparation"
    end

    # Transfer steering files to the replacement step without deleting their logical IDs.
    item_ids =
      steering_specs
      |> Enum.filter(&(steering_file_ids(Steering.contents(&1)) != []))
      |> Enum.map(&Map.fetch!(&1, :item_id))

    if item_ids != [] do
      ChatMessageContent
      |> Ash.Query.filter(
        chat_message_item_id in ^item_ids and kind == :media and
          chat_message_item.chat_message_step_id == ^source_step_id
      )
      |> Ash.read!(actor: actor)
      |> Enum.each(fn content ->
        content
        |> Ash.Changeset.for_update(:update, %{file_id: nil}, actor: actor)
        |> Ash.update!(actor: actor)
      end)
    end

    Enum.each(
      steps,
      &IntellectualClub.Chat.LinkedForkCleanup.destroy!(&1, :destroy, operation, actor)
    )

    message_id
    |> load_message!(actor)
    |> update_message!(
      %{status: :generating, error_detail: nil, token_count: 0, finished_at: nil},
      actor
    )

    step = insert_request_step!(prepared, actor)
    restore_steering_specs_in_transaction!(step, steering_specs, actor)
    prepared_result(prepared) |> Map.put(:step, step)
  end

  defp persist_step_snapshot!(message_id, %RuntimeTrace.Step{} = runtime_step, step_status, opts)
       when is_integer(message_id) and is_list(opts) do
    actor = actor_for_message!(message_id)

    transaction!(fn ->
      persist_step_snapshot_in_transaction!(message_id, runtime_step, step_status, actor)
    end)
  end

  defp persist_step_snapshot_in_transaction!(message_id, runtime_step, step_status, actor) do
    _message = lock_message!(message_id, actor)
    persistable = RuntimeTrace.persistable(runtime_step)

    unless is_integer(runtime_step.id) and is_integer(runtime_step.sequence) and
             runtime_step.sequence > 0 do
      raise ArgumentError, "A snapshot requires its saved step ID and sequence"
    end

    step = load_step!(runtime_step.id, actor)
    ensure_step_belongs_to_message!(step, message_id)

    if step.sequence != runtime_step.sequence do
      raise ArgumentError, "Runtime step sequence does not match its saved step"
    end

    ensure_runtime_request_matches!(step, runtime_step.raw_request, actor)

    if get_step_by_sequence(message_id, step.sequence + 1, actor) do
      raise ArgumentError, "Cannot persist a stale step after its successor was created"
    end

    now = DateTime.utc_now()
    status = step_status
    finished_at = if status in [:done, :canceled, :error], do: now, else: nil

    attrs = %{
      status: status,
      raw_response: normalize_optional_json(Map.get(persistable, :raw_response)),
      stop_reason: Map.get(persistable, :stop_reason),
      response_final: Map.get(persistable, :response_final, false) == true,
      input_tokens: Map.get(persistable, :input_tokens),
      output_tokens: Map.get(persistable, :output_tokens),
      cached_input_tokens: Map.get(persistable, :cached_input_tokens),
      reasoning_tokens: Map.get(persistable, :reasoning_tokens),
      cost: Map.get(persistable, :cost),
      first_token_at: Map.get(persistable, :first_token_at),
      last_token_at: Map.get(persistable, :last_token_at),
      finished_at: finished_at
    }

    step = update_step!(step, attrs, actor)

    replace_step_items!(step, Map.get(persistable, :items, []), actor)

    persist_usage_record!(
      step,
      Map.get(persistable, :usage),
      status,
      finished_at || now,
      actor
    )

    step
    |> load_step_with_items!(actor)
    |> Map.put(:raw_response, attrs.raw_response)
  end

  defp ensure_runtime_request_matches!(step, request, actor) do
    hash = Map.get(step, :request_hash)

    matches? =
      if is_binary(hash) do
        StepRequests.hash(request) == hash
      else
        StepRequests.equal?(
          StepRequests.request_for_step!(step.id, actor: actor),
          StepRequests.normalize!(request)
        )
      end

    unless matches?,
      do: raise(ArgumentError, "Runtime request differs from immutable saved request")
  end

  defp replace_step_items!(%ChatMessageStep{} = step, items, actor) when is_list(items) do
    persisted_step = load_step_with_items!(step, actor)

    persisted_step
    |> Map.get(:items, [])
    |> Enum.reject(&(&1.type == :steering))
    |> ordered_by_sequence()
    |> Enum.reverse()
    |> Enum.each(&Ash.destroy!(&1, actor: actor))

    leading_steering_count =
      persisted_step
      |> Map.get(:items, [])
      |> Enum.count(&(&1.type == :steering and steering_item_placement(&1) == :before_response))

    normalized_items =
      items
      |> Enum.filter(&is_map/1)
      |> Enum.reject(&(Map.get(&1, :type) == :steering))
      |> Enum.map(&offset_provider_item_sequence(&1, leading_steering_count))
      |> Enum.sort_by(&positive_int(Map.get(&1, :sequence), 0))

    {provider_items, result_items} =
      Enum.split_with(normalized_items, &(Map.get(&1, :type) != :tool_result))

    created_provider_items =
      provider_items
      |> Enum.map(&item_create_attributes(&1, step.id, nil))
      |> bulk_create_records!(ChatMessageItem, actor)

    created_by_sequence = Map.new(created_provider_items, &{&1.sequence, &1})

    calls_by_sequence =
      created_provider_items
      |> Enum.filter(&(&1.type == :tool_call))
      |> Map.new(&{&1.sequence, &1.id})

    calls_by_call_id =
      provider_items
      |> Enum.filter(&(Map.get(&1, :type) == :tool_call))
      |> Map.new(fn item ->
        created = Map.fetch!(created_by_sequence, Map.fetch!(item, :sequence))
        {tool_call_identity_from_persistable_item(item), created.id}
      end)

    created_result_items =
      result_items
      |> Enum.map(fn item ->
        call_id = tool_result_call_id_from_persistable_item(item)

        linked_id =
          Map.get(calls_by_call_id, call_id) ||
            preceding_tool_call_item_id(item, calls_by_sequence)

        item_create_attributes(item, step.id, linked_id)
      end)
      |> bulk_create_records!(ChatMessageItem, actor)

    created_by_sequence =
      Map.merge(created_by_sequence, Map.new(created_result_items, &{&1.sequence, &1}))

    normalized_items
    |> Enum.flat_map(fn item ->
      created = Map.fetch!(created_by_sequence, Map.fetch!(item, :sequence))
      content_create_attributes(created.id, Map.get(item, :contents, []))
    end)
    |> bulk_create_records!(ChatMessageContent, actor)

    :ok
  end

  defp item_create_attributes(item, step_id, linked_id) do
    %{
      chat_message_step_id: step_id,
      sequence: positive_int(Map.get(item, :sequence), 1),
      type: Map.get(item, :type, :other),
      tool_call_item_id: linked_id
    }
  end

  defp bulk_create_records!([], _resource, _actor), do: []

  defp bulk_create_records!(attrs, resource, actor) do
    result =
      Ash.bulk_create!(attrs, resource, :create,
        actor: actor,
        return_records?: true,
        return_errors?: true,
        stop_on_error?: true,
        transaction: :all,
        batch_size: 250
      )

    result.records
  end

  defp create_tool_result_contents!(item, %ToolResult{} = result, responses_item, actor) do
    opaque = %{
      "tool_call_id" => result.call_id,
      "call_id" => result.call_id,
      "tool_call_item_id" => result.tool_call_item_id,
      "name" => result.name,
      "raw" => result.result_raw,
      "responses_item" => responses_item
    }

    opaque =
      if result.file_references == [],
        do: opaque,
        else: Map.put(opaque, "file_references", result.file_references)

    text_content = %{
      external_id: Ash.UUID.generate(),
      sequence: 1,
      kind: :text,
      content_text: result.text,
      content_json: nil,
      file_id: nil
    }

    media_contents =
      result.media_contents
      |> Enum.map(&normalize_media_persistable_content/1)
      |> Enum.reject(&is_nil/1)

    opaque_content = %{
      external_id: Ash.UUID.generate(),
      sequence: @opaque_sequence,
      kind: :opaque,
      content_text: "",
      content_json: opaque,
      file_id: nil
    }

    create_contents!(item, [text_content | media_contents] ++ [opaque_content], actor)
  end

  defp create_artifact_items!(_step_id, %ToolResult{artifact_contents: []}, _sequence, _actor),
    do: :ok

  defp create_artifact_items!(step_id, %ToolResult{} = result, first_sequence, actor) do
    result.artifact_contents
    |> Enum.map(&normalize_media_persistable_content/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.with_index(first_sequence)
    |> Enum.each(fn {content, item_sequence} ->
      item =
        create_item!(
          %{
            chat_message_step_id: step_id,
            sequence: item_sequence,
            type: :artifact,
            tool_call_item_id: nil
          },
          actor
        )

      create_contents!(item, [%{content | sequence: 1}], actor)
    end)
  end

  defp maybe_create_error_item!(%ChatMessageStep{} = step, error_text, actor) do
    has_error_item? =
      step
      |> ordered_items()
      |> Enum.any?(&(&1.type == :error))

    if has_error_item? do
      :ok
    else
      item =
        create_item!(
          %{
            chat_message_step_id: step.id,
            sequence: next_item_sequence(step.items || []),
            type: :error,
            tool_call_item_id: nil
          },
          actor
        )

      create_contents!(
        item,
        [
          %{
            sequence: 1,
            kind: :text,
            content_text: to_string(error_text || "")
          }
        ],
        actor
      )
    end
  end

  defp create_retry_error_item!(%ChatMessageStep{} = step, text, metadata, actor) do
    item =
      create_item!(
        %{
          chat_message_step_id: step.id,
          sequence: next_item_sequence(step.items || []),
          type: :error,
          tool_call_item_id: nil
        },
        actor
      )

    contents = [
      %{
        sequence: 1,
        kind: :text,
        content_text: to_string(text || "")
      }
    ]

    contents =
      if map_size(metadata) > 0 do
        contents ++
          [
            %{
              sequence: @opaque_sequence,
              kind: :opaque,
              content_json: metadata
            }
          ]
      else
        contents
      end

    create_contents!(item, contents, actor)
  end

  defp retry_error_text(error_text, opts) when is_list(opts) do
    attempt = Keyword.get(opts, :attempt)
    delay_ms = Keyword.get(opts, :retry_delay_ms)
    retry_in = retry_delay_text(delay_ms)
    detail = error_text |> to_string() |> String.trim()
    media_rejected? = Keyword.get(opts, :retry_reason) in [:image_rejected, :media_rejected]

    prefix =
      case {media_rejected?, attempt} do
        {true, value} when is_integer(value) and value > 0 ->
          "The provider rejected media on attempt #{value}."

        {true, _other} ->
          "The provider rejected media."

        {false, value} when is_integer(value) and value > 0 ->
          "Transient provider error on attempt #{value}."

        {false, _other} ->
          "Transient provider error."
      end

    suffix =
      case {media_rejected?, retry_in} do
        {true, _retry_in} -> " Retrying with the affected attachments replaced by text."
        {false, ""} -> " Retrying."
        {false, value} -> " Retrying in #{value}."
      end

    if detail == "" do
      prefix <> suffix
    else
      prefix <> suffix <> "\n\n" <> detail
    end
  end

  defp retry_delay_text(delay_ms) when is_integer(delay_ms) and delay_ms > 0 do
    cond do
      delay_ms < 1000 ->
        "#{delay_ms} ms"

      rem(delay_ms, 1000) == 0 ->
        seconds = div(delay_ms, 1000)
        unit = if seconds == 1, do: "second", else: "seconds"
        "#{seconds} #{unit}"

      true ->
        seconds = Float.round(delay_ms / 1000.0, 1)
        "#{seconds} seconds"
    end
  end

  defp retry_delay_text(_delay_ms), do: ""

  defp retry_error_metadata(opts) when is_list(opts) do
    %{}
    |> maybe_put_metadata("attempt", Keyword.get(opts, :attempt))
    |> maybe_put_metadata("retry_delay_ms", Keyword.get(opts, :retry_delay_ms))
    |> maybe_put_metadata("status_code", Keyword.get(opts, :status_code))
    |> maybe_put_metadata("error_kind", Keyword.get(opts, :error_kind))
    |> maybe_put_metadata("retryable", Keyword.get(opts, :retryable))
    |> maybe_put_metadata("retry_reason", retry_reason(Keyword.get(opts, :retry_reason)))
    |> maybe_put_metadata("media_omissions", media_omissions(opts))
    |> maybe_put_metadata("media_retry_used", Keyword.get(opts, :media_retry_used))
  end

  defp media_omissions(opts) do
    case Keyword.get(opts, :media_omissions) do
      map when is_map(map) and map_size(map) > 0 ->
        Map.new(map, fn {id, reason} -> {id, Atom.to_string(reason)} end)

      _ ->
        nil
    end
  end

  defp retry_reason(reason) when is_atom(reason) and not is_nil(reason),
    do: Atom.to_string(reason)

  defp retry_reason(_reason), do: nil

  defp maybe_put_metadata(map, _key, nil), do: map
  defp maybe_put_metadata(map, _key, value) when is_binary(value) and value == "", do: map
  defp maybe_put_metadata(map, key, value), do: Map.put(map, key, value)

  defp retry_metadata_from_step(%ChatMessageStep{} = step) do
    step.items
    |> List.wrap()
    |> ordered_by_sequence()
    |> Enum.filter(&(&1.type == :error))
    |> Enum.flat_map(fn item ->
      item.contents
      |> List.wrap()
      |> ordered_by_sequence()
      |> Enum.filter(&(&1.kind == :opaque))
      |> Enum.map(&Map.get(&1, :content_json))
    end)
    |> Enum.find(fn
      %{"retryable" => true, "attempt" => n} when is_integer(n) and n > 0 -> true
      _ -> false
    end)
  end

  defp create_contents!(%ChatMessageItem{} = item, contents, actor) when is_list(contents) do
    item.id
    |> content_create_attributes(contents)
    |> bulk_create_records!(ChatMessageContent, actor)

    :ok
  end

  defp content_create_attributes(item_id, contents) do
    contents
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&positive_int(Map.get(&1, :sequence), 0))
    |> Enum.map(fn content ->
      %{
        chat_message_item_id: item_id,
        external_id: Map.get(content, :external_id) || Ash.UUID.generate(),
        sequence: positive_int(Map.get(content, :sequence), 1),
        kind: Map.get(content, :kind, :text),
        content_text: to_string(Map.get(content, :content_text) || ""),
        content_json: normalize_optional_json(Map.get(content, :content_json)),
        file_id: content_file_id!(content)
      }
    end)
  end

  # Stage provider uploads in the trace, but create their logical files only
  # inside the same transaction as the owning message contents.
  defp content_file_id!(%{kind: :media, pending_upload: %{} = upload}) do
    case IntellectualClub.Files.create_from_upload(upload) do
      {:ok, file} -> file.id
      {:error, reason} -> raise "Failed to store generated media: #{inspect(reason)}"
    end
  end

  defp content_file_id!(content), do: Map.get(content, :file_id)

  defp create_steering_item!(%ChatMessageStep{} = step, spec, placement, actor)
       when placement in [:before_response, :after_response] do
    step = load_step_with_items!(step, actor)

    sequence =
      case placement do
        :before_response ->
          step.items
          |> List.wrap()
          |> Enum.filter(
            &(&1.type == :steering and steering_item_placement(&1) == :before_response)
          )
          |> Enum.map(& &1.sequence)
          |> Enum.max(fn -> 0 end)
          |> Kernel.+(1)

        :after_response ->
          trailing_count =
            step.items
            |> List.wrap()
            |> Enum.count(
              &(&1.type == :steering and steering_item_placement(&1) == :after_response)
            )

          @steering_sequence_base + trailing_count
      end

    item =
      create_item!(
        %{
          chat_message_step_id: step.id,
          sequence: sequence,
          type: :steering,
          tool_call_item_id: nil
        },
        actor
      )

    contents =
      spec
      |> Steering.contents()
      |> Enum.with_index(1)
      |> Enum.map(fn {content, sequence} ->
        %{
          external_id: Ash.UUID.generate(),
          sequence: sequence,
          kind: content.kind,
          content_text: Map.get(content, :content_text) || "",
          content_json: nil,
          file_id: Map.get(content, :file_id)
        }
      end)

    create_contents!(
      item,
      contents ++
        [
          %{
            external_id: Ash.UUID.generate(),
            sequence: @opaque_sequence,
            kind: :opaque,
            content_text: "",
            content_json: %{"placement" => Atom.to_string(placement)},
            file_id: nil
          }
        ],
      actor
    )

    load_item_with_contents!(item, actor)
  end

  defp steering_file_ids(contents) do
    contents |> Enum.filter(&(&1.kind == :media)) |> Enum.map(& &1.file_id)
  end

  defp queued_steering_image_scope(message, specs, actor, opts) do
    ids = for spec <- specs, steering_file_ids(Steering.contents(spec)) != [], do: spec.id

    if ids == [] do
      opts
    else
      # Only the owned pending entries being delivered grant temporary image access.
      files =
        QueuedMessageContent
        |> Ash.Query.filter(
          kind == :media and queued_message_id in ^ids and
            queued_message.kind == :steer and queued_message.status == :pending and
            queued_message.target_generation_message_id == ^message.id and
            queued_message.chat_id == ^message.chat_id
        )
        |> Ash.read!(actor: actor, load: [:file])
        |> Enum.map(&to_string(&1.file.external_id))

      context = Keyword.get(opts, :request_context) || %{}
      context = Map.update(context, :available_file_external_ids, files, &Enum.uniq(&1 ++ files))
      Keyword.put(opts, :request_context, context)
    end
  end

  defp lock_queued_steers!(message_id, specs)
       when is_integer(message_id) and is_list(specs) do
    ids =
      specs
      |> Enum.map(&Map.get(&1, :id))
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()

    QueuedMessage
    |> Ash.Query.filter(
      id in ^ids and kind == :steer and status == :pending and
        target_generation_message_id == ^message_id
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.Query.load(:contents)
    |> Ash.read!(authorize?: false)
  end

  defp validate_queued_steering_specs([], _specs), do: {:error, :queued_steering_changed}

  defp validate_queued_steering_specs(queued_messages, specs) do
    actual = Enum.map(queued_messages, &%{id: &1.id, text: queued_steering_text(&1)})

    expected =
      specs
      |> Enum.map(&%{id: Map.get(&1, :id), text: to_string(Map.get(&1, :text) || "")})
      |> Enum.sort_by(& &1.id)

    revisions_match? =
      Enum.all?(queued_messages, fn queued_message ->
        spec = Enum.find(specs, &(Map.get(&1, :id) == queued_message.id))

        not Map.has_key?(spec || %{}, :updated_at) or
          Map.get(spec, :updated_at) == queued_message.updated_at
      end)

    files_match? =
      Enum.all?(queued_messages, fn queued ->
        spec = Enum.find(specs, &(Map.get(&1, :id) == queued.id)) || %{}
        actual_ids = queued |> QueuedMessages.content_specs() |> steering_file_ids()
        actual_ids == spec |> Steering.contents() |> steering_file_ids()
      end)

    if actual == expected and revisions_match? and files_match?,
      do: :ok,
      else: {:error, :queued_steering_changed}
  end

  defp queued_steering_text(%QueuedMessage{} = queued_message) do
    queued_message
    |> Map.get(:contents, [])
    |> List.wrap()
    |> Enum.reject(&match?(%Ash.NotLoaded{}, &1))
    |> Enum.filter(&(&1.kind == :text))
    |> Enum.sort_by(& &1.sequence)
    |> Enum.map_join("", &to_string(&1.content_text || ""))
  end

  defp mark_queued_steering_delivered!(queued_message, steering_item_id, actor) do
    queued_message
    |> Ash.Changeset.for_update(
      :update_state,
      %{
        status: :delivered,
        blocked_reason: nil,
        steering_item_id: steering_item_id,
        finished_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
      },
      actor: actor,
      authorize?: false
    )
    |> Ash.update!(actor: actor, authorize?: false)

    queued_message
    |> Map.get(:contents, [])
    |> List.wrap()
    |> Enum.reject(&match?(%Ash.NotLoaded{}, &1))
    |> Enum.each(fn content ->
      content
      |> Ash.Changeset.for_destroy(:destroy_after_transfer, %{},
        actor: actor,
        authorize?: false
      )
      |> Ash.destroy!(actor: actor, authorize?: false)
    end)
  end

  defp prepare_request_step!(message_id, sequence, prepared, actor, opts) do
    {changeset, snapshot} =
      StepRequests.prepare_create!(
        %{
          chat_message_id: message_id,
          sequence: sequence,
          status: :waiting_provider,
          raw_response: nil,
          response_final: false
        },
        prepared.request,
        Keyword.put(opts, :actor, actor)
      )

    # Preserve image staging and any future preparation metadata. A supplied
    # snapshot is only a hint; the resource derives its authoritative one above.
    prepared
    |> Map.put(:request_changeset, changeset)
    |> Map.put(:request, snapshot.request)
    |> Map.put(:request_snapshot, snapshot)
  end

  defp prepared_result(prepared), do: Map.delete(prepared, :request_changeset)

  defp insert_request_step!(prepared, actor) do
    step = Ash.create!(prepared.request_changeset, actor: actor, authorize?: true)

    prepared.bindings
    |> RequestImages.attach_staged_bindings_transactional(step.id)
    |> request_images_ok!()

    step
  end

  defp steering_item_payload(%ChatMessageItem{} = item) do
    %{
      item_id: item.id,
      contents: item |> ordered_contents() |> Enum.filter(&(&1.kind in [:text, :media])),
      text:
        item
        |> ordered_contents()
        |> Enum.filter(&(&1.kind == :text))
        |> Enum.map_join("", &to_string(&1.content_text || "")),
      placement: steering_item_placement(item)
    }
  end

  defp steering_item_placement(%ChatMessageItem{} = item) do
    item
    |> ordered_contents()
    |> Enum.find_value(fn
      %{kind: :opaque, content_json: %{} = json} ->
        case Map.get(json, "placement") do
          "before_response" -> :before_response
          "after_response" -> :after_response
          _other -> nil
        end

      _other ->
        nil
    end)
    |> case do
      nil -> :after_response
      placement -> placement
    end
  end

  defp offset_provider_item_sequence(item, 0) when is_map(item), do: item

  defp offset_provider_item_sequence(item, offset)
       when is_map(item) and is_integer(offset) and offset > 0 do
    sequence = positive_int(Map.get(item, :sequence), 1)
    Map.put(item, :sequence, sequence + offset)
  end

  defp ensure_step_belongs_to_message!(%ChatMessageStep{chat_message_id: message_id}, message_id),
    do: :ok

  defp ensure_step_belongs_to_message!(%ChatMessageStep{}, _message_id) do
    raise ArgumentError, "Step does not belong to message"
  end

  defp update_step!(%ChatMessageStep{} = step, attrs, actor) when is_map(attrs) do
    step
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp create_item!(attrs, actor) when is_map(attrs) do
    ChatMessageItem
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create!(actor: actor)
  end

  defp update_message!(%ChatMessage{} = message, attrs, actor) when is_map(attrs) do
    message
    |> Ash.Changeset.for_update(:set_generation_state, attrs, actor: actor)
    |> Ash.update!(actor: actor)
  end

  defp persist_usage_record!(step_or_id, raw_usage, step_status, occurred_at, actor, opts \\ []) do
    step =
      case step_or_id do
        %ChatMessageStep{} = step -> step
        step_id when is_integer(step_id) -> load_step!(step_id, actor)
      end

    existing = usage_record_for_step(step.id)

    attrs = %{
      status: step_status,
      response_final: step.response_final == true,
      occurred_at: occurred_at || DateTime.utc_now(),
      input_tokens: step.input_tokens,
      output_tokens: step.output_tokens,
      cached_input_tokens: step.cached_input_tokens,
      reasoning_tokens: step.reasoning_tokens,
      cost: step.cost,
      raw_usage: normalize_optional_json(raw_usage)
    }

    cond do
      not usage_present?(attrs) ->
        :ok

      existing ->
        :ok

      Keyword.get(opts, :create_if_missing?, true) ->
        step =
          Ash.load!(step, [owner: [], chat_message: [llm_configuration: [:provider]]],
            actor: actor,
            authorize?: false
          )

        message = step.chat_message
        configuration = message && message.llm_configuration

        if message && message.role == :assistant && configuration do
          provider = configuration.provider

          attrs =
            Map.merge(attrs, %{
              external_id: Ash.UUID.generate(),
              usage_user_id: step.owner_id,
              usage_user_id_snapshot: step.owner_id,
              usage_username_snapshot: username_snapshot(step.owner, step.owner_id),
              configuration_owner_id: configuration.owner_id,
              configuration_owner_id_snapshot: configuration.owner_id,
              llm_configuration_id: configuration.id,
              llm_configuration_id_snapshot: configuration.id,
              llm_configuration_external_id_snapshot: configuration.external_id,
              llm_configuration_label_snapshot:
                configuration_label(
                  configuration.model_name,
                  configuration.note,
                  configuration.id
                ),
              provider_id: provider && provider.id,
              provider_id_snapshot: provider && provider.id,
              provider_name_snapshot: provider && provider.name,
              provider_type_snapshot: provider && to_string(provider.type),
              chat_id: message.chat_id,
              chat_id_snapshot: message.chat_id,
              chat_message_id: message.id,
              chat_message_id_snapshot: message.id,
              chat_message_step_id: step.id,
              chat_message_step_id_snapshot: step.id,
              step_sequence: step.sequence
            })

          LlmUsageRecord
          |> Ash.Changeset.for_create(:create, attrs, actor: actor)
          |> Ash.create!(actor: actor)
        end

      true ->
        :ok
    end

    :ok
  end

  defp usage_record_for_step(step_id) when is_integer(step_id) do
    LlmUsageRecord
    |> Ash.Query.filter(chat_message_step_id_snapshot == ^step_id)
    |> Ash.read_one!(authorize?: false)
  end

  defp usage_present?(attrs) when is_map(attrs) do
    Enum.any?(
      [:input_tokens, :output_tokens, :cached_input_tokens, :reasoning_tokens, :cost],
      &(not is_nil(Map.get(attrs, &1)))
    )
  end

  defp load_message!(message_id, actor) when is_integer(message_id) do
    Ash.get!(ChatMessage, message_id, actor: actor)
  end

  defp lock_message!(message_id, actor) when is_integer(message_id) do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one!(actor: actor)
    |> case do
      %ChatMessage{} = message -> message
      nil -> raise ArgumentError, "Chat message not found"
    end
  end

  defp load_step!(step_id, actor) when is_integer(step_id) do
    Ash.get!(ChatMessageStep, step_id, actor: actor)
  end

  defp load_step_with_items!(step_or_id, actor, opts \\ [])

  defp load_step_with_items!(%ChatMessageStep{} = step, actor, opts) do
    loads = [
      items: [
        :tool_call_item_id,
        contents: [
          :file_id,
          file: [:id, :external_id, :filename, :mime_type, :size_bytes, :sha256]
        ]
      ]
    ]

    loads = if Keyword.get(opts, :response?, false), do: [:raw_response | loads], else: loads
    Ash.load!(step, loads, actor: actor, lazy?: false)
  end

  defp load_step_with_items!(step_id, actor, opts) when is_integer(step_id) do
    step_id |> load_step!(actor) |> load_step_with_items!(actor, opts)
  end

  defp load_step_for_runtime!(step_id, actor, opts) do
    response? = Keyword.get(opts, :response?, true)
    step = load_step_with_items!(step_id, actor, response?: response?)

    request =
      Keyword.get_lazy(opts, :raw_request, fn ->
        StepRequests.request_for_step!(step_id, actor: actor)
      end)

    %{step | raw_request: request, raw_response: if(response?, do: step.raw_response, else: nil)}
  end

  defp load_item_with_contents!(%ChatMessageItem{} = item, actor) do
    Ash.load!(
      item,
      [
        :tool_call_item_id,
        contents: [
          :file_id,
          file: [:id, :external_id, :filename, :mime_type, :size_bytes, :sha256]
        ]
      ],
      actor: actor
    )
  end

  defp get_step_by_sequence(message_id, sequence, actor) do
    ChatMessageStep
    |> Ash.Query.filter(chat_message_id == ^message_id and sequence == ^sequence)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: actor)
  end

  defp steps_for_message(message_id, actor, opts) do
    query =
      ChatMessageStep
      |> Ash.Query.filter(chat_message_id == ^message_id)
      |> Ash.Query.select([:id, :owner_id, :chat_message_id, :sequence, :status])
      |> maybe_filter_steps_from_sequence(Keyword.get(opts, :from_sequence))
      |> maybe_filter_step_statuses(Keyword.get(opts, :statuses))
      |> Ash.Query.sort(sequence: :asc, id: :asc)

    Ash.read!(query, actor: actor)
  end

  defp maybe_filter_steps_from_sequence(query, sequence)
       when is_integer(sequence) and sequence > 0 do
    Ash.Query.filter(query, sequence >= ^sequence)
  end

  defp maybe_filter_steps_from_sequence(query, _sequence), do: query

  defp maybe_filter_step_statuses(query, statuses) when is_list(statuses) and statuses != [] do
    Ash.Query.filter(query, status in ^statuses)
  end

  defp maybe_filter_step_statuses(query, _statuses), do: query

  defp missing_tool_calls(%ChatMessageStep{} = step) do
    calls_by_item_id = persisted_tool_calls_by_item_id(step)

    answered =
      step
      |> ordered_items()
      |> Enum.filter(&(&1.type == :tool_result))
      |> Enum.map(& &1.tool_call_item_id)
      |> Enum.filter(&is_integer/1)
      |> MapSet.new()

    calls_by_item_id
    |> Map.values()
    |> Enum.reject(&MapSet.member?(answered, &1.item_id))
    |> Enum.sort_by(& &1.sequence)
  end

  defp persisted_tool_calls_by_item_id(%ChatMessageStep{} = step) do
    step
    |> ordered_items()
    |> Enum.filter(&(&1.type == :tool_call))
    |> Enum.flat_map(&tool_call_from_item/1)
    |> Map.new(&{&1.item_id, &1})
  end

  defp tool_call_from_item(%ChatMessageItem{} = item) do
    opaque = latest_opaque_content(item)
    raw = tool_call_raw_from_opaque(opaque)

    call_id =
      [
        Map.get(opaque, "tool_call_id"),
        Map.get(opaque, "call_id"),
        Map.get(raw, "call_id"),
        Map.get(raw, "id")
      ]
      |> Enum.find("", &present_string?/1)
      |> to_string()
      |> String.trim()

    call_id = if call_id == "", do: "item_#{item.id}", else: call_id

    name =
      [
        Map.get(opaque, "name"),
        Map.get(raw, "name"),
        get_in(raw, ["function", "name"])
      ]
      |> Enum.find("", &present_string?/1)
      |> to_string()
      |> String.trim()

    args_value =
      Map.get(raw, "arguments") ||
        get_in(raw, ["function", "arguments"]) ||
        Map.get(opaque, "arguments")

    args = parse_tool_args(args_value)

    if name != "" do
      [
        %ToolCall{
          item_id: item.id,
          step_id: item.chat_message_step_id,
          sequence: item.sequence,
          created_at: item.created_at,
          steering_interruption: item.steering_interruption,
          call_id: call_id,
          name: name,
          args: args,
          raw: ensure_tool_call_raw(raw, call_id, name, args_value, args)
        }
      ]
    else
      []
    end
  end

  defp tool_result_from_item(%ChatMessageItem{} = item, calls_by_item_id)
       when is_map(calls_by_item_id) do
    opaque = latest_opaque_content(item)
    call = Map.get(calls_by_item_id, item.tool_call_item_id)
    responses_item = Map.get(opaque, "responses_item")

    call_id =
      [
        call && call.call_id,
        Map.get(opaque, "tool_call_id"),
        Map.get(opaque, "call_id"),
        is_map(responses_item) && Map.get(responses_item, "call_id")
      ]
      |> Enum.find("", &present_string?/1)
      |> to_string()
      |> String.trim()

    %ToolResult{
      item_id: item.id,
      step_id: item.chat_message_step_id,
      tool_call_item_id: item.tool_call_item_id,
      sequence: item.sequence,
      call_id: call_id,
      name: (call && call.name) || to_string(Map.get(opaque, "name") || ""),
      args: (call && call.args) || %{},
      text: item_text(item),
      raw: (call && call.raw) || %{},
      result_raw: normalize_json_map(Map.get(opaque, "raw")),
      responses_item: if(is_map(responses_item), do: Map.new(responses_item), else: nil),
      media_contents: media_contents_for_item(item),
      artifact_contents: [],
      file_references: normalize_list(Map.get(opaque, "file_references", []))
    }
  end

  defp normalize_tool_execution_result(%ToolCall{} = call, %ToolResult{} = result) do
    %ToolResult{
      result
      | step_id: call.step_id,
        tool_call_item_id: call.item_id,
        call_id: call.call_id,
        name: call.name,
        args: call.args || %{},
        raw: call.raw || %{}
    }
  end

  defp normalize_tool_execution_result(%ToolCall{} = call, result) when is_map(result) do
    %ToolResult{
      step_id: call.step_id,
      tool_call_item_id: call.item_id,
      call_id: call.call_id,
      name: call.name,
      args: call.args || %{},
      raw: call.raw || %{},
      text: to_string(Map.get(result, :text, "") || ""),
      result_raw: normalize_json_map(Map.get(result, :result_raw, %{})),
      media_contents: normalize_list(Map.get(result, :media_contents, [])),
      artifact_contents: normalize_list(Map.get(result, :artifact_contents, [])),
      file_references: normalize_list(Map.get(result, :file_references, []))
    }
  end

  defp existing_tool_result_item(%ChatMessageStep{} = step, tool_call_item_id)
       when is_integer(tool_call_item_id) do
    step
    |> ordered_items()
    |> Enum.find(&(&1.type == :tool_result and &1.tool_call_item_id == tool_call_item_id))
  end

  defp existing_tool_result_item(_step, _tool_call_item_id), do: nil

  defp responses_item_for_result(%ToolResult{responses_item: %{} = responses_item}),
    do: responses_item

  defp responses_item_for_result(%ToolResult{} = result) do
    %{
      "type" => "function_call_output",
      "id" => "fco_" <> Ash.UUID.generate(),
      "call_id" => result.call_id,
      "output" => result.text
    }
  end

  defp runtime_step_from_persisted_step(%ChatMessageStep{} = step, include_item?) do
    step
    |> ordered_items()
    |> Enum.reduce(persisted_step_header(step), fn item, runtime_step ->
      if include_item?.(item) do
        key = "db:#{item.id}"

        runtime_step =
          RuntimeTrace.apply_event(runtime_step, {:ensure_item, key, item.type, item.sequence})

        item
        |> ordered_contents()
        |> Enum.reduce(runtime_step, fn content, acc ->
          case content.kind do
            :text ->
              RuntimeTrace.apply_event(
                acc,
                {:set_text, key, item.type, content.sequence,
                 to_string(content.content_text || "")}
              )

            :opaque ->
              RuntimeTrace.apply_event(
                acc,
                {:set_opaque, key, item.type, content.sequence,
                 normalize_optional_json(content.content_json)}
              )

            :media ->
              RuntimeTrace.apply_event(
                acc,
                {:set_media, key, item.type, content.sequence, media_content_payload(content)}
              )

            _other ->
              acc
          end
        end)
      else
        runtime_step
      end
    end)
    |> Map.put(:first_token_at, step.first_token_at)
    |> Map.put(:last_token_at, step.last_token_at)
  end

  defp persisted_step_header(%ChatMessageStep{} = step) do
    RuntimeTrace.new_step(
      id: step.id,
      sequence: step.sequence,
      started_at: step.created_at,
      status: step.status,
      raw_request: step.raw_request || %{},
      raw_response: step.raw_response,
      stop_reason: step.stop_reason,
      response_final: step.response_final,
      input_tokens: step.input_tokens,
      output_tokens: step.output_tokens,
      cached_input_tokens: step.cached_input_tokens,
      reasoning_tokens: step.reasoning_tokens,
      cost: step.cost,
      first_token_at: step.first_token_at,
      last_token_at: step.last_token_at
    )
  end

  defp runtime_step_has_tool_calls?(%RuntimeTrace.Step{} = runtime_step) do
    runtime_step.items_by_key
    |> Map.values()
    |> Enum.any?(&match?(%RuntimeTrace.Item{type: :tool_call}, &1))
  end

  defp latest_opaque_content(%ChatMessageItem{} = item) do
    item
    |> ordered_contents()
    |> Enum.reverse()
    |> Enum.find_value(%{}, fn
      %{kind: :opaque, content_json: %{} = json} -> normalize_tool_call_map(json)
      _other -> nil
    end)
  end

  defp tool_call_raw_from_opaque(%{} = opaque) do
    case Map.get(opaque, "raw") do
      %{} = raw ->
        normalize_tool_call_map(raw)

      _other ->
        case Map.get(opaque, "responses_item") do
          %{} = raw -> normalize_tool_call_map(raw)
          _other -> normalize_tool_call_map(opaque)
        end
    end
  end

  defp tool_call_raw_from_opaque(_other), do: %{}

  defp tool_call_identity_from_persistable_item(item) when is_map(item) do
    item
    |> persistable_opaque_payloads()
    |> Enum.find_value("", fn opaque ->
      raw = tool_call_raw_from_opaque(opaque)

      [
        Map.get(opaque, "tool_call_id"),
        Map.get(opaque, "call_id"),
        Map.get(raw, "call_id"),
        Map.get(raw, "id")
      ]
      |> Enum.find("", &present_string?/1)
    end)
    |> to_string()
    |> String.trim()
  end

  defp tool_result_call_id_from_persistable_item(item) when is_map(item) do
    item
    |> persistable_opaque_payloads()
    |> Enum.find_value("", fn opaque ->
      responses_item = Map.get(opaque, "responses_item")

      [
        Map.get(opaque, "tool_call_id"),
        Map.get(opaque, "call_id"),
        is_map(responses_item) && Map.get(responses_item, "call_id")
      ]
      |> Enum.find("", &present_string?/1)
    end)
    |> to_string()
    |> String.trim()
  end

  defp persistable_opaque_payloads(item) when is_map(item) do
    item
    |> Map.get(:contents, [])
    |> normalize_list()
    |> Enum.sort_by(&positive_int(Map.get(&1, :sequence), 0))
    |> Enum.flat_map(fn content ->
      if Map.get(content, :kind) == :opaque and
           is_map(Map.get(content, :content_json)) do
        [normalize_tool_call_map(Map.get(content, :content_json))]
      else
        []
      end
    end)
  end

  defp preceding_tool_call_item_id(item, calls_by_sequence) when is_map(calls_by_sequence) do
    item_sequence = positive_int(Map.get(item, :sequence), 0)

    calls_by_sequence
    |> Enum.filter(fn {sequence, _id} -> sequence < item_sequence end)
    |> Enum.max_by(fn {sequence, _id} -> sequence end, fn -> nil end)
    |> case do
      {_sequence, id} -> id
      nil -> nil
    end
  end

  defp text_for_item_types(%ChatMessageStep{} = step, item_types) when is_list(item_types) do
    step
    |> ordered_items()
    |> Enum.filter(&(&1.type in item_types))
    |> Enum.map(&item_text/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp item_text(%ChatMessageItem{} = item) do
    item
    |> ordered_contents()
    |> Enum.filter(&(&1.kind == :text))
    |> Enum.map_join("", &to_string(&1.content_text || ""))
  end

  defp media_contents_for_item(%ChatMessageItem{} = item) do
    item
    |> ordered_contents()
    |> Enum.filter(&(&1.kind == :media))
    |> Enum.map(&media_content_payload/1)
  end

  defp media_content_payload(content) do
    file = Map.get(content, :file)

    %{
      external_id: content.external_id,
      sequence: content.sequence,
      kind: :media,
      file_id: content.file_id,
      file: file_payload(file)
    }
  end

  defp normalize_media_persistable_content(content) when is_map(content) do
    file_id = Map.get(content, :file_id)
    sequence = Map.get(content, :sequence, 1)

    if is_integer(file_id) do
      %{
        external_id: Map.get(content, :external_id) || Ash.UUID.generate(),
        sequence: positive_int(sequence, 1),
        kind: :media,
        content_text: "",
        content_json: nil,
        file_id: file_id
      }
    else
      nil
    end
  end

  defp normalize_media_persistable_content(_content), do: nil

  defp file_payload(%{} = file) do
    %{
      id: Map.get(file, :id),
      external_id: Map.get(file, :external_id),
      filename: Map.get(file, :filename),
      mime_type: Map.get(file, :mime_type),
      size_bytes: Map.get(file, :size_bytes),
      sha256: Map.get(file, :sha256)
    }
  end

  defp file_payload(_file), do: %{}

  defp ordered_items(%ChatMessageStep{} = step), do: ordered_by_sequence(step.items || [])
  defp ordered_contents(%ChatMessageItem{} = item), do: ordered_by_sequence(item.contents || [])

  defp next_item_sequence(items) when is_list(items) do
    items
    |> Enum.map(&positive_int(Map.get(&1, :sequence), 0))
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp tool_result_sequence(items, %ToolCall{sequence: call_sequence})
       when is_list(items) and is_integer(call_sequence) and call_sequence > 0 do
    candidate = @tool_result_sequence_base + call_sequence * @tool_result_sequence_stride

    if sequence_used?(items, candidate) do
      next_item_sequence(items)
    else
      candidate
    end
  end

  defp tool_result_sequence(items, _call) when is_list(items), do: next_item_sequence(items)

  defp sequence_used?(items, sequence) when is_list(items) and is_integer(sequence) do
    Enum.any?(items, &(Map.get(&1, :sequence) == sequence))
  end

  defp ordered_by_sequence(values) when is_list(values) do
    Enum.sort_by(values, &positive_int(Map.get(&1, :sequence), 0))
  end

  defp parse_tool_args(%{} = args), do: args

  defp parse_tool_args(args) when is_binary(args) do
    text = String.trim(args)

    if text == "" do
      %{}
    else
      case Jason.decode(text) do
        {:ok, %{} = obj} -> obj
        _other -> %{}
      end
    end
  end

  defp parse_tool_args(_other), do: %{}

  defp ensure_tool_call_raw(raw, call_id, name, args_value, args)
       when is_binary(call_id) and is_binary(name) do
    raw = normalize_tool_call_map(raw)
    arguments = tool_call_arguments_text(args_value, args)

    cond do
      is_map(Map.get(raw, "function")) or Map.get(raw, "type") == "function" ->
        function =
          raw
          |> Map.get("function", %{})
          |> normalize_tool_call_map()
          |> Map.put("name", name)
          |> Map.put("arguments", arguments)

        raw
        |> Map.put("id", call_id)
        |> Map.put("type", "function")
        |> Map.put("function", function)

      present_string?(Map.get(raw, "call_id")) or present_string?(Map.get(raw, "name")) or
          Map.get(raw, "type") == "function_call" ->
        raw
        |> Map.put("id", Map.get(raw, "id") || call_id)
        |> Map.put("type", "function_call")
        |> Map.put("call_id", call_id)
        |> Map.put("name", name)
        |> Map.put("arguments", arguments)

      true ->
        %{
          "id" => call_id,
          "type" => "function_call",
          "call_id" => call_id,
          "name" => name,
          "arguments" => arguments
        }
    end
  end

  defp tool_call_arguments_text(value, %{} = args) do
    cond do
      is_binary(value) and String.trim(value) != "" -> value
      is_map(value) and map_size(value) > 0 -> Jason.encode!(value)
      map_size(args) > 0 -> Jason.encode!(args)
      true -> "{}"
    end
  end

  defp normalize_tool_call_map(%{} = value) do
    Map.new(value, fn {key, nested} ->
      {to_string(key), normalize_tool_call_value(nested)}
    end)
  end

  defp normalize_tool_call_map(_other), do: %{}

  defp normalize_tool_call_value(%{} = value), do: normalize_tool_call_map(value)

  defp normalize_tool_call_value(list) when is_list(list),
    do: Enum.map(list, &normalize_tool_call_value/1)

  defp normalize_tool_call_value(value), do: value

  defp normalize_json_map(%{} = value), do: Map.new(value)
  defp normalize_json_map(nil), do: %{}
  defp normalize_json_map(value) when is_list(value), do: %{"items" => value}
  defp normalize_json_map(value), do: %{"raw" => value}

  defp normalize_optional_json(nil), do: nil
  defp normalize_optional_json(%{} = value), do: Map.new(value)
  defp normalize_optional_json(value) when is_list(value), do: %{"items" => value}
  defp normalize_optional_json(value), do: %{"raw" => value}

  defp normalize_list(value) when is_list(value), do: value
  defp normalize_list(_value), do: []

  defp request_images_ok!(:ok), do: :ok

  defp request_images_ok!({:error, reason}) do
    raise "Failed to attach request files: #{inspect(reason)}"
  end

  defp restore_steering_specs_in_transaction!(%ChatMessageStep{} = step, specs, actor)
       when is_list(specs) do
    Enum.each(specs, fn spec ->
      placement =
        case Map.get(spec, :placement) do
          :before_response -> :before_response
          _other -> :after_response
        end

      if Steering.contents(spec) != [] do
        create_steering_item!(step, spec, placement, actor)
      end
    end)
  end

  defp positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_int(_value, default), do: default

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_other), do: false

  defp actor_for_message!(message_id) when is_integer(message_id) do
    message = Ash.get!(ChatMessage, message_id, authorize?: false)
    %User{id: message.owner_id}
  end

  defp actor_for_step!(step_id) when is_integer(step_id) do
    step = Ash.get!(ChatMessageStep, step_id, authorize?: false)
    %User{id: step.owner_id}
  end

  defp ensure_request_step_creation_allowed!(
         %ChatMessage{status: :generating, id: message_id},
         sequence,
         opts
       )
       when sequence > 1 do
    require_generation_lease!(message_id, opts)
  end

  defp ensure_request_step_creation_allowed!(%ChatMessage{}, _sequence, _opts), do: :ok

  defp require_generation_lease!(message_id, opts) do
    case Keyword.get(opts, :lease) do
      %Lease{message_id: ^message_id, fence_token: token} when is_binary(token) -> :ok
      _other -> raise ArgumentError, "Generation step transition requires a fenced lease"
    end
  end

  defp request_transaction!(message_id, opts, fun) do
    # Retry is owned by the actual Ash transaction boundary, not preparation or
    # cleanup. Nested transactions propagate to that owner without local retry.
    case Keyword.get(opts, :lease) do
      nil ->
        transaction!(fun)

      %Lease{message_id: ^message_id} = lease ->
        cond do
          Lease.registered?(lease) ->
            case Lease.with_fence(lease, fn -> transaction!(fun) end, require_generating?: true) do
              {:ok, result} ->
                result

              {:error, reason} ->
                if PersistenceFailure.lease_lost?(reason),
                  do: exit({:generation_lease_lost, reason}),
                  else: raise(PersistenceFailure.new(reason, operation: :request_publication))
            end

          Lease.authorizes?(lease) and Ash.DataLayer.in_transaction?(ChatMessageStep) ->
            transaction!(fun)

          true ->
            exit({:generation_lease_lost, :lease_lost})
        end

      _other ->
        raise ArgumentError, "Publication lease does not belong to the message"
    end
  end

  defp transaction!(fun) when is_function(fun, 0) do
    case PersistenceFailure.ash_transaction(@transaction_resources, fun) do
      {:ok, result} -> result
      {:error, error} -> raise PersistenceFailure.new(error, operation: :persistence)
    end
  end

  defp username_snapshot(%User{username: username}, _user_id)
       when is_binary(username) and username != "",
       do: username

  defp username_snapshot(_user, user_id), do: "User ##{user_id}"

  defp configuration_label(model_name, note, id) do
    model_name =
      case model_name do
        value when is_binary(value) and value != "" -> value
        _other -> "Configuration ##{id}"
      end

    note =
      case note do
        value when is_binary(value) -> String.trim(value)
        _other -> ""
      end

    if note == "", do: model_name, else: "#{model_name} (#{note})"
  end
end
