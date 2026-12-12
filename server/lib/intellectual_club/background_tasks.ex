defmodule IntellectualClub.BackgroundTasks do
  @moduledoc """
  Ash domain and service API for durable background tool execution.

  Launch calls persist an envelope before starting work. The source tool-call
  reference makes launch idempotent across generation recovery. Adapters own
  backend-specific execution and recovery decisions, while this module owns
  authorization, lifecycle state, output cursors, and supervision.
  """

  use Ash.Domain

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.BackgroundTaskEvent
  alias IntellectualClub.BackgroundTasks.Registry, as: AdapterRegistry
  alias IntellectualClub.BackgroundTasks.Supervisor, as: TaskSupervisor
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Generation.Lease
  alias IntellectualClub.Outlets.Runtime, as: OutletRuntime
  alias IntellectualClub.Repo
  alias IntellectualClub.Secrets.DriverSecrets
  alias IntellectualClub.Tools.Drivers.{Outlet, Ssh}
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.ToolInstance

  require Ash.Query
  require Logger

  @active_statuses [:queued, :running]
  @terminal_statuses [:completed, :failed, :canceled]
  @event_page_size 500
  @event_page_max_bytes 48_000
  @maintenance_retry_limit 12
  @wait_poll_interval_ms 250

  resources do
    resource(BackgroundTask)
    resource(BackgroundTaskEvent)
  end

  @spec start_tool(ToolInstance.t(), String.t(), map(), ExecutionContext.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def start_tool(
        %ToolInstance{} = tool_instance,
        target_function,
        args,
        %ExecutionContext{} = context
      )
      when is_binary(target_function) and is_map(args) do
    adapter = adapter_for_tool(tool_instance)
    kind = kind_for_tool(tool_instance, target_function)

    start_envelope(tool_instance, target_function, args, context,
      adapter: adapter,
      kind: kind
    )
  end

  @spec start_fork(ToolInstance.t(), String.t(), String.t(), ExecutionContext.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def start_fork(%ToolInstance{} = tool_instance, brief, prompt, %ExecutionContext{} = context)
      when is_binary(brief) and is_binary(prompt) do
    start_envelope(tool_instance, "fork", %{"brief" => brief, "prompt" => prompt}, context,
      adapter: "fork",
      kind: "fork"
    )
  end

  @spec start_spawn(ToolInstance.t(), String.t(), String.t(), ExecutionContext.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def start_spawn(
        %ToolInstance{} = tool_instance,
        brief,
        prompt,
        %ExecutionContext{} = context
      )
      when is_binary(brief) and is_binary(prompt) do
    start_envelope(
      tool_instance,
      "spawn",
      %{"brief" => brief, "prompt" => prompt},
      context,
      adapter: "spawn",
      kind: "spawn"
    )
  end

  @spec snapshot(Ecto.UUID.t(), String.t() | integer() | nil, pos_integer()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def snapshot(task_id, cursor, owner_id)
      when is_binary(task_id) and is_integer(owner_id) and owner_id > 0 do
    actor = actor(owner_id)

    # A runner can reply after the source was deleted. Never publish its output
    # using the envelope we read before the external call.
    with {:ok, task} <- fetch_owned(task_id, actor),
         adapter_snapshot = reconcile_adapter_snapshot(task, cursor),
         {:ok, task} <- fetch_owned(task_id, actor),
         {:ok, events, has_more_progress?} <- list_events(task.id, cursor, actor) do
      base = snapshot_map(task, cursor, events, has_more_progress?)
      {:ok, merge_adapter_snapshot(base, adapter_snapshot)}
    end
  end

  def snapshot(_task_id, _cursor, _owner_id), do: {:error, :not_found}

  @doc "Waits for all (default) or any owned tasks to finish, returning all statuses on exit."
  @spec wait([Ecto.UUID.t()], pos_integer(), non_neg_integer() | :infinity, :all | :any) ::
          {:ok, map()} | {:error, term()}
  def wait(task_ids, owner_id, timeout_ms \\ :infinity, wait_mode \\ :all)
      when is_list(task_ids) and is_integer(owner_id) and owner_id > 0 and
             (timeout_ms == :infinity or (is_integer(timeout_ms) and timeout_ms >= 0)) and
             wait_mode in [:all, :any] do
    deadline =
      if timeout_ms == :infinity,
        do: :infinity,
        else: System.monotonic_time(:millisecond) + timeout_ms

    do_wait(Enum.uniq(task_ids), actor(owner_id), deadline, wait_mode)
  end

  defp do_wait(task_ids, actor, deadline, wait_mode) do
    query =
      BackgroundTask
      |> Ash.Query.filter(id in ^task_ids)
      |> Ash.Query.select([:id, :status])

    with {:ok, tasks} <- Ash.read(query, actor: actor) do
      if length(tasks) != length(task_ids) do
        {:error, :not_found}
      else
        tasks_by_id = Map.new(tasks, &{&1.id, &1})

        finished? =
          case wait_mode do
            :all -> Enum.all?(tasks, &(&1.status in @terminal_statuses))
            :any -> Enum.any?(tasks, &(&1.status in @terminal_statuses))
          end

        remaining_ms =
          if deadline == :infinity,
            do: @wait_poll_interval_ms,
            else: Kernel.max(deadline - System.monotonic_time(:millisecond), 0)

        if finished? or remaining_ms == 0 do
          statuses =
            Enum.map(task_ids, fn task_id ->
              %{
                "background_task_id" => task_id,
                "status" => Atom.to_string(Map.fetch!(tasks_by_id, task_id).status)
              }
            end)

          {:ok, %{"background_tasks" => statuses, "timed_out" => not finished?}}
        else
          IntellectualClub.Generation.ToolExecution.interruptible(fn ->
            Process.sleep(Kernel.min(remaining_ms, @wait_poll_interval_ms))
          end)

          do_wait(task_ids, actor, deadline, wait_mode)
        end
      end
    end
  end

  @spec cancel(Ecto.UUID.t(), pos_integer(), String.t() | integer() | nil) ::
          {:ok, map()} | {:error, :not_found | term()}
  def cancel(task_id, owner_id, cursor \\ nil)

  def cancel(task_id, owner_id, cursor)
      when is_binary(task_id) and is_integer(owner_id) and owner_id > 0 do
    actor = actor(owner_id)

    with {:ok, %BackgroundTask{} = task} <- fetch_owned(task_id, actor) do
      if task.status in @terminal_statuses do
        snapshot(task.id, cursor, owner_id)
      else
        with :ok <- cancel_active_task(task) do
          snapshot(task.id, cursor, owner_id)
        end
      end
    end
  end

  def cancel(_task_id, _owner_id, _cursor), do: {:error, :not_found}

  @doc false
  @spec request_cancel_for_lifecycle_message!(pos_integer()) :: [Ecto.UUID.t()]
  def request_cancel_for_lifecycle_message!(message_id)
      when is_integer(message_id) and message_id > 0 do
    case Ash.transaction(BackgroundTask, fn ->
           BackgroundTask
           |> Ash.Query.filter(
             (lifecycle_message_id == ^message_id or
                (is_nil(lifecycle_message_id) and source_message_id == ^message_id)) and
               status in ^@active_statuses
           )
           |> Ash.Query.sort(id: :asc)
           |> Ash.Query.lock("FOR NO KEY UPDATE")
           |> Ash.read!(authorize?: false)
           |> Enum.map(fn task ->
             if task.cancel_requested == true do
               task.id
             else
               case update_task(task, %{cancel_requested: true}, actor(task.owner_id)) do
                 {:ok, %BackgroundTask{} = requested} ->
                   requested.id

                 {:error, reason} ->
                   raise "Failed to request background cancellation: #{inspect(reason)}"
               end
             end
           end)
         end) do
      {:ok, task_ids} ->
        task_ids

      {:error, reason} ->
        raise "Failed to scope background tasks to generation: #{inspect(reason)}"
    end
  end

  def request_cancel_for_lifecycle_message!(_message_id), do: []

  @doc false
  @spec cancel_for_lifecycle_message_async(pos_integer()) :: :ok
  def cancel_for_lifecycle_message_async(message_id)
      when is_integer(message_id) and message_id > 0 do
    _ = start_maintenance_task(fn -> cancel_active_tasks_for_lifecycle_message(message_id) end)
    :ok
  end

  def cancel_for_lifecycle_message_async(_message_id), do: :ok

  @doc "Builds a payload-free cancellation reference while deletion holds the task lock."
  @spec deletion_cancel_ref(BackgroundTask.t()) :: BackgroundTask.t()
  def deletion_cancel_ref(%BackgroundTask{} = task) do
    %BackgroundTask{
      id: task.id,
      adapter: task.adapter,
      owner_id: task.owner_id,
      tool_instance_id: task.tool_instance_id,
      target_chat_id: task.target_chat_id,
      source_tool_call_item_id: task.source_tool_call_item_id,
      runner_ref:
        Map.take(
          task.runner_ref || %{},
          ~w(runner_id runner_session_id fork_message_id
          fork_generation_message_id spawn_prompt_message_id spawn_message_id spawn_generation_message_id)
        )
    }
  end

  @doc "Best-effort cancellation after committed deletion; never recreate the envelope."
  @spec cancel_deleted_task(BackgroundTask.t()) :: :ok
  def cancel_deleted_task(%BackgroundTask{} = ref) do
    # SSH registers the channel closer on the execution process we are about to stop.
    if ref.adapter == "ssh", do: Ssh.cancel_background_command(ref.id)
    TaskSupervisor.discard_task(ref.id)

    case ref.adapter do
      "outlet" -> Outlet.cancel_deleted_background(ref)
      legacy when legacy in ["fork", "spawn"] -> cancel_adapter(ref)
      _other -> :ok
    end

    :ok
  end

  @doc "Returns an owned task record for adapter integrations."
  @spec get(Ecto.UUID.t(), pos_integer()) :: {:ok, BackgroundTask.t()} | {:error, :not_found}
  def get(task_id, owner_id)
      when is_binary(task_id) and is_integer(owner_id) and owner_id > 0 do
    fetch_owned(task_id, actor(owner_id))
  end

  def get(_task_id, _owner_id), do: {:error, :not_found}

  @doc "Updates backend-specific references without bypassing task ownership policies."
  @spec update_runner_ref(BackgroundTask.t() | Ecto.UUID.t(), map()) ::
          {:ok, BackgroundTask.t()} | {:error, term()}
  def update_runner_ref(task_or_id, runner_ref) when is_map(runner_ref) do
    with {:ok, task} <- resolve_internal_task(task_or_id) do
      update_task(task, %{runner_ref: normalize_json(runner_ref)}, actor(task.owner_id))
    end
  end

  @doc false
  @spec with_active_task_authority(BackgroundTask.t(), ExecutionContext.t(), (-> result)) ::
          result | {:error, term()}
        when result: term()
  def with_active_task_authority(
        %BackgroundTask{id: task_id},
        %ExecutionContext{} = context,
        fun
      )
      when is_binary(task_id) and is_function(fun, 0) do
    do_with_active_task_authority(task_id, context, fun, 0)
  end

  def with_active_task_authority(_task, _context, _fun),
    do: {:error, :invalid_background_task}

  defp do_with_active_task_authority(task_id, context, fun, attempt) do
    with {:ok, observed} <- fetch_internal(task_id),
         lifecycle_message_id when is_integer(lifecycle_message_id) <-
           lifecycle_generation_message_id(observed),
         %ChatMessage{chat_id: lifecycle_chat_id} <-
           ChatMessage
           |> Ash.Query.filter(id == ^lifecycle_message_id)
           |> Ash.Query.select([:id, :chat_id])
           |> Ash.read_one!(authorize?: false) do
      case Ash.transaction([Chat, ChatMessage, BackgroundTask], fn ->
             # Match generation/cancel lock ordering, including the parent-chat FK
             # checked when a background fork creates its child chat.
             lock_authority_chats!([observed.source_chat_id, lifecycle_chat_id])
             lifecycle_message = lock_lifecycle_message(lifecycle_message_id)

             current =
               lock_background_task(task_id,
                 select: [
                   :id,
                   :status,
                   :cancel_requested,
                   :owner_id,
                   :source_chat_id,
                   :source_message_id,
                   :lifecycle_message_id,
                   :source_step_id,
                   :source_tool_call_item_id
                 ]
               )

             current_lifecycle_message_id = lifecycle_generation_message_id(current)

             case {lifecycle_message, current} do
               {_message, %BackgroundTask{}}
               when current_lifecycle_message_id != lifecycle_message_id ->
                 {:retry_lifecycle, current_lifecycle_message_id}

               {%ChatMessage{role: :assistant, status: :generating},
                %BackgroundTask{status: status, cancel_requested: cancel_requested}}
               when status in @active_statuses and cancel_requested != true ->
                 if task_authorizes_context?(current, context) do
                   fun.()
                 else
                   Repo.rollback(:background_task_context_mismatch)
                 end

               {%ChatMessage{}, %BackgroundTask{}} ->
                 Repo.rollback(:lifecycle_generation_inactive)

               {nil, %BackgroundTask{}} ->
                 Repo.rollback(:lifecycle_generation_missing)

               {_lifecycle_message, %BackgroundTask{}} ->
                 Repo.rollback(:background_task_inactive)

               {_lifecycle_message, nil} ->
                 Repo.rollback(:background_task_not_found)
             end
           end) do
        {:ok, {:retry_lifecycle, message_id}}
        when is_integer(message_id) and attempt < 2 ->
          do_with_active_task_authority(task_id, context, fun, attempt + 1)

        {:ok, {:retry_lifecycle, _message_id}} ->
          {:error, :background_task_lifecycle_unstable}

        {:ok, result} ->
          result

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, reason} -> {:error, reason}
      _other -> {:error, :lifecycle_generation_missing}
    end
  end

  defp lock_authority_chats!(chat_ids) do
    ids = chat_ids |> Enum.filter(&is_integer/1) |> Enum.uniq() |> Enum.sort()

    chats =
      Chat
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id])
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.lock("FOR NO KEY UPDATE")
      |> Ash.read!(authorize?: false)

    if length(chats) != length(ids), do: Repo.rollback(:lifecycle_generation_missing)
    :ok
  end

  defp task_authorizes_context?(%BackgroundTask{} = task, %ExecutionContext{} = context) do
    task.owner_id == context.owner_id and
      task.source_chat_id == context.chat_id and
      task.source_message_id == (context.assistant_message_id || context.message_id) and
      task.source_step_id == context.step_id and
      task.source_tool_call_item_id == context.tool_call_item_id
  end

  @doc "Associates a detached fork envelope with its root child chat."
  @spec set_target_chat(BackgroundTask.t() | Ecto.UUID.t(), pos_integer()) ::
          {:ok, BackgroundTask.t()} | {:error, term()}
  def set_target_chat(task_or_id, chat_id) when is_integer(chat_id) and chat_id > 0 do
    with {:ok, task} <- resolve_internal_task(task_or_id) do
      update_task(task, %{target_chat_id: chat_id}, actor(task.owner_id))
    end
  end

  @doc false
  @spec set_fork_reference(BackgroundTask.t() | Ecto.UUID.t(), map()) ::
          {:ok, BackgroundTask.t()} | {:error, term()}
  def set_fork_reference(task_or_id, reference) when is_map(reference) do
    case set_subagent_reference(task_or_id, Map.put(reference, :primitive, :fork)) do
      {:error, :invalid_subagent_reference} -> {:error, :invalid_fork_reference}
      result -> result
    end
  end

  @doc "Associates a detached subagent envelope with its prepared child generation."
  @spec set_subagent_reference(BackgroundTask.t() | Ecto.UUID.t(), map()) ::
          {:ok, BackgroundTask.t()} | {:error, term()}
  def set_subagent_reference(task_or_id, reference) when is_map(reference) do
    with {:ok, task} <- resolve_internal_task(task_or_id),
         chat_id when is_integer(chat_id) and chat_id > 0 <-
           reference_value(reference, :chat_id),
         message_id when is_integer(message_id) and message_id > 0 <-
           reference_value(reference, :message_id),
         generation_message_id
         when is_integer(generation_message_id) and
                generation_message_id > 0 <-
           reference_value(reference, :generation_message_id),
         {:ok, reference_attrs} <-
           subagent_reference_attrs(task, reference, chat_id, message_id, generation_message_id) do
      runner_ref =
        task.runner_ref
        |> case do
          %{} = refs -> normalize_json(refs)
          _other -> %{}
        end
        |> Map.merge(reference_attrs)

      update_task(task, %{target_chat_id: chat_id, runner_ref: runner_ref}, actor(task.owner_id))
    else
      _other -> {:error, :invalid_subagent_reference}
    end
  end

  defp subagent_reference_attrs(task, reference, chat_id, message_id, generation_message_id) do
    primitive =
      reference_value(reference, :primitive) || Map.get(task, :kind) || Map.get(task, :adapter)

    case to_string(primitive) do
      "fork" ->
        {:ok,
         %{
           "fork_chat_id" => chat_id,
           "fork_message_id" => message_id,
           "fork_generation_message_id" => generation_message_id,
           "fork_url" => to_string(reference_value(reference, :url) || "/chats/#{chat_id}")
         }}

      "spawn" ->
        case reference_value(reference, :prompt_message_id) do
          prompt_message_id when is_integer(prompt_message_id) and prompt_message_id > 0 ->
            {:ok,
             %{
               "spawn_chat_id" => chat_id,
               "spawn_prompt_message_id" => prompt_message_id,
               "spawn_message_id" => message_id,
               "spawn_generation_message_id" => generation_message_id,
               "spawn_url" => to_string(reference_value(reference, :url) || "/chats/#{chat_id}")
             }}

          _other ->
            {:error, :invalid_subagent_reference}
        end

      _other ->
        {:error, :invalid_subagent_reference}
    end
  end

  defp reference_value(reference, key) when is_map(reference) and is_atom(key) do
    Map.get(reference, key) || Map.get(reference, Atom.to_string(key))
  end

  @spec active_fork_root_chat_ids(list(integer())) :: MapSet.t(integer())
  def active_fork_root_chat_ids(parent_chat_ids) when is_list(parent_chat_ids) do
    active_subagent_root_chat_ids(parent_chat_ids)
  end

  def active_fork_root_chat_ids(_other), do: MapSet.new()

  @spec active_subagent_root_chat_ids(list(integer())) :: MapSet.t(integer())
  def active_subagent_root_chat_ids(parent_chat_ids) when is_list(parent_chat_ids) do
    parent_chat_ids = parent_chat_ids |> Enum.filter(&is_integer/1) |> Enum.uniq()

    if parent_chat_ids == [] do
      MapSet.new()
    else
      tasks =
        BackgroundTask
        |> Ash.Query.filter(
          kind in ["fork", "spawn"] and status in ^@active_statuses and
            source_chat_id in ^parent_chat_ids and
            (not is_nil(target_chat_id) or not is_nil(source_tool_call_item_id))
        )
        |> Ash.Query.select([:target_chat_id, :source_tool_call_item_id])
        |> Ash.read!(authorize?: false)

      direct_ids =
        tasks
        |> Enum.map(& &1.target_chat_id)
        |> Enum.filter(&is_integer/1)

      missing_source_ids =
        tasks
        |> Enum.filter(&is_nil(&1.target_chat_id))
        |> Enum.map(& &1.source_tool_call_item_id)
        |> Enum.filter(&is_integer/1)

      fallback_ids =
        if missing_source_ids == [] do
          []
        else
          Chat
          |> Ash.Query.filter(
            parent_tool_call_item_id in ^missing_source_ids and
              parent_relation_kind in [:fork, :spawn]
          )
          |> Ash.Query.select([:id])
          |> Ash.read!(authorize?: false)
          |> Enum.map(& &1.id)
        end

      legacy_ids = MapSet.new(direct_ids ++ fallback_ids)
      MapSet.union(legacy_ids, Subagent.active_background_root_chat_ids(parent_chat_ids))
    end
  end

  def active_subagent_root_chat_ids(_other), do: MapSet.new()

  @doc "Appends a cursor-addressable stdout or stderr chunk."
  @spec append_event(BackgroundTask.t() | Ecto.UUID.t(), :stdout | :stderr, binary()) ::
          {:ok, BackgroundTaskEvent.t()} | {:error, term()}
  def append_event(task_or_id, stream, data)
      when stream in [:stdout, :stderr] and is_binary(data) do
    with {:ok, task} <- resolve_internal_task(task_or_id) do
      safe_data = if String.valid?(data), do: data, else: String.replace_invalid(data)
      actor = actor(task.owner_id)

      BackgroundTaskEvent
      |> Ash.Changeset.for_create(
        :append,
        %{
          background_task_id: task.id,
          stream: stream,
          data: safe_data,
          byte_size: byte_size(data)
        },
        actor: actor
      )
      |> Ash.create(actor: actor)
    end
  end

  @doc false
  def fetch_internal(task_id) when is_binary(task_id) do
    case Ash.get(BackgroundTask, task_id, authorize?: false, not_found_error?: false) do
      {:ok, %BackgroundTask{} = task} -> {:ok, task}
      {:ok, nil} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def load_tool_instance(%BackgroundTask{tool_instance_id: tool_instance_id, owner_id: owner_id})
      when is_integer(tool_instance_id) and is_integer(owner_id) do
    case Ash.get(ToolInstance, tool_instance_id, actor: actor(owner_id)) do
      {:ok, %ToolInstance{} = tool_instance} -> DriverSecrets.hydrate(tool_instance)
      _other -> {:error, :tool_instance_not_found}
    end
  end

  def load_tool_instance(_task), do: {:error, :tool_instance_not_found}

  @doc false
  @spec execution_context(BackgroundTask.t()) :: ExecutionContext.t()
  def execution_context(%BackgroundTask{} = task) do
    map = task.execution_context || %{}

    %ExecutionContext{
      owner_id: context_value(map, "owner_id", task.owner_id),
      chat_id: context_value(map, "chat_id"),
      root_chat_id: context_value(map, "root_chat_id"),
      message_id: context_value(map, "message_id"),
      assistant_message_id: context_value(map, "assistant_message_id"),
      step_id: context_value(map, "step_id"),
      generation_fence_token: context_value(map, "generation_fence_token"),
      provider_type: context_value(map, "provider_type"),
      available_file_external_ids: context_value(map, "available_file_external_ids", []),
      available_secret_binding_external_ids:
        context_value(map, "available_secret_binding_external_ids", []),
      tool_call_item_id: context_value(map, "tool_call_item_id"),
      tool_call_created_at: map |> context_value("tool_call_created_at") |> parse_datetime()
    }
  end

  @doc false
  def mark_running(%BackgroundTask{} = task) do
    do_mark_running(task.id, lifecycle_generation_message_id(task), 0)
  end

  defp do_mark_running(task_id, lifecycle_message_id, attempt)
       when is_binary(task_id) and is_integer(lifecycle_message_id) do
    case Ash.transaction([ChatMessage, BackgroundTask], fn ->
           lifecycle_message = lock_lifecycle_message(lifecycle_message_id)
           current = lock_background_task(task_id)
           current_lifecycle_message_id = lifecycle_generation_message_id(current)

           cond do
             is_nil(current) ->
               Repo.rollback(:not_found)

             current_lifecycle_message_id != lifecycle_message_id ->
               {:retry_lifecycle, current_lifecycle_message_id}

             current.status in @terminal_statuses ->
               current

             not lifecycle_generation_active?(lifecycle_message) ->
               update_task!(current, %{
                 status: :canceled,
                 cancel_requested: true,
                 finished_at: DateTime.utc_now()
               })

             current.status == :queued and current.cancel_requested != true ->
               update_task!(current, %{
                 status: :running,
                 started_at: current.started_at || DateTime.utc_now(),
                 error: nil
               })

             true ->
               Repo.rollback(:not_queued)
           end
         end) do
      {:ok, %BackgroundTask{} = current} ->
        {:ok, current}

      {:ok, {:retry_lifecycle, next_message_id}}
      when is_integer(next_message_id) and attempt < 2 ->
        do_mark_running(task_id, next_message_id, attempt + 1)

      {:ok, {:retry_lifecycle, _message_id}} ->
        {:error, :background_task_lifecycle_unstable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_mark_running(_task_id, _lifecycle_message_id, _attempt),
    do: {:error, :lifecycle_generation_missing}

  @doc false
  def mark_running_detached(%BackgroundTask{} = task, refs) when is_map(refs) do
    with {:ok, current} <- fetch_internal(task.id) do
      runner_ref =
        Map.get(refs, "runner_ref")
        |> case do
          %{} = value -> value
          _other -> refs
        end

      attrs = %{runner_ref: normalize_json(runner_ref)}

      attrs =
        case Map.get(refs, "target_chat_id") do
          value when is_integer(value) and value > 0 -> Map.put(attrs, :target_chat_id, value)
          _other -> attrs
        end

      update_task(current, attrs, actor(current.owner_id))
    end
  end

  @doc false
  def mark_completed(%BackgroundTask{} = task, result) do
    transition_nonterminal(task, fn current ->
      update_task(
        current,
        %{
          status: :completed,
          result: execution_result_map(result),
          error: nil,
          finished_at: DateTime.utc_now()
        },
        actor(current.owner_id)
      )
    end)
  end

  @doc false
  def mark_failed(%BackgroundTask{} = task, code, reason, outcome \\ "unknown") do
    transition_nonterminal(task, fn current ->
      update_task(
        current,
        %{
          status: :failed,
          error: error_map(code, reason, outcome),
          finished_at: DateTime.utc_now()
        },
        actor(current.owner_id)
      )
    end)
  end

  @doc false
  def mark_canceled(%BackgroundTask{} = task) do
    transition_nonterminal(task, fn current ->
      update_task(
        current,
        %{
          status: :canceled,
          cancel_requested: true,
          finished_at: DateTime.utc_now()
        },
        actor(current.owner_id)
      )
    end)
  end

  defp transition_nonterminal(%BackgroundTask{} = task, fun) when is_function(fun, 1) do
    case Ash.transaction(BackgroundTask, fn ->
           current =
             BackgroundTask
             |> Ash.Query.filter(id == ^task.id)
             |> Ash.Query.lock("FOR NO KEY UPDATE")
             |> Ash.read_one!(authorize?: false)

           if is_nil(current) do
             {:error, :not_found}
           else
             if current.status in @terminal_statuses, do: {:ok, current}, else: fun.(current)
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp update_task(%BackgroundTask{} = task, attrs, actor) when is_map(attrs) do
    task
    |> Ash.Changeset.for_update(:update_state, attrs, actor: actor)
    |> Ash.update(actor: actor)
  end

  defp update_task!(%BackgroundTask{} = task, attrs) when is_map(attrs) do
    case update_task(task, attrs, actor(task.owner_id)) do
      {:ok, %BackgroundTask{} = updated} -> updated
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp resolve_internal_task(%BackgroundTask{} = task), do: fetch_internal(task.id)
  defp resolve_internal_task(task_id) when is_binary(task_id), do: fetch_internal(task_id)
  defp resolve_internal_task(_other), do: {:error, :not_found}

  defp required_owner_id(%ExecutionContext{owner_id: owner_id})
       when is_integer(owner_id) and owner_id > 0,
       do: {:ok, owner_id}

  defp required_owner_id(_context), do: {:error, :owner_id_required}

  defp adapter_for_tool(%ToolInstance{type: type}) do
    case type |> to_string() |> String.trim() do
      "ssh" -> "ssh"
      "outlet" -> "outlet"
      other -> other
    end
  end

  defp kind_for_tool(%ToolInstance{type: type}, function_name) do
    type = type |> to_string() |> String.trim()

    case {type, function_name} do
      {"ssh", "run_command"} -> "ssh_command"
      {"outlet", _function_name} -> "outlet_function"
      _other -> "#{type}_tool"
    end
  end

  defp serialize_execution_context(%ExecutionContext{} = context) do
    context
    |> Map.from_struct()
    |> Enum.into(%{}, fn {key, value} -> {Atom.to_string(key), normalize_json(value)} end)
  end

  defp execution_result_map(result) do
    result = ExecutionResult.normalize(result)

    payload = %{
      "text" => result.text,
      "raw" => normalize_json(result.raw),
      "media" => normalize_json(result.media),
      "artifacts" => normalize_json(result.artifacts)
    }

    if result.file_references == [],
      do: payload,
      else: Map.put(payload, "file_references", normalize_json(result.file_references))
  end

  defp error_map(code, %{} = reason, outcome) do
    reason = normalize_json(reason)

    %{
      "code" => to_string(Map.get(reason, "code", code)),
      "message" => to_string(Map.get(reason, "message", inspect(reason))),
      "outcome" => to_string(Map.get(reason, "outcome", outcome))
    }
  end

  defp error_map(code, reason, outcome) do
    %{
      "code" => to_string(code),
      "message" => error_message(reason),
      "outcome" => to_string(outcome)
    }
  end

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(reason), do: inspect(reason)

  defp actor(owner_id), do: %User{id: owner_id}

  defp context_value(map, key, default \\ nil) do
    Map.get(map, key, default)
  end

  defp parse_datetime(%DateTime{} = value), do: value

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _other -> nil
    end
  end

  defp parse_datetime(_other), do: nil

  defp normalize_json(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp normalize_json(%_{} = value), do: value |> Map.from_struct() |> normalize_json()

  defp normalize_json(%{} = value) do
    Map.new(value, fn {key, nested} -> {to_string(key), normalize_json(nested)} end)
  end

  defp normalize_json(value) when is_list(value), do: Enum.map(value, &normalize_json/1)

  defp normalize_json(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> normalize_json()

  defp normalize_json(value) when is_boolean(value) or is_nil(value), do: value
  defp normalize_json(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_json(value), do: value

  defp cursor_id(nil), do: 0
  defp cursor_id(value) when is_integer(value) and value >= 0, do: value

  defp cursor_id(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed >= 0 -> parsed
      _other -> 0
    end
  end

  defp cursor_id(_other), do: 0

  defp normalize_cursor(nil), do: nil
  defp normalize_cursor(value) when is_integer(value) and value >= 0, do: Integer.to_string(value)
  defp normalize_cursor(value) when is_binary(value), do: value
  defp normalize_cursor(_other), do: nil

  defp runner_value(task, key) do
    task.runner_ref
    |> case do
      %{} = refs -> Map.get(refs, key, "")
      _other -> ""
    end
    |> to_string()
  end

  defp datetime_iso(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp datetime_iso(_other), do: nil

  @doc "Marks active envelopes tied to an outlet session that was replaced."
  @spec fail_outlet_session(integer(), String.t(), String.t()) :: :ok
  def fail_outlet_session(tool_instance_id, runner_id, runner_session_id)
      when is_integer(tool_instance_id) and is_binary(runner_id) and
             is_binary(runner_session_id) do
    list_active_outlet_tasks(tool_instance_id)
    |> Enum.filter(fn task ->
      runner_value(task, "runner_id") == runner_id and
        runner_value(task, "runner_session_id") == runner_session_id
    end)
    |> Enum.each(fn task ->
      _ =
        mark_failed(
          task,
          "outlet_runner_restarted",
          "Outlet runner session was replaced before completion.",
          "unknown"
        )
    end)

    :ok
  end

  def fail_outlet_session(_tool_instance_id, _runner_id, _runner_session_id), do: :ok

  @doc "Reconciles active outlet envelopes without blocking the outlet runtime GenServer."
  @spec reconcile_outlet_async(integer(), String.t(), String.t()) :: :ok
  def reconcile_outlet_async(tool_instance_id, runner_id, runner_session_id)
      when is_integer(tool_instance_id) and is_binary(runner_id) and
             is_binary(runner_session_id) do
    start_maintenance_task(fn ->
      reconcile_outlet_session(tool_instance_id, runner_id, runner_session_id)
    end)

    :ok
  end

  def reconcile_outlet_async(_tool_instance_id, _runner_id, _runner_session_id), do: :ok

  @doc false
  @spec reconcile_outlet_session(integer(), String.t(), String.t()) :: :ok
  def reconcile_outlet_session(tool_instance_id, runner_id, runner_session_id)
      when is_integer(tool_instance_id) and is_binary(runner_id) and
             is_binary(runner_session_id) do
    reconcile_outlet(tool_instance_id, runner_id, runner_session_id)
  end

  def reconcile_outlet_session(_tool_instance_id, _runner_id, _runner_session_id), do: :ok

  @doc "Loads durable file-access context for an authenticated outlet background call."
  @spec fetch_outlet_execution_context(ToolInstance.t(), Ecto.UUID.t()) ::
          {:ok, ExecutionContext.t()} | {:error, :not_found}
  def fetch_outlet_execution_context(%ToolInstance{id: tool_instance_id}, task_id)
      when is_integer(tool_instance_id) and is_binary(task_id) do
    with {:ok, %BackgroundTask{} = task} <- fetch_internal(task_id),
         true <- task.adapter == "outlet" and task.tool_instance_id == tool_instance_id do
      {:ok, execution_context(task)}
    else
      _other -> {:error, :not_found}
    end
  end

  def fetch_outlet_execution_context(_tool_instance, _task_id), do: {:error, :not_found}

  @doc "Recovers queued work and reconciles running work after backend startup."
  @spec recover() :: :ok
  def recover do
    _ = Subagent.reconcile_inactive_lifecycle_subchats()
    tasks = active_tasks()
    lifecycle_messages = lifecycle_messages_by_id(tasks)

    tasks
    |> Enum.each(fn task ->
      case safe_reconcile_active_task(task, lifecycle_messages, :startup) do
        :ok -> :ok
        {:error, _reason} -> schedule_recovery_retry(task.id)
      end
    end)

    :ok
  end

  @doc "Reaps active durable tasks whose local worker disappeared."
  @spec reap_lost_workers() :: :ok | {:error, term()}
  def reap_lost_workers do
    _ = Subagent.reconcile_inactive_lifecycle_subchats()
    tasks = active_tasks()
    lifecycle_messages = lifecycle_messages_by_id(tasks)

    failures =
      tasks
      |> Enum.reduce([], fn task, failures ->
        case safe_reconcile_active_task(task, lifecycle_messages, :live) do
          :ok -> failures
          {:error, reason} -> [{task.id, reason} | failures]
        end
      end)

    case failures do
      [] -> :ok
      failures -> {:error, {:task_recovery_failed, Enum.reverse(failures)}}
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec recover_async() :: :ok
  def recover_async do
    start_maintenance_task(fn -> recover_until_available(0) end)

    :ok
  end

  defp start_envelope(tool_instance, function_name, args, context, opts) do
    with :ok <- require_source_tool_call(context),
         {:ok, owner_id} <- required_owner_id(context),
         {:ok, task} <- find_or_create_task(tool_instance, function_name, args, context, opts) do
      if task.status == :queued and task.cancel_requested != true do
        start_worker_best_effort(task.id)
      end

      {:ok, launch_result(task, owner_id)}
    end
  end

  defp require_source_tool_call(%ExecutionContext{tool_call_item_id: id})
       when is_integer(id) and id > 0,
       do: :ok

  defp require_source_tool_call(_context) do
    {:error, "Background task launch requires a persisted source tool call."}
  end

  defp find_or_create_task(tool_instance, function_name, args, context, opts) do
    with_parent_generation_fence(context, fn ->
      do_find_or_create_task(tool_instance, function_name, args, context, opts)
    end)
  end

  defp do_find_or_create_task(tool_instance, function_name, args, context, opts) do
    actor = actor(context.owner_id)
    source_tool_call_item_id = context.tool_call_item_id

    case find_by_source_tool_call(source_tool_call_item_id, actor) do
      %BackgroundTask{} = task ->
        {:ok, task}

      nil ->
        attrs = %{
          kind: Keyword.fetch!(opts, :kind),
          adapter: Keyword.fetch!(opts, :adapter),
          status: :queued,
          function_name: function_name,
          arguments: normalize_json(args),
          execution_context: serialize_execution_context(context),
          runner_ref: %{},
          tool_instance_id: tool_instance.id,
          source_chat_id: context.chat_id,
          source_message_id: context.assistant_message_id || context.message_id,
          lifecycle_message_id: context.assistant_message_id || context.message_id,
          source_step_id: context.step_id,
          source_tool_call_item_id: source_tool_call_item_id
        }

        case BackgroundTask
             |> Ash.Changeset.for_create(:create, attrs, actor: actor)
             |> Ash.create(actor: actor) do
          {:ok, task} ->
            {:ok, task}

          {:error, error} ->
            case find_by_source_tool_call(source_tool_call_item_id, actor) do
              %BackgroundTask{} = task -> {:ok, task}
              nil -> {:error, error}
            end
        end
    end
  end

  defp with_parent_generation_fence(
         %ExecutionContext{generation_fence_token: fence_token} = context,
         fun
       )
       when is_binary(fence_token) and is_function(fun, 0) do
    message_id = context.message_id || context.assistant_message_id

    case Lease.with_token_fence(message_id, fence_token, fun,
           allowed_statuses: [:generating],
           required_role: :assistant
         ) do
      {:ok, result} ->
        result

      {:error, reason} when reason in [:lease_lost, :invalid_status, :invalid_role, :not_found] ->
        {:error, :parent_generation_stale}

      {:error, _reason} = error ->
        error
    end
  end

  defp with_parent_generation_fence(%ExecutionContext{}, fun) when is_function(fun, 0),
    do: fun.()

  defp find_by_source_tool_call(source_tool_call_item_id, actor)
       when is_integer(source_tool_call_item_id) do
    BackgroundTask
    |> Ash.Query.filter(source_tool_call_item_id == ^source_tool_call_item_id)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: actor)
  end

  defp find_by_source_tool_call(_source_tool_call_item_id, _actor), do: nil

  defp launch_result(task, _owner_id) do
    status = Atom.to_string(task.status)
    ref_id = TaskRef.format_task(task.id)

    %ExecutionResult{
      text: "Started #{ref_id}.",
      raw: %{
        "task_id" => ref_id,
        "background_task_id" => task.id,
        "kind" => task.kind,
        "status" => status
      },
      media: [],
      artifacts: []
    }
  end

  defp fetch_owned(task_id, actor) do
    case Ash.get(BackgroundTask, task_id, actor: actor) do
      {:ok, %BackgroundTask{} = task} -> {:ok, task}
      _other -> {:error, :not_found}
    end
  end

  defp list_events(task_id, cursor, actor) do
    cursor_id = cursor_id(cursor)

    fetched =
      BackgroundTaskEvent
      |> Ash.Query.filter(background_task_id == ^task_id and id > ^cursor_id)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(@event_page_size + 1)
      |> Ash.read!(actor: actor)

    {events, has_more?} = take_event_page(fetched)

    {:ok, events, has_more?}
  rescue
    exception -> {:error, exception}
  end

  defp take_event_page(events) when is_list(events) do
    page_candidates = Enum.take(events, @event_page_size)
    extra_beyond_limit? = length(events) > @event_page_size

    selected =
      page_candidates
      |> Enum.reduce_while({[], 0}, fn event, {selected, bytes} ->
        event_bytes = Kernel.max(event.byte_size || byte_size(event.data || ""), 0)

        if selected != [] and bytes + event_bytes > @event_page_max_bytes do
          {:halt, {selected, bytes}}
        else
          {:cont, {[event | selected], bytes + event_bytes}}
        end
      end)
      |> elem(0)
      |> Enum.reverse()

    has_more? = extra_beyond_limit? or length(selected) < length(page_candidates)
    {selected, has_more?}
  end

  defp snapshot_map(task, cursor, events, has_more_progress?) do
    next_cursor =
      case List.last(events) do
        %BackgroundTaskEvent{id: id} -> Integer.to_string(id)
        _other -> normalize_cursor(cursor) || "0"
      end

    %{
      "background_task_id" => task.id,
      "kind" => task.kind,
      "status" => Atom.to_string(task.status),
      "cancel_requested" => task.cancel_requested == true,
      "target_chat_id" => task.target_chat_id,
      "runner_ref" => task.runner_ref || %{},
      "progress" =>
        Enum.map(events, fn event ->
          %{
            "cursor" => Integer.to_string(event.id),
            "type" => Atom.to_string(event.stream),
            "text" => event.data
          }
        end),
      "has_more_progress" => has_more_progress?,
      "next_cursor" => next_cursor,
      "result" => snapshot_result(task),
      "error" => task.error,
      "created_at" => datetime_iso(task.inserted_at),
      "started_at" => datetime_iso(task.started_at),
      "finished_at" => datetime_iso(task.finished_at),
      "updated_at" => datetime_iso(task.updated_at)
    }
  end

  # Older outlet tasks may still contain attachment descriptors. A status or
  # cancellation receipt must never publish those files or grant access to them.
  defp snapshot_result(%BackgroundTask{adapter: "outlet", result: %{} = result}),
    do: Map.merge(Map.delete(result, "file_references"), %{"media" => [], "artifacts" => []})

  defp snapshot_result(%BackgroundTask{result: result}), do: result

  defp reconcile_adapter_snapshot(task, cursor) do
    with {:ok, module} <- AdapterRegistry.fetch(task.adapter),
         true <- function_exported?(module, :snapshot_background, 2),
         {:ok, %{} = extra} <-
           apply(module, :snapshot_background, [task, normalize_cursor(cursor)]) do
      extra = normalize_json(extra)
      unless task.status in @terminal_statuses, do: persist_adapter_snapshot(task, extra)
      adapter_snapshot_view(extra)
    else
      _other -> %{}
    end
  rescue
    _exception -> %{}
  catch
    _kind, _reason -> %{}
  end

  defp merge_adapter_snapshot(base, extra) when is_map(base) and is_map(extra) do
    Map.merge(base, extra)
  end

  defp adapter_snapshot_view(extra) when is_map(extra) do
    Map.take(extra, [
      "progress",
      "has_more_progress",
      "next_cursor",
      "url",
      "status_detail",
      "outlet_error"
    ])
  end

  defp persist_adapter_snapshot(task, extra) do
    task = persist_adapter_refs(task, extra)
    status = Map.get(extra, "status") |> to_string()

    case status do
      "completed" ->
        _ = mark_completed(task, Map.get(extra, "result") || %{})

      "failed" ->
        error = Map.get(extra, "error") || %{}

        _ =
          mark_failed(
            task,
            Map.get(error, "code", "execution_failed"),
            error,
            Map.get(error, "outcome", "unknown")
          )

      "canceled" ->
        _ = mark_canceled(task)

      _other ->
        :ok
    end
  end

  defp persist_adapter_refs(task, extra) do
    task =
      case Map.get(extra, "runner_ref") do
        %{} = refs ->
          case update_runner_ref(task, refs) do
            {:ok, updated} -> updated
            _other -> task
          end

        _other ->
          task
      end

    case Map.get(extra, "target_chat_id") do
      chat_id when is_integer(chat_id) and chat_id > 0 ->
        case set_target_chat(task, chat_id) do
          {:ok, updated} -> updated
          _other -> task
        end

      _other ->
        task
    end
  end

  defp recover_task(%BackgroundTask{status: :queued, cancel_requested: true} = task, _mode) do
    _ = mark_canceled(task)
  end

  defp recover_task(%BackgroundTask{status: :running, cancel_requested: true} = task, _mode) do
    recover_cancel_requested(task)
  end

  defp recover_task(%BackgroundTask{status: :queued, adapter: "outlet"} = task, :live) do
    recover_live_outlet_queue(task)
  end

  defp recover_task(%BackgroundTask{status: :queued, adapter: "outlet"}, _mode), do: :ok

  defp recover_task(%BackgroundTask{status: :queued} = task, _mode) do
    _ = TaskSupervisor.start_task(task.id)
  end

  defp recover_task(%BackgroundTask{status: :running} = task, mode) do
    recover_running(task, mode)
  end

  defp recover_task(_task, _mode), do: :ok

  defp recover_live_outlet_queue(%BackgroundTask{} = task) do
    with {:ok, tool_instance} <- load_tool_instance(task),
         {:ok, _identity} <- OutletRuntime.runner_identity(tool_instance) do
      TaskSupervisor.start_task(task.id)
    else
      {:error, :offline} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp recover_cancel_requested(%BackgroundTask{} = task) do
    case cancel_adapter(task) do
      :ok -> mark_canceled(task)
      {:error, _reason} = error -> error
      other -> {:error, {:cancel_not_acknowledged, other}}
    end
  end

  defp recover_running(%BackgroundTask{} = task, mode) do
    with {:ok, module} <- AdapterRegistry.fetch(task.adapter),
         true <- function_exported?(module, :recover_background, 1) do
      case apply(module, :recover_background, [task]) do
        :restart ->
          with {:ok, %BackgroundTask{status: :queued, cancel_requested: false} = queued} <-
                 requeue_running_task(task) do
            _ = TaskSupervisor.start_task(queued.id)
          end

        :keep ->
          :ok

        :execution_lost ->
          if mode == :live, do: best_effort_stop_lost_execution(task)

          mark_failed(
            task,
            "execution_lost",
            "Background execution state was lost during backend restart.",
            "unknown"
          )

        {:completed, result} ->
          _ = mark_completed(task, result)

        {:failed, reason} ->
          _ = mark_failed(task, "execution_failed", reason, "unknown")

        :canceled ->
          _ = mark_canceled(task)
      end
    else
      _other ->
        _ = mark_failed(task, "unknown_adapter", task.adapter, "unknown")
    end
  rescue
    exception ->
      _ = mark_failed(task, "recovery_failed", Exception.message(exception), "unknown")
  catch
    kind, reason ->
      _ = mark_failed(task, "recovery_failed", inspect({kind, reason}), "unknown")
  end

  defp best_effort_stop_lost_execution(%BackgroundTask{} = task) do
    case cancel_adapter(task) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Background task lost execution cleanup failed task_id=#{task.id}: #{inspect(reason)}"
        )

        :ok

      _other ->
        :ok
    end
  end

  defp requeue_running_task(%BackgroundTask{} = task) do
    transition_nonterminal(task, fn current ->
      if current.status == :running and current.cancel_requested != true do
        update_task(
          current,
          %{status: :queued, started_at: nil, finished_at: nil},
          actor(current.owner_id)
        )
      else
        {:error, :not_restartable}
      end
    end)
  end

  defp reconcile_outlet(tool_instance_id, runner_id, runner_session_id) do
    list_active_outlet_tasks(tool_instance_id)
    |> Enum.each(fn task ->
      case safe_reconcile_outlet_task(task, runner_id, runner_session_id) do
        :ok ->
          :ok

        {:error, _reason} ->
          schedule_outlet_reconciliation_retry(task.id, runner_id, runner_session_id)
      end
    end)
  end

  defp reconcile_outlet_task(task, runner_id, runner_session_id) do
    bound_runner_id = runner_value(task, "runner_id")
    bound_session_id = runner_value(task, "runner_session_id")
    bound? = bound_runner_id != "" or bound_session_id != ""
    same_session? = bound_runner_id == runner_id and bound_session_id == runner_session_id

    result =
      cond do
        bound? and not same_session? ->
          mark_failed(
            task,
            "outlet_runner_restarted",
            "Outlet runner session changed before completion.",
            "unknown"
          )

        task.cancel_requested == true ->
          case cancel_adapter(task) do
            :ok -> mark_canceled(task)
            {:error, _reason} = error -> error
            other -> {:error, {:cancel_not_acknowledged, other}}
          end

        task.status == :queued ->
          TaskSupervisor.start_task(task.id)

        task.status == :running and not worker_active?(task.id) ->
          recover_running(task, :live)

        true ->
          :ok
      end

    normalize_maintenance_result(result)
  end

  defp list_active_outlet_tasks(tool_instance_id) do
    BackgroundTask
    |> Ash.Query.filter(
      adapter == "outlet" and tool_instance_id == ^tool_instance_id and
        status in ^@active_statuses
    )
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp safe_recover_task(task, mode) do
    task
    |> recover_task(mode)
    |> normalize_maintenance_result()
  rescue
    exception ->
      Logger.warning(
        "Background task recovery failed task_id=#{task.id}: #{Exception.message(exception)}"
      )

      {:error, exception}
  catch
    kind, reason ->
      Logger.warning(
        "Background task recovery stopped task_id=#{task.id}: #{inspect({kind, reason})}"
      )

      {:error, {kind, reason}}
  end

  defp safe_reconcile_active_task(%BackgroundTask{} = task, lifecycle_messages, mode)
       when is_map(lifecycle_messages) do
    do_safe_reconcile_active_task(task, lifecycle_messages, mode, 0)
  end

  defp do_safe_reconcile_active_task(task, lifecycle_messages, mode, attempt) do
    lifecycle_message =
      Map.get(lifecycle_messages, lifecycle_generation_message_id(task))

    cond do
      task.cancel_requested == true ->
        cancel_active_task(task)

      lifecycle_generation_active?(lifecycle_message) ->
        safe_recover_if_lost(task, mode)

      true ->
        cancel_inactive_lifecycle_task(
          task,
          lifecycle_generation_message_id(task),
          mode,
          attempt
        )
    end
  rescue
    exception ->
      Logger.warning(
        "Background task lifecycle reconciliation failed task_id=#{task.id}: " <>
          Exception.message(exception)
      )

      {:error, exception}
  catch
    kind, reason ->
      Logger.warning(
        "Background task lifecycle reconciliation stopped task_id=#{task.id}: " <>
          inspect({kind, reason})
      )

      {:error, {kind, reason}}
  end

  defp cancel_inactive_lifecycle_task(task, lifecycle_message_id, mode, attempt)
       when is_integer(lifecycle_message_id) and attempt < 3 do
    requested_ids = request_cancel_for_lifecycle_message!(lifecycle_message_id)

    if task.id in requested_ids do
      cancel_active_task(task)
    else
      case fetch_internal(task.id) do
        {:ok, %BackgroundTask{status: status} = current} when status in @active_statuses ->
          fresh_messages = lifecycle_messages_by_id([current])
          do_safe_reconcile_active_task(current, fresh_messages, mode, attempt + 1)

        {:ok, %BackgroundTask{}} ->
          :ok

        {:error, :not_found} ->
          :ok

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp cancel_inactive_lifecycle_task(task, nil, _mode, _attempt),
    do: cancel_active_task(task)

  defp cancel_inactive_lifecycle_task(_task, _lifecycle_message_id, _mode, _attempt),
    do: :ok

  defp safe_recover_if_lost(%BackgroundTask{} = task, mode) do
    if worker_active?(task.id) do
      :ok
    else
      with_recovery_lock(task.id, fn ->
        case fetch_internal(task.id) do
          {:ok, %BackgroundTask{status: status} = current} when status in @active_statuses ->
            if worker_active?(current.id), do: :ok, else: safe_recover_task(current, mode)

          {:ok, %BackgroundTask{}} ->
            :ok

          {:error, :not_found} ->
            :ok

          {:error, _reason} = error ->
            error
        end
      end)
    end
  rescue
    exception ->
      Logger.warning(
        "Background task live recovery failed task_id=#{task.id}: #{Exception.message(exception)}"
      )

      {:error, exception}
  catch
    kind, reason ->
      Logger.warning(
        "Background task live recovery stopped task_id=#{task.id}: #{inspect({kind, reason})}"
      )

      {:error, {kind, reason}}
  end

  defp safe_reconcile_outlet_task(task, runner_id, runner_session_id) do
    reconcile_outlet_task(task, runner_id, runner_session_id)
  rescue
    exception ->
      Logger.warning(
        "Outlet background reconciliation failed task_id=#{task.id}: " <>
          Exception.message(exception)
      )

      {:error, exception}
  catch
    kind, reason ->
      Logger.warning(
        "Outlet background reconciliation stopped task_id=#{task.id}: " <>
          inspect({kind, reason})
      )

      {:error, {kind, reason}}
  end

  defp schedule_recovery_retry(task_id) do
    start_maintenance_task(fn -> retry_recovery_task(task_id, 1) end)
  end

  defp retry_recovery_task(_task_id, attempt) when attempt > @maintenance_retry_limit, do: :ok

  defp retry_recovery_task(task_id, attempt) do
    Process.sleep(maintenance_retry_delay(attempt))

    case fetch_internal(task_id) do
      {:ok, %BackgroundTask{status: status} = task} when status in @active_statuses ->
        lifecycle_messages = lifecycle_messages_by_id([task])

        case safe_reconcile_active_task(task, lifecycle_messages, :startup) do
          :ok -> :ok
          {:error, _reason} -> retry_recovery_task(task_id, attempt + 1)
        end

      {:error, :not_found} ->
        :ok

      {:error, _reason} ->
        retry_recovery_task(task_id, attempt + 1)

      _other ->
        :ok
    end
  end

  defp schedule_outlet_reconciliation_retry(task_id, runner_id, runner_session_id) do
    start_maintenance_task(fn ->
      retry_outlet_reconciliation(task_id, runner_id, runner_session_id, 1)
    end)
  end

  defp retry_outlet_reconciliation(_task_id, _runner_id, _runner_session_id, attempt)
       when attempt > @maintenance_retry_limit,
       do: :ok

  defp retry_outlet_reconciliation(task_id, runner_id, runner_session_id, attempt) do
    Process.sleep(maintenance_retry_delay(attempt))

    case fetch_internal(task_id) do
      {:ok, %BackgroundTask{adapter: "outlet", status: status} = task}
      when status in @active_statuses ->
        case safe_reconcile_outlet_task(task, runner_id, runner_session_id) do
          :ok ->
            :ok

          {:error, _reason} ->
            retry_outlet_reconciliation(
              task_id,
              runner_id,
              runner_session_id,
              attempt + 1
            )
        end

      {:error, :not_found} ->
        :ok

      {:error, _reason} ->
        retry_outlet_reconciliation(task_id, runner_id, runner_session_id, attempt + 1)

      _other ->
        :ok
    end
  end

  defp recover_until_available(attempt) do
    recover()
  rescue
    exception ->
      Logger.warning("Background task recovery failed: #{Exception.message(exception)}")
      Process.sleep(maintenance_retry_delay(attempt + 1))
      recover_until_available(attempt + 1)
  catch
    kind, reason ->
      Logger.warning("Background task recovery stopped: #{inspect({kind, reason})}")
      Process.sleep(maintenance_retry_delay(attempt + 1))
      recover_until_available(attempt + 1)
  end

  defp start_maintenance_task(fun) when is_function(fun, 0) do
    supervisor = IntellectualClub.BackgroundTasks.ExecutionSupervisor

    if Process.whereis(supervisor) do
      Task.Supervisor.start_child(supervisor, fun)
    else
      Task.start(fun)
    end
  end

  defp maintenance_retry_delay(attempt) when is_integer(attempt) do
    Kernel.min(
      5_000,
      trunc(:math.pow(2, Kernel.min(Kernel.max(attempt, 1), 8))) * 25
    )
  end

  defp normalize_maintenance_result(:ok), do: :ok
  defp normalize_maintenance_result({:ok, _value}), do: :ok
  defp normalize_maintenance_result({:error, _reason} = error), do: error
  defp normalize_maintenance_result(other), do: {:error, {:unexpected_result, other}}

  defp start_worker_best_effort(task_id) when is_binary(task_id) do
    case TaskSupervisor.start_task(task_id) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Background task worker could not start task_id=#{task_id}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "Background task worker could not start task_id=#{task_id}: " <>
          Exception.message(exception)
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "Background task worker could not start task_id=#{task_id}: #{inspect({kind, reason})}"
      )

      :ok
  end

  defp with_recovery_lock(task_id, fun) when is_binary(task_id) and is_function(fun, 0) do
    registry = IntellectualClub.BackgroundTasks.ProcessRegistry
    lock_key = {:background_task_recovery, task_id}

    case Registry.register(registry, lock_key, nil) do
      {:ok, _owner} ->
        try do
          fun.()
        after
          Registry.unregister(registry, lock_key)
        end

      {:error, {:already_registered, _pid}} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec worker_active?(Ecto.UUID.t()) :: boolean()
  def worker_active?(task_id) when is_binary(task_id) do
    Registry.lookup(IntellectualClub.BackgroundTasks.ProcessRegistry, task_id) != []
  end

  def worker_active?(_task_id), do: false

  defp active_tasks do
    BackgroundTask
    |> Ash.Query.filter(status in ^@active_statuses)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp lifecycle_messages_by_id(tasks) when is_list(tasks) do
    message_ids =
      tasks
      |> Enum.map(&lifecycle_generation_message_id/1)
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()

    if message_ids == [] do
      %{}
    else
      ChatMessage
      |> Ash.Query.filter(id in ^message_ids)
      |> Ash.Query.select([:id, :role, :status, :owner_id])
      |> Ash.read!(authorize?: false)
      |> Map.new(&{&1.id, &1})
    end
  end

  defp lifecycle_generation_message_id(%BackgroundTask{lifecycle_message_id: message_id})
       when is_integer(message_id),
       do: message_id

  defp lifecycle_generation_message_id(%BackgroundTask{source_message_id: message_id})
       when is_integer(message_id),
       do: message_id

  defp lifecycle_generation_message_id(%BackgroundTask{execution_context: context})
       when is_map(context) do
    case Map.get(context, "assistant_message_id") || Map.get(context, "message_id") do
      message_id when is_integer(message_id) -> message_id
      _other -> nil
    end
  end

  defp lifecycle_generation_message_id(_task), do: nil

  defp lifecycle_generation_active?(%ChatMessage{role: :assistant, status: :generating}),
    do: true

  defp lifecycle_generation_active?(_message), do: false

  defp lock_lifecycle_message(message_id) when is_integer(message_id) do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.select([:id, :role, :status, :owner_id])
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one!(authorize?: false)
  end

  defp lock_background_task(task_id, opts \\ []) when is_binary(task_id) and is_list(opts) do
    query =
      BackgroundTask
      |> Ash.Query.filter(id == ^task_id)
      |> Ash.Query.lock("FOR NO KEY UPDATE")

    query =
      case Keyword.get(opts, :select) do
        fields when is_list(fields) -> Ash.Query.select(query, fields)
        _other -> query
      end

    Ash.read_one!(query, authorize?: false)
  end

  defp cancel_active_tasks_for_lifecycle_message(message_id) when is_integer(message_id) do
    _ = Subagent.cancel_for_lifecycle_message(message_id)

    BackgroundTask
    |> Ash.Query.filter(
      (lifecycle_message_id == ^message_id or
         (is_nil(lifecycle_message_id) and source_message_id == ^message_id)) and
        status in ^@active_statuses
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.read!(authorize?: false)
    |> Enum.reduce_while(:ok, fn task, :ok ->
      case cancel_active_task(task) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp cancel_active_task(%BackgroundTask{} = task) do
    with {:ok, %BackgroundTask{} = current} <- fetch_internal(task.id) do
      if current.status in @terminal_statuses do
        :ok
      else
        with {:ok, requested} <-
               update_task(current, %{cancel_requested: true}, actor(current.owner_id)) do
          adapter_result = cancel_adapter(requested)

          case TaskSupervisor.cancel_task(requested.id) do
            :ok -> :ok
            {:error, _reason} -> :ok
            :not_found -> maybe_finish_detached_cancel(requested, adapter_result)
          end

          :ok
        end
      end
    end
  end

  defp cancel_adapter(task) do
    with {:ok, module} <- AdapterRegistry.fetch(task.adapter),
         true <- function_exported?(module, :cancel_background, 1) do
      module.cancel_background(task)
    else
      _other -> :ok
    end
  rescue
    exception -> {:error, Exception.message(exception)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp maybe_finish_detached_cancel(%BackgroundTask{status: :queued} = task, _adapter_result) do
    mark_canceled(task)
  end

  defp maybe_finish_detached_cancel(task, :ok), do: mark_canceled(task)
  defp maybe_finish_detached_cancel(_task, {:error, _reason}), do: :ok
  defp maybe_finish_detached_cancel(task, _other), do: mark_canceled(task)
end
