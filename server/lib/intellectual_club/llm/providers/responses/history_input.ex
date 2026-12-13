defmodule IntellectualClub.Llm.Providers.Responses.HistoryInput do
  @moduledoc """
  Projects canonical persisted history into Responses API input items.
  """

  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Llm.Providers.Common.ToolCallHistory

  @responses_item_types MapSet.new([
                          "reasoning",
                          "function_call",
                          "function_call_output"
                        ])

  @doc """
  Builds Responses API `input[]` items from a linear message branch.
  """
  def build_input_items(history, opts \\ []) when is_list(history) and is_list(opts) do
    history
    |> Steering.project_history(:responses, &input_items_from_history_entry(&1, opts))
    |> Enum.flat_map(fn
      nil -> []
      %{} = item -> [item]
      _other -> []
    end)
  end

  defp input_items_from_history_entry(message, opts) do
    if History.trace_message?(message) do
      case History.message_role(message) do
        "user" ->
          input_contents =
            History.project_user_input_contents(message)

          [
            %{
              "type" => "message",
              "role" => "user",
              "content" => Media.responses_message_content(input_contents, opts)
            }
          ]

        "assistant" ->
          steps =
            message
            |> History.steps()
            |> Enum.sort_by(&History.sort_seq/1)
            |> Enum.map(fn step -> Enum.sort_by(History.items(step), &History.sort_seq/1) end)

          items = Enum.concat(steps)

          result_refs =
            ToolCallHistory.result_refs(items, fn item ->
              case item_for_tool_result(item) do
                %{} = map -> Map.get(map, "call_id")
                _other -> nil
              end
            end)

          # Answer phases and tool pairing span the entire message, whereas
          # artifact media belongs to the end of the step that produced it.
          last_answer_index = last_non_empty_answer_item_index(Enum.with_index(items))

          {out, _count} =
            Enum.flat_map_reduce(steps, 0, fn step_items, offset ->
              indexed = Enum.with_index(step_items, offset)

              {project_step(indexed, opts, result_refs, last_answer_index),
               offset + length(step_items)}
            end)

          if out == [] do
            fallback_text =
              History.project_text_for_item_types(message, History.assistant_answer_item_types())

            if String.trim(fallback_text) == "" do
              []
            else
              [synthesized_answer_item(fallback_text, "final_answer")]
            end
          else
            out
          end

        _other ->
          []
      end
    else
      case History.normalize_message(message) do
        nil ->
          []

        %{"role" => "user", "content" => text} ->
          [
            %{
              "type" => "message",
              "role" => "user",
              "content" => [%{"type" => "input_text", "text" => text}]
            }
          ]

        %{"role" => "assistant", "content" => text} ->
          [
            %{
              "type" => "message",
              "role" => "assistant",
              "status" => "completed",
              "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
            }
          ]
      end
    end
  end

  defp project_step(indexed, opts, result_refs, last_answer_index) do
    {artifacts, items} =
      Enum.split_with(indexed, fn {item, _} -> History.item_type(item) == :artifact end)

    # After compaction a carried steer can precede the same-step suffix.
    # Only a trailing steer belongs after the generated media.
    {trailing, body} =
      Enum.split_while(Enum.reverse(items), fn {item, _} ->
        History.item_type(item) == :steering and
          Enum.any?(History.opaque_payloads(item), &(&1["placement"] == "after_response"))
      end)

    project_indexed_items(Enum.reverse(body), opts, result_refs, last_answer_index) ++
      Media.artifact_followup_input_items(Enum.map(artifacts, &elem(&1, 0)), opts) ++
      project_indexed_items(Enum.reverse(trailing), opts, result_refs, last_answer_index)
  end

  defp project_indexed_items([], _opts, _result_refs, _last_answer_index), do: []

  defp project_indexed_items(
         [{item, _item_index} = indexed_item | rest],
         opts,
         result_refs,
         last_answer_index
       ) do
    case History.item_type(item) do
      :tool_result ->
        {batch_tail, remaining} =
          Enum.split_while(rest, fn {candidate, _index} ->
            History.item_type(candidate) == :tool_result
          end)

        result_items = Enum.map([indexed_item | batch_tail], &elem(&1, 0))

        output_items =
          Enum.flat_map(result_items, fn result_item ->
            case item_for_tool_result(result_item) do
              nil -> []
              %{} = map -> [map]
            end
          end)

        media_items =
          result_items
          |> Enum.map(&History.media_contents_for_item/1)
          |> Media.media_followup_input_items(opts)

        output_items ++
          media_items ++
          project_indexed_items(remaining, opts, result_refs, last_answer_index)

      _other ->
        project_indexed_item(indexed_item, opts, result_refs, last_answer_index) ++
          project_indexed_items(rest, opts, result_refs, last_answer_index)
    end
  end

  defp project_indexed_item({item, item_index}, opts, result_refs, last_answer_index) do
    case History.item_type(item) do
      :reasoning ->
        case extract_responses_item(item) do
          %{"type" => "reasoning", "encrypted_content" => encrypted} = payload
          when is_binary(encrypted) and encrypted != "" ->
            [sanitize_item(payload)]

          _other ->
            []
        end

      type when type in [:answer, :handoff_summary] ->
        text = History.item_text(item)

        if String.trim(text) == "" do
          []
        else
          [synthesized_answer_item(text, answer_phase(item_index, last_answer_index))]
        end

      :tool_call ->
        case item_for_tool_call(item) do
          nil ->
            []

          %{} = map ->
            if ToolCallHistory.paired?(item, Map.get(map, "call_id"), result_refs) do
              [map]
            else
              []
            end
        end

      :steering ->
        case Media.responses_message_content(History.contents(item), opts) do
          [] -> []
          content -> [%{"type" => "message", "role" => "user", "content" => content}]
        end

      _other ->
        []
    end
  end

  defp item_for_tool_call(item) do
    case extract_responses_item(item) do
      %{} = responses_item ->
        case get_any(responses_item, ["type"]) do
          "function_call" -> sanitize_item(responses_item)
          "reasoning" -> nil
          _other -> nil
        end

      _other ->
        tool_meta = extract_tool_meta(item)
        raw = tool_meta |> get_any(["raw"])

        if is_map(raw) and is_map(get_any(raw, ["function"])) do
          fn_spec = get_any(raw, ["function"]) || %{}

          name = fn_spec |> get_any(["name"]) |> to_string() |> String.trim()
          call_id = raw |> get_any(["id"]) |> to_string() |> String.trim()
          args = fn_spec |> get_any(["arguments"]) |> normalize_arguments_json()

          if name == "" do
            nil
          else
            %{
              "type" => "function_call",
              "id" =>
                "fc_" <>
                  if(call_id == "", do: Integer.to_string(History.sort_seq(item)), else: call_id),
              "call_id" => if(call_id == "", do: nil, else: call_id),
              "name" => name,
              "arguments" => args
            }
          end
        else
          name = tool_meta |> get_any(["name"]) |> to_string() |> String.trim()

          call_id =
            tool_meta
            |> get_any(["tool_call_id", "call_id"])
            |> to_string()
            |> String.trim()

          args = tool_meta |> get_any(["arguments"]) |> normalize_arguments_json()

          if name == "" do
            nil
          else
            %{
              "type" => "function_call",
              "id" =>
                "fc_" <>
                  if(call_id == "", do: Integer.to_string(History.sort_seq(item)), else: call_id),
              "call_id" => if(call_id == "", do: nil, else: call_id),
              "name" => name,
              "arguments" => args
            }
          end
        end
    end
  end

  defp item_for_tool_result(item) do
    case extract_responses_item(item) do
      %{} = responses_item ->
        case get_any(responses_item, ["type"]) do
          "function_call_output" ->
            sanitize_item(responses_item)

          "reasoning" ->
            nil

          _other ->
            nil
        end

      _other ->
        tool_meta = extract_tool_meta(item)

        call_id =
          tool_meta
          |> get_any(["tool_call_id", "call_id"])
          |> to_string()
          |> String.trim()

        text = History.item_text(item)

        %{
          "type" => "function_call_output",
          "id" =>
            "fco_" <>
              if(call_id == "", do: Integer.to_string(History.sort_seq(item)), else: call_id),
          "call_id" => if(call_id == "", do: nil, else: call_id),
          "output" => text
        }
    end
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

  defp last_non_empty_answer_item_index(indexed_items) when is_list(indexed_items) do
    Enum.reduce(indexed_items, nil, fn {item, index}, acc ->
      case History.item_type(item) do
        type when type in [:answer, :handoff_summary] ->
          if item |> History.item_text() |> String.trim() == "", do: acc, else: index

        _other ->
          acc
      end
    end)
  end

  defp answer_phase(item_index, last_answer_index)
       when is_integer(item_index) and is_integer(last_answer_index) do
    if item_index == last_answer_index, do: "final_answer", else: "commentary"
  end

  defp answer_phase(_item_index, _last_answer_index), do: "final_answer"

  defp synthesized_answer_item(text, phase) do
    %{
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "phase" => phase,
      "content" => [
        %{
          "type" => "output_text",
          "text" => text,
          "annotations" => []
        }
      ]
    }
  end

  defp sanitize_item(item) when is_map(item) do
    item_type = get_any(item, ["type"]) |> to_string()
    id = get_any(item, ["id"])

    if item_type == "reasoning" and is_binary(id) and String.starts_with?(id, "rs_") do
      Map.delete(Map.new(item), "id")
    else
      Map.new(item)
    end
  end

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

  defp get_any(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, &Map.get(map, &1))
  end

  defp get_any(_map, _keys), do: nil
end
