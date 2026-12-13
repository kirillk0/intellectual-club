defmodule IntellectualClub.Outlets.Runtime do
  @moduledoc """
  In-memory outlet runtime transport.

  This process keeps, per outlet tool instance:
  - runner presence (online/last seen)
  - a FIFO queue of pending calls
  - a map of running calls
  - at most one long-poll waiter for `/api/outlet/poll/`
  - result waiters for server-side `execute()` calls

  Tool calls are NOT persisted: if the server restarts, pending/running calls are lost.
  Pairing requests are persisted separately in the database.
  """

  use GenServer

  alias IntellectualClub.Files
  alias IntellectualClub.Outlets.{BackgroundTaskSupervisor, Config}
  alias IntellectualClub.Tools.ExecutionContext

  require Logger

  @sweep_interval_ms 1_000

  @runner_disconnected_error "Runner disconnected."
  @runner_session_replaced_error "Runner session replaced before completion."
  @runner_call_missing_error "Outlet runner no longer tracks this call; execution outcome is unknown."
  @auto_discovery_function "outlet.list_tools"
  @max_background_control_capacity 32
  @default_background_control_timeout_ms 10_000

  @type tool_instance :: %{id: integer(), config: map()} | map()

  @type poll_task :: %{
          optional(:background_task_id) => String.t(),
          optional(:cursor) => String.t(),
          optional(:context) => map(),
          call_id: String.t(),
          operation: String.t(),
          function: String.t(),
          arguments: map()
        }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, Keyword.put_new(opts, :name, __MODULE__))
  end

  @doc false
  def reset! do
    reply = GenServer.call(__MODULE__, :reset, 5_000)
    await_background_notification_tasks()
    reply
  end

  @impl true
  def init(_opts) do
    state = %{
      instances: %{},
      waiter_index: %{}
    }

    Process.send_after(self(), :sweep, @sweep_interval_ms)
    {:ok, state}
  end

  @spec poll(tool_instance(), map()) ::
          {:ok, %{status: String.t(), runner_id: String.t(), tasks: list(poll_task())}}
          | {:error, :runner_already_active}
  def poll(tool_instance, payload) when is_map(tool_instance) and is_map(payload) do
    cfg = Config.from_tool_instance(tool_instance)
    timeout_ms = poll_call_timeout_ms(cfg, payload)
    GenServer.call(__MODULE__, {:poll, tool_instance, payload}, timeout_ms)
  end

  @spec complete(tool_instance(), map()) ::
          :ok | {:error, :not_found | :runner_already_active}
  def complete(tool_instance, payload) when is_map(tool_instance) and is_map(payload) do
    GenServer.call(__MODULE__, {:complete, tool_instance, payload}, 10_000)
  end

  @spec enqueue_and_wait(tool_instance(), String.t(), map()) ::
          {:ok, map()} | {:error, String.t()}
  def enqueue_and_wait(tool_instance, function_name, args, execution_context \\ nil)
      when is_map(tool_instance) and is_binary(function_name) and is_map(args) do
    request = {:enqueue_and_wait, tool_instance, function_name, args, execution_context}

    case GenServer.call(__MODULE__, request, :infinity) do
      {:with_uploads, runtime, ref, reply} ->
        send(runtime, {:uploads_received, ref})
        reply

      reply ->
        reply
    end
  end

  @spec background_control_and_wait(
          tool_instance(),
          String.t(),
          String.t(),
          String.t() | nil,
          map(),
          String.t() | nil,
          any(),
          map() | nil
        ) :: {:ok, map()} | {:error, String.t() | :runtime_unavailable}
  def background_control_and_wait(
        tool_instance,
        operation,
        background_task_id,
        function_name \\ nil,
        args \\ %{},
        cursor \\ nil,
        execution_context \\ nil,
        expected_runner \\ nil
      )
      when is_map(tool_instance) and
             operation in ["background_start", "background_status", "background_cancel"] and
             is_binary(background_task_id) and is_map(args) do
    try do
      GenServer.call(
        __MODULE__,
        {:background_control_and_wait, tool_instance, operation, background_task_id,
         function_name, args, cursor, execution_context, expected_runner},
        background_control_timeout_ms()
      )
    catch
      :exit, {:timeout, _details} ->
        {:error, "Outlet background control timed out."}

      :exit, _reason ->
        {:error, :runtime_unavailable}
    end
  end

  defp background_control_timeout_ms do
    Application.get_env(
      :intellectual_club,
      :outlet_background_control_timeout_ms,
      @default_background_control_timeout_ms
    )
  end

  @spec enqueue_if_absent(tool_instance(), String.t(), map()) :: :ok | :already_present
  def enqueue_if_absent(tool_instance, function_name, args, execution_context \\ nil)
      when is_map(tool_instance) and is_binary(function_name) and is_map(args) do
    GenServer.call(
      __MODULE__,
      {:enqueue_if_absent, tool_instance, function_name, args, execution_context},
      5_000
    )
  end

  @spec fetch_running_call(tool_instance(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch_running_call(tool_instance, call_id)
      when is_map(tool_instance) and is_binary(call_id) do
    GenServer.call(__MODULE__, {:fetch_running_call, tool_instance, call_id}, 5_000)
  end

  @doc "Binds a server-side upload to the running call that authorized it."
  @spec register_uploaded_file(tool_instance(), String.t(), Files.File.t()) ::
          :ok | {:error, :not_found}
  def register_uploaded_file(tool_instance, call_id, %Files.File{} = file) do
    case GenServer.call(
           __MODULE__,
           {:register_uploaded_file, tool_instance.id, call_id, file},
           5_000
         ) do
      :ok ->
        :ok

      {:error, :not_found} = error ->
        # The call ended while the server was receiving this upload.
        Files.delete_file_and_maybe_payload(file.id)
        error
    end
  end

  @spec online?(tool_instance()) :: boolean()
  def online?(tool_instance) when is_map(tool_instance) do
    try do
      GenServer.call(__MODULE__, {:online?, tool_instance}, 5_000)
    catch
      :exit, _reason -> false
    end
  end

  @spec runner_metadata(tool_instance()) :: map()
  def runner_metadata(tool_instance) when is_map(tool_instance) do
    try do
      GenServer.call(__MODULE__, {:runner_metadata, tool_instance}, 5_000)
    catch
      :exit, _reason -> %{}
    end
  end

  @spec runner_identity(tool_instance()) ::
          {:ok, %{runner_id: String.t(), runner_session_id: String.t()}} | {:error, :offline}
  def runner_identity(tool_instance) when is_map(tool_instance) do
    try do
      GenServer.call(__MODULE__, {:runner_identity, tool_instance}, 5_000)
    catch
      :exit, _reason -> {:error, :offline}
    end
  end

  @impl true
  def handle_call({:online?, tool_instance}, _from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    instance = get_instance(state, tool_instance_id, cfg)
    online = runner_online?(instance, now_ms)
    state = put_instance(state, tool_instance_id, instance)
    {:reply, online, state}
  end

  def handle_call({:runner_metadata, tool_instance}, _from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    metadata =
      case Map.get(state.instances, tool_instance_id) do
        nil ->
          %{}

        instance ->
          instance = Map.put(instance, :config, cfg)

          if runner_online?(instance, now_ms) do
            case get_in(instance, [:runner, :metadata]) do
              %{} = metadata -> metadata
              _other -> %{}
            end
          else
            %{}
          end
      end

    {:reply, metadata, state}
  end

  def handle_call({:runner_identity, tool_instance}, _from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()
    instance = get_instance(state, tool_instance_id, cfg)

    reply =
      case instance.runner do
        %{runner_id: runner_id, runner_session_id: runner_session_id}
        when is_binary(runner_id) and is_binary(runner_session_id) ->
          if runner_online?(instance, now_ms) do
            {:ok, %{runner_id: runner_id, runner_session_id: runner_session_id}}
          else
            {:error, :offline}
          end

        _other ->
          {:error, :offline}
      end

    {:reply, reply, put_instance(state, tool_instance_id, instance)}
  end

  def handle_call(:reset, _from, state) do
    state = drain_waiters(state, "Outlet runtime was reset.")
    {:reply, :ok, %{state | instances: %{}}}
  end

  def handle_call({:poll, tool_instance, payload}, from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    instance = get_instance(state, tool_instance_id, cfg)

    runner_id = normalize_string(payload, "runner_id", default: Ecto.UUID.generate())

    runner_session_id =
      normalize_string(payload, "runner_session_id", default: runner_id)

    metadata =
      case Map.get(payload, "metadata") do
        %{} = m -> m
        _ -> %{}
      end

    runner_was_online? = runner_online?(instance, now_ms)

    with false <- stale_poll?(instance, payload, runner_id, runner_session_id),
         {:ok, instance, state} <-
           touch_runner(
             instance,
             state,
             tool_instance_id,
             runner_id,
             runner_session_id,
             now_ms,
             metadata,
             allow_session_replacement?: true
           ) do
      if not runner_was_online? do
        notify_background_runner_connected(
          tool_instance_id,
          runner_id,
          runner_session_id
        )
      end

      {instance, state} = reconcile_active_calls(instance, state, payload)

      {capacity, control_capacity, max_wait_ms} =
        normalize_poll_params(instance, payload, cfg, runner_id, runner_session_id)

      instance = maybe_schedule_auto_discovery(instance, runner_session_id, capacity, now_ms)

      {claimed, instance} =
        claim_tasks(
          instance,
          capacity,
          control_capacity,
          runner_id,
          runner_session_id,
          now_ms
        )

      tasks = Enum.map(claimed, &task_payload/1)

      cond do
        tasks != [] ->
          state = put_instance(state, tool_instance_id, instance)
          {:reply, {:ok, %{status: "ok", runner_id: runner_id, tasks: tasks}}, state}

        (capacity <= 0 and control_capacity <= 0) or max_wait_ms <= 0 ->
          state = put_instance(state, tool_instance_id, instance)
          {:reply, {:ok, %{status: "idle", runner_id: runner_id, tasks: []}}, state}

        true ->
          {instance, state, prev_waiter} = pop_poll_waiter(instance, state, tool_instance_id)
          maybe_reply_prev_poll(prev_waiter)

          {instance, state} =
            register_poll_waiter(
              instance,
              state,
              tool_instance_id,
              from,
              runner_id,
              runner_session_id,
              capacity,
              control_capacity,
              max_wait_ms
            )

          state = put_instance(state, tool_instance_id, instance)
          {:noreply, state}
      end
    else
      true ->
        {:reply, {:ok, %{status: "idle", runner_id: runner_id, tasks: []}}, state}

      {:error, :runner_already_active, instance, state} ->
        state = put_instance(state, tool_instance_id, instance)
        {:reply, {:error, :runner_already_active}, state}
    end
  end

  def handle_call(
        {:enqueue_and_wait, tool_instance, function_name, args, execution_context},
        from,
        state
      ) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    instance = get_instance(state, tool_instance_id, cfg)

    if runner_online?(instance, now_ms) do
      call = new_call(function_name, args, execution_context, now_ms)

      call_id = call.call_id
      {instance, state} = register_call_waiter(instance, state, tool_instance_id, call_id, from)
      instance = %{instance | pending: instance.pending ++ [call]}
      {instance, state} = maybe_deliver_tasks(instance, state, tool_instance_id, now_ms)

      state = put_instance(state, tool_instance_id, instance)
      {:noreply, state}
    else
      state = put_instance(state, tool_instance_id, instance)
      {:reply, {:error, "Runner is offline."}, state}
    end
  end

  def handle_call(
        {:background_control_and_wait, tool_instance, operation, background_task_id,
         function_name, args, cursor, execution_context, expected_runner},
        from,
        state
      ) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()
    instance = get_instance(state, tool_instance_id, cfg)

    cond do
      not runner_online?(instance, now_ms) ->
        {:reply, {:error, "Runner is offline."}, put_instance(state, tool_instance_id, instance)}

      not expected_runner_session?(instance.runner, expected_runner) ->
        {:reply, {:error, @runner_session_replaced_error},
         put_instance(state, tool_instance_id, instance)}

      true ->
        call =
          new_call(function_name || "", args, execution_context, now_ms,
            operation: operation,
            background_task_id: background_task_id,
            cursor: cursor,
            expected_runner: expected_runner
          )

        call_id = call.call_id
        {instance, state} = register_call_waiter(instance, state, tool_instance_id, call_id, from)
        instance = %{instance | pending: instance.pending ++ [call]}
        {instance, state} = maybe_deliver_tasks(instance, state, tool_instance_id, now_ms)

        {:noreply, put_instance(state, tool_instance_id, instance)}
    end
  end

  def handle_call(
        {:enqueue_if_absent, tool_instance, function_name, args, execution_context},
        _from,
        state
      ) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    instance = get_instance(state, tool_instance_id, cfg)

    if call_present?(instance, function_name) do
      state = put_instance(state, tool_instance_id, instance)
      {:reply, :already_present, state}
    else
      call = new_call(function_name, args, execution_context, now_ms)

      instance = %{instance | pending: instance.pending ++ [call]}
      {instance, state} = maybe_deliver_tasks(instance, state, tool_instance_id, now_ms)
      state = put_instance(state, tool_instance_id, instance)
      {:reply, :ok, state}
    end
  end

  def handle_call({:fetch_running_call, tool_instance, call_id}, _from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    instance = get_instance(state, tool_instance_id, cfg)

    case Map.get(instance.running, call_id) do
      nil ->
        {:reply, {:error, :not_found}, put_instance(state, tool_instance_id, instance)}

      call ->
        {:reply, {:ok, call}, put_instance(state, tool_instance_id, instance)}
    end
  end

  def handle_call({:register_uploaded_file, tool_id, call_id, file}, _from, state) do
    case get_in(state.instances, [tool_id, :running, call_id]) do
      %{operation: "execute"} = call ->
        uploads = Map.put(Map.get(call, :uploaded_files, %{}), file.id, file)

        state =
          put_in(
            state.instances[tool_id].running[call_id],
            Map.put(call, :uploaded_files, uploads)
          )

        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:complete, tool_instance, payload}, _from, state) do
    tool_instance_id = tool_instance.id
    cfg = Config.from_tool_instance(tool_instance)
    now_ms = now_ms()

    instance = get_instance(state, tool_instance_id, cfg)

    runner_id = normalize_string(payload, "runner_id", default: Ecto.UUID.generate())
    runner_session_id = normalize_string(payload, "runner_session_id", default: runner_id)

    metadata =
      case Map.get(payload, "metadata") do
        %{} = m -> m
        _ -> %{}
      end

    call_id = normalize_string(payload, "call_id", default: "")

    case Map.fetch(instance.running, call_id) do
      :error ->
        state = put_instance(state, tool_instance_id, instance)
        {:reply, {:error, :not_found}, state}

      {:ok, call} ->
        owns_call? =
          to_string(call.runner_id) == runner_id and
            to_string(call.runner_session_id) == runner_session_id

        if owns_call? do
          case touch_runner(
                 instance,
                 state,
                 tool_instance_id,
                 runner_id,
                 runner_session_id,
                 now_ms,
                 metadata
               ) do
            {:error, :runner_already_active, instance, state} ->
              state = put_instance(state, tool_instance_id, instance)
              {:reply, {:error, :runner_already_active}, state}

            {:ok, instance, state} ->
              payload = validate_completion(call, payload)

              status =
                payload
                |> Map.get("status", "done")
                |> to_string()
                |> String.trim()
                |> case do
                  "error" -> "error"
                  _ -> "done"
                end

              result_text =
                payload
                |> Map.get("result_text", "")
                |> to_string()

              error_text =
                payload
                |> Map.get("error_text", "")
                |> to_string()

              result_raw =
                case Map.get(payload, "result_raw") do
                  %{} = m -> m
                  nil -> %{}
                  other -> %{"result" => other}
                end

              result_media =
                case Map.get(payload, "result_media") do
                  list when is_list(list) -> Enum.filter(list, &is_map/1)
                  _ -> []
                end

              result_artifacts =
                case Map.get(payload, "result_artifacts") do
                  list when is_list(list) -> Enum.filter(list, &is_map/1)
                  _ -> []
                end

              {waiter, call_waiters} = Map.pop(instance.call_waiters, call_id)
              running = Map.delete(instance.running, call_id)
              instance = %{instance | running: running, call_waiters: call_waiters}
              uploads = Map.get(call, :uploaded_files, %{})

              reply =
                if status == "done" do
                  {:ok,
                   %{
                     text: result_text,
                     raw: result_raw,
                     media: result_media,
                     artifacts: result_artifacts,
                     uploaded_files: uploads
                   }}
                else
                  {:error, error_text |> blank_to_default("Outlet call failed.")}
                end

              state = reply_to_call(state, waiter, reply, Map.keys(uploads))
              state = put_instance(state, tool_instance_id, instance)
              {:reply, :ok, state}
          end
        else
          state = put_instance(state, tool_instance_id, instance)
          {:reply, {:error, :not_found}, state}
        end
    end
  end

  @impl true
  def handle_info({:poll_timeout, tool_instance_id, poll_id}, state) do
    case Map.get(state.instances, tool_instance_id) do
      nil ->
        {:noreply, state}

      instance ->
        case instance.poll_waiter do
          %{id: ^poll_id} ->
            {instance, state, waiter} = pop_poll_waiter(instance, state, tool_instance_id)

            if waiter do
              GenServer.reply(
                waiter.from,
                {:ok, %{status: "idle", runner_id: waiter.runner_id, tasks: []}}
              )
            end

            state = put_instance(state, tool_instance_id, instance)
            {:noreply, state}

          _other ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:uploads_received, ref}, state) do
    case Map.get(state.waiter_index, ref) do
      {:unclaimed_uploads, _ids} -> {:noreply, forget_waiter(state, ref)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor_ref, :process, _pid, _reason}, state) do
    case Map.get(state.waiter_index, monitor_ref) do
      nil ->
        {:noreply, state}

      {:unclaimed_uploads, ids} ->
        cleanup_uploads_async(ids)
        {:noreply, %{state | waiter_index: Map.delete(state.waiter_index, monitor_ref)}}

      {:poll, tool_instance_id, poll_id} ->
        {state, _dropped?} =
          drop_poll_waiter_by_ref(state, tool_instance_id, poll_id, monitor_ref)

        {:noreply, state}

      {:call, tool_instance_id, call_id} ->
        state = drop_call_waiter_by_ref(state, tool_instance_id, call_id, monitor_ref)
        {:noreply, state}
    end
  end

  def handle_info(:sweep, state) do
    now_ms = now_ms()

    {instances, waiter_index} =
      Enum.reduce(state.instances, {state.instances, state.waiter_index}, fn {tool_instance_id,
                                                                              instance},
                                                                             {instances_acc,
                                                                              waiter_index_acc} ->
        cfg = instance.config
        grace_ms = seconds_to_ms(cfg.disconnect_grace_seconds)

        {instance, waiter_index_acc} =
          cond do
            instance.runner == nil ->
              {instance, waiter_index_acc}

            runner_online?(instance, now_ms) ->
              instance = put_in(instance.runner.offline_since_ms, nil)
              {instance, waiter_index_acc}

            is_nil(instance.runner.offline_since_ms) ->
              instance = put_in(instance.runner.offline_since_ms, now_ms)
              {instance, waiter_index_acc}

            now_ms - instance.runner.offline_since_ms >= grace_ms ->
              {instance, waiter_index_acc} =
                fail_all_calls(
                  instance,
                  waiter_index_acc,
                  tool_instance_id,
                  @runner_disconnected_error
                )

              {instance, waiter_index_acc}

            true ->
              {instance, waiter_index_acc}
          end

        instances_acc = Map.put(instances_acc, tool_instance_id, instance)
        {instances_acc, waiter_index_acc}
      end)

    Process.send_after(self(), :sweep, @sweep_interval_ms)
    {:noreply, %{state | instances: instances, waiter_index: waiter_index}}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp seconds_to_ms(seconds) when is_number(seconds), do: trunc(seconds * 1000)

  defp poll_call_timeout_ms(%Config{} = cfg, payload) do
    raw = Map.get(payload, "max_wait_seconds")

    value =
      cond do
        is_number(raw) -> raw * 1.0
        is_binary(raw) -> parse_float(raw)
        true -> cfg.poll_max_wait_seconds
      end

    max_wait_seconds =
      value
      |> clamp_float(0.0, cfg.poll_max_wait_seconds)
      |> min(cfg.runner_online_timeout_seconds)

    trunc(max_wait_seconds * 1000) + 2_000
  end

  defp parse_float(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> 0.0
    end
  end

  defp clamp_float(value, min_value, max_value)
       when is_number(value) and is_number(min_value) and is_number(max_value) do
    value |> max(min_value) |> min(max_value) |> Kernel.*(1.0)
  end

  defp normalize_string(map, key, opts) when is_map(map) and is_binary(key) and is_list(opts) do
    default = Keyword.get(opts, :default, "")

    value =
      map
      |> Map.get(key, default)
      |> to_string()
      |> String.trim()

    if value == "" do
      to_string(default)
    else
      value
    end
  end

  defp default_instance(%Config{} = cfg) do
    %{
      config: cfg,
      runner: nil,
      auto_discovery_session_id: nil,
      pending: [],
      running: %{},
      call_waiters: %{},
      poll_waiter: nil
    }
  end

  defp new_call(function_name, args, execution_context, now_ms, opts \\ [])
       when is_binary(function_name) and is_map(args) and is_list(opts) do
    {expected_runner_id, expected_runner_session_id} =
      expected_runner_values(Keyword.get(opts, :expected_runner))

    %{
      call_id: Ecto.UUID.generate(),
      function_name: function_name,
      arguments: args,
      execution_context: execution_context,
      operation: Keyword.get(opts, :operation, "execute"),
      background_task_id: Keyword.get(opts, :background_task_id),
      cursor: Keyword.get(opts, :cursor),
      expected_runner_id: expected_runner_id,
      expected_runner_session_id: expected_runner_session_id,
      status: :queued,
      enqueued_at_ms: now_ms,
      auto_discovery: Keyword.get(opts, :auto_discovery, false)
    }
  end

  defp get_instance(state, tool_instance_id, %Config{} = cfg) do
    Map.get(state.instances, tool_instance_id, default_instance(cfg))
    |> Map.put(:config, cfg)
  end

  defp put_instance(state, tool_instance_id, instance) do
    put_in(state.instances[tool_instance_id], instance)
  end

  defp runner_online?(instance, now_ms) do
    case instance.runner do
      %{last_seen_ms: last_seen_ms} when is_integer(last_seen_ms) ->
        timeout_ms = seconds_to_ms(instance.config.runner_online_timeout_seconds)
        now_ms - last_seen_ms <= timeout_ms

      _ ->
        false
    end
  end

  defp touch_runner(
         instance,
         state,
         tool_instance_id,
         runner_id,
         runner_session_id,
         now_ms,
         metadata,
         opts \\ []
       ) do
    allow_session_replacement? = Keyword.get(opts, :allow_session_replacement?, false)

    case instance.runner do
      nil ->
        runner = %{
          runner_id: runner_id,
          runner_session_id: runner_session_id,
          last_seen_ms: now_ms,
          offline_since_ms: nil,
          metadata: runner_metadata(metadata, %{})
        }

        {:ok, %{instance | runner: runner}, state}

      %{runner_id: prev_id, runner_session_id: prev_session} = runner ->
        same_runner? = to_string(prev_id) == runner_id
        same_session? = same_runner? and to_string(prev_session) == runner_session_id

        cond do
          same_session? ->
            runner = %{
              runner
              | last_seen_ms: now_ms,
                metadata: runner_metadata(metadata, runner.metadata)
            }

            {:ok, %{instance | runner: runner}, state}

          same_runner? and allow_session_replacement? ->
            replace_runner_session(
              instance,
              state,
              tool_instance_id,
              runner_id,
              runner_session_id,
              now_ms,
              metadata
            )

          runner_online?(instance, now_ms) ->
            {:error, :runner_already_active, instance, state}

          true ->
            replace_runner_session(
              instance,
              state,
              tool_instance_id,
              runner_id,
              runner_session_id,
              now_ms,
              metadata
            )
        end
    end
  end

  defp replace_runner_session(
         instance,
         state,
         tool_instance_id,
         runner_id,
         runner_session_id,
         now_ms,
         metadata
       ) do
    previous_runner = instance.runner
    {instance, state, prev_waiter} = pop_poll_waiter(instance, state, tool_instance_id)
    maybe_reply_prev_poll(prev_waiter)

    {instance, state} =
      fail_pending_session_calls(
        instance,
        state,
        previous_runner,
        @runner_session_replaced_error
      )

    {instance, state} =
      fail_running_calls(
        instance,
        state,
        tool_instance_id,
        @runner_session_replaced_error
      )

    runner = %{
      runner_id: runner_id,
      runner_session_id: runner_session_id,
      last_seen_ms: now_ms,
      offline_since_ms: nil,
      metadata: runner_metadata(metadata, %{})
    }

    case previous_runner do
      %{runner_id: previous_runner_id, runner_session_id: previous_session_id} ->
        notify_background_runner_replaced(
          tool_instance_id,
          to_string(previous_runner_id),
          to_string(previous_session_id)
        )

      _other ->
        :ok
    end

    notify_background_runner_connected(tool_instance_id, runner_id, runner_session_id)

    {:ok, %{instance | runner: runner}, state}
  end

  defp runner_metadata(%{} = metadata, _fallback) when map_size(metadata) > 0, do: metadata
  defp runner_metadata(_metadata, %{} = fallback), do: fallback
  defp runner_metadata(_metadata, _fallback), do: %{}

  defp stale_poll?(instance, payload, runner_id, runner_session_id) do
    sequence = poll_sequence(payload)

    case instance.runner do
      %{runner_id: ^runner_id, runner_session_id: ^runner_session_id} = runner ->
        is_integer(sequence) and sequence <= Map.get(runner, :last_poll_sequence, 0)

      _other ->
        false
    end
  end

  defp poll_sequence(%{"poll_sequence" => sequence}) when is_integer(sequence) and sequence > 0,
    do: sequence

  defp poll_sequence(_payload), do: nil

  defp reconcile_active_calls(instance, state, payload) do
    sequence = poll_sequence(payload)
    active_call_ids = Map.get(payload, "active_call_ids")

    # A missing or malformed snapshot is not evidence that any call was lost.
    valid_snapshot? =
      is_integer(sequence) and is_list(active_call_ids) and
        Enum.all?(active_call_ids, &(is_binary(&1) and String.trim(&1) != ""))

    {instance, state} =
      if valid_snapshot? do
        active_call_ids = MapSet.new(active_call_ids)
        runner = instance.runner

        missing_ids =
          instance.running
          |> Enum.filter(fn {call_id, call} ->
            call.runner_id == runner.runner_id and
              call.runner_session_id == runner.runner_session_id and
              not MapSet.member?(active_call_ids, call_id)
          end)
          |> Enum.map(fn {call_id, _call} -> call_id end)

        fail_call_ids(instance, state, missing_ids, @runner_call_missing_error)
      else
        {instance, state}
      end

    instance =
      if is_integer(sequence) do
        %{instance | runner: Map.put(instance.runner, :last_poll_sequence, sequence)}
      else
        instance
      end

    {instance, state}
  end

  defp expected_runner_session?(_runner, nil), do: true

  defp expected_runner_session?(runner, expected_runner)
       when is_map(runner) and is_map(expected_runner) do
    {expected_runner_id, expected_runner_session_id} = expected_runner_values(expected_runner)

    expected_runner_id != nil and expected_runner_session_id != nil and
      to_string(runner.runner_id) == expected_runner_id and
      to_string(runner.runner_session_id) == expected_runner_session_id
  end

  defp expected_runner_session?(_runner, _expected_runner), do: false

  defp expected_runner_values(expected_runner) when is_map(expected_runner) do
    runner_id =
      Map.get(expected_runner, "runner_id")
      |> normalize_optional_string()

    runner_session_id =
      Map.get(
        expected_runner,
        "runner_session_id"
      )
      |> normalize_optional_string()

    {runner_id, runner_session_id}
  end

  defp expected_runner_values(_expected_runner), do: {nil, nil}

  defp normalize_optional_string(nil), do: nil

  defp normalize_optional_string(value) do
    case value |> to_string() |> String.trim() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_poll_params(instance, payload, %Config{} = cfg, runner_id, runner_session_id) do
    capacity_raw = Map.get(payload, "capacity", cfg.max_concurrency)

    capacity =
      cond do
        is_integer(capacity_raw) ->
          capacity_raw

        is_float(capacity_raw) ->
          trunc(capacity_raw)

        is_binary(capacity_raw) ->
          case Integer.parse(String.trim(capacity_raw)) do
            {parsed, ""} -> parsed
            _ -> cfg.max_concurrency
          end

        true ->
          cfg.max_concurrency
      end

    capacity = capacity |> max(0) |> min(cfg.max_concurrency)

    active_execute =
      instance.running
      |> Enum.count(fn {_id, call} ->
        call.runner_id == runner_id and call.runner_session_id == runner_session_id and
          not background_control_call?(call)
      end)

    capacity = max(0, min(capacity, cfg.max_concurrency - active_execute))

    control_capacity_raw = Map.get(payload, "control_capacity", 0)

    control_capacity =
      cond do
        is_integer(control_capacity_raw) ->
          control_capacity_raw

        is_float(control_capacity_raw) ->
          trunc(control_capacity_raw)

        is_binary(control_capacity_raw) ->
          case Integer.parse(String.trim(control_capacity_raw)) do
            {parsed, ""} -> parsed
            _other -> 0
          end

        true ->
          0
      end
      |> max(0)
      |> min(@max_background_control_capacity)

    active_control =
      instance.running
      |> Enum.count(fn {_id, call} ->
        call.runner_id == runner_id and call.runner_session_id == runner_session_id and
          background_control_call?(call)
      end)

    control_capacity =
      max(0, min(control_capacity, @max_background_control_capacity - active_control))

    max_wait_raw =
      Map.get(
        payload,
        "max_wait_seconds",
        cfg.poll_max_wait_seconds
      )

    max_wait_seconds =
      cond do
        is_number(max_wait_raw) -> max_wait_raw * 1.0
        is_binary(max_wait_raw) -> parse_float(max_wait_raw)
        true -> cfg.poll_max_wait_seconds
      end
      |> clamp_float(0.0, cfg.poll_max_wait_seconds)
      |> min(cfg.runner_online_timeout_seconds)

    {capacity, control_capacity, seconds_to_ms(max_wait_seconds)}
  end

  defp maybe_schedule_auto_discovery(instance, runner_session_id, capacity, now_ms)
       when is_map(instance) and is_binary(runner_session_id) and is_integer(capacity) do
    cond do
      capacity <= 0 ->
        instance

      to_string(Map.get(instance, :auto_discovery_session_id, "")) == runner_session_id ->
        instance

      call_present?(instance, @auto_discovery_function) ->
        %{instance | auto_discovery_session_id: runner_session_id}

      true ->
        call = new_call(@auto_discovery_function, %{}, nil, now_ms, auto_discovery: true)

        %{
          instance
          | pending: instance.pending ++ [call],
            auto_discovery_session_id: runner_session_id
        }
    end
  end

  defp claim_tasks(
         instance,
         capacity,
         control_capacity,
         runner_id,
         runner_session_id,
         now_ms
       )
       when is_integer(capacity) and capacity >= 0 and is_integer(control_capacity) and
              control_capacity >= 0 do
    if (capacity <= 0 and control_capacity <= 0) or instance.pending == [] do
      {[], instance}
    else
      {claimed, rest, _execute_left, _control_left} =
        Enum.reduce(
          instance.pending,
          {[], [], capacity, control_capacity},
          fn call, {claimed, rest, execute_left, control_left} ->
            cond do
              background_control_call?(call) and control_left > 0 ->
                {[call | claimed], rest, execute_left, control_left - 1}

              not background_control_call?(call) and execute_left > 0 ->
                {[call | claimed], rest, execute_left - 1, control_left}

              true ->
                {claimed, [call | rest], execute_left, control_left}
            end
          end
        )

      claimed = Enum.reverse(claimed)
      rest = Enum.reverse(rest)

      claimed =
        Enum.map(claimed, fn call ->
          call
          |> Map.put(:status, :running)
          |> Map.put(:started_at_ms, now_ms)
          |> Map.put(:runner_id, runner_id)
          |> Map.put(:runner_session_id, runner_session_id)
        end)

      running =
        Enum.reduce(claimed, instance.running, fn call, acc ->
          Map.put(acc, call.call_id, call)
        end)

      instance = %{instance | pending: rest, running: running}
      {claimed, instance}
    end
  end

  defp task_payload(call) do
    payload = %{
      call_id: call.call_id,
      operation: Map.get(call, :operation, "execute"),
      function: call.function_name,
      arguments: call.arguments || %{}
    }

    payload
    |> maybe_put_task_value(:background_task_id, Map.get(call, :background_task_id))
    |> maybe_put_task_value(:cursor, Map.get(call, :cursor))
    |> maybe_put_task_value(:context, routing_context(Map.get(call, :execution_context)))
  end

  # Expose only routing metadata, never the internal authorization context.
  defp routing_context(%ExecutionContext{} = context) do
    %{
      chat_id: context.chat_id,
      root_chat_id: context.root_chat_id,
      user_id: context.owner_id
    }
  end

  defp routing_context(_context), do: nil

  defp maybe_put_task_value(payload, _key, nil), do: payload
  defp maybe_put_task_value(payload, _key, ""), do: payload
  defp maybe_put_task_value(payload, key, value), do: Map.put(payload, key, value)

  defp validate_completion(call, payload) do
    if background_control_call?(call) and background_attachments?(payload) do
      # Acknowledge delivery, but fail the task rather than retry the same invalid result.
      %{
        "result_raw" => %{
          "background_task_id" => call.background_task_id,
          "status" => "failed",
          "error" => %{
            "code" => "outlet_background_attachments_not_supported",
            "message" => "Background outlet calls cannot return media or artifacts.",
            "outcome" => "unknown"
          }
        }
      }
    else
      payload
    end
  end

  defp background_attachments?(payload) do
    result =
      case payload["result_raw"] do
        %{"result" => %{} = result} -> result
        _other -> %{}
      end

    Enum.any?(
      [
        payload["result_media"],
        payload["result_artifacts"],
        result["media"],
        result["artifacts"]
      ],
      &(&1 not in [nil, []])
    )
  end

  defp background_control_call?(call) when is_map(call) do
    Map.get(call, :operation, "execute") in [
      "background_start",
      "background_status",
      "background_cancel"
    ]
  end

  defp background_control_call?(_call), do: false

  defp call_present?(instance, function_name)
       when is_map(instance) and is_binary(function_name) do
    Enum.any?(instance.pending, &(&1.function_name == function_name)) or
      Enum.any?(instance.running, fn {_call_id, call} -> call.function_name == function_name end)
  end

  defp maybe_reply_prev_poll(nil), do: :ok

  defp maybe_reply_prev_poll(prev_waiter) do
    GenServer.reply(
      prev_waiter.from,
      {:ok, %{status: "idle", runner_id: prev_waiter.runner_id, tasks: []}}
    )
  end

  defp register_poll_waiter(
         instance,
         state,
         tool_instance_id,
         from,
         runner_id,
         runner_session_id,
         capacity,
         control_capacity,
         max_wait_ms
       ) do
    pid = elem(from, 0)
    monitor_ref = Process.monitor(pid)
    poll_id = make_ref()

    timer_ref =
      Process.send_after(self(), {:poll_timeout, tool_instance_id, poll_id}, max_wait_ms)

    waiter = %{
      id: poll_id,
      from: from,
      monitor_ref: monitor_ref,
      capacity: capacity,
      control_capacity: control_capacity,
      runner_id: runner_id,
      runner_session_id: runner_session_id,
      timer_ref: timer_ref
    }

    waiter_index = Map.put(state.waiter_index, monitor_ref, {:poll, tool_instance_id, poll_id})
    state = %{state | waiter_index: waiter_index}

    instance = %{instance | poll_waiter: waiter}
    {instance, state}
  end

  defp pop_poll_waiter(instance, state, _tool_instance_id) do
    case instance.poll_waiter do
      nil ->
        {instance, state, nil}

      waiter ->
        if waiter.timer_ref do
          _ = Process.cancel_timer(waiter.timer_ref)
        end

        Process.demonitor(waiter.monitor_ref, [:flush])
        waiter_index = Map.delete(state.waiter_index, waiter.monitor_ref)
        state = %{state | waiter_index: waiter_index}

        instance = %{instance | poll_waiter: nil}
        {instance, state, waiter}
    end
  end

  defp register_call_waiter(instance, state, tool_instance_id, call_id, from) do
    pid = elem(from, 0)
    monitor_ref = Process.monitor(pid)

    waiter = %{from: from, monitor_ref: monitor_ref}

    waiter_index = Map.put(state.waiter_index, monitor_ref, {:call, tool_instance_id, call_id})
    state = %{state | waiter_index: waiter_index}

    call_waiters = Map.put(instance.call_waiters, call_id, waiter)
    instance = %{instance | call_waiters: call_waiters}

    {instance, state}
  end

  # Sending a reply is not proof of receipt. Keep the caller monitor until
  # enqueue_and_wait acknowledges the handoff, before any subsequent DOWN.
  defp reply_to_call(state, %{from: from, monitor_ref: ref}, {:ok, _} = reply, [_ | _] = ids) do
    GenServer.reply(from, {:with_uploads, self(), ref, reply})
    put_in(state.waiter_index[ref], {:unclaimed_uploads, ids})
  end

  defp reply_to_call(state, waiter, reply, ids) do
    cleanup_uploads_async(ids)

    if waiter do
      GenServer.reply(waiter.from, reply)
      forget_waiter(state, waiter.monitor_ref)
    else
      state
    end
  end

  defp forget_waiter(state, ref) do
    Process.demonitor(ref, [:flush])
    %{state | waiter_index: Map.delete(state.waiter_index, ref)}
  end

  defp maybe_deliver_tasks(instance, state, _tool_instance_id, now_ms) do
    case instance.poll_waiter do
      nil ->
        {instance, state}

      waiter ->
        {claimed, instance} =
          claim_tasks(
            instance,
            waiter.capacity,
            waiter.control_capacity,
            waiter.runner_id,
            waiter.runner_session_id,
            now_ms
          )

        if claimed == [] do
          {instance, state}
        else
          if waiter.timer_ref do
            _ = Process.cancel_timer(waiter.timer_ref)
          end

          Process.demonitor(waiter.monitor_ref, [:flush])
          waiter_index = Map.delete(state.waiter_index, waiter.monitor_ref)
          state = %{state | waiter_index: waiter_index}

          GenServer.reply(
            waiter.from,
            {:ok,
             %{
               status: "ok",
               runner_id: waiter.runner_id,
               tasks: Enum.map(claimed, &task_payload/1)
             }}
          )

          instance = %{instance | poll_waiter: nil}
          {instance, state}
        end
    end
  end

  defp drop_poll_waiter_by_ref(state, tool_instance_id, poll_id, monitor_ref) do
    waiter_index = Map.delete(state.waiter_index, monitor_ref)
    state = %{state | waiter_index: waiter_index}

    case Map.get(state.instances, tool_instance_id) do
      nil ->
        {state, false}

      instance ->
        if instance.poll_waiter && instance.poll_waiter.id == poll_id do
          if instance.poll_waiter.timer_ref do
            _ = Process.cancel_timer(instance.poll_waiter.timer_ref)
          end

          instance = %{instance | poll_waiter: nil}
          state = put_instance(state, tool_instance_id, instance)
          {state, true}
        else
          {state, false}
        end
    end
  end

  defp drop_call_waiter_by_ref(state, tool_instance_id, call_id, monitor_ref) do
    waiter_index = Map.delete(state.waiter_index, monitor_ref)
    state = %{state | waiter_index: waiter_index}

    case Map.get(state.instances, tool_instance_id) do
      nil ->
        state

      instance ->
        pending = Enum.reject(instance.pending, &(&1.call_id == call_id))
        {call, running} = Map.pop(instance.running, call_id)
        discard_call_uploads([call])
        call_waiters = Map.delete(instance.call_waiters, call_id)
        instance = %{instance | pending: pending, running: running, call_waiters: call_waiters}
        put_instance(state, tool_instance_id, instance)
    end
  end

  defp fail_pending_session_calls(instance, state, previous_runner, error_text) do
    case previous_runner do
      %{runner_id: runner_id, runner_session_id: runner_session_id} ->
        runner_id = to_string(runner_id)
        runner_session_id = to_string(runner_session_id)

        {failed, pending} =
          Enum.split_with(instance.pending, fn call ->
            Map.get(call, :expected_runner_id) == runner_id and
              Map.get(call, :expected_runner_session_id) == runner_session_id
          end)

        {call_waiters, state} =
          Enum.reduce(failed, {instance.call_waiters, state}, fn call,
                                                                 {call_waiters, state_acc} ->
            case Map.pop(call_waiters, call.call_id) do
              {nil, call_waiters} ->
                {call_waiters, state_acc}

              {waiter, call_waiters} ->
                Process.demonitor(waiter.monitor_ref, [:flush])
                GenServer.reply(waiter.from, {:error, error_text})

                waiter_index = Map.delete(state_acc.waiter_index, waiter.monitor_ref)
                {call_waiters, %{state_acc | waiter_index: waiter_index}}
            end
          end)

        {%{instance | pending: pending, call_waiters: call_waiters}, state}

      _other ->
        {instance, state}
    end
  end

  defp fail_running_calls(instance, state, _tool_instance_id, error_text) do
    fail_call_ids(instance, state, Map.keys(instance.running), error_text)
  end

  defp fail_call_ids(instance, state, call_ids, error_text) do
    {instance, state} =
      Enum.reduce(call_ids, {instance, state}, fn call_id, {instance_acc, state_acc} ->
        {waiter, call_waiters} = Map.pop(instance_acc.call_waiters, call_id)
        instance_acc = %{instance_acc | call_waiters: call_waiters}

        state_acc =
          if waiter do
            Process.demonitor(waiter.monitor_ref, [:flush])
            GenServer.reply(waiter.from, {:error, error_text})
            waiter_index = Map.delete(state_acc.waiter_index, waiter.monitor_ref)
            %{state_acc | waiter_index: waiter_index}
          else
            state_acc
          end

        {instance_acc, state_acc}
      end)

    {failed, running} = Map.split(instance.running, call_ids)
    discard_call_uploads(Map.values(failed))
    {%{instance | running: running}, state}
  end

  defp fail_all_calls(instance, waiter_index, tool_instance_id, error_text) do
    {waiter_index, _} =
      Enum.reduce(instance.call_waiters, {waiter_index, 0}, fn {_call_id, waiter}, {idx_acc, n} ->
        Process.demonitor(waiter.monitor_ref, [:flush])
        GenServer.reply(waiter.from, {:error, error_text})
        {Map.delete(idx_acc, waiter.monitor_ref), n + 1}
      end)

    _tool_instance_id = tool_instance_id
    discard_call_uploads(Map.values(instance.running))

    instance = %{instance | pending: [], running: %{}, call_waiters: %{}}
    {instance, waiter_index}
  end

  # Only server-registered uploads belong to the call, never IDs from the runner.
  defp discard_call_uploads(calls) do
    ids = for %{uploaded_files: uploads} <- calls, {id, _file} <- uploads, do: id
    cleanup_uploads_async(ids)
  end

  defp cleanup_uploads_async([]), do: :ok

  defp cleanup_uploads_async(ids) do
    task = fn -> Enum.each(ids, &delete_upload/1) end

    case Task.Supervisor.start_child(BackgroundTaskSupervisor, task) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning("Outlet upload cleanup failed to start: #{inspect(reason)}")
    end
  catch
    :exit, reason -> Logger.warning("Outlet upload cleanup unavailable: #{inspect(reason)}")
  end

  defp delete_upload(id) do
    case Files.delete_file_and_maybe_payload(id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to delete outlet upload #{id}: #{inspect(reason)}")
    end
  catch
    kind, reason ->
      Logger.warning("Failed to delete outlet upload #{id}: #{inspect({kind, reason})}")
  end

  defp blank_to_default(value, default) when is_binary(value) and is_binary(default) do
    if String.trim(value) == "", do: default, else: value
  end

  defp notify_background_runner_connected(tool_instance_id, runner_id, runner_session_id) do
    notify_background_tasks(
      :reconcile_outlet_session,
      [tool_instance_id, runner_id, runner_session_id]
    )
  end

  defp notify_background_runner_replaced(tool_instance_id, runner_id, runner_session_id) do
    notify_background_tasks(
      :fail_outlet_session,
      [tool_instance_id, runner_id, runner_session_id]
    )
  end

  defp notify_background_tasks(function_name, args)
       when is_atom(function_name) and is_list(args) do
    module = IntellectualClub.BackgroundTasks

    if Code.ensure_loaded?(module) and function_exported?(module, function_name, length(args)) do
      _ =
        Task.Supervisor.start_child(
          BackgroundTaskSupervisor,
          fn ->
            try do
              apply(module, function_name, args)
            rescue
              exception ->
                Logger.warning(
                  "Outlet background reconciliation failed: #{Exception.message(exception)}"
                )
            catch
              kind, reason ->
                Logger.warning(
                  "Outlet background reconciliation stopped: #{inspect({kind, reason})}"
                )
            end
          end
        )
    end

    :ok
  end

  defp await_background_notification_tasks do
    await_background_notification_tasks(System.monotonic_time(:millisecond) + 1_000)
  end

  defp await_background_notification_tasks(deadline_ms) do
    supervisor = BackgroundTaskSupervisor

    if Process.whereis(supervisor) do
      case Task.Supervisor.children(supervisor) do
        [] ->
          :ok

        children ->
          if System.monotonic_time(:millisecond) < deadline_ms do
            Process.sleep(5)
            await_background_notification_tasks(deadline_ms)
          else
            Enum.each(children, &Task.Supervisor.terminate_child(supervisor, &1))
          end
      end
    end

    :ok
  end

  defp drain_waiters(state, error_text) do
    Enum.reduce(state.instances, state, fn {id, instance}, state ->
      {instance, state, waiter} = pop_poll_waiter(instance, state, id)
      maybe_reply_prev_poll(waiter)
      {_instance, waiter_index} = fail_all_calls(instance, state.waiter_index, id, error_text)
      %{state | waiter_index: waiter_index}
    end)
  end
end
