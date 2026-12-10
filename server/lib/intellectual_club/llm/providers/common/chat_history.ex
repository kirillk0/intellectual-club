defmodule IntellectualClub.Llm.Providers.Common.ChatHistory do
  @moduledoc """
  Projects canonical persisted history into Chat Completions messages.
  """

  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Llm.Providers.Common.ToolCallHistory

  @responses_item_types MapSet.new([
                          "message",
                          "reasoning",
                          "function_call",
                          "function_call_output"
                        ])

  @doc """
  Builds Chat Completions-compatible history from a linear message branch.
  """
  def build_messages(history, opts \\ []) when is_list(history) and is_list(opts) do
    history
    |> Steering.project_history(:chat, &messages_from_history_entry(&1, opts))
    |> Enum.flat_map(&normalize_payload_message/1)
  end

  defp messages_from_history_entry(message, opts) do
    if History.trace_message?(message) do
      case History.message_role(message) do
        "user" ->
          input_contents =
            History.project_user_input_contents(message)

          [
            %{
              "role" => "user",
              "content" => Media.chat_message_content(input_contents, opts)
            }
          ]

        "assistant" ->
          steps =
            message
            |> History.steps()
            |> Enum.sort_by(&History.sort_seq/1)

          result_refs =
            steps
            |> Enum.flat_map(&History.items/1)
            |> ToolCallHistory.result_refs(fn item ->
              item
              |> tool_result_payload()
              |> get_any(["tool_call_id", "call_id"])
            end)

          emitted = Enum.flat_map(steps, &messages_from_step(&1, opts, result_refs))

          if emitted == [] do
            fallback_text =
              History.project_text_for_item_types(message, History.assistant_answer_item_types())

            if String.trim(fallback_text) == "" do
              []
            else
              [%{"role" => "assistant", "content" => fallback_text}]
            end
          else
            emitted
          end

        _other ->
          []
      end
    else
      case History.normalize_message(message) do
        nil -> []
        normalized -> [normalized]
      end
    end
  end

  defp normalize_payload_message(%{} = message) do
    role =
      message
      |> Map.get("role")
      |> normalize_chat_role()

    case role do
      "user" ->
        content = Map.get(message, "content")

        [
          Map.put(Map.new(message), "role", "user")
          |> Map.put("content", History.normalize_content(content))
        ]

      "assistant" ->
        content = Map.get(message, "content")

        [
          Map.put(Map.new(message), "role", "assistant")
          |> Map.put("content", History.normalize_content(content))
        ]

      "tool" ->
        content = Map.get(message, "content")

        [
          Map.put(Map.new(message), "role", "tool")
          |> Map.put("content", History.normalize_content(content))
        ]

      _other ->
        case History.normalize_message(message) do
          nil -> []
          normalized -> [normalized]
        end
    end
  end

  defp normalize_payload_message(_other), do: []

  defp messages_from_step(step, opts, result_refs) do
    items = step |> History.items() |> Enum.sort_by(&History.sort_seq/1)

    items
    |> Enum.chunk_by(&(History.item_type(&1) == :steering))
    |> Enum.flat_map(fn [first | _rest] = trace_items ->
      if History.item_type(first) == :steering do
        Enum.flat_map(trace_items, &steering_message(&1, opts))
      else
        messages_from_trace_items(trace_items, opts, result_refs)
      end
    end)
  end

  defp steering_message(item, opts) do
    case Media.chat_message_content(History.contents(item), opts) do
      "" -> []
      text -> [%{"role" => "user", "content" => text}]
    end
  end

  defp messages_from_trace_items(items, opts, result_refs) do
    {answer_parts, tool_calls, tool_results} =
      Enum.reduce(items, {[], [], []}, fn item, {answers_acc, calls_acc, results_acc} ->
        case History.item_type(item) do
          type when type in [:answer, :handoff_summary] ->
            {[History.item_text(item) | answers_acc], calls_acc, results_acc}

          :tool_call ->
            call =
              case tool_call_payload(item) do
                %{} = payload -> payload
                _other -> nil
              end

            next_calls =
              if is_map(call) and
                   ToolCallHistory.paired?(item, tool_call_id(call), result_refs) do
                [{item, call} | calls_acc]
              else
                calls_acc
              end

            {answers_acc, next_calls, results_acc}

          :tool_result ->
            {answers_acc, calls_acc, [tool_result_payload(item) | results_acc]}

          :artifact ->
            {answers_acc, calls_acc, results_acc}

          :reasoning ->
            {answers_acc, calls_acc, results_acc}

          _other ->
            {answers_acc, calls_acc, results_acc}
        end
      end)

    answer_text =
      answer_parts
      |> Enum.reverse()
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    tool_calls_with_items = Enum.reverse(tool_calls)
    tool_calls = Enum.map(tool_calls_with_items, fn {_item, call} -> call end)
    tool_results = Enum.reverse(tool_results)

    assistant_message =
      case Keyword.get(opts, :assistant_message_builder) do
        builder when is_function(builder, 3) ->
          builder.(items, answer_text, tool_calls_with_items)

        _other ->
          %{"role" => "assistant", "content" => answer_text}
          |> maybe_put("tool_calls", tool_calls, tool_calls != [])
          |> Map.merge(reasoning_fields(items))
      end

    tool_call_ids =
      tool_calls
      |> Enum.map(&tool_call_id/1)

    tool_call_ids_by_item_id =
      tool_calls_with_items
      |> Enum.flat_map(fn {item, call} ->
        item_id = History.item_id(item)
        call_id = tool_call_id(call)

        if is_integer(item_id) and call_id != "" do
          [{item_id, call_id}]
        else
          []
        end
      end)
      |> Map.new()

    projected_results =
      tool_results
      |> Enum.with_index()
      |> Enum.map(fn {result, idx} ->
        text =
          result
          |> get_any(["content", "text"])
          |> to_string()

        linked_call_id =
          result
          |> get_any(["tool_call_item_id"])
          |> case do
            item_id when is_integer(item_id) -> Map.get(tool_call_ids_by_item_id, item_id)
            _other -> nil
          end

        call_id =
          [
            linked_call_id,
            result
            |> get_any(["tool_call_id", "call_id"])
            |> to_string()
            |> String.trim(),
            Enum.at(tool_call_ids, idx) |> to_string() |> String.trim()
          ]
          |> Enum.find("", &present_string?/1)

        text =
          if String.trim(text) == "" do
            "(tool returned no output)"
          else
            text
          end

        base_messages =
          if call_id == "" do
            []
          else
            [
              %{"role" => "tool", "content" => text, "tool_call_id" => call_id}
            ]
          end

        {base_messages, Map.get(result, "media_contents", [])}
      end)

    tool_messages = Enum.flat_map(projected_results, &elem(&1, 0))

    media_messages =
      projected_results
      |> Enum.map(&elem(&1, 1))
      |> Media.media_followup_messages(opts)

    tool_messages = tool_messages ++ media_messages

    if assistant_message["content"] in [nil, "", []] and tool_calls == [] and
         map_size(Map.drop(assistant_message, ["role", "content"])) == 0 do
      tool_messages
    else
      [assistant_message | tool_messages]
    end
  end

  defp reasoning_fields(items) do
    items
    |> Enum.filter(&(History.item_type(&1) == :reasoning))
    |> Enum.flat_map(&History.opaque_payloads/1)
    |> Enum.reduce(%{}, fn payload, acc ->
      case Map.get(payload, "chat_completion_reasoning") do
        %{} = fields ->
          fields = Map.take(fields, ["reasoning_details", "reasoning", "reasoning_content"])

          if Enum.any?(fields, fn {_key, value} -> value not in [nil, "", []] end),
            do: Map.merge(acc, fields),
            else: acc

        _other ->
          acc
      end
    end)
  end

  defp tool_call_id(call) when is_map(call) do
    call
    |> get_any(["id"])
    |> to_string()
    |> String.trim()
  end

  defp tool_call_id(_call), do: ""

  defp tool_call_payload(item) do
    responses_item = extract_responses_item(item)

    cond do
      is_map(responses_item) and get_any(responses_item, ["type"]) == "function_call" ->
        call_id =
          responses_item
          |> get_any(["call_id", "id"])
          |> to_string()
          |> String.trim()

        name = responses_item |> get_any(["name"]) |> to_string() |> String.trim()

        arguments =
          responses_item
          |> get_any(["arguments"])
          |> normalize_arguments_json()

        if name == "" do
          nil
        else
          %{
            "id" =>
              if(call_id == "",
                do: "call_" <> Integer.to_string(History.sort_seq(item)),
                else: call_id
              ),
            "type" => "function",
            "function" => %{
              "name" => name,
              "arguments" => arguments
            }
          }
        end

      true ->
        tool_meta = extract_tool_meta(item)
        raw = tool_meta |> get_any(["raw"])

        if is_map(raw) and is_map(get_any(raw, ["function"])) do
          call_id =
            raw
            |> get_any(["id"])
            |> to_string()
            |> String.trim()

          call_id =
            if call_id == "" do
              tool_meta
              |> get_any(["tool_call_id", "call_id"])
              |> to_string()
              |> String.trim()
            else
              call_id
            end

          if call_id == "" do
            raw
          else
            Map.put(Map.new(raw), "id", call_id)
          end
        else
          call_id =
            tool_meta
            |> get_any(["tool_call_id", "call_id"])
            |> to_string()
            |> String.trim()

          name = tool_meta |> get_any(["name"]) |> to_string() |> String.trim()

          arguments =
            tool_meta |> get_any(["arguments"]) |> normalize_arguments_json()

          if name == "" do
            nil
          else
            %{
              "id" =>
                if(call_id == "",
                  do: "call_" <> Integer.to_string(History.sort_seq(item)),
                  else: call_id
                ),
              "type" => "function",
              "function" => %{
                "name" => name,
                "arguments" => arguments
              }
            }
          end
        end
    end
  end

  defp tool_result_payload(item) do
    responses_item = extract_responses_item(item)
    tool_meta = extract_tool_meta(item)

    text =
      case responses_item do
        %{} ->
          responses_output_text(responses_item)

        _other ->
          History.item_text(item)
      end

    text =
      if String.trim(text) == "" do
        History.item_text(item)
      else
        text
      end

    call_id =
      case responses_item do
        %{} ->
          responses_item
          |> get_any(["call_id"])
          |> to_string()
          |> String.trim()

        _other ->
          ""
      end
      |> case do
        "" ->
          tool_meta
          |> get_any(["tool_call_id", "call_id"])
          |> to_string()
          |> String.trim()

        value ->
          value
      end

    %{
      "content" => text,
      "tool_call_id" => call_id,
      "tool_call_item_id" => History.tool_call_item_id(item),
      "media_contents" => History.media_contents_for_item(item)
    }
  end

  defp extract_responses_item(item) do
    item
    |> History.opaque_payloads()
    |> Enum.find_value(fn payload ->
      responses_item = get_any(payload, ["responses_item"])

      cond do
        is_map(responses_item) ->
          Map.new(responses_item)

        is_map(payload) and
            MapSet.member?(
              @responses_item_types,
              to_string(get_any(payload, ["type"]) || "")
            ) ->
          Map.new(payload)

        true ->
          nil
      end
    end)
  end

  defp extract_tool_meta(item) do
    item
    |> History.opaque_payloads()
    |> Enum.find(%{}, fn payload ->
      not is_map(get_any(payload, ["responses_item"])) and
        (Map.has_key?(payload, "tool_call_id") or Map.has_key?(payload, "call_id") or
           Map.has_key?(payload, "raw") or Map.has_key?(payload, "name"))
    end)
  end

  defp responses_output_text(item_map) when is_map(item_map) do
    output = get_any(item_map, ["output"])

    cond do
      is_binary(output) ->
        output

      is_list(output) ->
        output
        |> Enum.map(&responses_content_part_text/1)
        |> Enum.filter(&is_binary/1)
        |> Enum.join("")

      is_nil(output) ->
        ""

      true ->
        Jason.encode!(%{"output" => output})
    end
  end

  defp responses_content_part_text(part) when is_map(part) do
    type = get_any(part, ["type"])

    cond do
      type in ["output_text", "input_text", "text", "summary_text", "reasoning_text"] ->
        get_any(part, ["text"])

      type == "refusal" ->
        get_any(part, ["refusal"])

      true ->
        nil
    end
  end

  defp responses_content_part_text(_other), do: nil

  defp normalize_arguments_json(nil), do: "{}"

  defp normalize_arguments_json(%{} = arguments) do
    Jason.encode!(arguments)
  end

  defp normalize_arguments_json(arguments) when is_binary(arguments) do
    arguments
    |> String.trim()
    |> case do
      "" -> "{}"
      text -> text
    end
  end

  defp normalize_arguments_json(other), do: to_string(other)

  defp normalize_chat_role("user"), do: "user"
  defp normalize_chat_role("assistant"), do: "assistant"
  defp normalize_chat_role("tool"), do: "tool"
  defp normalize_chat_role(_other), do: nil

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_other), do: false

  defp maybe_put(map, _key, _value, false), do: map
  defp maybe_put(map, key, value, true), do: Map.put(map, key, value)

  defp get_any(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, &Map.get(map, &1))
  end

  defp get_any(_map, _keys), do: nil
end
