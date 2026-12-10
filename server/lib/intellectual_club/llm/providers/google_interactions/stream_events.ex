defmodule IntellectualClub.Llm.Providers.GoogleInteractions.StreamEvents do
  @moduledoc """
  Google Interactions API streaming event reducer.
  """

  alias IntellectualClub.Llm.Providers.GoogleInteractions.Payload

  @opaque_sequence 10_000
  @retryable_http_status_codes MapSet.new([429, 502, 503, 504, 507, 520])
  @retryable_error_codes MapSet.new([
                           "resource_exhausted",
                           "unavailable",
                           "deadline_exceeded",
                           "internal",
                           "rate_limit_exceeded",
                           "server_is_overloaded"
                         ])

  @type trace_event :: IntellectualClub.Generation.RuntimeTrace.trace_event()

  @type event ::
          {:trace, trace_event()}
          | {:response_complete, map()}
          | {:response_error, map()}

  @spec new_state() :: map()
  def new_state do
    %{
      buffer: "",
      current_event: nil,
      data_lines: [],
      steps_by_index: %{},
      closed_indexes: MapSet.new(),
      argument_deltas: %{},
      done?: false
    }
  end

  @spec handle_event(map(), map(), map(), (event() -> any())) :: map()
  def handle_event(state, %{"event_type" => "error"} = obj, raw_request, emit) do
    error = Map.get(obj, "error") || %{}

    emit.(
      {:response_error,
       %{
         provider: :google_interactions,
         status_code: provider_error_status_code(error),
         url: nil,
         retryable: retryable_provider_error_payload?(error),
         error_kind: "provider",
         error_text: provider_error_text(error, "Provider error"),
         raw_request: raw_request,
         raw_response: obj
       }}
    )

    %{state | done?: true}
  end

  def handle_event(state, %{"event_type" => "step.start"} = obj, _raw_request, emit) do
    index = Map.get(obj, "index")
    step = Map.get(obj, "step")

    if is_integer(index) and is_map(step) do
      item_key = item_key(index, step)
      item_type = canonical_item_type(step)

      emit.({:trace, {:ensure_item, item_key, item_type, index + 1}})
      emit_step_final_contents(index, step, emit)

      put_step(state, index, step)
    else
      state
    end
  end

  def handle_event(state, %{"event_type" => "step.delta"} = obj, _raw_request, emit) do
    index = Map.get(obj, "index")
    delta = Map.get(obj, "delta")

    if is_integer(index) and is_map(delta) do
      handle_step_delta(state, index, delta, emit)
    else
      state
    end
  end

  def handle_event(state, %{"event_type" => "step.stop"} = obj, _raw_request, emit) do
    index = Map.get(obj, "index")

    if is_integer(index) do
      step = state |> Map.get(:steps_by_index, %{}) |> Map.get(index, %{"type" => "model_output"})
      emit_step_final_contents(index, with_arguments(step, state, index), emit)
      %{state | closed_indexes: MapSet.put(state.closed_indexes, index)}
    else
      state
    end
  end

  def handle_event(state, %{"event_type" => "interaction.completed"} = obj, raw_request, emit) do
    interaction = if is_map(obj["interaction"]), do: obj["interaction"], else: %{}
    finish_interaction(interaction, state, raw_request, emit)

    %{state | done?: true}
  end

  def handle_event(state, %{"event_type" => "interaction.failed"} = obj, raw_request, emit) do
    interaction = Map.get(obj, "interaction") || %{}

    emit.(
      {:response_error,
       %{
         provider: :google_interactions,
         status_code: nil,
         url: nil,
         retryable: false,
         error_kind: "provider",
         error_text: "Interaction failed.",
         raw_request: raw_request,
         raw_response: interaction
       }}
    )

    %{state | done?: true}
  end

  def handle_event(state, _obj, _raw_request, _emit), do: state

  @spec emit_completed_response(map(), map(), (event() -> any())) :: :ok
  def emit_completed_response(response, raw_request, emit)
      when is_map(response) and is_map(raw_request) and is_function(emit, 1) do
    finish_interaction(response, new_state(), raw_request, emit)
  end

  defp finish_interaction(%{"status" => status} = interaction, _state, raw_request, emit)
       when status in ["failed", "cancelled", "budget_exceeded"] do
    emit.(
      {:response_error,
       %{
         provider: :google_interactions,
         status_code: nil,
         url: nil,
         retryable: false,
         error_kind: "provider",
         error_text: "Interaction finished with status #{status}.",
         raw_request: raw_request,
         raw_response: interaction
       }}
    )

    :ok
  end

  defp finish_interaction(response, state, raw_request, emit) do
    streamed =
      state.steps_by_index
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {index, step} -> {index, with_arguments(step, state, index)} end)

    streamed_calls =
      for {index, %{"type" => "function_call"} = step} <- streamed,
          into: %{},
          do: {item_key(index, step), {index, step}}

    snapshot = response["steps"]
    snapshot? = is_list(snapshot) and snapshot != []
    indexed = if snapshot?, do: Enum.with_index(snapshot, &{&2, &1}), else: streamed
    limited? = response["status"] == "incomplete"

    steps =
      Enum.flat_map(indexed, fn
        {index, %{"type" => "function_call"} = step} ->
          {complete?, source} =
            case Map.get(streamed_calls, item_key(index, step)) do
              {source_index, source} ->
                {MapSet.member?(state.closed_indexes, source_index) or
                   (snapshot? and not limited?), source}

              nil ->
                {snapshot?, nil}
            end

          step = Map.update(step, "arguments", nil, &final_arguments(&1, source))
          if complete? and valid_call?(step), do: [{index, normalize_step(step)}], else: []

        {index, %{} = step} ->
          Enum.map(Payload.response_steps(%{"steps" => [step]}), &{index, &1})

        _other ->
          []
      end)

    valid_calls = call_keys(steps)

    dropped =
      MapSet.difference(
        MapSet.union(MapSet.new(Map.keys(streamed_calls)), call_keys(indexed)),
        valid_calls
      )

    Enum.each(dropped, &emit.({:trace, {:drop_item, &1}}))
    Enum.each(steps, fn {index, step} -> emit_step_final_contents(index, step, emit) end)

    stop_reason =
      cond do
        MapSet.size(valid_calls) > 0 -> :tool_calls
        limited? or MapSet.size(dropped) > 0 -> :max_tokens
        response["status"] == "completed" -> :end_turn
        true -> :other
      end

    response = Map.put(response, "steps", Enum.map(steps, &elem(&1, 1)))
    usage = normalize_usage(Map.get(response, "usage"))
    emit.({:trace, {:set_step_raw_response, response}})
    emit.({:trace, {:set_step_usage, usage}})
    emit.({:trace, {:set_step_response_final, true}})

    emit.(
      {:response_complete,
       %{
         provider: :google_interactions,
         stop_reason: stop_reason,
         raw_request: raw_request,
         raw_response: response,
         usage: usage
       }}
    )

    :ok
  end

  defp handle_step_delta(state, index, %{"type" => "text", "text" => text}, emit)
       when is_binary(text) do
    step =
      state
      |> step_for_index(index, "model_output")
      |> append_text_content(text)

    item_key = item_key(index, step)
    emit.({:trace, {:ensure_item, item_key, :answer, index + 1}})
    emit.({:trace, {:append_text, item_key, :answer, 1, text}})

    put_step(state, index, step)
  end

  defp handle_step_delta(state, index, %{"type" => "thought_signature"} = delta, emit) do
    signature = Map.get(delta, "signature")

    step =
      state
      |> step_for_index(index, "thought")
      |> maybe_put_non_empty("signature", signature)

    item_key = item_key(index, step)

    emit.({:trace, {:ensure_item, item_key, :reasoning, index + 1}})
    emit.({:trace, {:set_opaque, item_key, :reasoning, @opaque_sequence, opaque_step(step)}})

    put_step(state, index, step)
  end

  defp handle_step_delta(
         state,
         index,
         %{"type" => "thought_summary", "content" => %{} = content},
         emit
       ) do
    text = content_text(content)

    step =
      state
      |> step_for_index(index, "thought")
      |> append_summary_content(content)

    item_key = item_key(index, step)
    emit.({:trace, {:ensure_item, item_key, :reasoning, index + 1}})

    if text != "" do
      emit.({:trace, {:append_text, item_key, :reasoning, 1, text}})
    end

    emit.({:trace, {:set_opaque, item_key, :reasoning, @opaque_sequence, opaque_step(step)}})

    put_step(state, index, step)
  end

  defp handle_step_delta(
         state,
         index,
         %{"type" => "arguments_delta", "arguments" => fragment},
         emit
       )
       when is_binary(fragment) do
    step = step_for_index(state, index, "function_call")
    key = item_key(index, step)
    previous = Map.get(state.argument_deltas, index, [])

    if previous == [] do
      emit.({:trace, {:ensure_item, key, :tool_call, index + 1}})

      emit.(
        {:trace,
         {:set_text, key, :tool_call, 1,
          "Tool call: #{step["name"]}\nCall ID: #{step["id"] || step["call_id"]}\nArguments:\n" <>
            fragment}}
      )
    else
      emit.({:trace, {:append_text, key, :tool_call, 1, fragment}})
    end

    state = put_step(state, index, step)
    %{state | argument_deltas: Map.put(state.argument_deltas, index, [fragment | previous])}
  end

  defp handle_step_delta(state, index, delta, emit) do
    step =
      state
      |> step_for_index(index, infer_step_type(delta))
      |> append_delta_payload(delta)

    item_key = item_key(index, step)
    item_type = canonical_item_type(step)

    emit.({:trace, {:ensure_item, item_key, item_type, index + 1}})
    emit.({:trace, {:set_opaque, item_key, item_type, @opaque_sequence, opaque_step(step)}})

    put_step(state, index, step)
  end

  defp emit_step_final_contents(index, step, emit) when is_map(step) do
    step = normalize_step(step)
    item_key = item_key(index, step)

    case canonical_item_type(step) do
      :answer ->
        text = step |> Map.get("content", []) |> text_from_content_list()
        emit.({:trace, {:ensure_item, item_key, :answer, index + 1}})

        if text != "" do
          emit.({:trace, {:set_text, item_key, :answer, 1, text}})
        end

      :reasoning ->
        text = step |> Map.get("summary", []) |> text_from_content_list()
        emit.({:trace, {:ensure_item, item_key, :reasoning, index + 1}})

        if text != "" do
          emit.({:trace, {:set_text, item_key, :reasoning, 1, text}})
        end

        emit.({:trace, {:set_opaque, item_key, :reasoning, @opaque_sequence, opaque_step(step)}})

      :tool_call ->
        emit_function_call_trace(index, step, emit)

      :tool_result ->
        text = step |> Map.get("result") |> result_text()
        emit.({:trace, {:ensure_item, item_key, :tool_result, index + 1}})

        if text != "" do
          emit.({:trace, {:set_text, item_key, :tool_result, 1, text}})
        end

        emit.(
          {:trace, {:set_opaque, item_key, :tool_result, @opaque_sequence, opaque_step(step)}}
        )

      item_type ->
        emit.({:trace, {:ensure_item, item_key, item_type, index + 1}})
        emit.({:trace, {:set_opaque, item_key, item_type, @opaque_sequence, opaque_step(step)}})
    end
  end

  defp emit_function_call_trace(index, step, emit) when is_map(step) do
    item_key = item_key(index, step)
    call_id = step |> Map.get("id") |> to_string() |> String.trim()
    name = step |> Map.get("name") |> to_string() |> String.trim()
    arguments = Map.get(step, "arguments") || %{}
    arguments_text = arguments_text(arguments)

    text =
      ["Tool call: #{name}", "Call ID: #{call_id}", "Arguments:", arguments_text]
      |> Enum.join("\n")
      |> String.trim()

    opaque =
      step
      |> opaque_step()
      |> Map.merge(%{
        "tool_call_id" => call_id,
        "call_id" => call_id,
        "name" => name,
        "arguments" => Payload.normalize_tool_call_arguments(arguments),
        "raw" => step
      })

    emit.({:trace, {:ensure_item, item_key, :tool_call, index + 1}})
    emit.({:trace, {:set_text, item_key, :tool_call, 1, text}})
    emit.({:trace, {:set_opaque, item_key, :tool_call, @opaque_sequence, opaque}})
  end

  defp call_keys(indexed) do
    for {index, %{"type" => "function_call"} = step} <- indexed,
        into: MapSet.new(),
        do: item_key(index, step)
  end

  # Empty terminal placeholders must not overwrite arguments received during streaming.
  defp final_arguments(value, source) do
    case {decode_arguments(value), source} do
      {empty, %{"arguments" => raw}} when empty == %{} and is_binary(raw) and raw != "" ->
        decode_arguments(raw)

      {args, _} ->
        args
    end
  end

  defp decode_arguments(%{} = value), do: value

  defp decode_arguments(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{} = args} -> args
      _ -> nil
    end
  end

  defp decode_arguments(_), do: nil

  defp valid_call?(step) do
    id = step["id"] || step["call_id"]

    is_binary(id) and String.trim(id) != "" and is_binary(step["name"]) and
      String.trim(step["name"]) != "" and is_map(step["arguments"])
  end

  defp put_step(state, index, step) do
    # Keep the raw argument fragments intact until the terminal event. Normalization is lossy.
    %{state | steps_by_index: Map.put(state.steps_by_index, index, step)}
  end

  defp step_for_index(state, index, fallback_type) do
    Map.get(state.steps_by_index, index, %{"type" => fallback_type})
  end

  defp normalize_step(step) when is_map(step) do
    case Payload.response_steps(%{"steps" => [step]}) do
      [normalized] -> normalized
      [] -> Map.new(step)
    end
  end

  defp append_text_content(step, text) when is_map(step) and is_binary(text) do
    Map.update(step, "content", [%{"type" => "text", "text" => text}], fn
      [%{"type" => "text", "text" => existing} | rest] ->
        [%{"type" => "text", "text" => to_string(existing || "") <> text} | rest]

      list when is_list(list) ->
        list ++ [%{"type" => "text", "text" => text}]

      _other ->
        [%{"type" => "text", "text" => text}]
    end)
  end

  defp append_summary_content(step, content) when is_map(step) and is_map(content) do
    Map.update(step, "summary", [content], fn
      list when is_list(list) -> list ++ [content]
      _other -> [content]
    end)
  end

  defp with_arguments(step, state, index) do
    case Map.fetch(state.argument_deltas, index) do
      {:ok, reversed} ->
        prefix = if is_binary(step["arguments"]), do: step["arguments"], else: ""
        Map.put(step, "arguments", IO.iodata_to_binary([prefix | Enum.reverse(reversed)]))

      :error ->
        step
    end
  end

  defp append_delta_payload(step, delta) when is_map(step) and is_map(delta) do
    deltas =
      step
      |> Map.get("deltas", [])
      |> case do
        list when is_list(list) -> list
        _other -> []
      end

    Map.put(step, "deltas", deltas ++ [Map.new(delta)])
  end

  defp item_key(_index, %{"type" => "function_call", "id" => id})
       when is_binary(id) and id != "" do
    "fc:" <> String.trim(id)
  end

  defp item_key(_index, %{"type" => "function_call", "call_id" => id})
       when is_binary(id) and id != "", do: "fc:" <> String.trim(id)

  defp item_key(index, %{"type" => "function_result", "call_id" => call_id})
       when is_binary(call_id) and call_id != "" do
    "fr:" <> call_id <> ":" <> Integer.to_string(index)
  end

  defp item_key(index, %{"type" => type}) when is_binary(type) do
    "step:" <> Integer.to_string(index) <> ":" <> type
  end

  defp item_key(index, _step), do: "step:" <> Integer.to_string(index)

  defp canonical_item_type(%{"type" => "model_output"}), do: :answer
  defp canonical_item_type(%{"type" => "thought"}), do: :reasoning
  defp canonical_item_type(%{"type" => "function_call"}), do: :tool_call
  defp canonical_item_type(%{"type" => "function_result"}), do: :tool_result
  defp canonical_item_type(%{"type" => "user_input"}), do: :input
  defp canonical_item_type(_step), do: :other

  defp infer_step_type(%{"type" => "text"}), do: "model_output"
  defp infer_step_type(%{"type" => "thought_signature"}), do: "thought"
  defp infer_step_type(%{"type" => "thought_summary"}), do: "thought"
  defp infer_step_type(%{"type" => "arguments_delta"}), do: "function_call"
  defp infer_step_type(_delta), do: "model_output"

  defp opaque_step(step) when is_map(step) do
    %{"google_interaction_step" => normalize_step(step)}
  end

  defp normalize_usage(usage) when is_map(usage) do
    reasoning_tokens = coerce_int(Map.get(usage, "total_thought_tokens"))

    %{
      input_tokens: coerce_int(Map.get(usage, "total_input_tokens")),
      output_tokens:
        sum_present_ints([
          Map.get(usage, "total_output_tokens"),
          reasoning_tokens
        ]),
      cached_input_tokens: coerce_int(Map.get(usage, "total_cached_tokens")),
      reasoning_tokens: reasoning_tokens,
      google: usage
    }
  end

  defp normalize_usage(_usage), do: nil

  defp sum_present_ints(values) when is_list(values) do
    values = values |> Enum.map(&coerce_int/1) |> Enum.reject(&is_nil/1)
    if values == [], do: nil, else: Enum.sum(values)
  end

  defp text_from_content_list(contents) when is_list(contents) do
    contents
    |> Enum.map(&content_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("")
  end

  defp text_from_content_list(_contents), do: ""

  defp content_text(%{} = content) do
    case content do
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"text" => text} when is_binary(text) -> text
      _other -> ""
    end
  end

  defp content_text(_content), do: ""

  defp result_text(result) when is_binary(result), do: result

  defp result_text(result) when is_map(result) do
    case result do
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      map -> Jason.encode!(map)
    end
  end

  defp result_text(result) when is_list(result), do: text_from_content_list(result)
  defp result_text(nil), do: ""
  defp result_text(result), do: to_string(result)

  defp arguments_text(arguments) when is_binary(arguments), do: arguments
  defp arguments_text(arguments) when is_map(arguments), do: Jason.encode!(arguments)
  defp arguments_text(arguments), do: to_string(arguments || "{}")

  defp maybe_put_non_empty(map, key, value) when is_map(map) do
    value = value |> to_string() |> String.trim()

    if value == "" do
      map
    else
      Map.put(map, key, value)
    end
  end

  defp provider_error_text(%{"message" => message}, _fallback)
       when is_binary(message) and message != "" do
    message
  end

  defp provider_error_text(error, _fallback) when is_binary(error) and error != "", do: error
  defp provider_error_text(_error, fallback), do: fallback

  defp provider_error_status_code(error) when is_map(error) do
    error
    |> Map.get("code")
    |> coerce_int()
  end

  defp provider_error_status_code(_error), do: nil

  defp retryable_provider_error_payload?(error) when is_map(error) do
    status_code = provider_error_status_code(error)

    code =
      error
      |> Map.get("code")
      |> to_string()
      |> String.downcase()

    status =
      error
      |> Map.get("status")
      |> to_string()
      |> String.downcase()

    message =
      error
      |> Map.get("message")
      |> to_string()

    (is_integer(status_code) and MapSet.member?(@retryable_http_status_codes, status_code)) or
      MapSet.member?(@retryable_error_codes, code) or
      MapSet.member?(@retryable_error_codes, status) or
      retryable_provider_message?(message)
  end

  defp retryable_provider_error_payload?(_error), do: false

  defp retryable_provider_message?(message) when is_binary(message) do
    text = message |> String.trim() |> String.downcase()

    text != "" and
      (String.contains?(text, "high demand") or
         String.contains?(text, "try again later") or
         String.contains?(text, "temporarily unavailable") or
         String.contains?(text, "overloaded") or
         String.contains?(text, "rate limit") or
         String.contains?(text, "rate-limited"))
  end

  defp coerce_int(nil), do: nil
  defp coerce_int(value) when is_boolean(value), do: nil
  defp coerce_int(value) when is_integer(value), do: value
  defp coerce_int(value) when is_float(value), do: trunc(value)

  defp coerce_int(value) when is_binary(value) do
    value = String.trim(value)

    if value == "" do
      nil
    else
      case Integer.parse(value) do
        {int, ""} -> int
        _other -> nil
      end
    end
  end

  defp coerce_int(_value), do: nil
end
