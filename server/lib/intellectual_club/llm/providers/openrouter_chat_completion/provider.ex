defmodule IntellectualClub.Llm.Providers.OpenRouterChatCompletion do
  @moduledoc """
  OpenRouter Chat Completions provider package.
  """

  @behaviour IntellectualClub.Llm.Providers.Common.ProviderType

  alias IntellectualClub.Llm.Providers.Common.ChatCompletions.ImageMapper
  alias IntellectualClub.Llm.Providers.Common.RequestBuilder
  alias IntellectualClub.Generation.RequestPayload
  alias IntellectualClub.Llm.Providers.Common.AuthValidation
  alias IntellectualClub.Llm.Providers.Common.ChatAdapterHelpers
  alias IntellectualClub.Llm.Providers.Common.HostedWebSearch
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.Llm.Providers.OpenRouterChatCompletion.ModelDiscovery
  alias IntellectualClub.Llm.Providers.OpenRouterChatCompletion.Trace

  @type_id "openrouter_chat_completion"
  @anthropic_tool_call_id_pattern ~r/^[a-zA-Z0-9_-]+$/
  @anthropic_tool_call_id_rewrite ~r/[^a-zA-Z0-9_-]+/

  @impl true
  def type, do: @type_id

  @impl true
  def label, do: "OpenRouter Chat Completions"

  @impl true
  def metadata do
    %{
      type: type(),
      label: label(),
      default_auth_method: "api_key",
      auth_methods: [
        %{value: "api_key", label: "API key", credential: "api_key", required: true}
      ],
      base_url_options: ["https://openrouter.ai/api/v1"],
      default_base_url: "https://openrouter.ai/api/v1",
      supports_audio_input: true,
      supports_model_discovery: true,
      supports_hosted_web_search: true
    }
  end

  @impl true
  def validate_provider(provider, opts) do
    AuthValidation.validate(provider, Keyword.put(opts, :metadata, metadata()))
  end

  @impl true
  def list_models(provider) do
    ModelDiscovery.list_models(provider)
  end

  @impl true
  def supports_cache_control?, do: true

  @impl true
  def apply_standard_parameters(parameters, settings)
      when is_map(parameters) and is_map(settings) do
    parameters
    |> maybe_put_temperature(Map.get(settings, :temperature))
    |> maybe_put_reasoning_effort(Map.get(settings, :reasoning_effort))
    |> HostedWebSearch.maybe_put_tool(
      Map.get(settings, :web_search_enabled, false),
      %{"type" => "openrouter:web_search"},
      "type"
    )
  end

  @impl true
  def map_request_images(request, acc, mapper),
    do: ImageMapper.map_request_images(request, acc, mapper)

  @impl true
  def prepare_request(request, context) when is_map(request) do
    put_session_id(request, context)
  end

  @impl true
  def build_initial_request(opts) when is_map(opts) do
    messages =
      opts
      |> Map.put(:provider_type, type())
      |> ChatAdapterHelpers.build_initial_messages()
      |> sanitize_messages_for_model(model_name: Map.get(opts, :model_name))

    raw_request =
      RequestBuilder.build_chat_completions_payload(
        Map.get(opts, :model_name),
        Map.get(opts, :parameters, %{}) || %{},
        messages,
        tools: Map.get(opts, :tools, [])
      )

    %{
      raw_request: raw_request,
      request_snapshot: request_snapshot(raw_request)
    }
  end

  @impl true
  def build_followup_request(opts) when is_map(opts) do
    context = Map.get(opts, :context, %{})
    runtime_step = Map.fetch!(opts, :runtime_step)
    previous_raw_request = RequestPayload.stringify_keys(runtime_step.raw_request || %{})

    followup =
      ChatAdapterHelpers.build_followup_messages(
        opts
        |> Map.put(:provider_type, type())
        |> Map.put(:cache_control_enabled, Map.get(context, :cache_control_enabled, false))
        |> Map.put(:history_length, Map.get(context, :history_length))
        |> Map.put(:supports_image_input, Map.get(context, :supports_image_input, false))
        |> Map.put(:supports_audio_input, Map.get(context, :supports_audio_input, false))
      )

    raw_request =
      RequestBuilder.build_chat_completions_payload(
        RequestPayload.model_name(previous_raw_request, Map.get(context, :model_name)),
        RequestPayload.parameters(previous_raw_request, Map.get(context, :parameters, %{})),
        sanitize_messages_for_model(followup.messages,
          model_name:
            RequestPayload.model_name(previous_raw_request, Map.get(context, :model_name))
        ),
        tools: followup_tools_from_request(previous_raw_request, Map.get(opts, :tools, []))
      )

    %{
      runtime_step: followup.runtime_step,
      raw_request: raw_request,
      request_snapshot: request_snapshot(raw_request)
    }
  end

  @impl true
  def inject_steering(raw_request, steering_items, context)
      when is_map(raw_request) and is_list(steering_items) and is_map(context) do
    payload = RequestPayload.stringify_keys(raw_request)

    messages =
      payload
      |> RequestPayload.messages()
      |> Steering.append_input(
        Steering.chat_messages(steering_items, context, type()),
        steering_items,
        :chat
      )
      |> ChatAdapterHelpers.apply_followup_cache_control(context)

    raw_request = Map.put(payload, "messages", messages)

    %{raw_request: raw_request, request_snapshot: request_snapshot(raw_request)}
  end

  @impl true
  def request_snapshot(raw_request), do: ChatAdapterHelpers.request_snapshot(raw_request)

  defp maybe_put_temperature(parameters, nil), do: parameters

  defp maybe_put_temperature(parameters, temperature) do
    parameters
    |> RequestPayload.stringify_keys()
    |> Map.put("temperature", temperature)
  end

  defp maybe_put_reasoning_effort(parameters, nil), do: parameters

  defp maybe_put_reasoning_effort(parameters, effort) do
    parameters = RequestPayload.stringify_keys(parameters)

    reasoning =
      case Map.get(parameters, "reasoning") do
        %{} = value -> value
        _other -> %{}
      end

    reasoning =
      reasoning
      |> Map.drop(["max_tokens", "enabled"])
      |> Map.put("effort", to_string(effort))

    parameters
    |> Map.delete("reasoning_effort")
    |> Map.put("reasoning", reasoning)
  end

  defp followup_tools_from_request(previous_raw_request, tools) do
    hosted_tools =
      previous_raw_request
      |> RequestPayload.tools()
      |> Enum.filter(fn
        %{} = tool ->
          tool = RequestPayload.stringify_keys(tool)
          type = tool |> Map.get("type") |> to_string() |> String.trim()
          type != "" and type != "function"

        _other ->
          false
      end)

    hosted_tools ++ if(is_list(tools), do: tools, else: [])
  end

  @impl true
  def stream_generate(opts, emit) when is_map(opts) and is_function(emit, 1) do
    context = Map.get(opts, :context, %{})

    request_payload = Map.get(opts, :request_payload, %{}) || %{}

    base_url = Map.get(context, :provider_base_url)
    api_key = Map.get(context, :provider_api_key)
    model_name = RequestPayload.model_name(request_payload)

    cond do
      not is_binary(base_url) or String.trim(base_url) == "" ->
        emit_response_error(
          emit,
          Map.get(context, :provider_type),
          "Provider base URL is not set",
          request_payload
        )

      not is_binary(api_key) or String.trim(api_key) == "" ->
        emit_response_error(
          emit,
          Map.get(context, :provider_type),
          "Provider API key is not set",
          request_payload
        )

      not is_binary(model_name) or String.trim(model_name) == "" ->
        emit_response_error(
          emit,
          Map.get(context, :provider_type),
          "Configuration model_name is not set",
          request_payload
        )

      true ->
        Trace.stream_generate(
          %{
            base_url: base_url,
            api_key: api_key,
            custom_headers: Map.get(context, :provider_custom_headers),
            request_payload: request_payload,
            request_step_id: Map.get(opts, :request_step_id),
            image_mapper: &map_request_images/3,
            image_cache: Map.get(opts, :image_cache, %{}),
            image_cache_update: Map.get(opts, :image_cache_update),
            image_sent_update: Map.get(opts, :image_sent_update),
            image_llm_configuration_id: Map.get(opts, :image_llm_configuration_id),
            timeout_ms: Map.get(opts, :timeout_ms, 300_000)
          },
          emit
        )
    end
  end

  defp emit_response_error(emit, provider, error_text, raw_request) do
    emit.(
      {:response_error,
       %{
         provider: provider,
         error_text: error_text,
         raw_request: raw_request,
         raw_response: nil
       }}
    )

    :ok
  end

  defp put_session_id(%{} = raw_request, source) do
    case session_id_from_source(source) do
      nil -> raw_request
      session_id -> Map.put(raw_request, "session_id", session_id)
    end
  end

  defp session_id_from_source(%{} = source) do
    source
    |> Map.get(:conversation_affinity_id, Map.get(source, :chat_id))
    |> chat_session_id()
  end

  defp session_id_from_source(_source), do: nil

  defp chat_session_id(chat_id) when is_integer(chat_id) and chat_id > 0 do
    "intellectual-club:chat:#{chat_id}"
  end

  defp chat_session_id(_chat_id), do: nil

  defp sanitize_messages_for_model(messages, model_name: model_name) when is_list(messages) do
    if model_requires_strict_tool_call_ids?(model_name) do
      sanitize_messages_for_anthropic(messages)
    else
      messages
    end
  end

  defp sanitize_messages_for_model(messages, _opts), do: messages

  defp model_requires_strict_tool_call_ids?(model_name) do
    model_name
    |> to_string()
    |> String.downcase()
    |> String.starts_with?("anthropic/")
  end

  defp sanitize_messages_for_anthropic(messages) do
    {id_map, _used} =
      Enum.reduce(messages, {%{}, MapSet.new()}, fn msg, {id_map, used} ->
        if is_map(msg) and Map.get(msg, "role") == "assistant" and
             is_list(Map.get(msg, "tool_calls")) do
          Enum.reduce(msg["tool_calls"], {id_map, used}, fn tool_call, {id_map, used} ->
            original = if is_map(tool_call), do: Map.get(tool_call, "id"), else: nil

            if is_binary(original) and original != "" and not Map.has_key?(id_map, original) do
              candidate = sanitize_tool_call_id_for_anthropic(original)
              {candidate, used} = ensure_unique_id(candidate, used)
              {Map.put(id_map, original, candidate), used}
            else
              {id_map, used}
            end
          end)
        else
          {id_map, used}
        end
      end)

    if map_size(id_map) == 0 do
      messages
    else
      Enum.map(messages, fn msg ->
        if is_map(msg) do
          rewrite_message_tool_call_ids(msg, id_map)
        else
          msg
        end
      end)
    end
  end

  defp sanitize_tool_call_id_for_anthropic(""), do: "call"

  defp sanitize_tool_call_id_for_anthropic(value) when is_binary(value) do
    if Regex.match?(@anthropic_tool_call_id_pattern, value) do
      value
    else
      cleaned =
        value
        |> then(&Regex.replace(@anthropic_tool_call_id_rewrite, &1, "_"))
        |> String.trim("_")

      if cleaned == "", do: "call", else: cleaned
    end
  end

  defp ensure_unique_id(candidate, used) do
    if MapSet.member?(used, candidate) do
      ensure_unique_id(candidate, used, 1)
    else
      {candidate, MapSet.put(used, candidate)}
    end
  end

  defp ensure_unique_id(base, used, suffix) do
    candidate = "#{base}_#{suffix}"

    if MapSet.member?(used, candidate) do
      ensure_unique_id(base, used, suffix + 1)
    else
      {candidate, MapSet.put(used, candidate)}
    end
  end

  defp rewrite_message_tool_call_ids(msg, id_map) do
    case Map.get(msg, "role") do
      "assistant" ->
        tool_calls = Map.get(msg, "tool_calls")

        if is_list(tool_calls) do
          new_tool_calls =
            Enum.map(tool_calls, fn tool_call ->
              if is_map(tool_call) do
                tc_id = Map.get(tool_call, "id")

                if is_binary(tc_id) and Map.has_key?(id_map, tc_id) do
                  Map.put(tool_call, "id", id_map[tc_id])
                else
                  tool_call
                end
              else
                tool_call
              end
            end)

          Map.put(msg, "tool_calls", new_tool_calls)
        else
          msg
        end

      "tool" ->
        tc_id = Map.get(msg, "tool_call_id")

        if is_binary(tc_id) and Map.has_key?(id_map, tc_id) do
          Map.put(msg, "tool_call_id", id_map[tc_id])
        else
          msg
        end

      _other ->
        msg
    end
  end
end
