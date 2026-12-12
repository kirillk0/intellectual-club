defmodule IntellectualClub.BackgroundTasks.ReadCursor do
  @moduledoc """
  In-memory virtual read cursor for unread background output and subchat messages.

  Keeps track of how much output a parent chat has already observed for a given
  subchat generation or background tool task so callers receive only unread text
  without exposing opaque cursor tokens to the model. State is intentionally
  ephemeral across server restarts.
  """

  use GenServer

  @table :intellectual_club_read_cursors
  @default_ttl_ms :timer.hours(24)
  @default_prune_interval_ms :timer.minutes(15)

  @type subchat_read_mode :: :unread | :final_answer | :empty
  @type task_read_mode :: :unread | :final_answer | :empty

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    table =
      case :ets.whereis(@table) do
        :undefined ->
          :ets.new(@table, [
            :named_table,
            :set,
            :public,
            read_concurrency: true,
            write_concurrency: true
          ])

        existing ->
          existing
      end

    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    prune_interval_ms = Keyword.get(opts, :prune_interval_ms, @default_prune_interval_ms)
    schedule_prune(prune_interval_ms)

    {:ok, %{table: table, ttl_ms: ttl_ms, prune_interval_ms: prune_interval_ms}}
  end

  @impl true
  def handle_info(:prune, %{ttl_ms: ttl_ms, prune_interval_ms: prune_interval_ms} = state) do
    prune_expired(ttl_ms)
    schedule_prune(prune_interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc "Clears all virtual cursors (used in tests)."
  @spec clear_all() :: :ok
  def clear_all do
    case :ets.whereis(@table) do
      :undefined -> :ok
      table -> :ets.delete_all_objects(table) && :ok
    end
  end

  @doc "Reads the stored cursor state for a key."
  @spec get(term()) :: map() | nil
  def get(key) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      table ->
        case :ets.lookup(table, key) do
          [{^key, state}] when is_map(state) -> state
          _other -> nil
        end
    end
  end

  @doc "Stores cursor state for a key with a refreshed timestamp."
  @spec put(term(), map()) :: :ok
  def put(key, state) when is_map(state) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      table ->
        :ets.insert(table, {key, Map.put(state, :touched_at_ms, now_ms())})
        :ok
    end
  end

  @doc "Drops buffered output for deleted task IDs, including cursors in other parent chats."
  @spec delete_tasks([Ecto.UUID.t()]) :: :ok
  def delete_tasks([]), do: :ok

  def delete_tasks(ids) when is_list(ids) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      table ->
        ids = Map.from_keys(ids, true)

        :ets.select_delete(table, [
          {{{:bg_task, :_, :"$1"}, :_}, [{:is_map_key, :"$1", {:const, ids}}], [true]}
        ])

        :ok
    end
  end

  @doc "Deletes a single cursor entry."
  @spec delete(term()) :: :ok
  def delete(key) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      table -> :ets.delete(table, key) && :ok
    end
  end

  @doc """
  Marks a subchat generation as completely read up to `full_answer`.

  Used when a synchronous subchat invocation already delivered the full answer.
  """
  @spec mark_subchat_read(pos_integer(), pos_integer(), String.t()) :: :ok
  def mark_subchat_read(parent_chat_id, child_message_id, full_answer)
      when is_integer(parent_chat_id) and is_integer(child_message_id) and is_binary(full_answer) do
    offset = byte_size(full_answer)

    put(subchat_key(parent_chat_id, child_message_id), %{
      offset: offset,
      digest: digest(full_answer),
      completed_read?: true,
      reread_offset: 0
    })
  end

  def mark_subchat_read(_parent_chat_id, _child_message_id, _full_answer), do: :ok

  @doc """
  Reads unread subchat answer text up to `max_bytes`, advancing the virtual cursor.

  When `status == :completed` and all text was already read previously (for example
  when re-reading after parent context compaction), returns only `last_step_answer`
  with mode `:final_answer`.
  """
  @spec read_subchat(
          pos_integer(),
          pos_integer(),
          String.t(),
          String.t(),
          atom(),
          keyword()
        ) :: {String.t(), subchat_read_mode(), boolean()}
  def read_subchat(
        parent_chat_id,
        child_message_id,
        full_answer,
        last_step_answer,
        status,
        opts \\ []
      )
      when is_integer(parent_chat_id) and is_integer(child_message_id) and
             is_binary(full_answer) and is_binary(last_step_answer) and is_atom(status) and
             is_list(opts) do
    max_bytes = Keyword.get(opts, :max_bytes, :infinity)
    dry_run? = Keyword.get(opts, :dry_run?, false)
    reread_final? = Keyword.get(opts, :reread_final?, true)
    key = subchat_key(parent_chat_id, child_message_id)
    existing = get(key)

    start_offset = valid_prefix_offset(existing, full_answer)
    total_bytes = byte_size(full_answer)
    remaining = binary_part(full_answer, start_offset, total_bytes - start_offset)

    cond do
      remaining != "" ->
        {chunk, truncated?} = take_utf8_bytes(remaining, max_bytes)
        new_offset = start_offset + byte_size(chunk)
        prefix = binary_part(full_answer, 0, new_offset)

        maybe_put(
          key,
          %{
            offset: new_offset,
            digest: digest(prefix),
            completed_read?: status != :running and not truncated?,
            reread_offset: 0
          },
          dry_run?
        )

        {chunk, :unread, truncated?}

      status == :completed and reread_final? ->
        fallback =
          if String.trim(last_step_answer) != "", do: last_step_answer, else: full_answer

        fallback_size = byte_size(fallback)
        stored_reread = Map.get(existing || %{}, :reread_offset, 0)

        reread_offset =
          if is_integer(stored_reread) and stored_reread > 0 and stored_reread < fallback_size,
            do: stored_reread,
            else: 0

        slice = binary_part(fallback, reread_offset, fallback_size - reread_offset)
        {chunk, truncated?} = take_utf8_bytes(slice, max_bytes)
        next_reread_offset = if truncated?, do: reread_offset + byte_size(chunk), else: 0

        maybe_put(
          key,
          %{
            offset: start_offset,
            digest: digest(binary_part(full_answer, 0, start_offset)),
            completed_read?: true,
            reread_offset: next_reread_offset
          },
          dry_run?
        )

        {chunk, :final_answer, truncated?}

      true ->
        {"", :empty, false}
    end
  end

  @doc """
  Returns the backend cursor previously stored for a background tool task.
  """
  @spec task_backend_cursor(pos_integer(), String.t()) :: String.t() | nil
  def task_backend_cursor(parent_chat_id, task_id)
      when is_integer(parent_chat_id) and is_binary(task_id) do
    case get(task_key(parent_chat_id, task_id)) do
      %{cursor: cursor} when is_binary(cursor) and cursor != "" -> cursor
      _other -> nil
    end
  end

  def task_backend_cursor(_parent_chat_id, _task_id), do: nil

  @doc """
  Extracts unread output for a background tool task snapshot (`outlet` or `ssh`),
  advancing the virtual cursor without duplicating progress and terminal result text.
  """
  @spec read_task(pos_integer(), String.t(), map(), keyword()) ::
          {String.t(), task_read_mode(), boolean()}
  def read_task(parent_chat_id, task_id, snapshot, opts \\ [])
      when is_integer(parent_chat_id) and is_binary(task_id) and is_map(snapshot) and
             is_list(opts) do
    max_bytes = Keyword.get(opts, :max_bytes, :infinity)
    dry_run? = Keyword.get(opts, :dry_run?, false)
    reread_final? = Keyword.get(opts, :reread_final?, true)
    key = task_key(parent_chat_id, task_id)

    state =
      get(key) ||
        %{
          cursor: nil,
          pending_text: "",
          seen_progress?: false,
          seen_bytes: 0,
          terminal_read?: false,
          terminal_offset: 0,
          reread_offset: 0
        }

    status = snapshot |> Map.get("status", "") |> to_string()
    terminal? = status in ["completed", "failed", "canceled"]
    progress_text = join_progress_text(Map.get(snapshot, "progress"))
    has_more_progress? = Map.get(snapshot, "has_more_progress") == true
    next_cursor = normalize_cursor(Map.get(snapshot, "next_cursor")) || state.cursor
    result_text = extract_result_text(snapshot)

    if terminal? do
      read_terminal_task(
        key,
        state,
        progress_text,
        has_more_progress?,
        next_cursor,
        result_text,
        max_bytes,
        dry_run?,
        reread_final?
      )
    else
      combined = state.pending_text <> progress_text

      if combined == "" do
        maybe_put(key, %{state | cursor: next_cursor}, dry_run?)
        {"", if(has_more_progress?, do: :unread, else: :empty), has_more_progress?}
      else
        {chunk, truncated_chunk?} = take_utf8_bytes(combined, max_bytes)
        leftover = binary_part(combined, byte_size(chunk), byte_size(combined) - byte_size(chunk))
        more? = truncated_chunk? or leftover != "" or has_more_progress?

        maybe_put(
          key,
          %{
            state
            | cursor: next_cursor,
              pending_text: leftover,
              seen_progress?: true,
              seen_bytes: state.seen_bytes + byte_size(chunk)
          },
          dry_run?
        )

        {chunk, :unread, more?}
      end
    end
  end

  defp read_terminal_task(
         key,
         state,
         progress_text,
         has_more_progress?,
         next_cursor,
         result_text,
         max_bytes,
         dry_run?,
         reread_final?
       ) do
    cond do
      state.terminal_read? == true ->
        total_size = byte_size(result_text)

        cond do
          not reread_final? ->
            {"", :empty, false}

          total_size == 0 ->
            {"", :final_answer, false}

          true ->
            stored_reread = Map.get(state, :reread_offset, 0)

            reread_offset =
              if is_integer(stored_reread) and stored_reread > 0 and stored_reread < total_size,
                do: stored_reread,
                else: 0

            slice = binary_part(result_text, reread_offset, total_size - reread_offset)
            {chunk, truncated?} = take_utf8_bytes(slice, max_bytes)
            next_reread_offset = if truncated?, do: reread_offset + byte_size(chunk), else: 0

            maybe_put(key, Map.put(state, :reread_offset, next_reread_offset), dry_run?)
            {chunk, :final_answer, truncated?}
        end

      not state.seen_progress? and result_text != "" ->
        # Never observed running progress and have a final result_text: read directly
        # from result_text to avoid repeating chunked progress alongside the final result.
        offset = min(state.terminal_offset || 0, byte_size(result_text))
        remaining = binary_part(result_text, offset, byte_size(result_text) - offset)

        if remaining == "" do
          maybe_put(
            key,
            %{
              state
              | cursor: next_cursor,
                terminal_read?: true,
                terminal_offset: offset,
                reread_offset: 0
            },
            dry_run?
          )

          {"", :empty, false}
        else
          {chunk, truncated?} = take_utf8_bytes(remaining, max_bytes)
          new_offset = offset + byte_size(chunk)

          maybe_put(
            key,
            %{
              state
              | cursor: next_cursor,
                terminal_offset: new_offset,
                terminal_read?: not truncated?,
                reread_offset: 0
            },
            dry_run?
          )

          {chunk, :unread, truncated?}
        end

      true ->
        # Either running progress was already observed, or no final result_text exists
        # (e.g. failed/canceled tasks with diagnostics in progress events): drain all
        # remaining progress pages losslessly before marking terminal_read?.
        tail = state.pending_text <> progress_text

        effective_tail =
          if tail == "" and state.seen_bytes == 0 and not has_more_progress? and
               result_text != "" do
            result_text
          else
            tail
          end

        if effective_tail == "" do
          if has_more_progress? do
            maybe_put(
              key,
              %{
                state
                | cursor: next_cursor,
                  pending_text: "",
                  seen_progress?: true,
                  terminal_read?: false,
                  reread_offset: 0
              },
              dry_run?
            )

            {"", :unread, true}
          else
            maybe_put(
              key,
              %{
                state
                | cursor: next_cursor,
                  pending_text: "",
                  seen_progress?: true,
                  terminal_read?: true,
                  reread_offset: 0
              },
              dry_run?
            )

            {"", :empty, false}
          end
        else
          {chunk, truncated_chunk?} = take_utf8_bytes(effective_tail, max_bytes)

          leftover =
            binary_part(
              effective_tail,
              byte_size(chunk),
              byte_size(effective_tail) - byte_size(chunk)
            )

          more_remaining? = truncated_chunk? or leftover != "" or has_more_progress?

          maybe_put(
            key,
            %{
              state
              | cursor: next_cursor,
                pending_text: leftover,
                seen_progress?: true,
                seen_bytes: state.seen_bytes + byte_size(chunk),
                terminal_read?: not more_remaining?,
                reread_offset: 0
            },
            dry_run?
          )

          {chunk, :unread, more_remaining?}
        end
    end
  end

  defp maybe_put(_key, _state, true), do: :ok
  defp maybe_put(key, state, false), do: put(key, state)

  defp subchat_key(parent_chat_id, child_message_id),
    do: {:subchat, parent_chat_id, child_message_id}

  defp task_key(parent_chat_id, task_id), do: {:bg_task, parent_chat_id, task_id}

  defp valid_prefix_offset(%{offset: offset, digest: expected_digest}, full_answer)
       when is_integer(offset) and offset > 0 and is_binary(expected_digest) and
              offset <= byte_size(full_answer) do
    prefix = binary_part(full_answer, 0, offset)
    if digest(prefix) == expected_digest, do: offset, else: 0
  end

  defp valid_prefix_offset(_existing, _full_answer), do: 0

  defp digest(text) when is_binary(text), do: :crypto.hash(:sha256, text)

  defp join_progress_text(entries) when is_list(entries) do
    entries
    |> Enum.map(fn
      %{"text" => text} when is_binary(text) -> text
      %{text: text} when is_binary(text) -> text
      _other -> ""
    end)
    |> Enum.join("")
  end

  defp join_progress_text(_entries), do: ""

  defp extract_result_text(%{"result" => %{"text" => text}}) when is_binary(text), do: text
  defp extract_result_text(%{"result" => %{text: text}}) when is_binary(text), do: text
  defp extract_result_text(_snapshot), do: ""

  defp normalize_cursor(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_cursor(value) when is_integer(value) and value >= 0, do: Integer.to_string(value)
  defp normalize_cursor(_value), do: nil

  @doc false
  @spec take_utf8_bytes(String.t(), non_neg_integer() | :infinity) :: {String.t(), boolean()}
  def take_utf8_bytes(text, :infinity) when is_binary(text), do: {text, false}

  def take_utf8_bytes(text, max_bytes)
      when is_binary(text) and is_integer(max_bytes) and max_bytes >= 0 do
    cond do
      byte_size(text) <= max_bytes ->
        {text, false}

      max_bytes == 0 ->
        {"", true}

      true ->
        prefix = binary_part(text, 0, max_bytes)

        valid_prefix =
          if String.valid?(prefix) do
            prefix
          else
            1..4
            |> Enum.reduce_while("", fn trim, _acc ->
              size = max(max_bytes - trim, 0)
              candidate = binary_part(text, 0, size)
              if String.valid?(candidate), do: {:halt, candidate}, else: {:cont, ""}
            end)
          end

        {valid_prefix, byte_size(valid_prefix) < byte_size(text)}
    end
  end

  defp prune_expired(ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      table ->
        cutoff = now_ms() - ttl_ms

        table
        |> :ets.tab2list()
        |> Enum.each(fn
          {key, %{touched_at_ms: touched}} when is_integer(touched) and touched < cutoff ->
            :ets.delete(table, key)

          _other ->
            :ok
        end)

        :ok
    end
  end

  defp prune_expired(_ttl_ms), do: :ok

  defp schedule_prune(interval_ms) when is_integer(interval_ms) and interval_ms > 0 do
    Process.send_after(self(), :prune, interval_ms)
  end

  defp schedule_prune(_interval_ms), do: :ok

  defp now_ms, do: System.monotonic_time(:millisecond)
end
