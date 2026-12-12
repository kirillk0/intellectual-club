defmodule IntellectualClub.Chat.Subagent do
  @moduledoc """
  Shared policy and lifecycle helpers for linked subagent chats.

  Fork and spawn use different preparation strategies, but they share nesting,
  context compaction, synchronous waiting, and durable reference callback semantics.
  """

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.ReadCursor
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Chat.QueuedMessage
  alias IntellectualClub.Chat.QueuedMessages
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Generation.Context, as: GenerationContext
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Generation.ToolExecution
  alias IntellectualClub.Generation.QueueCoordinator
  alias IntellectualClub.Generation.Supervisor, as: GenerationSupervisor
  alias IntellectualClub.Repo
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.ToolInstance

  require Ash.Query
  require Logger

  @creation_relation_kinds [:fork, :spawn]
  @creation_functions ["fork", "fork_background", "spawn", "spawn_background"]
  @subchat_management_functions [
    "followup_subchat",
    "followup_subchat_background",
    "steer_subchat"
  ]
  @source_tool_call_unique_constraint "chat_messages_unique_source_tool_call_item_id_index"
  @max_wait_retry_ms 5_000
  @progress_page_max_bytes 48_000

  @doc false
  @spec with_parent_generation_fence(ExecutionContext.t(), (-> result)) ::
          result | {:error, term()}
        when result: term()
  def with_parent_generation_fence(
        %ExecutionContext{generation_fence_token: fence_token} = context,
        fun
      )
      when is_binary(fence_token) and is_function(fun, 0) do
    message_id = context.message_id || context.assistant_message_id

    fence_result =
      if is_integer(context.chat_id) do
        Lease.with_token_chat_fence(message_id, context.chat_id, fence_token, fun,
          allowed_statuses: [:generating],
          required_role: :assistant
        )
      else
        Lease.with_token_fence(message_id, fence_token, fun,
          allowed_statuses: [:generating],
          required_role: :assistant
        )
      end

    case fence_result do
      {:ok, result} ->
        result

      {:error, reason} when reason in [:lease_lost, :invalid_status, :invalid_role, :not_found] ->
        {:error, :parent_generation_stale}

      {:error, _reason} = error ->
        error
    end
  end

  def with_parent_generation_fence(
        %ExecutionContext{generation_fence_token: nil},
        fun
      )
      when is_function(fun, 0),
      do: fun.()

  def with_parent_generation_fence(%ExecutionContext{}, _fun),
    do: {:error, :invalid_parent_generation_fence}

  @doc false
  @spec with_invocation_authority(ExecutionContext.t(), keyword(), (-> result)) ::
          result | {:error, term()}
        when result: term()
  def with_invocation_authority(%ExecutionContext{} = context, opts, fun)
      when is_list(opts) and is_function(fun, 0) do
    case Keyword.fetch(opts, :background_task_authority) do
      {:ok, %BackgroundTask{} = task} ->
        BackgroundTasks.with_active_task_authority(task, context, fun)

      {:ok, _invalid_authority} ->
        {:error, :invalid_background_task_authority}

      :error ->
        with_parent_generation_fence(context, fun)
    end
  end

  def with_invocation_authority(_context, _opts, _fun),
    do: {:error, :invalid_invocation_authority}

  @doc """
  Commits invocation authority and the durable reference before provider work starts.

  Returned reference or provider-start failures cancel the prepared child generation.
  A durable recovery deferral preserves the committed reference and child.
  Process exits and throws are intentionally allowed to escape so durable preparation can
  be recovered after a crash.
  """
  @spec start_invocation(
          ExecutionContext.t(),
          map(),
          keyword(),
          (map() -> any()),
          (-> {:ok, map()} | {:error, term()})
        ) :: {:ok, map()} | {:error, term()}
  def start_invocation(
        %ExecutionContext{} = context,
        reference,
        opts,
        cancel_fun,
        provider_start_fun
      )
      when is_map(reference) and is_list(opts) and is_function(cancel_fun, 1) and
             is_function(provider_start_fun, 0) do
    with :ok <-
           with_invocation_authority(context, opts, fn ->
             commit_reference(reference, opts)
           end),
         {:ok, %{} = started_reference} <-
           accept_deferred_start(provider_start_fun.(), reference) do
      {:ok, started_reference}
    else
      {:error, _reason} = error ->
        cancel_fun.(reference)
        error

      other ->
        cancel_fun.(reference)
        {:error, {:invalid_provider_start_result, other}}
    end
  end

  def start_invocation(_context, _reference, _opts, _cancel_fun, _provider_start_fun),
    do: {:error, :invalid_subagent_invocation}

  defp accept_deferred_start({:error, {:recovery_deferred, _retry_at}}, reference),
    do: {:ok, reference}

  defp accept_deferred_start(result, _reference), do: result

  @spec ensure_creation_allowed(ToolInstance.t(), Chat.t(), map()) ::
          :ok | {:error, String.t()}
  def ensure_creation_allowed(%ToolInstance{} = tool_instance, %Chat{} = chat, actor) do
    limit = nested_subchats_limit(tool_instance)

    case creation_depth_up_to(chat, actor, limit) do
      {:ok, depth} when depth <= limit ->
        :ok

      _exceeded_or_invalid_chain ->
        {:error,
         "Nested subchat creation is unavailable for this subagent. " <>
           "Continue working on the task yourself without creating another subchat."}
    end
  end

  @doc false
  @spec preflight_creation_allowed(ToolInstance.t(), ExecutionContext.t()) ::
          :ok | {:error, String.t()}
  def preflight_creation_allowed(
        %ToolInstance{} = tool_instance,
        %ExecutionContext{} = context
      ) do
    actor = actor_from_context(context)

    case {actor, context.chat_id} do
      {%User{} = actor, chat_id} when is_integer(chat_id) ->
        case fetch_owned_chat(chat_id, actor) do
          {:ok, %Chat{} = chat} -> ensure_creation_allowed(tool_instance, chat, actor)
          _other -> :ok
        end

      _other ->
        :ok
    end
  end

  def preflight_creation_allowed(_tool_instance, _context), do: :ok

  @spec ensure_handoff_allowed(ToolInstance.t(), ExecutionContext.t()) ::
          :ok | {:error, String.t()}
  def ensure_handoff_allowed(%ToolInstance{} = tool_instance, %ExecutionContext{} = context) do
    actor = actor_from_context(context)

    if is_nil(actor) or not is_integer(context.chat_id) do
      :ok
    else
      case fetch_owned_chat(context.chat_id, actor) do
        {:ok, %Chat{subagent: true} = chat} ->
          if handoff_allowed_in_subchat?(tool_instance, chat, actor),
            do: :ok,
            else: {:error, "Handoff is disabled inside subagent chats."}

        _other ->
          :ok
      end
    end
  end

  def ensure_handoff_allowed(_tool_instance, _context), do: :ok

  @doc """
  Whether a subagent chat may compact its current generation context.

  The policy belongs to the tool instance that created the subagent lineage
  (`parent_tool_instance`) while the actor can read it; otherwise the tool
  instance executing the handoff decides.
  """
  @spec handoff_allowed_in_subchat?(ToolInstance.t(), Chat.t(), map()) :: boolean()
  def handoff_allowed_in_subchat?(%ToolInstance{} = tool_instance, %Chat{} = chat, actor) do
    case lineage_tool_instance(chat, tool_instance, actor) do
      %ToolInstance{} = lineage_tool_instance -> allow_handoff_in_subchats?(lineage_tool_instance)
      nil -> allow_handoff_in_subchats?(tool_instance)
    end
  end

  defp lineage_tool_instance(
         %Chat{parent_tool_instance_id: id},
         %ToolInstance{id: id} = tool_instance,
         _actor
       )
       when is_integer(id),
       do: tool_instance

  defp lineage_tool_instance(%Chat{parent_tool_instance_id: id}, _tool_instance, actor)
       when is_integer(id) do
    case Ash.get(ToolInstance, id, actor: actor) do
      {:ok, %ToolInstance{} = lineage_tool_instance} -> lineage_tool_instance
      _other -> nil
    end
  end

  defp lineage_tool_instance(_chat, _tool_instance, _actor), do: nil

  @doc """
  Returns agent management functions that subchat policy rejects in the chat.

  The chat may be a not yet persisted child that already carries its parent link
  and relation kind. Chats outside a subagent lineage are never restricted.
  """
  @spec unavailable_functions(ToolInstance.t(), map(), term()) :: [String.t()]
  def unavailable_functions(
        %ToolInstance{} = tool_instance,
        %Chat{subagent: true} = chat,
        %{id: actor_id} = actor
      )
      when is_integer(actor_id) do
    handoff =
      if handoff_allowed_in_subchat?(tool_instance, chat, actor), do: [], else: ["handoff"]

    creation =
      case ensure_creation_allowed(tool_instance, chat, actor) do
        :ok -> []
        {:error, _reason} -> @creation_functions ++ @subchat_management_functions
      end

    handoff ++ creation
  end

  def unavailable_functions(_tool_instance, _chat, _actor), do: []

  @spec await_snapshot(map(), map(), (map(), map(), nil -> {:ok, map()} | {:error, term()})) ::
          {:ok, map()} | {:error, term()}
  def await_snapshot(reference, actor, snapshot_fun)
      when is_map(reference) and is_function(snapshot_fun, 3) do
    with {:ok, normalized_reference} <- normalize_reference(reference, actor) do
      do_await_snapshot(reference, normalized_reference, actor, snapshot_fun, 0)
    end
  end

  @doc false
  @spec await_snapshot(map(), User.t()) :: {:ok, map()} | {:error, term()}
  def await_snapshot(reference, %User{} = actor) when is_map(reference) do
    await_snapshot(reference, actor, &snapshot/3)
  end

  @doc false
  @spec reconcile_background_wait(map(), User.t(), (map(), User.t(), nil -> term())) ::
          {:waiting, %{generation_message_id: pos_integer(), pid: pid()}}
          | {:retry, term()}
          | {:completed, ExecutionResult.t()}
          | {:failed, term()}
          | :canceled
          | {:error, term()}
  def reconcile_background_wait(reference, actor, snapshot_fun \\ &snapshot/3)

  def reconcile_background_wait(reference, %User{} = actor, snapshot_fun)
      when is_map(reference) and is_function(snapshot_fun, 3) do
    do_reconcile_background_wait(reference, actor, snapshot_fun, resume?: true)
  end

  @doc false
  @spec reconcile_background_wait_read_only(
          map(),
          User.t(),
          (map(), User.t(), nil -> term())
        ) ::
          {:waiting, %{generation_message_id: pos_integer(), pid: pid()}}
          | {:retry, term()}
          | {:completed, ExecutionResult.t()}
          | {:failed, term()}
          | :canceled
          | {:error, term()}
  def reconcile_background_wait_read_only(reference, actor, snapshot_fun \\ &snapshot/3)

  def reconcile_background_wait_read_only(reference, %User{} = actor, snapshot_fun)
      when is_map(reference) and is_function(snapshot_fun, 3) do
    do_reconcile_background_wait(reference, actor, snapshot_fun, resume?: false)
  end

  defp do_reconcile_background_wait(reference, actor, snapshot_fun, opts) do
    with {:ok, normalized_reference} <- normalize_reference(reference, actor),
         {:ok, state} <-
           resolve_wait_state(normalized_reference.generation_message_id, actor, opts) do
      case state do
        %{status: :running, generation_message_id: message_id, pid: pid}
        when is_integer(message_id) and is_pid(pid) ->
          {:waiting, %{generation_message_id: message_id, pid: pid}}

        %{status: :retry, generation_message_id: message_id} ->
          {:retry, {:generation_worker_not_ready, message_id}}

        %{status: status} when status in [:completed, :failed, :canceled] ->
          case snapshot_fun.(reference, actor, nil) do
            {:ok, terminal} -> background_execution_result(terminal)
            {:error, _reason} = error -> error
          end
      end
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc false
  @spec await_background_snapshot(map(), User.t(), (map(), User.t(), nil -> term())) ::
          {:completed, ExecutionResult.t()} | {:failed, term()} | :canceled | {:error, term()}
  def await_background_snapshot(reference, actor, snapshot_fun \\ &snapshot/3)

  def await_background_snapshot(reference, %User{} = actor, snapshot_fun)
      when is_map(reference) and is_function(snapshot_fun, 3) do
    case await_snapshot(reference, actor, snapshot_fun) do
      {:ok, terminal} ->
        background_execution_result(terminal)

      {:error, _reason} = error ->
        cancel_reference_generation(reference, actor)
        error
    end
  rescue
    exception ->
      cancel_reference_generation(reference, actor)
      {:error, Exception.message(exception)}
  catch
    kind, reason ->
      cancel_reference_generation(reference, actor)
      {:error, {kind, reason}}
  end

  @doc """
  Returns answer progress and completed attachments for a subagent reference.

  The cursor is opaque and falls back to a full replacement when the observed
  answer changes. Progress belongs to the referenced generation message only.
  """
  @spec snapshot(map(), User.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def snapshot(reference, actor, cursor \\ nil)

  def snapshot(reference, %User{} = actor, cursor) when is_map(reference) do
    with {:ok, reference} <- normalize_reference(reference, actor),
         {:ok, state} <- resolve_snapshot_state(reference.generation_message_id, actor) do
      {progress, next_cursor} = answer_progress(state.answer, cursor, reference)

      {:ok,
       %{
         status: state.status,
         progress: progress,
         next_cursor: next_cursor,
         result: snapshot_result(reference, state),
         error: Map.get(state, :error),
         url: reference.url
       }}
    end
  end

  def snapshot(_reference, _actor, _cursor), do: {:error, :invalid_subagent_reference}

  @doc """
  Returns each fork or spawn chat's current generation lifecycle without loading
  traces or resuming orphaned workers. The result is keyed by subchat id.
  """
  @spec lifecycle_states([Chat.t()], User.t()) :: %{optional(pos_integer()) => map()}
  def lifecycle_states(chats, %User{}) when is_list(chats) do
    Enum.reduce(chats, %{}, fn
      %Chat{
        id: chat_id,
        subagent: true,
        parent_relation_kind: kind,
        last_message: %ChatMessage{} = message
      },
      states
      when kind in [:fork, :spawn] ->
        Map.put(states, chat_id, lifecycle_state(message))

      _chat, states ->
        states
    end)
  end

  def lifecycle_states(_chats, _actor), do: %{}

  @doc false
  @spec resume_generation_if_needed(pos_integer(), User.t()) :: :ok | {:error, term()}
  def resume_generation_if_needed(message_id, %User{} = actor) when is_integer(message_id) do
    message = Ash.get!(ChatMessage, message_id, actor: actor)

    resume_loaded_generation_if_needed(message, actor)
  end

  defp resume_loaded_generation_if_needed(%ChatMessage{} = message, actor) do
    if message.status == :generating and
         is_nil(GenerationSupervisor.generation_worker_pid(message.id)) do
      case GenerationSupervisor.resume_orphaned_message(message.id, actor: actor) do
        {:ok, _context} ->
          :ok

        {:error, reason} when reason in [:already_running, :invalid_status] ->
          :ok

        {:error, {:recovery_deferred, _retry_at}} ->
          :ok

        {:error, :no_steps_to_retry} ->
          case QueueCoordinator.fail_generation(message.id,
                 error_detail: "Orphaned generation (worker not found)"
               ) do
            result when result in [:failed, :not_generating, :not_found] -> :ok
            {:error, reason} -> {:error, reason}
          end

        {:error, reason} ->
          {:error, "Failed to resume subagent: #{inspect(reason)}"}
      end
    else
      :ok
    end
  end

  @doc false
  @spec cancel_reference_generation(map(), User.t()) :: :ok
  def cancel_reference_generation(reference, %User{} = actor) when is_map(reference) do
    message_id = Map.get(reference, :generation_message_id)

    case GenerationSupervisor.cancel_generation(message_id,
           include_background_tasks?: true,
           cancel_orphaned?: true
         ) do
      :not_found ->
        case Ash.get(ChatMessage, message_id, actor: actor) do
          {:ok, %ChatMessage{status: :generating}} ->
            _ =
              QueueCoordinator.cancel_generation(message_id,
                error_detail: "Orphaned generation (worker not found)"
              )

          _other ->
            :ok
        end

      _other ->
        :ok
    end

    :ok
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end

  @doc false
  @spec execution_result_from_snapshot(map()) :: ExecutionResult.t()
  def execution_result_from_snapshot(%{status: :completed, result: result})
      when is_map(result) do
    %ExecutionResult{
      text: to_string(Map.get(result, :text, "")),
      raw: Map.get(result, :raw, %{}),
      media: [],
      file_references: Map.get(result, :file_references, [])
    }
  end

  def execution_result_from_snapshot(%{status: status, error: error})
      when status in [:failed, :canceled] do
    error_result(error)
  end

  @doc false
  @spec sync_execution_result_from_snapshot(map(), User.t(), keyword()) :: ExecutionResult.t()
  def sync_execution_result_from_snapshot(snapshot, actor, opts \\ [])

  def sync_execution_result_from_snapshot(%{status: :completed} = snapshot, actor, opts) do
    result = execution_result_from_snapshot(snapshot)

    {final_chat_id, final_message_id} =
      result.raw
      |> Map.values()
      |> Enum.find_value({nil, nil}, fn
        %{"final_message_id" => message_id} = payload when is_integer(message_id) ->
          {Map.get(payload, "chat_id") || Map.get(payload, "final_chat_id"), message_id}

        _other ->
          nil
      end)

    case final_message_id do
      message_id when is_integer(message_id) and message_id > 0 ->
        message = load_final_message!(message_id, actor)
        chat_id = final_chat_id || message.chat_id
        full_answer = message_answer_text(message)

        if is_integer(Keyword.get(opts, :parent_chat_id)) do
          ReadCursor.mark_subchat_read(
            Keyword.get(opts, :parent_chat_id),
            message.id,
            full_answer
          )
        end

        body =
          full_answer
          |> case do
            value when is_binary(value) and value != "" ->
              value
              |> then(&final_text(%{text: &1}))
              |> with_attachment_manifest(result.file_references)

            _other ->
              result.text
          end

        header = completed_header(chat_id, message, nil)

        raw =
          if chat_id > 0 do
            Map.put(result.raw, "subchat_id", TaskRef.format_subchat(chat_id))
          else
            result.raw
          end

        %{result | text: header <> "\n" <> body, raw: raw}

      _other ->
        result
    end
  end

  def sync_execution_result_from_snapshot(snapshot, _actor, _opts) do
    execution_result_from_snapshot(snapshot)
  end

  @doc """
  Sends a synchronous follow-up prompt to an existing child subchat owned by the
  calling chat and tool instance, and waits for the new turn to finish.
  """
  @spec followup(ToolInstance.t(), term(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def followup(
        %ToolInstance{} = tool_instance,
        subchat_id,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(prompt) do
    with {:ok, reference} <-
           start_followup(tool_instance, subchat_id, prompt, context, actor, background?: false),
         {:ok, snapshot} <- await_snapshot(reference, actor) do
      {:ok, sync_execution_result_from_snapshot(snapshot, actor, parent_chat_id: context.chat_id)}
    end
  end

  @doc """
  Starts a background follow-up turn in an existing child subchat and returns
  immediately with its `"chat:<id>"` handle.
  """
  @spec followup_background(ToolInstance.t(), term(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def followup_background(
        %ToolInstance{} = tool_instance,
        subchat_id,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(prompt) do
    with {:ok, reference} <-
           start_followup(tool_instance, subchat_id, prompt, context, actor, background?: true) do
      ref_id = TaskRef.format_subchat(reference.chat_id)

      {:ok,
       %ExecutionResult{
         text: "Started follow-up in #{ref_id}.",
         raw: %{
           "subchat_id" => ref_id,
           "chat_id" => reference.chat_id,
           "generation_message_id" => reference.generation_message_id,
           "prompt_message_id" => reference.prompt_message_id,
           "status" => "running",
           "url" => reference.url
         },
         media: [],
         artifacts: []
       }}
    end
  end

  @doc """
  Queues steering for an active child subchat generation.

  If the subchat has already finished before steering can be delivered, no new
  turn is started; instead, any unread result (or final answer) is returned
  immediately so the parent can decide whether to send a follow-up.
  """
  @spec steer(ToolInstance.t(), term(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def steer(
        %ToolInstance{} = tool_instance,
        subchat_id,
        message_text,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(message_text) do
    message_text = String.trim(message_text)

    with :ok <- validate_non_empty(message_text, "message"),
         :ok <- preflight_creation_allowed(tool_instance, context),
         {:ok, chat_id} <- parse_subchat_arg(subchat_id),
         {:ok, %Chat{} = child} <- fetch_scoped_subchat(chat_id, tool_instance, context, actor),
         {:ok, %ChatMessage{} = latest} <- latest_assistant_message(child.id, actor) do
      case QueuedMessages.get_by_source_tool_call_item(context.tool_call_item_id, actor) do
        %QueuedMessage{} = existing ->
          finalize_steer_queue_result(child, existing, context, actor)

        nil ->
          cond do
            is_integer(context.tool_call_item_id) ->
              case QueuedMessages.enqueue_steer(latest.id, message_text, actor,
                     fallback_to_follow_up?: false,
                     source_tool_call_item_id: context.tool_call_item_id,
                     record_canceled_on_terminal?: true
                   ) do
                {:ok, %QueuedMessage{} = queued} ->
                  finalize_steer_queue_result(child, queued, context, actor)

                {:error, :generation_not_active} ->
                  steer_already_finished_result(child, context, actor, latest.id)

                {:error, reason} ->
                  {:error, reason}
              end

            latest.status == :generating ->
              case QueuedMessages.enqueue_steer(latest.id, message_text, actor,
                     fallback_to_follow_up?: false
                   ) do
                {:ok, %QueuedMessage{} = queued} ->
                  finalize_steer_queue_result(child, queued, context, actor)

                {:error, :generation_not_active} ->
                  steer_already_finished_result(child, context, actor, latest.id)

                {:error, reason} ->
                  {:error, reason}
              end

            true ->
              steer_already_finished_result(child, context, actor, latest.id)
          end
      end
    end
  end

  defp finalize_steer_queue_result(%Chat{} = child, %QueuedMessage{} = queued, context, actor) do
    if queued.status == :pending and is_integer(queued.target_generation_message_id) do
      GenerationSupervisor.queue_changed(queued.target_generation_message_id)
    end

    current =
      case QueuedMessages.get(queued.id, actor) do
        {:ok, %QueuedMessage{} = refreshed} -> refreshed
        _other -> queued
      end

    if current.status == :canceled do
      steer_already_finished_result(child, context, actor, current.target_generation_message_id)
    else
      ref_id = TaskRef.format_subchat(child.id)

      {:ok,
       %ExecutionResult{
         text: "Steering queued for #{ref_id}.",
         raw: %{
           "subchat_id" => ref_id,
           "chat_id" => child.id,
           "generation_message_id" => current.target_generation_message_id,
           "queued_message_id" => current.id,
           "status" => "running",
           "steered" => true
         },
         media: [],
         artifacts: []
       }}
    end
  end

  @doc """
  Fetches a child subchat belonging to `parent_chat_id` and `actor`.
  """
  @spec fetch_parent_subchat(pos_integer(), pos_integer(), User.t()) ::
          {:ok, Chat.t()} | {:error, :not_found}
  def fetch_parent_subchat(chat_id, parent_chat_id, %User{id: actor_id} = actor)
      when is_integer(chat_id) and chat_id > 0 and is_integer(parent_chat_id) and
             parent_chat_id > 0 and is_integer(actor_id) do
    Chat
    |> Ash.Query.filter(
      id == ^chat_id and owner_id == ^actor_id and subagent == true and
        parent_chat_id == ^parent_chat_id and parent_relation_kind in ^@creation_relation_kinds
    )
    |> Ash.Query.limit(1)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, [%Chat{} = chat]} -> {:ok, chat}
      _other -> {:error, :not_found}
    end
  end

  def fetch_parent_subchat(_chat_id, _parent_chat_id, _actor), do: {:error, :not_found}

  @doc """
  Checks current execution status of a child subchat for wait loops, resuming
  orphaned generations if needed.
  """
  @spec wait_status(pos_integer(), pos_integer(), User.t()) ::
          {:ok, %{chat: Chat.t(), message: ChatMessage.t(), status: atom(), terminal?: boolean()}}
          | {:error, term()}
  def wait_status(chat_id, parent_chat_id, %User{} = actor)
      when is_integer(chat_id) and is_integer(parent_chat_id) do
    with {:ok, %Chat{} = child} <- fetch_parent_subchat(chat_id, parent_chat_id, actor),
         {:ok, %ChatMessage{} = latest} <- latest_assistant_message(child.id, actor),
         :ok <- resume_loaded_generation_if_needed(latest, actor),
         {:ok, %ChatMessage{} = refreshed} <- Ash.get(ChatMessage, latest.id, actor: actor) do
      status = message_status_to_subagent_status(refreshed.status)

      {:ok,
       %{
         chat: child,
         message: refreshed,
         status: status,
         terminal?: status in [:completed, :failed, :canceled]
       }}
    end
  end

  @doc """
  Loads subchat state and computes exact formatting overhead without advancing
  the in-memory virtual `ReadCursor`.
  """
  @spec prepare_unread_snapshot(pos_integer(), pos_integer(), User.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def prepare_unread_snapshot(chat_id, parent_chat_id, %User{} = actor, opts \\ [])
      when is_integer(chat_id) and is_integer(parent_chat_id) and is_list(opts) do
    header_note = Keyword.get(opts, :header_note)
    requested_message_id = Keyword.get(opts, :message_id)
    reread_final? = Keyword.get(opts, :reread_final?, true)

    with {:ok, %Chat{} = child} <- fetch_parent_subchat(chat_id, parent_chat_id, actor),
         {:ok, %ChatMessage{} = target} <-
           resolve_target_assistant_message(child.id, requested_message_id, actor),
         :ok <- resume_loaded_generation_if_needed(target, actor) do
      message = load_final_message!(target.id, actor)
      {:ok, prepare_snapshot_data(child, message, parent_chat_id, header_note, reread_final?)}
    end
  end

  @doc """
  Renders a previously prepared subchat snapshot, advancing the virtual
  `ReadCursor` by at most `max_bytes`.
  """
  @spec render_prepared_snapshot(map(), pos_integer(), non_neg_integer() | :infinity, keyword()) ::
          {:ok, map()}
  def render_prepared_snapshot(%{} = prepared, parent_chat_id, max_bytes, opts \\ [])
      when is_integer(parent_chat_id) and is_list(opts) do
    build_unread_snapshot(prepared, parent_chat_id, max_bytes, opts)
  end

  @doc """
  Returns a compact, cursorless snapshot of a child subchat using the in-memory
  virtual `ReadCursor` so only unread assistant messages are emitted.
  """
  @spec read_unread_snapshot(pos_integer(), pos_integer(), User.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def read_unread_snapshot(chat_id, parent_chat_id, %User{} = actor, opts \\ [])
      when is_integer(chat_id) and is_integer(parent_chat_id) and is_list(opts) do
    max_bytes = Keyword.get(opts, :max_bytes, :infinity)

    with {:ok, prepared} <- prepare_unread_snapshot(chat_id, parent_chat_id, actor, opts) do
      render_prepared_snapshot(prepared, parent_chat_id, max_bytes)
    end
  end

  @doc """
  Cancels the active generation of a child subchat and prepares its snapshot
  without advancing the virtual `ReadCursor`.
  """
  @spec cancel_subchat_and_prepare(pos_integer(), pos_integer(), User.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def cancel_subchat_and_prepare(chat_id, parent_chat_id, %User{} = actor, opts \\ [])
      when is_integer(chat_id) and is_integer(parent_chat_id) and is_list(opts) do
    with {:ok, %Chat{} = child} <- fetch_parent_subchat(chat_id, parent_chat_id, actor),
         {:ok, %ChatMessage{} = latest} <- latest_assistant_message(child.id, actor) do
      if latest.status == :generating do
        cancel_reference_generation(%{generation_message_id: latest.id}, actor)
      end

      prepare_opts = Keyword.put_new(opts, :reread_final?, false)
      prepare_unread_snapshot(child.id, parent_chat_id, actor, prepare_opts)
    end
  end

  @doc """
  Cancels the active generation of a child subchat and returns its unread snapshot.
  """
  @spec cancel_subchat(pos_integer(), pos_integer(), User.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def cancel_subchat(chat_id, parent_chat_id, %User{} = actor, opts \\ [])
      when is_integer(chat_id) and is_integer(parent_chat_id) and is_list(opts) do
    max_bytes = Keyword.get(opts, :max_bytes, :infinity)

    with {:ok, prepared} <- cancel_subchat_and_prepare(chat_id, parent_chat_id, actor, opts) do
      render_prepared_snapshot(prepared, parent_chat_id, max_bytes)
    end
  end

  @doc """
  Cancels all active subchat generations (both background and synchronous
  follow-ups) tied to `parent_message_id`.
  """
  @spec cancel_for_lifecycle_message(pos_integer()) :: :ok
  def cancel_for_lifecycle_message(parent_message_id)
      when is_integer(parent_message_id) and parent_message_id > 0 do
    tool_call_item_ids = tool_call_item_ids_for_message(parent_message_id)

    messages =
      ChatMessage
      |> Ash.Query.filter(
        status == :generating and
          ((lifecycle_parent_message_id == ^parent_message_id and
              owner_id == lifecycle_parent_message.owner_id) or
             (source_tool_call_item_id in ^tool_call_item_ids and
                owner_id == source_tool_call_item.owner_id))
      )
      |> Ash.Query.select([:id, :owner_id])
      |> Ash.read!(authorize?: false)

    Enum.each(messages, fn msg ->
      cancel_reference_generation(%{generation_message_id: msg.id}, %User{id: msg.owner_id})
    end)

    :ok
  rescue
    exception ->
      Logger.warning(
        "cancel_for_lifecycle_message failed parent_message_id=#{parent_message_id}: #{Exception.message(exception)}"
      )

      :ok
  end

  def cancel_for_lifecycle_message(_parent_message_id), do: :ok

  @doc """
  Cancels active subchat generations whose parent message (via
  `lifecycle_parent_message_id` or `source_tool_call_item_id`) is no longer
  generating (for example after a crash between parent completion and async
  child cancellation).
  """
  @spec reconcile_inactive_lifecycle_subchats() :: :ok
  def reconcile_inactive_lifecycle_subchats do
    active =
      ChatMessage
      |> Ash.Query.filter(
        status == :generating and
          (lifecycle_cancel_requested == true or not is_nil(lifecycle_parent_message_id) or
             not is_nil(source_tool_call_item_id))
      )
      |> Ash.Query.select([
        :id,
        :owner_id,
        :lifecycle_cancel_requested,
        :lifecycle_parent_message_id,
        :source_tool_call_item_id
      ])
      |> Ash.read!(authorize?: false)

    case active do
      [] ->
        :ok

      messages ->
        source_item_parent_map =
          messages
          |> Enum.map(& &1.source_tool_call_item_id)
          |> Enum.filter(&is_integer/1)
          |> Enum.uniq()
          |> tool_call_item_parent_message_ids()

        resolved =
          Enum.map(messages, fn msg ->
            parent_id =
              msg.lifecycle_parent_message_id ||
                Map.get(source_item_parent_map, msg.source_tool_call_item_id)

            {msg, parent_id}
          end)

        parent_ids =
          resolved
          |> Enum.map(&elem(&1, 1))
          |> Enum.filter(&is_integer/1)
          |> Enum.uniq()

        parents =
          if parent_ids == [] do
            %{}
          else
            ChatMessage
            |> Ash.Query.filter(id in ^parent_ids)
            |> Ash.Query.select([:id, :owner_id, :status])
            |> Ash.read!(authorize?: false)
            |> Map.new(&{&1.id, &1})
          end

        Enum.each(resolved, fn {msg, parent_id} ->
          # A missing parent leaves an orphan; a foreign legacy parent has no
          # authority to stop this owner's generation.
          inactive_parent? =
            case Map.get(parents, parent_id) do
              nil -> true
              parent -> parent.owner_id == msg.owner_id and parent.status != :generating
            end

          if msg.lifecycle_cancel_requested == true or inactive_parent? do
            cancel_reference_generation(%{generation_message_id: msg.id}, %User{id: msg.owner_id})
          end
        end)

        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "reconcile_inactive_lifecycle_subchats failed: #{Exception.message(exception)}"
      )

      :ok
  end

  defp tool_call_item_ids_for_message(message_id) when is_integer(message_id) do
    step_ids =
      ChatMessageStep
      |> Ash.Query.filter(chat_message_id == ^message_id)
      |> Ash.Query.select([:id])
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.id)

    if step_ids == [] do
      []
    else
      ChatMessageItem
      |> Ash.Query.filter(type == :tool_call and chat_message_step_id in ^step_ids)
      |> Ash.Query.select([:id])
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.id)
    end
  end

  defp tool_call_item_parent_message_ids([]), do: %{}

  defp tool_call_item_parent_message_ids(item_ids) when is_list(item_ids) do
    items =
      ChatMessageItem
      |> Ash.Query.filter(id in ^item_ids)
      |> Ash.Query.select([:id, :chat_message_step_id])
      |> Ash.read!(authorize?: false)

    step_ids =
      items
      |> Enum.map(& &1.chat_message_step_id)
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()

    step_to_message =
      if step_ids == [] do
        %{}
      else
        ChatMessageStep
        |> Ash.Query.filter(id in ^step_ids)
        |> Ash.Query.select([:id, :chat_message_id])
        |> Ash.read!(authorize?: false)
        |> Map.new(&{&1.id, &1.chat_message_id})
      end

    Map.new(items, fn item ->
      {item.id, Map.get(step_to_message, item.chat_message_step_id)}
    end)
  end

  @doc """
  Returns chat IDs of active background subchats directly parented under `parent_chat_ids`.
  """
  @spec active_background_root_chat_ids([pos_integer()]) :: MapSet.t(pos_integer())
  def active_background_root_chat_ids(parent_chat_ids) when is_list(parent_chat_ids) do
    parent_chat_ids = parent_chat_ids |> Enum.filter(&is_integer/1) |> Enum.uniq()

    if parent_chat_ids == [] do
      MapSet.new()
    else
      ChatMessage
      |> Ash.Query.filter(
        status == :generating and not is_nil(lifecycle_parent_message_id) and
          chat.parent_chat_id in ^parent_chat_ids and chat.subagent == true
      )
      |> Ash.Query.select([:chat_id])
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.chat_id)
      |> Enum.filter(&is_integer/1)
      |> MapSet.new()
    end
  rescue
    _exception -> MapSet.new()
  end

  def active_background_root_chat_ids(_other), do: MapSet.new()

  @doc false
  @spec error_result(term()) :: ExecutionResult.t()
  def error_result(reason) do
    text = to_string(reason || "Subagent generation failed.")

    %ExecutionResult{
      text: text,
      raw: %{"isError" => true, "error" => text},
      media: [],
      artifacts: []
    }
  end

  defp normalize_reference(reference, actor) when is_map(reference) do
    generation_message_id = Map.get(reference, :generation_message_id)
    message_id = Map.get(reference, :message_id) || generation_message_id
    requested_chat_id = Map.get(reference, :chat_id)

    with true <- is_integer(generation_message_id) and generation_message_id > 0,
         {:ok, %ChatMessage{} = message} <-
           Ash.get(ChatMessage, generation_message_id, actor: actor),
         chat_id = requested_chat_id || message.chat_id,
         true <- is_integer(chat_id) and chat_id > 0,
         {:ok, %Chat{} = chat} <- fetch_owned_chat(chat_id, actor),
         true <- message.chat_id == chat.id do
      {:ok,
       %{
         primitive: normalize_primitive(Map.get(reference, :primitive)),
         chat_id: chat.id,
         message_id: if(is_integer(message_id), do: message_id, else: generation_message_id),
         generation_message_id: generation_message_id,
         prompt_message_id: normalize_optional_id(Map.get(reference, :prompt_message_id)),
         url: Map.get(reference, :url) || "/chats/#{chat.id}"
       }}
    else
      false -> {:error, :invalid_subagent_reference}
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_subagent_reference}
    end
  end

  defp do_await_snapshot(reference, normalized_reference, actor, snapshot_fun, retry_attempt) do
    case resolve_wait_state(normalized_reference.generation_message_id, actor) do
      {:ok, %{status: :running, pid: pid} = state} when is_pid(pid) ->
        await_generation_process(
          reference,
          normalized_reference,
          actor,
          snapshot_fun,
          state,
          retry_attempt
        )

      {:ok, %{status: :retry}} ->
        ToolExecution.interruptible(fn ->
          receive do
          after
            wait_retry_delay(retry_attempt) -> :ok
          end
        end)

        do_await_snapshot(
          reference,
          normalized_reference,
          actor,
          snapshot_fun,
          retry_attempt + 1
        )

      {:ok, %{status: status}} when status in [:completed, :failed, :canceled] ->
        case snapshot_fun.(reference, actor, nil) do
          {:ok, %{status: :running}} ->
            do_await_snapshot(reference, normalized_reference, actor, snapshot_fun, 0)

          {:ok, %{status: terminal_status} = snapshot}
          when terminal_status in [:completed, :failed, :canceled] ->
            {:ok, snapshot}

          {:error, _reason} = error ->
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp await_generation_process(
         reference,
         normalized_reference,
         actor,
         snapshot_fun,
         %{generation_message_id: message_id, pid: pid},
         retry_attempt
       ) do
    monitor_ref = Process.monitor(pid)

    case resolve_wait_state(normalized_reference.generation_message_id, actor) do
      {:ok, %{status: :running, generation_message_id: ^message_id, pid: ^pid}} ->
        ToolExecution.interruptible(fn ->
          receive do
            {:DOWN, ^monitor_ref, :process, ^pid, _reason} -> :ok
          end
        end)

        do_await_snapshot(reference, normalized_reference, actor, snapshot_fun, 0)

      other ->
        Process.demonitor(monitor_ref, [:flush])

        continue_await_after_observation(
          other,
          reference,
          normalized_reference,
          actor,
          snapshot_fun,
          retry_attempt
        )
    end
  end

  defp continue_await_after_observation(
         {:ok, %{status: status}},
         reference,
         normalized_reference,
         actor,
         snapshot_fun,
         retry_attempt
       )
       when status in [:running, :retry, :completed, :failed, :canceled] do
    do_await_snapshot(
      reference,
      normalized_reference,
      actor,
      snapshot_fun,
      retry_attempt
    )
  end

  defp continue_await_after_observation(
         {:error, _reason} = error,
         _reference,
         _normalized_reference,
         _actor,
         _snapshot_fun,
         _retry_attempt
       ),
       do: error

  defp wait_retry_delay(attempt) when is_integer(attempt) and attempt >= 0 do
    min(@max_wait_retry_ms, trunc(:math.pow(2, min(attempt, 8))) * 25)
  end

  defp resolve_wait_state(message_id, actor, opts \\ []) when is_integer(message_id) do
    with {:ok, %ChatMessage{} = message} <- load_wait_message(message_id, actor) do
      resolve_wait_message(message, actor, opts)
    end
  end

  defp resolve_wait_message(
         %ChatMessage{status: :generating} = message,
         actor,
         opts
       ) do
    case GenerationSupervisor.generation_worker_pid(message.id) do
      pid when is_pid(pid) ->
        {:ok, %{status: :running, generation_message_id: message.id, pid: pid}}

      nil ->
        if Keyword.get(opts, :resume?, true) do
          with :ok <- resume_loaded_generation_if_needed(message, actor) do
            case GenerationSupervisor.generation_worker_pid(message.id) do
              pid when is_pid(pid) ->
                {:ok, %{status: :running, generation_message_id: message.id, pid: pid}}

              nil ->
                case load_wait_message(message.id, actor) do
                  {:ok, %ChatMessage{status: :generating}} ->
                    {:ok, %{status: :retry, generation_message_id: message.id}}

                  {:ok, %ChatMessage{} = refreshed} ->
                    resolve_wait_message(refreshed, actor, opts)

                  {:error, _reason} = error ->
                    error
                end
            end
          end
        else
          {:ok, %{status: :retry, generation_message_id: message.id}}
        end
    end
  end

  defp resolve_wait_message(%ChatMessage{status: :done} = message, _actor, _opts) do
    {:ok, %{status: :completed, generation_message_id: message.id}}
  end

  defp resolve_wait_message(
         %ChatMessage{status: :error} = message,
         _actor,
         _opts
       ) do
    {:ok,
     %{
       status: :failed,
       generation_message_id: message.id,
       error: message.error_detail || "Subagent generation failed."
     }}
  end

  defp resolve_wait_message(
         %ChatMessage{status: :canceled} = message,
         _actor,
         _opts
       ) do
    {:ok, %{status: :canceled, generation_message_id: message.id}}
  end

  defp resolve_wait_message(%ChatMessage{} = message, _actor, _opts) do
    {:ok,
     %{
       status: :failed,
       generation_message_id: message.id,
       error: "Subagent generation has an invalid status."
     }}
  end

  defp load_wait_message(message_id, actor) when is_integer(message_id) do
    Ash.get(ChatMessage, message_id, actor: actor)
  end

  defp resolve_snapshot_state(message_id, actor) when is_integer(message_id) do
    with :ok <- resume_generation_if_needed(message_id, actor) do
      message = load_final_message!(message_id, actor)
      answer = message_answer_text(message)

      {status, error} =
        case message.status do
          :generating -> {:running, nil}
          :done -> {:completed, nil}
          :error -> {:failed, message.error_detail || "Subagent generation failed."}
          :canceled -> {:canceled, "Subagent generation was canceled."}
          _other -> {:failed, "Subagent generation has an invalid status."}
        end

      final =
        if status == :completed do
          %{
            chat_id: message.chat_id,
            message_id: message.id,
            text: answer,
            artifacts: Enum.uniq_by(message_artifacts(message), & &1.file_external_id)
          }
        end

      {:ok, %{status: status, answer: answer, final: final, error: error}}
    end
  end

  defp lifecycle_state(%ChatMessage{} = message) do
    %{
      message_id: message.id,
      chat_id: message.chat_id,
      active_generation_message_id: if(message.status == :generating, do: message.id, else: nil),
      last_message_status: message.status,
      updated_at: message.updated_at
    }
  end

  defp message_answer_text(%ChatMessage{} = message) do
    runtime_step =
      case GenerationSupervisor.get_generation_state(message.id) do
        {:ok, %{step: %{} = step}} -> step
        _other -> nil
      end

    runtime_step_id = trace_value(runtime_step, :id)
    fork_step_sequence = fork_instruction_step_sequence(message)

    persisted_steps =
      message.steps
      |> List.wrap()
      |> Enum.reject(&(is_integer(runtime_step_id) and &1.id == runtime_step_id))

    (persisted_steps ++ List.wrap(runtime_step))
    |> subagent_steps(fork_step_sequence)
    |> Enum.sort_by(&(trace_value(&1, :sequence) || 0))
    |> Enum.map(&answer_text_from_trace/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp message_artifacts(%ChatMessage{} = message) do
    message.steps
    |> List.wrap()
    |> subagent_steps(fork_instruction_step_sequence(message))
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(&ordered_items/1)
    |> Enum.filter(&(History.item_type(&1) == :artifact))
    |> Enum.flat_map(&History.media_contents_for_item/1)
    |> Enum.map(&Media.media_descriptor/1)
    |> Enum.reject(&is_nil/1)
  end

  defp subagent_steps(steps, fork_step_sequence) do
    Enum.filter(steps, fn step ->
      sequence = trace_value(step, :sequence)

      not is_integer(fork_step_sequence) or
        (is_integer(sequence) and sequence > fork_step_sequence)
    end)
  end

  defp fork_instruction_step_sequence(%ChatMessage{} = message) do
    message.steps
    |> List.wrap()
    |> Enum.find_value(fn step ->
      if Enum.any?(List.wrap(Map.get(step, :items)), &fork_instruction_result?/1) do
        step.sequence
      end
    end)
  end

  defp fork_instruction_result?(item) do
    History.item_type(item) == :tool_result and
      Enum.any?(History.opaque_payloads(item), fn opaque ->
        case Map.get(opaque, "raw") do
          %{"fork_instruction" => %{"subagent" => true}} -> true
          _other -> match?(%{"subagent" => true}, Map.get(opaque, "fork_instruction"))
        end
      end)
  end

  defp answer_text_from_trace(step) when is_map(step) do
    step
    |> trace_value(:items, [])
    |> List.wrap()
    |> Enum.sort_by(&(trace_value(&1, :sequence) || 0))
    |> Enum.filter(fn item ->
      History.assistant_answer_item?(item) or
        trace_value(item, :type) in ["answer", "handoff_summary"]
    end)
    |> Enum.map(&answer_item_text/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp answer_text_from_trace(_step), do: ""

  defp answer_item_text(item) do
    item
    |> trace_value(:contents, [])
    |> List.wrap()
    |> Enum.sort_by(&(trace_value(&1, :sequence) || 0))
    |> Enum.flat_map(fn content ->
      text = trace_value(content, :content_text)

      if trace_value(content, :kind) in [:text, "text"] and is_binary(text),
        do: [text],
        else: []
    end)
    |> Enum.join("")
  end

  defp answer_progress(answer, cursor, reference) when is_binary(answer) do
    {offset, mode} = cursor_offset(cursor, answer, reference)
    remaining = binary_part(answer, offset, byte_size(answer) - offset)
    delta = valid_answer_prefix(remaining, @progress_page_max_bytes)
    next_offset = offset + byte_size(delta)
    next_cursor = encode_cursor(answer, next_offset, reference)

    progress =
      if delta == "" do
        []
      else
        [%{type: "answer", text: delta, mode: mode, cursor: next_cursor}]
      end

    {progress, next_cursor}
  end

  defp cursor_offset(nil, _answer, _reference), do: {0, "replace"}
  defp cursor_offset("", _answer, _reference), do: {0, "replace"}

  defp cursor_offset(cursor, answer, reference) when is_binary(cursor) do
    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         {:ok, %{} = payload} <- Jason.decode(decoded),
         true <- payload["message_id"] == reference.generation_message_id,
         offset when is_integer(offset) and offset >= 0 <- payload["offset"],
         true <- offset <= byte_size(answer),
         prefix = binary_part(answer, 0, offset),
         true <- payload["digest"] == answer_digest(prefix) do
      {offset, "append"}
    else
      _other -> {0, "replace"}
    end
  end

  defp cursor_offset(_cursor, _answer, _reference), do: {0, "replace"}

  defp encode_cursor(answer, offset, reference)
       when is_binary(answer) and is_integer(offset) and offset >= 0 do
    offset = min(offset, byte_size(answer))
    prefix = binary_part(answer, 0, offset)

    %{
      "message_id" => reference.generation_message_id,
      "offset" => offset,
      "digest" => answer_digest(prefix)
    }
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp answer_digest(text) when is_binary(text) do
    :crypto.hash(:sha256, text)
    |> Base.encode16(case: :lower)
  end

  defp valid_answer_prefix(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp valid_answer_prefix(text, max_bytes) when is_binary(text) and is_integer(max_bytes) do
    prefix = binary_part(text, 0, max(max_bytes, 0))

    if String.valid?(prefix) do
      prefix
    else
      1..4
      |> Enum.reduce_while("", fn trim, _fallback ->
        size = max(max_bytes - trim, 0)
        candidate = binary_part(text, 0, size)

        if String.valid?(candidate), do: {:halt, candidate}, else: {:cont, ""}
      end)
    end
  end

  defp snapshot_result(reference, %{status: :completed, final: final}) when is_map(final) do
    text = final |> final_text() |> with_attachment_manifest(final.artifacts)
    primitive = normalize_primitive(Map.get(reference, :primitive))
    primitive_key = Atom.to_string(primitive)

    payload = %{
      "chat_id" => reference.chat_id,
      "message_id" => reference.message_id,
      "generation_message_id" => reference.generation_message_id,
      "final_chat_id" => final.chat_id,
      "final_message_id" => final.message_id,
      "url" => reference.url
    }

    payload =
      if primitive == :spawn do
        Map.put(payload, "prompt_message_id", Map.get(reference, :prompt_message_id))
      else
        payload
      end

    %{
      text: text,
      file_references: final.artifacts,
      raw: %{
        primitive_key => payload
      }
    }
  end

  defp snapshot_result(_reference, _state), do: nil

  defp with_attachment_manifest(text, []), do: text

  defp with_attachment_manifest(text, artifacts) do
    manifest =
      Enum.map_join(artifacts, "\n", fn artifact ->
        "[Subagent file file_id=#{artifact.file_external_id} " <>
          "filename=#{inspect(artifact.filename)} mime_type=#{inspect(artifact.mime_type)} " <>
          "size_bytes=#{artifact.size_bytes}]"
      end)

    manifest <> "\n\n" <> text
  end

  defp background_execution_result(%{status: :completed} = snapshot) do
    {:completed, execution_result_from_snapshot(snapshot)}
  end

  defp background_execution_result(%{status: :failed, error: error}), do: {:failed, error}
  defp background_execution_result(%{status: :canceled}), do: :canceled

  defp final_text(%{text: text} = final) when is_binary(text) do
    case String.trim(text) do
      "" ->
        if Map.get(final, :artifacts, []) == [],
          do: "Subagent completed without a final answer.",
          else: "Subagent completed with attachments."

      value ->
        value
    end
  end

  defp final_text(_final), do: "Subagent completed without a final answer."

  defp load_final_message!(message_id, actor) do
    Ash.get!(ChatMessage, message_id,
      actor: actor,
      load: [
        :chat,
        steps: [
          :sequence,
          :status,
          :created_at,
          :updated_at,
          :first_token_at,
          :last_token_at,
          :finished_at,
          items: [
            :sequence,
            :type,
            :created_at,
            :updated_at,
            contents: [
              :sequence,
              :kind,
              :content_text,
              :content_json,
              :file_id,
              :file
            ]
          ]
        ]
      ]
    )
  end

  defp ordered_items(%{steps: steps}) when is_list(steps) do
    steps
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(&ordered_items/1)
  end

  defp ordered_items(%{items: items}) when is_list(items) do
    Enum.sort_by(items, &sort_seq/1)
  end

  defp ordered_items(_other), do: []

  defp sort_seq(%{sequence: sequence}) when is_integer(sequence), do: sequence
  defp sort_seq(_other), do: 0

  defp trace_value(value, key, default \\ nil)

  defp trace_value(value, key, default) when is_map(value) and is_atom(key) do
    Map.get(value, key, default)
  end

  defp trace_value(_value, _key, default), do: default

  defp normalize_primitive(:spawn), do: :spawn
  defp normalize_primitive("spawn"), do: :spawn
  defp normalize_primitive(_other), do: :fork

  defp normalize_optional_id(value) when is_integer(value) and value > 0, do: value
  defp normalize_optional_id(_value), do: nil

  defp commit_reference(reference, opts) when is_map(reference) and is_list(opts) do
    result =
      case Keyword.get(opts, :on_reference) do
        callback when is_function(callback, 1) -> callback.(reference)
        _other -> :ok
      end

    case result do
      :ok ->
        :ok

      {:ok, _value} ->
        :ok

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:invalid_reference_callback_result, other}}
    end
  end

  @spec nested_subchats_limit(ToolInstance.t()) :: non_neg_integer()
  def nested_subchats_limit(%ToolInstance{} = tool_instance) do
    value =
      tool_instance
      |> Map.get(:config, %{})
      |> config_get("nested_subchats_limit", 0)

    case value do
      value when is_integer(value) and value >= 0 -> value
      value when is_binary(value) -> parse_non_negative_integer(value)
      _other -> 0
    end
  end

  @spec allow_handoff_in_subchats?(ToolInstance.t()) :: boolean()
  def allow_handoff_in_subchats?(%ToolInstance{} = tool_instance) do
    tool_instance
    |> Map.get(:config, %{})
    |> config_get("allow_handoff_in_subchats", false)
    |> truthy?()
  end

  defp creation_depth_up_to(%Chat{} = chat, actor, limit) do
    do_creation_depth_up_to(chat, actor, limit, 0, MapSet.new())
  end

  defp do_creation_depth_up_to(%Chat{} = chat, actor, limit, depth, visited) do
    if MapSet.member?(visited, chat.id) do
      {:error, :parent_cycle}
    else
      visited = MapSet.put(visited, chat.id)

      depth =
        if chat.parent_relation_kind in @creation_relation_kinds do
          depth + 1
        else
          depth
        end

      cond do
        depth > limit ->
          {:exceeded, depth}

        not is_integer(chat.parent_chat_id) ->
          {:ok, depth}

        true ->
          case fetch_owned_chat(chat.parent_chat_id, actor) do
            {:ok, parent} -> do_creation_depth_up_to(parent, actor, limit, depth, visited)
            _other -> {:ok, depth}
          end
      end
    end
  end

  defp actor_from_context(%ExecutionContext{owner_id: owner_id})
       when is_integer(owner_id) and owner_id > 0 do
    %User{id: owner_id}
  end

  defp actor_from_context(_context), do: nil

  defp fetch_owned_chat(chat_id, %{id: actor_id} = actor)
       when is_integer(chat_id) and is_integer(actor_id) do
    Chat
    |> Ash.Query.filter(id == ^chat_id and owner_id == ^actor_id)
    |> Ash.Query.limit(1)
    |> Ash.read(actor: actor)
    |> case do
      {:ok, [%Chat{} = chat]} -> {:ok, chat}
      {:ok, []} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_owned_chat(_chat_id, _actor), do: {:error, :invalid_chat_id}

  defp config_get(config, key, default) when is_map(config) and is_binary(key) do
    Map.get(config, key, default)
  end

  defp config_get(_config, _key, default), do: default

  defp parse_non_negative_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed >= 0 -> parsed
      _other -> 0
    end
  end

  defp truthy?(value), do: value in [true, "true", "1", 1]

  defp start_followup(tool_instance, subchat_id, prompt, context, actor, opts) do
    prompt = String.trim(prompt)
    background? = Keyword.get(opts, :background?, false)

    with :ok <- validate_non_empty(prompt, "prompt"),
         :ok <- preflight_creation_allowed(tool_instance, context),
         :ok <- validate_followup_context(context),
         {:ok, chat_id} <- parse_subchat_arg(subchat_id),
         {:ok, %Chat{} = child} <- fetch_scoped_subchat(chat_id, tool_instance, context, actor),
         {:ok, prepared} <- prepare_followup(child, prompt, context, actor, background?),
         {:ok, reference} <- launch_prepared_followup(prepared, context, actor) do
      {:ok, reference}
    end
  end

  defp prepare_followup(
         %Chat{} = child,
         prompt,
         %ExecutionContext{} = context,
         actor,
         background?
       ) do
    case fetch_followup_message_by_tool_call(child.id, context.tool_call_item_id, actor) do
      %ChatMessage{} = existing ->
        {:ok, existing_followup_prepared(child, existing)}

      nil ->
        lifecycle_parent_message_id =
          if background?, do: context.assistant_message_id || context.message_id, else: nil

        transaction_result =
          with_parent_generation_fence(context, fn ->
            Repo.transaction(fn ->
              locked_child =
                Chat
                |> Ash.Query.filter(id == ^child.id and owner_id == ^actor.id)
                |> Ash.Query.lock("FOR NO KEY UPDATE")
                |> Ash.read_one!(actor: actor)

              cond do
                is_nil(locked_child) ->
                  {:error, :not_found}

                existing =
                    fetch_followup_message_by_tool_call(
                      locked_child.id,
                      context.tool_call_item_id,
                      actor
                    ) ->
                  {:ok, existing_followup_prepared(locked_child, existing)}

                active = active_generating_message(locked_child.id, actor) ->
                  {:error, active_generation_busy_error(locked_child, active, actor)}

                QueueCoordinator.ensure_direct_start_allowed(locked_child.id) != :ok ->
                  {:error,
                   "Subchat #{TaskRef.format_subchat(locked_child.id)} has queued user messages waiting to run. " <>
                     "Wait for them to finish before sending a follow-up."}

                true ->
                  {:ok, prompt_message} =
                    Threads.add_message_to_end(locked_child, :user, prompt,
                      actor: actor,
                      llm_configuration_id: locked_child.llm_configuration_id
                    )

                  generation_context =
                    GenerationContext.build!(locked_child.id,
                      actor: actor,
                      parent_id: prompt_message.id,
                      lifecycle_parent_message_id: lifecycle_parent_message_id,
                      source_tool_call_item_id: context.tool_call_item_id
                    )

                  {:ok,
                   %{
                     state: :new,
                     chat: locked_child,
                     prompt_message_id: prompt_message.id,
                     generation_message_id: generation_context.message_id,
                     generation_context: generation_context
                   }}
              end
            end)
            |> unwrap_followup_transaction()
          end)

        recover_followup_preparation(transaction_result, child, context, actor)
    end
  rescue
    error -> recover_followup_preparation({:error, error}, child, context, actor)
  end

  defp recover_followup_preparation({:ok, prepared}, _child, _context, _actor),
    do: {:ok, prepared}

  defp recover_followup_preparation({:error, error}, child, context, actor) do
    if source_tool_call_unique_constraint_error?(error) do
      case fetch_followup_message_by_tool_call(child.id, context.tool_call_item_id, actor) do
        %ChatMessage{} = existing -> {:ok, existing_followup_prepared(child, existing)}
        nil -> {:error, error}
      end
    else
      {:error, error}
    end
  end

  defp launch_prepared_followup(
         %{state: :new, generation_context: gen_ctx} = prepared,
         parent_context,
         actor
       ) do
    reference = followup_reference(prepared)

    start_invocation(
      parent_context,
      reference,
      [],
      &cancel_reference_generation(&1, actor),
      fn ->
        case GenerationSupervisor.start_prepared_generation(
               gen_ctx.chat_id,
               gen_ctx.message_id,
               gen_ctx.step_id,
               gen_ctx.request_payload || %{},
               actor: actor,
               available_file_external_ids: gen_ctx.available_file_external_ids || [],
               available_secret_binding_external_ids:
                 gen_ctx.available_secret_binding_external_ids || []
             ) do
          {:ok, _ctx} ->
            {:ok, reference}

          {:error, :already_running} ->
            {:ok, reference}

          {:error, :invalid_status} = error ->
            if followup_generation_started_or_terminal?(gen_ctx.message_id, actor),
              do: {:ok, reference},
              else: error

          {:error, _reason} = error ->
            error
        end
      end
    )
  end

  defp launch_prepared_followup(%{state: :existing} = prepared, parent_context, actor) do
    reference = followup_reference(prepared)

    start_invocation(
      parent_context,
      reference,
      [],
      &cancel_reference_generation(&1, actor),
      fn ->
        case resume_generation_if_needed(prepared.generation_message_id, actor) do
          :ok -> {:ok, reference}
          {:error, _reason} = error -> error
        end
      end
    )
  end

  defp followup_generation_started_or_terminal?(message_id, actor) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{status: status}} when status in [:done, :error] ->
        true

      {:ok, %ChatMessage{status: :generating}} ->
        GenerationSupervisor.get_generation_state(message_id) != :not_found

      _other ->
        false
    end
  end

  defp existing_followup_prepared(%Chat{} = chat, %ChatMessage{} = message) do
    %{
      state: :existing,
      chat: chat,
      prompt_message_id: message.parent_id,
      generation_message_id: message.id
    }
  end

  defp followup_reference(prepared) do
    %{
      primitive: normalize_primitive(prepared.chat.parent_relation_kind),
      chat_id: prepared.chat.id,
      prompt_message_id: prepared.prompt_message_id,
      message_id: prepared.generation_message_id,
      generation_message_id: prepared.generation_message_id,
      url: "/chats/#{prepared.chat.id}"
    }
  end

  defp fetch_followup_message_by_tool_call(chat_id, tool_call_item_id, actor)
       when is_integer(chat_id) and is_integer(tool_call_item_id) do
    ChatMessage
    |> Ash.Query.filter(
      chat_id == ^chat_id and source_tool_call_item_id == ^tool_call_item_id and
        role == :assistant
    )
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: actor)
  end

  defp fetch_followup_message_by_tool_call(_chat_id, _tool_call_item_id, _actor), do: nil

  defp active_generating_message(chat_id, actor) when is_integer(chat_id) do
    ChatMessage
    |> Ash.Query.filter(chat_id == ^chat_id and role == :assistant and status == :generating)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: actor)
  end

  defp active_generation_busy_error(%Chat{} = child, %ChatMessage{} = active, actor) do
    loaded = load_final_message!(active.id, actor)
    metrics = subagent_activity_metrics(loaded)
    ref_id = TaskRef.format_subchat(child.id)

    "Subchat #{ref_id} is currently running (step #{metrics.step_count}, elapsed #{format_duration(metrics.elapsed_seconds)}). " <>
      "Wait for it to finish or use steer_subchat to guide the active run."
  end

  defp steer_already_finished_result(
         %Chat{} = child,
         %ExecutionContext{} = context,
         actor,
         target_message_id
       ) do
    opts =
      [header_note: "already finished — steer not sent"]
      |> then(fn list ->
        if is_integer(target_message_id) and target_message_id > 0,
          do: Keyword.put(list, :message_id, target_message_id),
          else: list
      end)

    with {:ok, snap} <- read_unread_snapshot(child.id, context.chat_id, actor, opts) do
      {:ok,
       %ExecutionResult{
         text: snap.text,
         raw: Map.put(snap.raw, "steered", false),
         media: [],
         artifacts: [],
         file_references: snap.file_references
       }}
    end
  end

  defp fetch_scoped_subchat(
         chat_id,
         %ToolInstance{} = tool_instance,
         %ExecutionContext{} = context,
         actor
       ) do
    with {:ok, %Chat{} = child} <- fetch_parent_subchat(chat_id, context.chat_id, actor) do
      cond do
        is_integer(child.parent_tool_instance_id) and
            child.parent_tool_instance_id == tool_instance.id ->
          {:ok, child}

        is_nil(child.parent_tool_instance_id) and tool_instance.type == "native-agent-management" ->
          {:ok, child}

        true ->
          {:error,
           "Subchat #{TaskRef.format_subchat(chat_id)} does not belong to this tool instance."}
      end
    else
      {:error, :not_found} ->
        {:error, "Subchat #{TaskRef.format_subchat(chat_id)} was not found in this chat."}
    end
  end

  defp resolve_target_assistant_message(chat_id, message_id, actor)
       when is_integer(chat_id) and is_integer(message_id) and message_id > 0 do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{chat_id: ^chat_id, role: :assistant} = msg} ->
        {:ok, msg}

      _other ->
        latest_assistant_message(chat_id, actor)
    end
  end

  defp resolve_target_assistant_message(chat_id, _message_id, actor) when is_integer(chat_id) do
    latest_assistant_message(chat_id, actor)
  end

  defp latest_assistant_message(chat_id, actor) when is_integer(chat_id) do
    ChatMessage
    |> Ash.Query.filter(chat_id == ^chat_id and role == :assistant)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %ChatMessage{} = msg} -> {:ok, msg}
      {:ok, nil} -> {:error, "Subchat has no assistant generation."}
      {:error, reason} -> {:error, reason}
    end
  end

  @subchat_truncation_hint "[output truncated — call background_tasks__wait with timeout_seconds: 0 to read more]"
  @subchat_compact_truncation_hint "[truncated]"

  defp prepare_snapshot_data(
         %Chat{} = child,
         %ChatMessage{} = message,
         parent_chat_id,
         header_note,
         reread_final?
       ) do
    status = message_status_to_subagent_status(message.status)
    {full_answer, last_step_answer, metrics} = extract_subagent_answers_and_metrics(message)

    {full_chunk, read_mode, full_truncated?} =
      ReadCursor.read_subchat(
        parent_chat_id,
        message.id,
        full_answer,
        last_step_answer,
        status,
        max_bytes: :infinity,
        dry_run?: true,
        reread_final?: reread_final?
      )

    artifacts =
      if status == :completed and (reread_final? or read_mode != :empty) do
        Enum.uniq_by(message_artifacts(message), & &1.file_external_id)
      else
        []
      end

    effective_header_note =
      if is_nil(header_note) and status != :running and has_undelivered_tool_steer?(message.id) do
        "steer not delivered before finish"
      else
        header_note
      end

    full_hint = if full_truncated?, do: @subchat_truncation_hint, else: nil

    full_rendered_bytes =
      format_subchat_text(
        child.id,
        status,
        message.error_detail,
        metrics,
        artifacts,
        effective_header_note,
        full_chunk,
        read_mode,
        full_truncated?,
        full_hint,
        reread_final?
      )
      |> byte_size()

    full_hint_framing_bytes =
      (format_subchat_text(
         child.id,
         status,
         message.error_detail,
         metrics,
         artifacts,
         effective_header_note,
         "x",
         read_mode,
         true,
         @subchat_truncation_hint,
         reread_final?
       )
       |> byte_size()) - 1

    compact_hint_framing_bytes =
      (format_subchat_text(
         child.id,
         status,
         message.error_detail,
         metrics,
         artifacts,
         effective_header_note,
         "x",
         read_mode,
         true,
         @subchat_compact_truncation_hint,
         reread_final?
       )
       |> byte_size()) - 1

    no_hint_framing_bytes =
      (format_subchat_text(
         child.id,
         status,
         message.error_detail,
         metrics,
         artifacts,
         effective_header_note,
         "x",
         read_mode,
         true,
         nil,
         reread_final?
       )
       |> byte_size()) - 1

    %{
      child: child,
      message: message,
      status: status,
      full_answer: full_answer,
      last_step_answer: last_step_answer,
      metrics: metrics,
      artifacts: artifacts,
      header_note: effective_header_note,
      reread_final?: reread_final?,
      full_truncated?: full_truncated?,
      full_chunk_bytes: byte_size(full_chunk),
      full_hint: full_hint,
      full_rendered_bytes: full_rendered_bytes,
      full_hint_framing_bytes: full_hint_framing_bytes,
      compact_hint_framing_bytes: compact_hint_framing_bytes,
      no_hint_framing_bytes: no_hint_framing_bytes,
      min_reserved_bytes: min(full_rendered_bytes, no_hint_framing_bytes)
    }
  end

  defp has_undelivered_tool_steer?(message_id) when is_integer(message_id) do
    QueuedMessage
    |> Ash.Query.filter(
      target_generation_message_id == ^message_id and kind == :steer and status == :canceled and
        fallback_to_follow_up == false
    )
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
    |> Kernel.!=(nil)
  rescue
    _exception -> false
  end

  defp build_unread_snapshot(
         %{
           child: child,
           message: message,
           status: status,
           full_answer: full_answer,
           last_step_answer: last_step_answer,
           metrics: metrics,
           artifacts: artifacts,
           header_note: header_note
         } = prepared,
         parent_chat_id,
         max_bytes,
         opts
       ) do
    reread_final? = Map.get(prepared, :reread_final?, true)
    truncation_hint = Keyword.get(opts, :truncation_hint, @subchat_truncation_hint)

    {chunk, read_mode, truncated?} =
      ReadCursor.read_subchat(
        parent_chat_id,
        message.id,
        full_answer,
        last_step_answer,
        status,
        max_bytes: max_bytes,
        reread_final?: reread_final?
      )

    text =
      format_subchat_text(
        child.id,
        status,
        message.error_detail,
        metrics,
        artifacts,
        header_note,
        chunk,
        read_mode,
        truncated?,
        truncation_hint,
        reread_final?
      )

    ref_id = TaskRef.format_subchat(child.id)

    raw = %{
      "id" => ref_id,
      "subchat_id" => ref_id,
      "chat_id" => child.id,
      "generation_message_id" => message.id,
      "kind" => to_string(child.parent_relation_kind || :subchat),
      "status" => Atom.to_string(status),
      "step" => metrics.step_count,
      "elapsed_seconds" => metrics.elapsed_seconds,
      "read_mode" => Atom.to_string(read_mode),
      "truncated" => truncated?,
      "url" => "/chats/#{child.id}"
    }

    {:ok,
     %{
       text: text,
       status: status,
       file_references: artifacts,
       raw: raw,
       truncated?: truncated?
     }}
  end

  defp format_subchat_text(
         chat_id,
         status,
         error_detail,
         metrics,
         artifacts,
         header_note,
         chunk,
         read_mode,
         truncated?,
         truncation_hint,
         reread_final?
       ) do
    header = format_subchat_header(chat_id, status, metrics, read_mode, header_note)
    display_chunk = String.trim_leading(chunk, "\n")

    body =
      case status do
        :running ->
          cond do
            String.trim(display_chunk) != "" -> display_chunk
            truncated? -> ""
            true -> "(no new messages)"
          end

        :completed ->
          content =
            cond do
              String.trim(display_chunk) != "" -> display_chunk
              truncated? -> ""
              not reread_final? and read_mode == :empty -> "(no new messages)"
              artifacts != [] -> "Subagent completed with attachments."
              true -> "Subagent completed without a final answer."
            end

          with_attachment_manifest(content, artifacts)

        :failed ->
          error_line = "Error: #{error_detail || "Subagent generation failed."}"

          if String.trim(display_chunk) == "",
            do: error_line,
            else: display_chunk <> "\n\n" <> error_line

        :canceled ->
          if String.trim(display_chunk) == "",
            do: "Subagent generation was canceled.",
            else: display_chunk <> "\n\nSubagent generation was canceled."
      end

    has_hint? = truncated? and is_binary(truncation_hint) and truncation_hint != ""

    cond do
      has_hint? and body == "" ->
        header <> "\n" <> truncation_hint

      has_hint? ->
        header <> "\n" <> body <> "\n" <> truncation_hint

      body == "" ->
        header

      true ->
        header <> "\n" <> body
    end
  end

  defp extract_subagent_answers_and_metrics(%ChatMessage{} = message) do
    {runtime_step, raw_phase, runtime_first_token_at, runtime_last_activity_at} =
      case GenerationSupervisor.get_generation_state(message.id) do
        {kind, snap} when kind in [:ok, :busy] and is_map(snap) ->
          step =
            case Map.get(snap, :step) do
              %{} = step_map -> step_map
              _other -> nil
            end

          {
            step,
            Map.get(snap, :phase),
            Map.get(snap, :first_token_at),
            Map.get(snap, :last_activity_at)
          }

        _other ->
          {nil, nil, nil, nil}
      end

    runtime_step_id = trace_value(runtime_step, :id)
    fork_step_sequence = fork_instruction_step_sequence(message)

    all_persisted_subagent_steps =
      message.steps
      |> List.wrap()
      |> subagent_steps(fork_step_sequence)

    persisted_steps =
      Enum.reject(
        all_persisted_subagent_steps,
        &(is_integer(runtime_step_id) and &1.id == runtime_step_id)
      )

    ordered_steps =
      (persisted_steps ++ List.wrap(runtime_step))
      |> subagent_steps(fork_step_sequence)
      |> Enum.sort_by(&(trace_value(&1, :sequence) || 0))

    step_answers =
      ordered_steps
      |> Enum.map(&answer_text_from_trace/1)
      |> Enum.reject(&(String.trim(&1) == ""))

    full_answer = Enum.join(step_answers, "\n\n")
    last_step_answer = List.last(step_answers) || ""
    phase = resolve_subchat_phase(raw_phase, runtime_step, runtime_first_token_at)

    metrics =
      build_activity_metrics(
        message,
        ordered_steps,
        all_persisted_subagent_steps,
        runtime_step,
        runtime_last_activity_at,
        phase
      )

    {full_answer, last_step_answer, metrics}
  end

  defp subagent_activity_metrics(%ChatMessage{} = message) do
    {_full, _last, metrics} = extract_subagent_answers_and_metrics(message)
    metrics
  end

  defp build_activity_metrics(
         %ChatMessage{} = message,
         ordered_steps,
         persisted_subagent_steps,
         runtime_step,
         runtime_last_activity_at,
         phase
       ) do
    now = DateTime.utc_now()
    step_count = length(ordered_steps)

    end_time =
      if message.status == :generating do
        now
      else
        message.finished_at || message.updated_at || now
      end

    elapsed_seconds =
      case message.created_at do
        %DateTime{} = started -> max(DateTime.diff(end_time, started, :second), 0)
        _other -> 0
      end

    last_activity_seconds =
      if message.status == :generating do
        latest_ts =
          ([message.updated_at, message.created_at, runtime_last_activity_at] ++
             step_activity_timestamps(persisted_subagent_steps) ++
             step_activity_timestamps(List.wrap(runtime_step)))
          |> Enum.map(&parse_timestamp/1)
          |> Enum.filter(&match?(%DateTime{}, &1))
          |> Enum.max(DateTime, fn -> nil end)

        case latest_ts do
          %DateTime{} = ts -> max(DateTime.diff(now, ts, :second), 0)
          nil -> elapsed_seconds
        end
      else
        nil
      end

    %{
      step_count: step_count,
      elapsed_seconds: elapsed_seconds,
      last_activity_seconds: last_activity_seconds,
      phase: phase
    }
  end

  defp resolve_subchat_phase(raw_phase, runtime_step, first_token_at) do
    case raw_phase do
      :provider ->
        provider_stream_phase(runtime_step, first_token_at)

      phase when phase in [:tools, :waiting_tools, :executing_tools] ->
        :executing_tools

      :backoff ->
        :backoff

      phase when phase in [:waiting_provider, :thinking, :streaming] ->
        phase

      _other ->
        nil
    end
  end

  defp provider_stream_phase(runtime_step, first_token_at) do
    latest_output_type = latest_provider_output_item_type(runtime_step)

    cond do
      latest_output_type in [:reasoning, "reasoning"] ->
        :thinking

      latest_output_type != nil ->
        :streaming

      match?(%DateTime{}, parse_timestamp(first_token_at)) ->
        :streaming

      is_integer(trace_value(runtime_step, :time_to_first_token_ms)) ->
        :streaming

      true ->
        :waiting_provider
    end
  end

  defp latest_provider_output_item_type(step) when is_map(step) do
    items =
      case trace_value(step, :items) do
        list when is_list(list) -> list
        _other -> []
      end

    items
    |> Enum.sort_by(&(trace_value(&1, :sequence) || 0))
    |> Enum.filter(&active_provider_output_item?/1)
    |> Enum.map(&trace_value(&1, :type))
    |> List.last()
  end

  defp latest_provider_output_item_type(_step), do: nil

  defp active_provider_output_item?(item) when is_map(item) do
    case trace_value(item, :type) do
      type when type in [:reasoning, "reasoning", :tool_call, "tool_call"] ->
        true

      type
      when type in [:answer, "answer", :handoff_summary, "handoff_summary", :artifact, "artifact"] ->
        item_has_content?(item)

      _other ->
        false
    end
  end

  defp active_provider_output_item?(_item), do: false

  defp item_has_content?(item) when is_map(item) do
    contents =
      case trace_value(item, :contents) do
        list when is_list(list) -> list
        _other -> []
      end

    Enum.any?(contents, fn content ->
      text = trace_value(content, :content_text)
      json = trace_value(content, :content_json)
      kind = trace_value(content, :kind)

      (is_binary(text) and text != "") or not is_nil(json) or kind in [:media, "media"]
    end)
  end

  defp step_activity_timestamps(steps) when is_list(steps) do
    Enum.flat_map(steps, fn step ->
      items =
        case trace_value(step, :items) do
          list when is_list(list) -> list
          _other -> []
        end

      [
        trace_value(step, :updated_at),
        trace_value(step, :created_at),
        trace_value(step, :started_at),
        trace_value(step, :first_token_at),
        trace_value(step, :last_token_at),
        trace_value(step, :finished_at)
      ] ++
        Enum.flat_map(items, fn item ->
          [trace_value(item, :updated_at), trace_value(item, :created_at)]
        end)
    end)
  end

  defp step_activity_timestamps(_other), do: []

  defp parse_timestamp(%DateTime{} = dt), do: dt

  defp parse_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _other -> nil
    end
  end

  defp parse_timestamp(_other), do: nil

  defp completed_header(chat_id, %ChatMessage{} = message, header_note) do
    metrics = subagent_activity_metrics(message)
    format_subchat_header(chat_id, :completed, metrics, :unread, header_note)
  end

  defp format_subchat_header(chat_id, status, metrics, read_mode, header_note) do
    ref_id = TaskRef.format_subchat(chat_id)

    status_label =
      case {status, metrics.phase} do
        {:running, phase}
        when phase in [:waiting_provider, :thinking, :streaming, :executing_tools, :backoff] ->
          "running (#{format_phase(phase)})"

        _other ->
          Atom.to_string(status)
      end

    step_part =
      cond do
        metrics.step_count <= 0 -> nil
        status == :running -> "step #{metrics.step_count}"
        metrics.step_count == 1 -> "1 step"
        true -> "#{metrics.step_count} steps"
      end

    time_part =
      if status == :running do
        "elapsed #{format_duration(metrics.elapsed_seconds)}"
      else
        format_duration(metrics.elapsed_seconds)
      end

    activity_part =
      if status == :running and is_integer(metrics.last_activity_seconds) do
        "last activity #{format_duration(metrics.last_activity_seconds)} ago"
      else
        nil
      end

    mode_part = if read_mode == :final_answer, do: "final answer", else: nil

    parts =
      [ref_id, status_label, step_part, time_part, activity_part, mode_part, header_note]
      |> Enum.reject(&is_nil/1)

    "[" <> Enum.join(parts, " | ") <> "]"
  end

  defp format_phase(:waiting_provider), do: "waiting for model"
  defp format_phase(:thinking), do: "thinking"
  defp format_phase(:streaming), do: "writing"
  defp format_phase(:executing_tools), do: "running tools"
  defp format_phase(:backoff), do: "retrying"

  defp format_duration(seconds) when is_integer(seconds) and seconds < 60, do: "#{seconds}s"

  defp format_duration(seconds) when is_integer(seconds) do
    mins = div(seconds, 60)
    secs = rem(seconds, 60)
    "#{mins}m#{secs}s"
  end

  defp format_duration(_other), do: "0s"

  defp message_status_to_subagent_status(:generating), do: :running
  defp message_status_to_subagent_status(:done), do: :completed
  defp message_status_to_subagent_status(:error), do: :failed
  defp message_status_to_subagent_status(:canceled), do: :canceled
  defp message_status_to_subagent_status(_other), do: :failed

  defp validate_non_empty("", field), do: {:error, "#{field} is required"}
  defp validate_non_empty(_value, _field), do: :ok

  defp validate_followup_context(%ExecutionContext{} = context) do
    cond do
      not is_integer(context.chat_id) ->
        {:error, "chat_id is required"}

      not is_integer(context.assistant_message_id || context.message_id) ->
        {:error, "assistant_message_id is required"}

      not is_integer(context.tool_call_item_id) ->
        {:error, "tool_call_item_id is required"}

      true ->
        :ok
    end
  end

  defp parse_subchat_arg(value) do
    case TaskRef.parse_subchat(value) do
      {:ok, chat_id} -> {:ok, chat_id}
      :error -> {:error, "subchat_id must be a valid chat reference such as \"chat:123\""}
    end
  end

  defp unwrap_followup_transaction({:ok, result}), do: result
  defp unwrap_followup_transaction({:error, reason}), do: {:error, reason}

  defp source_tool_call_unique_constraint_error?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &source_tool_call_unique_constraint_error?/1)
  end

  defp source_tool_call_unique_constraint_error?(%{private_vars: vars}) when is_list(vars) do
    Keyword.get(vars, :constraint) == @source_tool_call_unique_constraint
  end

  defp source_tool_call_unique_constraint_error?(%{private_vars: vars}) when is_map(vars) do
    Map.get(vars, :constraint) == @source_tool_call_unique_constraint
  end

  defp source_tool_call_unique_constraint_error?(%{postgres: %{constraint: constraint}}) do
    constraint == @source_tool_call_unique_constraint
  end

  defp source_tool_call_unique_constraint_error?(%{constraint: constraint}) do
    constraint == @source_tool_call_unique_constraint
  end

  defp source_tool_call_unique_constraint_error?(%{error: error}) do
    source_tool_call_unique_constraint_error?(error)
  end

  defp source_tool_call_unique_constraint_error?(%{reason: reason}) do
    source_tool_call_unique_constraint_error?(reason)
  end

  defp source_tool_call_unique_constraint_error?(%RuntimeError{message: message})
       when is_binary(message) do
    String.contains?(message, @source_tool_call_unique_constraint)
  end

  defp source_tool_call_unique_constraint_error?(_error), do: false
end
