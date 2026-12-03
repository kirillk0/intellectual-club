defmodule IntellectualClub.Tools.BackgroundTasksTool do
  @moduledoc """
  Built-in `background_tasks` quasi-alias automatically injected whenever a chat
  has at least one enabled background tool or subchat function.

  Exposes `background_tasks__wait` (which also serves as an immediate status check
  when `timeout_seconds` is `0`) and `background_tasks__cancel`. Both accept typed
  identifiers: `"chat:<id>"` for subchats and `"task:<uuid>"` for background tool
  tasks (`outlet` / `ssh`).
  """

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.ReadCursor
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Generation.ToolExecution
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.ToolInstance

  require Ash.Query

  @alias_name "background_tasks"
  @builtin_marker :builtin_background_tasks
  @terminal_task_statuses [:completed, :failed, :canceled]
  @default_max_output_tokens 20_000
  @default_wait_poll_interval_ms 250
  @truncation_hint "[output truncated — call background_tasks__wait with timeout_seconds: 0 to read more]"
  @compact_truncation_hint "[truncated]"
  @min_chunk_bytes_for_hint 4

  @spec alias_name() :: String.t()
  def alias_name, do: @alias_name

  @spec builtin_marker() :: atom()
  def builtin_marker, do: @builtin_marker

  @spec builtin_marker?(term()) :: boolean()
  def builtin_marker?(@builtin_marker), do: true
  def builtin_marker?(_other), do: false

  @spec safe_to_interrupt?(String.t()) :: boolean()
  def safe_to_interrupt?("wait"), do: true
  def safe_to_interrupt?(_function_name), do: false

  @spec tool_group() :: map()
  def tool_group do
    %{
      alias: @alias_name,
      tool_instance: %{name: "Background Tasks", description: ""},
      type: "builtin-background-tasks",
      type_title: "Background Tasks",
      type_description:
        "Built-in controls for waiting on, checking, and canceling background subchats (`chat:<id>`) and background tasks (`task:<uuid>`).",
      instance_context: nil,
      functions: functions()
    }
  end

  @spec functions() :: [map()]
  def functions do
    [
      %{
        name: "wait",
        description:
          "Wait until all listed background subchats or tasks finish (default), or any one finishes " <>
            "with wait_mode=any, or timeout_seconds expires, and immediately return each item's " <>
            "status, activity summary, and unread output (or final answer on re-read). " <>
            "No separate status check is needed after waiting. Pass timeout_seconds=0 to check " <>
            "current status and unread output immediately without waiting.",
        parameters_schema: %{
          "type" => "object",
          "properties" => %{
            "ids" => %{
              "type" => "array",
              "items" => %{"type" => "string"},
              "minItems" => 1,
              "description" =>
                "Typed background IDs returned by background tools, e.g. \"chat:123\" or \"task:<uuid>\"."
            },
            "wait_mode" => %{
              "type" => "string",
              "enum" => ["all", "any"],
              "default" => "all",
              "description" =>
                "Wait for all listed items (default) or any one item to finish. An already finished item satisfies \"any\" immediately."
            },
            "timeout_seconds" => %{
              "type" => "number",
              "minimum" => 0,
              "description" =>
                "Maximum wait in seconds (fractional seconds allowed). Omit to wait without a time limit; pass 0 to check current status and unread output immediately."
            }
          },
          "required" => ["ids"],
          "additionalProperties" => false
        },
        enabled: true,
        safe_to_interrupt: true,
        is_background_function: false
      },
      %{
        name: "cancel",
        description:
          "Cancel a running background subchat (\"chat:<id>\") or background task (\"task:<uuid>\") " <>
            "owned by the current chat, and return its status and any remaining unread output.",
        parameters_schema: %{
          "type" => "object",
          "properties" => %{
            "id" => %{
              "type" => "string",
              "description" =>
                "Typed background ID to cancel, e.g. \"chat:123\" or \"task:<uuid>\"."
            }
          },
          "required" => ["id"],
          "additionalProperties" => false
        },
        enabled: true,
        safe_to_interrupt: false,
        is_background_function: false
      }
    ]
  end

  @spec execute(String.t(), map(), ExecutionContext.t() | nil) ::
          {:ok, ExecutionResult.t(), non_neg_integer()} | {:error, String.t()}
  def execute("wait", args, %ExecutionContext{} = context) when is_map(args) do
    with {:ok, owner_id} <- required_positive_integer(context.owner_id, "owner_id"),
         {:ok, parent_chat_id} <- required_positive_integer(context.chat_id, "chat_id"),
         {:ok, refs} <- parse_wait_ids(args),
         {:ok, wait_mode} <- parse_wait_mode(args),
         {:ok, timeout_ms, requested_timeout} <- parse_wait_timeout(args, context),
         actor = %User{id: owner_id},
         {:ok, source_tool_instance_ids} <- authorize_refs(refs, parent_chat_id, actor),
         max_output_tokens = resolve_max_output_tokens(source_tool_instance_ids, actor),
         {:ok, timed_out?} <- wait_for_refs(refs, parent_chat_id, actor, timeout_ms, wait_mode) do
      result =
        render_wait_result(
          refs,
          parent_chat_id,
          actor,
          timed_out?,
          requested_timeout,
          max_output_tokens
        )

      {:ok, result, max_output_tokens}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute("wait", _args, _context) do
    {:error, "Waiting for background tasks requires generation execution context."}
  end

  def execute("cancel", args, %ExecutionContext{} = context) when is_map(args) do
    with {:ok, owner_id} <- required_positive_integer(context.owner_id, "owner_id"),
         {:ok, parent_chat_id} <- required_positive_integer(context.chat_id, "chat_id"),
         {:ok, ref} <- parse_single_id(args),
         actor = %User{id: owner_id},
         {:ok, source_tool_instance_ids} <- authorize_refs([ref], parent_chat_id, actor),
         max_output_tokens = resolve_max_output_tokens(source_tool_instance_ids, actor),
         {:ok, rendered} <- cancel_ref(ref, parent_chat_id, actor, max_output_tokens) do
      {:ok,
       ExecutionResult.normalize(%ExecutionResult{
         text: rendered.text,
         raw: rendered.raw,
         media: [],
         artifacts: [],
         file_references: Map.get(rendered, :file_references, [])
       }), max_output_tokens}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute("cancel", _args, _context) do
    {:error, "Canceling background tasks requires generation execution context."}
  end

  def execute(function_name, _args, _context) when is_binary(function_name) do
    {:error, "Unknown background_tasks function: #{function_name}"}
  end

  defp parse_wait_ids(args) do
    case Map.get(args, "ids") do
      [_ | _] = raw_ids ->
        raw_ids
        |> Enum.reduce_while({:ok, []}, fn raw_id, {:ok, acc} ->
          case TaskRef.parse(raw_id) do
            {:ok, parsed} ->
              {:cont, {:ok, [parsed | acc]}}

            :error ->
              {:halt,
               {:error,
                "ids must contain valid typed IDs such as \"chat:123\" or \"task:<uuid>\""}}
          end
        end)
        |> case do
          {:ok, parsed} -> {:ok, parsed |> Enum.reverse() |> Enum.uniq()}
          error -> error
        end

      _other ->
        {:error,
         "ids must be a non-empty list of typed IDs such as \"chat:123\" or \"task:<uuid>\""}
    end
  end

  defp parse_single_id(args) do
    case Map.get(args, "id") do
      value when is_binary(value) ->
        case TaskRef.parse(value) do
          {:ok, parsed} ->
            {:ok, parsed}

          :error ->
            {:error, "id must be a valid typed ID such as \"chat:123\" or \"task:<uuid>\""}
        end

      _other ->
        {:error, "id is required"}
    end
  end

  defp parse_wait_mode(args) do
    case Map.get(args, "wait_mode") do
      value when value in [nil, "all"] -> {:ok, :all}
      "any" -> {:ok, :any}
      _other -> {:error, "wait_mode must be \"all\" or \"any\""}
    end
  end

  defp parse_wait_timeout(args, context) do
    case Map.get(args, "timeout_seconds") do
      nil ->
        {:ok, :infinity, nil}

      value when is_number(value) and value >= 0 ->
        timeout_ms = ceil(value * 1000)
        remaining_ms = remaining_wait_ms(timeout_ms, context)
        {:ok, remaining_ms, value}

      _other ->
        {:error, "timeout_seconds must be a non-negative number"}
    end
  end

  defp remaining_wait_ms(timeout_ms, %ExecutionContext{
         tool_call_created_at: %DateTime{} = started_at
       })
       when is_integer(timeout_ms) and timeout_ms >= 0 do
    elapsed_ms =
      DateTime.utc_now()
      |> DateTime.diff(started_at, :millisecond)
      |> max(0)
      |> min(timeout_ms)

    max(timeout_ms - elapsed_ms, 0)
  end

  defp remaining_wait_ms(timeout_ms, _context) when is_integer(timeout_ms) and timeout_ms >= 0,
    do: timeout_ms

  defp authorize_refs(refs, parent_chat_id, actor) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, tool_ids} ->
      case authorize_ref(ref, parent_chat_id, actor) do
        {:ok, tool_instance_id} ->
          next_ids =
            if is_integer(tool_instance_id) and tool_instance_id > 0,
              do: [tool_instance_id | tool_ids],
              else: tool_ids

          {:cont, {:ok, next_ids}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp authorize_ref({:subchat, chat_id}, parent_chat_id, actor) do
    case Subagent.fetch_parent_subchat(chat_id, parent_chat_id, actor) do
      {:ok, chat} ->
        {:ok, chat.parent_tool_instance_id}

      {:error, :not_found} ->
        {:error, "Subchat #{TaskRef.format_subchat(chat_id)} was not found in this chat."}
    end
  end

  defp authorize_ref({:task, task_id}, parent_chat_id, actor) do
    case fetch_scoped_task(task_id, parent_chat_id, actor) do
      {:ok, task} ->
        {:ok, task.tool_instance_id}

      {:error, :not_found} ->
        {:error, "Background task #{TaskRef.format_task(task_id)} was not found in this chat."}
    end
  end

  defp fetch_scoped_task(task_id, parent_chat_id, actor)
       when is_binary(task_id) and is_integer(parent_chat_id) do
    case Ash.get(BackgroundTask, task_id, actor: actor) do
      {:ok, %BackgroundTask{} = task}
      when is_nil(task.source_chat_id) or task.source_chat_id == parent_chat_id ->
        {:ok, task}

      _other ->
        {:error, :not_found}
    end
  end

  defp resolve_max_output_tokens([], _actor), do: @default_max_output_tokens

  defp resolve_max_output_tokens(tool_instance_ids, actor) do
    ids = Enum.uniq(tool_instance_ids)

    ToolInstance
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :max_output_tokens])
    |> Ash.read(actor: actor)
    |> case do
      {:ok, [_ | _] = instances} ->
        instances
        |> Enum.map(& &1.max_output_tokens)
        |> Enum.filter(&(is_integer(&1) and &1 >= 0))
        |> case do
          [] -> @default_max_output_tokens
          limits -> Enum.max(limits)
        end

      _other ->
        @default_max_output_tokens
    end
  end

  defp wait_for_refs(refs, parent_chat_id, actor, timeout_ms, wait_mode) do
    deadline =
      if timeout_ms == :infinity,
        do: :infinity,
        else: System.monotonic_time(:millisecond) + timeout_ms

    do_wait_for_refs(refs, parent_chat_id, actor, deadline, wait_mode)
  end

  defp do_wait_for_refs(refs, parent_chat_id, actor, deadline, wait_mode) do
    with {:ok, terminal_flags} <- check_refs_terminal(refs, parent_chat_id, actor) do
      finished? =
        case wait_mode do
          :all -> Enum.all?(terminal_flags)
          :any -> Enum.any?(terminal_flags)
        end

      remaining_ms =
        if deadline == :infinity,
          do: wait_poll_interval_ms(),
          else: max(deadline - System.monotonic_time(:millisecond), 0)

      if finished? or remaining_ms == 0 do
        {:ok, not finished?}
      else
        ToolExecution.interruptible(fn ->
          Process.sleep(min(remaining_ms, wait_poll_interval_ms()))
        end)

        do_wait_for_refs(refs, parent_chat_id, actor, deadline, wait_mode)
      end
    end
  end

  defp check_refs_terminal(refs, parent_chat_id, actor) do
    task_ids =
      for {:task, id} <- refs, do: id

    task_statuses =
      if task_ids == [] do
        {:ok, %{}}
      else
        BackgroundTask
        |> Ash.Query.filter(id in ^task_ids)
        |> Ash.Query.select([:id, :status, :source_chat_id])
        |> Ash.read(actor: actor)
        |> case do
          {:ok, tasks} ->
            valid_tasks =
              Enum.filter(tasks, fn task ->
                is_nil(task.source_chat_id) or task.source_chat_id == parent_chat_id
              end)

            if length(valid_tasks) != length(task_ids) do
              {:error, :not_found}
            else
              {:ok, Map.new(valid_tasks, &{&1.id, &1.status in @terminal_task_statuses})}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end

    with {:ok, tasks_terminal} <- task_statuses do
      Enum.reduce_while(refs, {:ok, []}, fn
        {:task, id}, {:ok, acc} ->
          {:cont, {:ok, [Map.fetch!(tasks_terminal, id) | acc]}}

        {:subchat, chat_id}, {:ok, acc} ->
          case Subagent.wait_status(chat_id, parent_chat_id, actor) do
            {:ok, %{terminal?: terminal?}} -> {:cont, {:ok, [terminal? | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end)
    end
  end

  defp render_wait_result(
         refs,
         parent_chat_id,
         actor,
         timed_out?,
         requested_timeout,
         max_output_tokens
       ) do
    total_budget = total_text_byte_budget(max_output_tokens)

    timeout_suffix =
      if timed_out? and requested_timeout not in [nil, 0, 0.0] do
        "\n\n(timed out after #{format_timeout_seconds(requested_timeout)} — call background_tasks__wait again to keep waiting)"
      else
        ""
      end

    separator_bytes = max(length(refs) - 1, 0) * 2
    prepared_entries = Enum.map(refs, &prepare_ref(&1, parent_chat_id, actor))

    suffix_minimums =
      future_reserved_sums(prepared_entries, separator_bytes + byte_size(timeout_suffix))

    total_count = length(prepared_entries)

    {blocks, raw_items, file_refs, _used_bytes} =
      prepared_entries
      |> Enum.zip(suffix_minimums)
      |> Enum.with_index()
      |> Enum.reduce({[], [], [], 0}, fn {{entry, future_min}, idx},
                                         {blocks, raws, files, used_bytes} ->
        remaining_count = total_count - idx
        pool = max(total_budget - used_bytes - future_min, 0)
        extra = max(pool - entry.min_reserved_bytes, 0)
        item_total_budget = min(pool, entry.min_reserved_bytes + div(extra, remaining_count))
        {chunk_budget, hint} = choose_budget_and_hint(entry, item_total_budget)
        rendered = render_prepared_entry(entry, parent_chat_id, chunk_budget, hint)

        {
          [rendered.text | blocks],
          [rendered.raw | raws],
          files ++ Map.get(rendered, :file_references, []),
          used_bytes + byte_size(rendered.text)
        }
      end)

    blocks = Enum.reverse(blocks)
    raw_items = Enum.reverse(raw_items)
    text = Enum.join(blocks, "\n\n") <> timeout_suffix

    ExecutionResult.normalize(%ExecutionResult{
      text: text,
      raw: %{
        "items" => raw_items,
        "timed_out" => timed_out?
      },
      media: [],
      artifacts: [],
      file_references: file_refs
    })
  end

  defp future_reserved_sums(entries, trailing_bytes) do
    {sums, _acc} =
      entries
      |> Enum.reverse()
      |> Enum.map_reduce(trailing_bytes, fn entry, acc ->
        {acc, acc + entry.min_reserved_bytes}
      end)

    Enum.reverse(sums)
  end

  defp choose_budget_and_hint(entry, item_total_budget) do
    cond do
      entry.full_rendered_bytes <= item_total_budget ->
        {:infinity, entry.full_hint}

      entry.full_truncated? and entry.full_chunk_bytes == 0 ->
        hint =
          cond do
            entry.full_hint_framing_bytes <= item_total_budget -> @truncation_hint
            entry.compact_hint_framing_bytes <= item_total_budget -> @compact_truncation_hint
            true -> nil
          end

        {:infinity, hint}

      entry.full_hint_framing_bytes + @min_chunk_bytes_for_hint <= item_total_budget ->
        {item_total_budget - entry.full_hint_framing_bytes, @truncation_hint}

      entry.compact_hint_framing_bytes + @min_chunk_bytes_for_hint <= item_total_budget ->
        {item_total_budget - entry.compact_hint_framing_bytes, @compact_truncation_hint}

      true ->
        {max(item_total_budget - entry.no_hint_framing_bytes, 0), nil}
    end
  end

  defp prepare_ref({:subchat, chat_id}, parent_chat_id, actor) do
    case Subagent.prepare_unread_snapshot(chat_id, parent_chat_id, actor) do
      {:ok, prepared} ->
        %{
          kind: :subchat,
          prepared: prepared,
          full_truncated?: prepared.full_truncated?,
          full_chunk_bytes: prepared.full_chunk_bytes,
          full_hint: prepared.full_hint,
          full_rendered_bytes: prepared.full_rendered_bytes,
          full_hint_framing_bytes: prepared.full_hint_framing_bytes,
          compact_hint_framing_bytes: prepared.compact_hint_framing_bytes,
          no_hint_framing_bytes: prepared.no_hint_framing_bytes,
          min_reserved_bytes: prepared.min_reserved_bytes
        }

      {:error, reason} ->
        ref_id = TaskRef.format_subchat(chat_id)
        err = error_message(reason)
        text = "[#{ref_id} | error]\n#{err}"
        size = byte_size(text)

        %{
          kind: :static,
          full_truncated?: false,
          full_chunk_bytes: 0,
          full_hint: nil,
          full_rendered_bytes: size,
          full_hint_framing_bytes: size,
          compact_hint_framing_bytes: size,
          no_hint_framing_bytes: size,
          min_reserved_bytes: size,
          rendered: %{
            text: text,
            raw: %{"id" => ref_id, "status" => "error", "error" => err},
            file_references: []
          }
        }
    end
  end

  defp prepare_ref({:task, task_id}, parent_chat_id, actor) do
    stored_cursor = ReadCursor.task_backend_cursor(parent_chat_id, task_id)

    case BackgroundTasks.snapshot(task_id, stored_cursor, actor.id) do
      {:ok, snapshot} ->
        prepared = prepare_task_snapshot(task_id, parent_chat_id, snapshot)

        %{
          kind: :task,
          prepared: prepared,
          full_truncated?: prepared.full_truncated?,
          full_chunk_bytes: prepared.full_chunk_bytes,
          full_hint: prepared.full_hint,
          full_rendered_bytes: prepared.full_rendered_bytes,
          full_hint_framing_bytes: prepared.full_hint_framing_bytes,
          compact_hint_framing_bytes: prepared.compact_hint_framing_bytes,
          no_hint_framing_bytes: prepared.no_hint_framing_bytes,
          min_reserved_bytes: prepared.min_reserved_bytes
        }

      {:error, reason} ->
        ref_id = TaskRef.format_task(task_id)
        err = error_message(reason)
        text = "[#{ref_id} | error]\n#{err}"
        size = byte_size(text)

        %{
          kind: :static,
          full_truncated?: false,
          full_chunk_bytes: 0,
          full_hint: nil,
          full_rendered_bytes: size,
          full_hint_framing_bytes: size,
          compact_hint_framing_bytes: size,
          no_hint_framing_bytes: size,
          min_reserved_bytes: size,
          rendered: %{
            text: text,
            raw: %{"id" => ref_id, "status" => "error", "error" => err},
            file_references: []
          }
        }
    end
  end

  defp render_prepared_entry(
         %{kind: :subchat, prepared: prepared},
         parent_chat_id,
         max_bytes,
         hint
       ) do
    {:ok, rendered} =
      Subagent.render_prepared_snapshot(prepared, parent_chat_id, max_bytes,
        truncation_hint: hint
      )

    rendered
  end

  defp render_prepared_entry(%{kind: :task, prepared: prepared}, parent_chat_id, max_bytes, hint) do
    render_prepared_task_snapshot(prepared, parent_chat_id, max_bytes, hint)
  end

  defp render_prepared_entry(
         %{kind: :static, rendered: rendered},
         _parent_chat_id,
         _max_bytes,
         _hint
       ),
       do: rendered

  defp cancel_ref({:subchat, chat_id}, parent_chat_id, actor, max_output_tokens) do
    with {:ok, prepared} <-
           Subagent.cancel_subchat_and_prepare(chat_id, parent_chat_id, actor,
             reread_final?: false
           ) do
      {max_bytes, hint} =
        choose_budget_and_hint(prepared, total_text_byte_budget(max_output_tokens))

      Subagent.render_prepared_snapshot(prepared, parent_chat_id, max_bytes,
        truncation_hint: hint
      )
    end
  end

  defp cancel_ref({:task, task_id}, parent_chat_id, actor, max_output_tokens) do
    stored_cursor = ReadCursor.task_backend_cursor(parent_chat_id, task_id)

    case BackgroundTasks.cancel(task_id, actor.id, stored_cursor) do
      {:ok, snapshot} ->
        prepared = prepare_task_snapshot(task_id, parent_chat_id, snapshot, reread_final?: false)

        {max_bytes, hint} =
          choose_budget_and_hint(prepared, total_text_byte_budget(max_output_tokens))

        {:ok, render_prepared_task_snapshot(prepared, parent_chat_id, max_bytes, hint)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prepare_task_snapshot(task_id, parent_chat_id, snapshot, opts \\ []) do
    reread_final? = Keyword.get(opts, :reread_final?, true)
    ref_id = TaskRef.format_task(task_id)
    status = snapshot |> Map.get("status", "unknown") |> to_string()
    elapsed_seconds = task_elapsed_seconds(snapshot, status)
    exit_code = task_exit_code(snapshot)
    status_detail = non_empty_string(Map.get(snapshot, "status_detail"))

    time_part =
      if status in ["queued", "running"] do
        "elapsed #{format_duration(elapsed_seconds)}"
      else
        format_duration(elapsed_seconds)
      end

    exit_part =
      if status in ["completed", "failed", "canceled"] and is_integer(exit_code),
        do: "exit #{exit_code}",
        else: nil

    base_header_parts =
      [ref_id, status, exit_part, time_part, status_detail]
      |> Enum.reject(&is_nil/1)

    {full_chunk, read_mode, full_truncated?} =
      ReadCursor.read_task(parent_chat_id, task_id, snapshot,
        max_bytes: :infinity,
        dry_run?: true,
        reread_final?: reread_final?
      )

    full_hint = if full_truncated?, do: @truncation_hint, else: nil

    full_rendered_bytes =
      format_task_text(
        base_header_parts,
        status,
        snapshot,
        full_chunk,
        read_mode,
        full_truncated?,
        full_hint,
        reread_final?
      )
      |> byte_size()

    full_hint_framing_bytes =
      (format_task_text(
         base_header_parts,
         status,
         snapshot,
         "x",
         read_mode,
         true,
         @truncation_hint,
         reread_final?
       )
       |> byte_size()) - 1

    compact_hint_framing_bytes =
      (format_task_text(
         base_header_parts,
         status,
         snapshot,
         "x",
         read_mode,
         true,
         @compact_truncation_hint,
         reread_final?
       )
       |> byte_size()) - 1

    no_hint_framing_bytes =
      (format_task_text(
         base_header_parts,
         status,
         snapshot,
         "x",
         read_mode,
         true,
         nil,
         reread_final?
       )
       |> byte_size()) - 1

    file_references =
      if not reread_final? and read_mode == :empty do
        []
      else
        extract_task_file_references(snapshot)
      end

    %{
      task_id: task_id,
      ref_id: ref_id,
      snapshot: snapshot,
      status: status,
      elapsed_seconds: elapsed_seconds,
      exit_code: exit_code,
      base_header_parts: base_header_parts,
      file_references: file_references,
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

  defp render_prepared_task_snapshot(prepared, parent_chat_id, max_bytes, truncation_hint) do
    %{
      task_id: task_id,
      ref_id: ref_id,
      snapshot: snapshot,
      status: status,
      elapsed_seconds: elapsed_seconds,
      exit_code: exit_code,
      base_header_parts: base_header_parts,
      file_references: file_references,
      reread_final?: reread_final?
    } = prepared

    {chunk, read_mode, truncated?} =
      ReadCursor.read_task(parent_chat_id, task_id, snapshot,
        max_bytes: max_bytes,
        reread_final?: reread_final?
      )

    text =
      format_task_text(
        base_header_parts,
        status,
        snapshot,
        chunk,
        read_mode,
        truncated?,
        truncation_hint,
        reread_final?
      )

    raw = %{
      "id" => ref_id,
      "background_task_id" => task_id,
      "kind" => Map.get(snapshot, "kind"),
      "status" => status,
      "exit_code" => exit_code,
      "elapsed_seconds" => elapsed_seconds,
      "read_mode" => Atom.to_string(read_mode),
      "truncated" => truncated?
    }

    %{
      text: text,
      raw: raw,
      file_references: file_references
    }
  end

  defp format_task_text(
         base_header_parts,
         status,
         snapshot,
         chunk,
         read_mode,
         truncated?,
         truncation_hint,
         reread_final?
       ) do
    header_parts =
      if read_mode == :final_answer,
        do: base_header_parts ++ ["final output"],
        else: base_header_parts

    header = "[" <> Enum.join(header_parts, " | ") <> "]"

    body =
      case status do
        s when s in ["queued", "running"] ->
          cond do
            chunk != "" -> chunk
            truncated? -> ""
            true -> "(no new output)"
          end

        "completed" ->
          cond do
            chunk != "" -> chunk
            truncated? -> ""
            not reread_final? and read_mode == :empty -> "(no new output)"
            true -> "(no output)"
          end

        "failed" ->
          err_text = format_task_error(Map.get(snapshot, "error"))

          if chunk == "",
            do: "Error: #{err_text}",
            else: chunk <> "\n\nError: #{err_text}"

        "canceled" ->
          if chunk == "",
            do: "Task was canceled.",
            else: chunk <> "\n\nTask was canceled."

        _other ->
          chunk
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

  defp extract_task_file_references(%{
         "status" => "completed",
         "kind" => kind,
         "result" => %{} = result
       }) do
    file_refs = List.wrap(Map.get(result, "file_references"))
    artifacts = List.wrap(Map.get(result, "artifacts"))

    if kind in ["fork", "spawn"] do
      file_refs ++ artifacts
    else
      file_refs
    end
  end

  defp extract_task_file_references(_snapshot), do: []

  defp task_elapsed_seconds(snapshot, status) do
    started_at =
      parse_iso8601(Map.get(snapshot, "started_at")) ||
        parse_iso8601(Map.get(snapshot, "created_at"))

    end_at =
      if status in ["queued", "running"] do
        DateTime.utc_now()
      else
        parse_iso8601(Map.get(snapshot, "finished_at")) ||
          parse_iso8601(Map.get(snapshot, "updated_at")) ||
          DateTime.utc_now()
      end

    case started_at do
      %DateTime{} = started -> max(DateTime.diff(end_at, started, :second), 0)
      _other -> 0
    end
  end

  defp parse_iso8601(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _other -> nil
    end
  end

  defp parse_iso8601(%DateTime{} = dt), do: dt
  defp parse_iso8601(_other), do: nil

  defp task_exit_code(%{"result" => %{"raw" => %{"exit_code" => code}}}) when is_integer(code),
    do: code

  defp task_exit_code(%{"result" => %{"exit_code" => code}}) when is_integer(code), do: code
  defp task_exit_code(_snapshot), do: nil

  defp format_task_error(%{"message" => message}) when is_binary(message) and message != "",
    do: message

  defp format_task_error(%{"code" => code}) when is_binary(code) and code != "", do: code
  defp format_task_error(error) when is_binary(error) and error != "", do: error
  defp format_task_error(nil), do: "Background task failed."
  defp format_task_error(other), do: inspect(other)

  defp non_empty_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_value), do: nil

  defp total_text_byte_budget(max_output_tokens)
       when is_integer(max_output_tokens) and max_output_tokens > 0 do
    # Matches `TokenCounter.estimate/1` (`ceil(byte_size / 3.5)`) so formatted text
    # never overflows `Executor.limit_execution_result/2` after cursors advance.
    trunc(max_output_tokens * 3.5)
  end

  defp total_text_byte_budget(_max_output_tokens), do: 0

  defp wait_poll_interval_ms do
    Application.get_env(
      :intellectual_club,
      :background_wait_poll_interval_ms,
      @default_wait_poll_interval_ms
    )
  end

  defp format_duration(seconds) when is_integer(seconds) and seconds < 60, do: "#{seconds}s"

  defp format_duration(seconds) when is_integer(seconds) do
    "#{div(seconds, 60)}m#{rem(seconds, 60)}s"
  end

  defp format_duration(_other), do: "0s"

  defp format_timeout_seconds(seconds) when is_integer(seconds), do: "#{seconds}s"

  defp format_timeout_seconds(seconds) when is_float(seconds) do
    "#{:erlang.float_to_binary(seconds, [:compact, decimals: 6])}s"
  end

  defp required_positive_integer(value, _field) when is_integer(value) and value > 0,
    do: {:ok, value}

  defp required_positive_integer(_value, field), do: {:error, "#{field} is required"}

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(reason), do: inspect(reason)
end
