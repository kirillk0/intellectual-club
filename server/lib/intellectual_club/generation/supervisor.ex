defmodule IntellectualClub.Generation.Supervisor do
  @moduledoc """
  Starts and manages per-message generation workers.
  """

  use DynamicSupervisor

  require Logger

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Generation.Context
  alias IntellectualClub.Generation.Context.PublicationError
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Generation.Persistence
  alias IntellectualClub.Generation.QueueCoordinator
  alias IntellectualClub.Generation.Recovery
  alias IntellectualClub.Generation.RecoveryGate
  alias IntellectualClub.Generation.Worker
  alias IntellectualClub.Generation.StepRequests
  alias IntellectualClub.Notifications.Dispatcher, as: NotificationsDispatcher

  require Ash.Query

  @manual_retry_statuses [:error, :canceled]
  @retry_from_step_statuses [:done, :error, :canceled]
  @resume_retry_statuses [:generating]
  @cancel_wait_timeout_ms 5_000
  @orphaned_generation_error "Orphaned generation (worker not found)"

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  def start_generation(chat_id, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    :ok = Context.authorize_chat!(chat_id, actor)

    start_direct_generation(chat_id, fn prepare -> prepare.(opts, nil) end)
  end

  @doc """
  Publishes one direct generation and starts it after the preparation callback returns.
  The callback can finish attachment or draft work after publication without exposing
  a workerless message to recovery. A failed or interrupted start remains recoverable.
  """
  def start_direct_generation(chat_id, fun) when is_function(fun, 1) do
    # The reservation is acquired inside the publication transaction, but its
    # lifetime encloses commit, post-commit work and worker adoption.
    key = make_ref()

    try do
      reserve = fn context ->
        case Lease.reserve(context.message_id) do
          {:ok, lease} ->
            Process.put(key, lease)
            context

          {:error, reason} ->
            raise PublicationError, reason: reason
        end
      end

      prepare = fn opts, parent ->
        if Process.get(key), do: raise(ArgumentError, "direct generation already prepared")
        QueueCoordinator.prepare_direct_generation(chat_id, opts, parent, reserve)
      end

      with {:ok, %{message_id: id} = context} <- fun.(prepare),
           %Lease{message_id: ^id} = reservation <- Process.get(key) do
        with_generation_start_lock(id, fn ->
          with {:ok, lease} <- Lease.fence(reservation), do: start_context(context, lease)
        end)
      else
        {:error, _reason} = error -> error
        _other -> {:error, :invalid_context}
      end
    after
      # A successful worker has already adopted the lease; only the owner can release it.
      if lease = Process.delete(key), do: Lease.release(lease)
    end
  end

  @doc "Starts a generation whose canonical assistant and initial step already exist."
  def start_prepared_context(%{message_id: message_id} = context)
      when is_integer(message_id) do
    with_generation_lease(message_id, &start_context(context, &1))
  end

  def start_prepared_context(_context), do: {:error, :invalid_context}

  defp start_context(context, lease) do
    actor = %User{id: Map.get(context, :owner_id)}

    gate_start(context.message_id, [actor: actor], lease, :start, fn ->
      start_worker(context, lease)
    end)
  end

  def start_prepared_generation(chat_id, message_id, step_id, _raw_request, opts \\ [])
      when is_integer(chat_id) and is_integer(message_id) and is_integer(step_id) and
             is_list(opts) do
    actor = Keyword.get(opts, :actor)

    :ok = Context.authorize_chat!(chat_id, actor)

    with_generation_lease(message_id, fn lease ->
      gate_start(message_id, opts, lease, :start, fn ->
        with {:ok, canonical_step} <- canonical_prepared_step(chat_id, message_id, actor) do
          context =
            Context.build_prepared!(
              chat_id,
              message_id,
              canonical_step.id,
              StepRequests.request_for_step!(canonical_step.id, actor: actor),
              opts
            )

          start_worker(context, lease)
        end
      end)
    end)
  end

  def retry_last_step(message_id, opts \\ []) when is_integer(message_id) and is_list(opts) do
    retry_opts = Keyword.put_new(opts, :allowed_statuses, @manual_retry_statuses)

    with_generation_reservation(
      message_id,
      &retry_with_reservation(message_id, retry_opts, &1)
    )
  end

  def retry_from_step(message_id, step_id, opts \\ [])
      when is_integer(message_id) and is_integer(step_id) and is_list(opts) do
    retry_opts =
      opts
      |> Keyword.put(:step_id, step_id)
      |> Keyword.put_new(:allowed_statuses, @retry_from_step_statuses)

    with_generation_reservation(
      message_id,
      &retry_with_reservation(message_id, retry_opts, &1)
    )
  end

  defp retry_with_reservation(message_id, retry_opts, lease) do
    allowed_statuses = Keyword.fetch!(retry_opts, :allowed_statuses)

    with {:ok, context} <- Context.prepare_retry(message_id, retry_opts),
         step_sequence when is_integer(step_sequence) and step_sequence > 0 <-
           Map.get(context, :initial_step_sequence),
         steering_specs when is_list(steering_specs) <-
           Persistence.steering_specs_for_step!(context.step_id),
         {:ok, request_payload, steering_specs} <-
           prepare_retry_steering(context, steering_specs),
         {:ok, {lease, step_id}} <-
           claim_retry_and_replace_steps(
             lease,
             context.chat_id,
             allowed_statuses,
             context.message_id,
             step_sequence,
             request_payload,
             steering_specs,
             context
           ) do
      context = %{replacement_request_context(context, step_id) | manual_retry?: true}
      start_worker(context, lease)
    else
      nil ->
        {:error, :no_steps_to_retry}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :retry_failed}
    end
  end

  def resume_orphaned_message(message_id, opts \\ [])
      when is_integer(message_id) and is_list(opts) do
    with_generation_lease(message_id, fn lease ->
      gate_start(message_id, opts, lease, :recovery, nil)
    end)
  end

  # Admission commits before Context can decode a corrupt request or a Worker
  # can repeat external work. Prepared entrypoints with a guard must reconcile
  # canonical state rather than replay the caller's potentially stale context.
  defp gate_start(message_id, opts, lease, mode, fresh_start) do
    actor = Keyword.get(opts, :actor)

    case RecoveryGate.admit(message_id, lease, actor, mode: mode) do
      {:ok, :fresh} ->
        run_admitted_start(message_id, lease, actor, fresh_start)

      {:ok, :admitted} ->
        run_admitted_start(message_id, lease, actor, fn ->
          do_resume_orphaned_message(message_id, opts, lease)
        end)

      {:ok, {:finish, _status}} ->
        case RecoveryGate.finish(message_id, lease, actor) do
          {:ok, status} -> recovery_finished(message_id, status)
          {:error, _reason} = error -> error
        end

      {:ok, {:finished, status}} ->
        recovery_finished(message_id, status)

      {:error, _reason} = error ->
        error
    end
  end

  defp run_admitted_start(message_id, lease, actor, fun) do
    result =
      try do
        fun.()
      rescue
        exception -> {:error, exception}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      {:error, reason}
      when reason not in [:already_running, :no_steps_to_retry, :invalid_status] ->
        # Do not persist exception payloads, requests, or credentials. Admission
        # already consumed the attempt even if this diagnostic write fails.
        case RecoveryGate.record_failure(message_id, lease, actor,
               operation: :recovery_start,
               error: "Generation recovery preparation or worker start failed"
             ) do
          {:error, registration_error} ->
            Logger.warning(
              "Failed to record generation recovery failure message_id=#{message_id} " <>
                "reason=#{inspect(registration_error, limit: 5, printable_limit: 500)}"
            )

          _other ->
            :ok
        end

        result

      _other ->
        result
    end
  end

  defp recovery_finished(message_id, status) do
    {:ok, %{message_id: message_id, status: status, recovery_finished?: true}}
  end

  defp do_resume_orphaned_message(message_id, opts, lease) do
    resume_opts =
      opts
      |> Keyword.put_new(:allowed_statuses, @resume_retry_statuses)
      |> Keyword.put(:resume?, true)

    with {:ok, context} <- Context.prepare_retry(message_id, resume_opts),
         step_sequence when is_integer(step_sequence) and step_sequence > 0 <-
           Map.get(context, :initial_step_sequence) do
      case orphaned_resume_strategy(context) do
        :restart_steered_step ->
          start_worker(%{context | initial_resume_mode: :steered_waiting_provider}, lease)

        :resume_waiting_tools ->
          start_worker(%{context | initial_resume_mode: :waiting_tools}, lease)

        :resume_completed_tool_step ->
          start_worker(%{context | initial_resume_mode: :completed_tool_step}, lease)

        mode when mode in [:continue_output_limit, :finalize_completed_step] ->
          start_worker(%{context | initial_resume_mode: mode}, lease)

        :restart_step ->
          with {:ok, step_id} <-
                 replace_steps_for_retry_with_fence(
                   lease,
                   context.message_id,
                   step_sequence,
                   context.request_payload || %{},
                   [],
                   context
                 ) do
            context = replacement_request_context(context, step_id)
            start_worker(context, lease)
          end
      end
    else
      nil ->
        {:error, :no_steps_to_retry}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :retry_failed}
    end
  end

  defp replacement_request_context(context, %{step: step, request: request} = replacement) do
    snapshot = context.adapter_module.request_snapshot(request)

    %{
      context
      | step_id: step.id,
        request_payload: request,
        request_images: Map.get(replacement, :request_images),
        system_prompt: Map.get(snapshot, :system_prompt) || "",
        messages: Map.get(snapshot, :model_input, []),
        history_length: Map.get(snapshot, :history_length),
        initial_step_status: :waiting_provider
    }
  end

  defp waiting_tools_status?(status), do: status == :waiting_tools

  defp completed_step_status?(status), do: status == :done

  defp orphaned_resume_strategy(context) when is_map(context) do
    cond do
      waiting_tools_status?(context.initial_step_status) and is_integer(context.step_id) ->
        :resume_waiting_tools

      context.initial_step_status == :waiting_provider and
        is_integer(context.step_id) and steered_waiting_provider_step?(context.step_id) ->
        :restart_steered_step

      completed_step_status?(context.initial_step_status) and is_integer(context.step_id) ->
        completed_step_resume_strategy(context.step_id)

      true ->
        :restart_step
    end
  end

  defp steered_waiting_provider_step?(step_id) when is_integer(step_id) do
    case Persistence.step_steering_state!(step_id) do
      %{before_response_count: count} when count > 0 -> true
      _other -> false
    end
  rescue
    _exception -> false
  end

  defp completed_step_resume_strategy(step_id) when is_integer(step_id) do
    case Persistence.step_tool_resume_state!(step_id) do
      %{tool_call_count: 0, stop_reason: :max_tokens} ->
        :continue_output_limit

      %{tool_call_count: 0} ->
        :finalize_completed_step

      %{missing_tool_call_count: 0} ->
        :resume_completed_tool_step

      _other ->
        :resume_waiting_tools
    end
  end

  def recover_orphaned_generations_async do
    Recovery.request()
  end

  def recover_orphaned_generations do
    Persistence.list_generating_messages_for_resume!()
    |> Enum.sort_by(&Map.get(&1, :id, 0))
    |> Enum.each(fn row ->
      message_id = Map.get(row, :id)
      owner_id = Map.get(row, :owner_id)

      if is_integer(message_id) and is_integer(owner_id) and owner_id > 0 do
        actor = %User{id: owner_id}

        case resume_orphaned_message(message_id, actor: actor) do
          {:ok, _context} ->
            Logger.info("Recovered orphaned generation message_id=#{message_id}")

          {:error, :already_running} ->
            :ok

          {:error, {:recovery_deferred, _retry_at}} ->
            :ok

          {:error, :no_steps_to_retry} ->
            _ =
              QueueCoordinator.fail_generation(message_id,
                error_detail: @orphaned_generation_error
              )

            Logger.info(
              "Failed orphaned generation without retryable steps message_id=#{message_id}"
            )

          {:error, reason} ->
            Logger.warning(
              "Failed to recover orphaned generation message_id=#{message_id}: #{inspect(reason)}"
            )
        end
      end
    end)

    :ok
  end

  def cancel_generation(message_id, opts \\ [])

  def cancel_generation(message_id, opts)
      when is_integer(message_id) and is_list(opts) do
    visited = Keyword.get(opts, :visited_message_ids, MapSet.new())

    if MapSet.member?(visited, message_id) do
      :ok
    else
      # Cancel persistence can remove a tool call that is the child's only anchor.
      child_chat_ids = subagent_root_chat_ids_for_message(message_id, opts)
      followup_message_ids = followup_subagent_message_ids_for_message(message_id, opts)

      case durable_cancel_and_signal(message_id) do
        {result, worker_pid}
        when result in [:ok, :not_found] and (is_nil(worker_pid) or is_pid(worker_pid)) ->
          if is_pid(worker_pid), do: await_worker_stopped(worker_pid)

          next_opts = Keyword.put(opts, :visited_message_ids, MapSet.put(visited, message_id))

          case cancel_descendant_generations_for_message(
                 message_id,
                 next_opts,
                 child_chat_ids,
                 followup_message_ids
               ) do
            :ok -> result
            {:error, _reason} = error -> error
          end

        {{:error, _reason} = error, worker_pid}
        when is_nil(worker_pid) or is_pid(worker_pid) ->
          if is_pid(worker_pid), do: await_worker_stopped(worker_pid)
          error

        {:error, _reason} = error ->
          error
      end
    end
  end

  def cancel_generation(_message_id, _opts), do: :not_found

  @doc false
  def with_generation_start_lock(message_id, fun)
      when is_integer(message_id) and message_id > 0 and is_function(fun, 0) do
    lock_id = {{__MODULE__, :generation_start, message_id}, self()}
    nodes = Enum.uniq([node() | Node.list()])

    :global.trans(lock_id, fun, nodes)
  end

  defp with_generation_lease(message_id, fun)
       when is_integer(message_id) and message_id > 0 and is_function(fun, 1) do
    with_generation_start_lock(message_id, fn ->
      if generation_worker_active?(message_id) do
        {:error, :already_running}
      else
        case Lease.acquire(message_id) do
          {:ok, lease} ->
            try do
              fun.(lease)
            after
              Lease.release(lease)
            end

          {:error, _reason} = error ->
            error
        end
      end
    end)
  end

  defp with_generation_reservation(message_id, fun)
       when is_integer(message_id) and message_id > 0 and is_function(fun, 1) do
    with_generation_start_lock(message_id, fn ->
      if generation_worker_active?(message_id) do
        {:error, :already_running}
      else
        case Lease.reserve(message_id) do
          {:ok, lease} ->
            try do
              fun.(lease)
            after
              Lease.release(lease)
            end

          {:error, _reason} = error ->
            error
        end
      end
    end)
  end

  @doc false
  @spec generation_worker_pid(integer()) :: pid() | nil
  def generation_worker_pid(message_id) when is_integer(message_id) do
    case Registry.lookup(IntellectualClub.Generation.Registry, {:message, message_id}) do
      [{pid, _metadata}] when is_pid(pid) ->
        pid

      [] ->
        case :global.whereis_name(Worker.global_name(message_id)) do
          pid when is_pid(pid) -> pid
          :undefined -> nil
        end
    end
  end

  @doc false
  @spec active_generation_candidates([integer()], [integer()]) :: %{
          chat_generations: [map()],
          message_generations: [map()]
        }
  def active_generation_candidates(chat_ids, message_ids)
      when is_list(chat_ids) and is_list(message_ids) do
    chat_generations =
      chat_ids
      |> normalize_generation_ids()
      |> Enum.flat_map(&local_generation_candidates_for_chat/1)

    message_generations =
      message_ids
      |> normalize_generation_ids()
      |> Enum.flat_map(fn message_id ->
        case Registry.lookup(IntellectualClub.Generation.Registry, {:message, message_id}) do
          [{pid, %{chat_id: chat_id, owner_id: owner_id}}]
          when is_pid(pid) and is_integer(chat_id) and is_integer(owner_id) ->
            [%{chat_id: chat_id, message_id: message_id, owner_id: owner_id}]

          _other ->
            []
        end
      end)

    %{
      chat_generations: chat_generations,
      message_generations: message_generations
    }
  end

  def active_generation_candidates(_chat_ids, _message_ids) do
    %{chat_generations: [], message_generations: []}
  end

  defp canonical_prepared_step(chat_id, message_id, actor) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok,
       %ChatMessage{
         chat_id: ^chat_id,
         role: :assistant,
         status: :generating
       }} ->
        ChatMessageStep
        |> Ash.Query.filter(chat_message_id == ^message_id)
        |> Ash.Query.select([:id, :chat_message_id, :sequence, :status])
        |> Ash.Query.sort(sequence: :desc, id: :desc)
        |> Ash.Query.limit(1)
        |> Ash.read_one(actor: actor)
        |> case do
          {:ok, %ChatMessageStep{} = step} -> {:ok, step}
          {:ok, nil} -> {:error, :no_steps_to_retry}
          {:error, reason} -> {:error, reason}
        end

      {:ok, %ChatMessage{chat_id: ^chat_id, role: :assistant}} ->
        {:error, :invalid_status}

      {:ok, _message} ->
        {:error, :not_found}

      {:error, _reason} ->
        {:error, :not_found}
    end
  end

  defp normalize_generation_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_integer(&1) and &1 > 0))
    |> Enum.uniq()
  end

  defp generation_worker_active?(message_id) when is_integer(message_id) do
    is_pid(generation_worker_pid(message_id))
  end

  defp generating_message?(message_id) when is_integer(message_id) do
    generation_message_status(message_id) == :generating
  end

  defp generation_message_status(message_id) when is_integer(message_id) do
    case read_generation_message_status(message_id) do
      {:ok, status} -> status
      _other -> nil
    end
  end

  defp durable_cancel_and_signal(message_id) when is_integer(message_id) do
    with_generation_start_lock(message_id, fn ->
      worker_pid = generation_worker_pid(message_id)

      _worker_result = cancel_active_worker(worker_pid, message_id)
      fallback_result = persist_cancel_fallback(message_id)
      result = cancellation_result(message_id, fallback_result)

      {result, worker_pid}
    end)
  end

  defp cancellation_result(message_id, fallback_result) when is_integer(message_id) do
    case read_generation_message_status(message_id) do
      {:ok, :canceled} ->
        finish_canceled_generation(message_id)
        :ok

      {:ok, :generating} ->
        {:error, {:cancellation_not_persisted, fallback_result}}

      {:ok, _terminal_status} ->
        :not_found

      :not_found ->
        :not_found

      {:error, reason} ->
        {:error, {:cancellation_status_unavailable, reason}}
    end
  end

  defp persist_cancel_fallback(message_id) when is_integer(message_id) do
    QueueCoordinator.cancel_generation(message_id, error_detail: nil)
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp read_generation_message_status(message_id) when is_integer(message_id) do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.select([:id, :status])
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %ChatMessage{status: status}} -> {:ok, status}
      {:ok, nil} -> :not_found
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish_canceled_generation(message_id) when is_integer(message_id) do
    NotificationsDispatcher.notify_generation_finished(message_id, :canceled)
    :ok
  end

  defp cancel_active_worker(nil, _message_id), do: {:error, :worker_not_found}

  defp cancel_active_worker(worker_pid, message_id) when is_pid(worker_pid) do
    case Worker.cancel_and_wait(worker_pid, @cancel_wait_timeout_ms) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning(
          "Generation worker cancellation persistence failed; using durable fallback " <>
            "message_id=#{message_id} reason=#{inspect(reason)}"
        )

        error
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Generation worker cancellation did not complete; using durable fallback " <>
          "message_id=#{message_id} reason=#{inspect(reason)}"
      )

      {:error, reason}
  end

  def queue_changed(message_id) when is_integer(message_id) do
    case generation_worker_pid(message_id) do
      pid when is_pid(pid) ->
        Worker.queue_changed(pid)
        :ok

      nil ->
        _ = recover_orphaned_generations_async()
        :ok
    end
  end

  def queue_changed(_message_id), do: :ok

  def cancel_for_chat(chat_id), do: cancel_for_chat(chat_id, [])

  defp cancel_for_chat(chat_id, opts) do
    orphan_exception_message_ids = Keyword.get(opts, :orphan_exception_message_ids, [])

    with {:ok, active_message_ids} <-
           cancel_active_workers_for_chat(chat_id,
             except_message_ids: orphan_exception_message_ids
           ),
         :ok <- cancel_descendant_generations_for_chat(chat_id) do
      # A generation left without a worker died on its own, so it fails rather than cancels.
      terminate_orphaned_generating_messages_for_chat(
        chat_id,
        Enum.uniq(active_message_ids ++ orphan_exception_message_ids),
        :error
      )
    end
  end

  defp cancel_active_workers_for_chat(chat_id, opts \\ [])

  defp cancel_active_workers_for_chat(chat_id, opts)
       when is_integer(chat_id) and is_list(opts) do
    message_ids = active_generation_message_ids_for_chat(chat_id)

    except_message_ids =
      opts
      |> Keyword.get(:except_message_ids, [])
      |> MapSet.new()

    results =
      message_ids
      |> Enum.reject(&MapSet.member?(except_message_ids, &1))
      |> Enum.map(fn message_id -> {message_id, durable_cancel_and_signal(message_id)} end)

    Enum.each(results, fn
      {_message_id, {_result, worker_pid}} when is_pid(worker_pid) ->
        await_worker_stopped(worker_pid)

      _other ->
        :ok
    end)

    case cancellation_failure(results) do
      nil -> {:ok, Enum.filter(message_ids, &generating_message?/1)}
      {message_id, reason} -> {:error, {:generation_cancel_failed, message_id, reason}}
    end
  end

  defp cancel_active_workers_for_chat(_chat_id, _opts), do: {:ok, []}

  defp cancellation_failure(results) when is_list(results) do
    Enum.find_value(results, fn
      {message_id, {{:error, reason}, _worker_pid}} -> {message_id, reason}
      {message_id, {:error, reason}} -> {message_id, reason}
      {_message_id, {result, _worker_pid}} when result in [:ok, :not_found] -> nil
      {message_id, other} -> {message_id, {:unexpected_cancel_result, other}}
    end)
  end

  defp cancel_descendant_generations_for_message(
         message_id,
         opts,
         known_child_ids,
         known_followup_message_ids
       ) do
    # Include children created while cancellation was waiting for the worker.
    child_ids =
      Enum.uniq(known_child_ids ++ subagent_root_chat_ids_for_message(message_id, opts))

    descendant_chat_ids =
      do_subagent_descendant_chat_ids(
        child_ids,
        MapSet.new(),
        child_ids,
        Keyword.get(opts, :include_background_tasks?, false)
      )

    followup_message_ids =
      Enum.uniq(
        known_followup_message_ids ++
          followup_subagent_message_ids_for_message(message_id, opts)
      )

    with :ok <- cancel_generations_for_descendant_chats(descendant_chat_ids) do
      cancel_followup_subagent_messages(followup_message_ids, descendant_chat_ids, opts)
    end
  end

  defp cancel_followup_subagent_messages([], _already_canceled_chat_ids, _opts), do: :ok

  defp cancel_followup_subagent_messages(followup_message_ids, already_canceled_chat_ids, opts) do
    canceled_chat_set = MapSet.new(already_canceled_chat_ids)
    visited = Keyword.get(opts, :visited_message_ids, MapSet.new())

    targets =
      followup_message_ids
      |> Enum.reject(&MapSet.member?(visited, &1))
      |> then(fn ids ->
        if ids == [] do
          []
        else
          ChatMessage
          |> Ash.Query.filter(id in ^ids)
          |> Ash.Query.select([:id, :chat_id])
          |> Ash.read!(authorize?: false)
          |> Enum.reject(&MapSet.member?(canceled_chat_set, &1.chat_id))
          |> Enum.map(& &1.id)
        end
      end)

    Enum.reduce_while(targets, :ok, fn target_message_id, :ok ->
      case cancel_generation(target_message_id, opts) do
        result when result in [:ok, :not_found] -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp subagent_root_chat_ids_for_message(message_id, opts) do
    case message_chat_id(message_id) do
      chat_id when is_integer(chat_id) ->
        Chat
        |> Ash.Query.filter(
          parent_chat_id == ^chat_id and subagent == true and owner_id == parent_chat.owner_id and
            (parent_message_id == ^message_id or
               parent_tool_call_item.chat_message_step.chat_message_id == ^message_id)
        )
        |> Ash.Query.select([:id])
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)
        |> exclude_background_subagent_roots([chat_id], opts)

      _other ->
        []
    end
  end

  defp followup_subagent_message_ids_for_message(message_id, opts)
       when is_integer(message_id) and is_list(opts) do
    include_background? = Keyword.get(opts, :include_background_tasks?, false)

    case message_chat_id(message_id) do
      parent_chat_id when is_integer(parent_chat_id) ->
        step_ids =
          ChatMessageStep
          |> Ash.Query.filter(chat_message_id == ^message_id)
          |> Ash.Query.select([:id])
          |> Ash.read!(authorize?: false)
          |> Enum.map(& &1.id)

        tool_call_item_ids =
          if step_ids == [] do
            []
          else
            ChatMessageItem
            |> Ash.Query.filter(type == :tool_call and chat_message_step_id in ^step_ids)
            |> Ash.Query.select([:id])
            |> Ash.read!(authorize?: false)
            |> Enum.map(& &1.id)
          end

        candidates =
          cond do
            include_background? and tool_call_item_ids == [] ->
              ChatMessage
              |> Ash.Query.filter(
                status == :generating and lifecycle_parent_message_id == ^message_id
              )
              |> Ash.Query.select([:id, :chat_id])
              |> Ash.read!(authorize?: false)

            include_background? ->
              ChatMessage
              |> Ash.Query.filter(
                status == :generating and
                  (lifecycle_parent_message_id == ^message_id or
                     source_tool_call_item_id in ^tool_call_item_ids)
              )
              |> Ash.Query.select([:id, :chat_id])
              |> Ash.read!(authorize?: false)

            tool_call_item_ids == [] ->
              []

            true ->
              ChatMessage
              |> Ash.Query.filter(
                status == :generating and is_nil(lifecycle_parent_message_id) and
                  source_tool_call_item_id in ^tool_call_item_ids
              )
              |> Ash.Query.select([:id, :chat_id])
              |> Ash.read!(authorize?: false)
          end

        candidate_chat_ids =
          candidates
          |> Enum.map(& &1.chat_id)
          |> Enum.filter(&is_integer/1)
          |> Enum.uniq()

        if candidate_chat_ids == [] do
          []
        else
          allowed_chat_ids =
            Chat
            |> Ash.Query.filter(
              id in ^candidate_chat_ids and parent_chat_id == ^parent_chat_id and subagent == true and
                owner_id == parent_chat.owner_id
            )
            |> Ash.Query.select([:id])
            |> Ash.read!(authorize?: false)
            |> MapSet.new(& &1.id)

          candidates
          |> Enum.filter(&MapSet.member?(allowed_chat_ids, &1.chat_id))
          |> Enum.map(& &1.id)
          |> Enum.uniq()
        end

      _other ->
        []
    end
  end

  defp cancel_descendant_generations_for_chat(chat_id, opts \\ [])

  defp cancel_descendant_generations_for_chat(chat_id, opts)
       when is_integer(chat_id) and is_list(opts) do
    chat_id
    |> subagent_descendant_chat_ids(opts)
    |> cancel_generations_for_descendant_chats()
  end

  defp cancel_descendant_generations_for_chat(_chat_id, _opts), do: :ok

  defp cancel_generations_for_descendant_chats(chat_ids) do
    Enum.reduce_while(chat_ids, :ok, fn descendant_chat_id, :ok ->
      with {:ok, active_message_ids} <- cancel_active_workers_for_chat(descendant_chat_id),
           :ok <-
             terminate_orphaned_generating_messages_for_chat(
               descendant_chat_id,
               active_message_ids,
               :canceled
             ) do
        {:cont, :ok}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp terminate_orphaned_generating_messages_for_chat(
         chat_id,
         except_message_ids,
         terminal_status
       )
       when is_integer(chat_id) and is_list(except_message_ids) and
              terminal_status in [:canceled, :error] do
    except_message_ids = MapSet.new(except_message_ids)

    ChatMessage
    |> Ash.Query.filter(chat_id == ^chat_id and status == :generating)
    |> Ash.Query.select([:id])
    |> Ash.read!(authorize?: false)
    |> Enum.reject(&MapSet.member?(except_message_ids, &1.id))
    |> Enum.reduce_while(:ok, fn message, :ok ->
      case terminate_orphaned_generation(message.id, terminal_status) do
        :canceled ->
          finish_canceled_generation(message.id)
          {:cont, :ok}

        result when result in [:failed, :not_generating, :not_found] ->
          {:cont, :ok}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp terminate_orphaned_generation(message_id, :canceled) do
    QueueCoordinator.cancel_generation(message_id, error_detail: @orphaned_generation_error)
  end

  defp terminate_orphaned_generation(message_id, :error) do
    QueueCoordinator.fail_generation(message_id, error_detail: @orphaned_generation_error)
  end

  defp message_chat_id(message_id) when is_integer(message_id) do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.select([:id, :chat_id])
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
    |> case do
      %ChatMessage{chat_id: chat_id} when is_integer(chat_id) -> chat_id
      _other -> nil
    end
  end

  defp subagent_descendant_chat_ids(chat_id, opts) when is_integer(chat_id) and is_list(opts) do
    include_background_tasks? = Keyword.get(opts, :include_background_tasks?, false)

    do_subagent_descendant_chat_ids(
      [chat_id],
      MapSet.new(),
      [],
      include_background_tasks?
    )
  end

  defp do_subagent_descendant_chat_ids([], _visited, acc, _include_background_tasks?),
    do: Enum.reverse(acc)

  defp do_subagent_descendant_chat_ids(
         parent_ids,
         visited,
         acc,
         include_background_tasks?
       ) do
    parent_ids =
      parent_ids
      |> Enum.filter(&is_integer/1)
      |> Enum.reject(&MapSet.member?(visited, &1))
      |> Enum.uniq()

    if parent_ids == [] do
      Enum.reverse(acc)
    else
      child_ids =
        Chat
        |> Ash.Query.filter(
          parent_chat_id in ^parent_ids and subagent == true and owner_id == parent_chat.owner_id
        )
        |> Ash.Query.select([:id])
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)
        |> Enum.filter(&is_integer/1)
        |> Enum.reject(&MapSet.member?(visited, &1))
        |> Enum.uniq()

      child_ids =
        if include_background_tasks? do
          child_ids
        else
          background_roots = active_background_subagent_root_chat_ids(parent_ids)
          Enum.reject(child_ids, &MapSet.member?(background_roots, &1))
        end

      visited = Enum.reduce(parent_ids, visited, &MapSet.put(&2, &1))

      do_subagent_descendant_chat_ids(
        child_ids,
        visited,
        child_ids ++ acc,
        include_background_tasks?
      )
    end
  end

  defp exclude_background_subagent_roots(child_ids, parent_ids, opts) do
    if Keyword.get(opts, :include_background_tasks?, false) do
      child_ids
    else
      background_roots = active_background_subagent_root_chat_ids(parent_ids)
      Enum.reject(child_ids, &MapSet.member?(background_roots, &1))
    end
  end

  defp active_background_subagent_root_chat_ids(parent_chat_ids) when is_list(parent_chat_ids) do
    if Code.ensure_loaded?(IntellectualClub.BackgroundTasks) and
         function_exported?(
           IntellectualClub.BackgroundTasks,
           :active_subagent_root_chat_ids,
           1
         ) do
      case apply(IntellectualClub.BackgroundTasks, :active_subagent_root_chat_ids, [
             parent_chat_ids
           ]) do
        %MapSet{} = ids -> ids
        ids when is_list(ids) -> MapSet.new(ids)
        _other -> MapSet.new()
      end
    else
      MapSet.new()
    end
  rescue
    exception ->
      Logger.warning(
        "Failed to load active background subagent roots: #{Exception.message(exception)}"
      )

      MapSet.new()
  end

  # A unique message key fences each Worker without reserving the whole chat.
  defp local_generation_candidates_for_chat(chat_id) do
    Registry.select(IntellectualClub.Generation.Registry, [
      {
        {{:message, :"$1"}, :"$2", %{chat_id: chat_id, owner_id: :"$3"}},
        [{:is_integer, :"$1"}, {:is_pid, :"$2"}, {:is_integer, :"$3"}],
        [%{chat_id: chat_id, message_id: :"$1", owner_id: :"$3"}]
      }
    ])
  end

  defp active_generation_message_ids_for_chat(chat_id) when is_integer(chat_id) do
    local_message_ids =
      chat_id
      |> local_generation_candidates_for_chat()
      |> Enum.map(& &1.message_id)

    global_message_ids =
      ChatMessage
      |> Ash.Query.filter(
        chat_id == ^chat_id and
          (status == :generating or not is_nil(generation_fence_token))
      )
      |> Ash.Query.select([:id])
      |> Ash.read!(authorize?: false)
      |> Enum.flat_map(fn message ->
        if is_pid(generation_worker_pid(message.id)), do: [message.id], else: []
      end)

    Enum.uniq(local_message_ids ++ global_message_ids)
  end

  defp await_worker_stopped(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @cancel_wait_timeout_ms ->
        Process.demonitor(ref, [:flush])
        :timeout
    end
  end

  @doc "Reads runtime state on demand from the owning Worker."
  def get_generation_state(message_id), do: poll_generation(message_id)

  def poll_generation(message_id, cursor \\ %{}, opts \\ []) when is_integer(message_id) do
    case generation_worker_pid(message_id) do
      pid when is_pid(pid) ->
        try do
          case Worker.poll(pid, cursor, opts) do
            %{phase: :initializing} = reply -> {:busy, reply}
            reply -> {:ok, reply}
          end
        catch
          :exit, {:noproc, _} when node(pid) == node() -> :not_found
          :exit, _ -> {:busy, %{status: :generating, phase: :initializing, step: nil}}
        end

      nil ->
        :not_found
    end
  end

  defp start_worker(context, %Lease{} = lease) when is_map(context) do
    spec = %{
      id: {Worker, context.message_id},
      start: {Worker, :start_link, [%{context: context, lease: lease, lease_owner: self()}]},
      restart: :temporary
    }

    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, _pid} ->
        {:ok, context}

      {:error, {:already_started, _pid}} ->
        {:error, :already_running}

      {:error, {:already_running, _pid}} ->
        {:error, :already_running}

      other ->
        other
    end
  end

  defp replace_steps_for_retry_with_fence(
         %Lease{} = lease,
         message_id,
         step_sequence,
         request_payload,
         steering_specs,
         request_context
       )
       when is_integer(message_id) and is_integer(step_sequence) and is_map(request_payload) and
              is_list(steering_specs) do
    case Lease.with_fence(
           lease,
           fn operation ->
             Persistence.replace_steps_for_retry!(
               message_id,
               step_sequence,
               request_payload,
               steering_specs,
               operation,
               request_context: request_context,
               return_request?: true,
               lease: lease
             )
           end,
           with_lock_scope: fn callback ->
             with_retry_cleanup(message_id, step_sequence, callback)
           end
         ) do
      {:ok, %{step: _step} = replacement} -> {:ok, replacement}
      {:error, _reason} = error -> error
      _other -> {:error, :retry_failed}
    end
  end

  defp claim_retry_and_replace_steps(
         %Lease{} = lease,
         chat_id,
         allowed_statuses,
         message_id,
         step_sequence,
         request_payload,
         steering_specs,
         request_context
       )
       when is_integer(chat_id) and is_list(allowed_statuses) and is_integer(message_id) and
              is_integer(step_sequence) and is_map(request_payload) and
              is_list(steering_specs) do
    case Lease.claim_and_run_with_chat(
           lease,
           chat_id,
           allowed_statuses,
           fn operation, fenced ->
             step_id =
               Persistence.replace_steps_for_retry!(
                 message_id,
                 step_sequence,
                 request_payload,
                 steering_specs,
                 operation,
                 request_context: request_context,
                 return_request?: true,
                 lease: fenced
               )

             :ok = RecoveryGate.reset!(message_id, %User{id: request_context.owner_id})
             step_id
           end,
           with_lock_scope: fn callback ->
             with_retry_cleanup(message_id, step_sequence, callback)
           end
         ) do
      {:ok, {%Lease{} = fenced, %{step: _step} = replacement}} ->
        {:ok, {fenced, replacement}}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :retry_failed}
    end
  end

  defp with_retry_cleanup(message_id, from_sequence, callback) do
    # Context already authorized the retry. The capability exists only inside
    # this SQL transaction body, before its row fences, never around manager RPCs.
    case Ash.get(ChatMessage, message_id, authorize?: false) do
      {:ok, %ChatMessage{} = message} ->
        actor = %User{id: message.owner_id}

        IntellectualClub.Chat.LinkedForkCleanup.with_scope(
          {:steps, message_id, from_sequence},
          actor,
          fn operation ->
            steps =
              IntellectualClub.Chat.LinkedForkCleanup.retry_steps!(
                operation,
                message_id,
                from_sequence,
                actor
              )

            if Enum.any?(steps, &(&1.sequence == from_sequence)) do
              callback.(operation)
            else
              {:error, :retry_step_not_found}
            end
          end
        )

      _other ->
        {:error, :not_found}
    end
  rescue
    # The scope includes the mutation callback: never turn a post-write exception
    # into an ordinary return value that could commit an already-written fence.
    error in ArgumentError -> Ash.DataLayer.rollback(ChatMessage, error)
  end

  defp prepare_retry_steering(context, steering_specs)
       when is_map(context) and is_list(steering_specs) do
    request_payload = Map.get(context, :request_payload) || %{}

    trailing =
      Enum.filter(steering_specs, fn spec ->
        Map.get(spec, :placement) == :after_response
      end)

    if trailing == [] do
      {:ok, request_payload, steering_specs}
    else
      adapter =
        Map.get(context, :adapter_module) ||
          IntellectualClub.Llm.Providers.Common.Registry.fetch_or_missing(
            Map.get(context, :provider_type)
          )

      injected = adapter.inject_steering(request_payload, trailing, context)

      with {:ok, raw_request} <- steering_raw_request(injected) do
        restored_specs =
          Enum.map(steering_specs, fn spec ->
            case Map.get(spec, :placement) do
              :after_response ->
                spec
                |> Map.new()
                |> Map.put(:placement, :before_response)

              _other ->
                spec
            end
          end)

        {:ok, raw_request, restored_specs}
      end
    end
  rescue
    exception -> {:error, {:steering_retry_failed, exception}}
  catch
    kind, reason -> {:error, {:steering_retry_failed, {kind, reason}}}
  end

  defp steering_raw_request(%{raw_request: %{} = raw_request}), do: {:ok, raw_request}
  defp steering_raw_request({:ok, value}), do: steering_raw_request(value)
  defp steering_raw_request(other), do: {:error, {:invalid_steering_request, other}}
end
