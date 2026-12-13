defmodule IntellectualClub.Llm.Providers.AnthropicMessages do
  @moduledoc """
  Anthropic Messages API provider package.
  """

  @behaviour IntellectualClub.Llm.Providers.Common.ProviderType

  alias IntellectualClub.Llm.Providers.AnthropicMessages.ImageMapper
  alias IntellectualClub.Generation.RequestPayload
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Llm.Providers.AnthropicMessages.Api
  alias IntellectualClub.Llm.Providers.AnthropicMessages.ModelDiscovery
  alias IntellectualClub.Llm.Providers.AnthropicMessages.Payload
  alias IntellectualClub.Llm.Providers.Common.AuthValidation
  alias IntellectualClub.Llm.Providers.Common.ChatAdapterHelpers
  alias IntellectualClub.Llm.Providers.Common.HostedWebSearch
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.Llm.Providers.Common.TraceHelpers

  @type_id "anthropic_messages"
  @anthropic_base_url "https://api.anthropic.com/v1"
  @deepseek_anthropic_base_url "https://api.deepseek.com/anthropic"
  @opaque_sequence 10_000

  @impl true
  def type, do: @type_id

  @impl true
  def label, do: "Anthropic Messages API"

  @impl true
  def metadata do
    %{
      type: type(),
      label: label(),
      default_auth_method: "api_key",
      auth_methods: [
        %{value: "api_key", label: "API key", credential: "api_key", required: true}
      ],
      base_url_options: [@anthropic_base_url, @deepseek_anthropic_base_url],
      default_base_url: @anthropic_base_url,
      supports_audio_input: false,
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
      %{"type" => "web_search_20250305", "name" => "web_search"},
      "name"
    )
  end

  @impl true
  def map_request_images(request, acc, mapper),
    do: ImageMapper.map_request_images(request, acc, mapper)

  @impl true
  def prepare_request(request, _context) when is_map(request) do
    version = request |> Map.get("anthropic_version") |> to_string() |> String.trim()
    Map.put(request, "anthropic_version", if(version == "", do: "2023-06-01", else: version))
  end

  @impl true
  def build_initial_request(opts) when is_map(opts) do
    {system, messages} =
      opts
      |> Map.put(:provider_type, type())
      |> Map.put(:supports_audio_input, false)
      |> Map.put(:assistant_message_builder, &Payload.history_assistant_message/3)
      |> ChatAdapterHelpers.build_initial_messages()
      |> Payload.from_chat_messages()

    raw_request =
      Payload.build_messages_payload(
        Map.get(opts, :model_name),
        Map.get(opts, :parameters, %{}) || %{},
        messages,
        system: system,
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

    {tool_result_message, runtime_step} =
      apply_tool_results(runtime_step, Map.get(opts, :results, []))

    messages =
      previous_raw_request
      |> Map.get("messages", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Kernel.++([assistant_message(runtime_step.raw_response, runtime_step)])
      |> Kernel.++(List.wrap(tool_result_message))
      |> Enum.reject(&is_nil/1)

    raw_request =
      Payload.build_messages_payload(
        RequestPayload.model_name(previous_raw_request, Map.get(context, :model_name)),
        RequestPayload.parameters(previous_raw_request, Map.get(context, :parameters, %{})),
        messages,
        system: Map.get(previous_raw_request, "system", Map.get(context, :system_prompt)),
        tools: followup_tools_from_request(previous_raw_request, Map.get(opts, :tools, []))
      )
      |> put_followup_tool_choice(previous_raw_request)
      |> maybe_apply_followup_cache_control(context)

    %{
      runtime_step: runtime_step,
      raw_request: raw_request,
      request_snapshot: request_snapshot(raw_request)
    }
  end

  @impl true
  def inject_steering(raw_request, steering_items, context)
      when is_map(raw_request) and is_list(steering_items) and is_map(context) do
    payload = RequestPayload.stringify_keys(raw_request)

    {_system, steering_messages} =
      steering_items
      |> Steering.chat_messages(Map.put(context, :supports_audio_input, false), type())
      |> Payload.from_chat_messages()

    steering_blocks = Enum.flat_map(steering_messages, &Map.fetch!(&1, "content"))

    messages =
      payload
      |> RequestPayload.messages()
      |> append_steering_blocks(steering_blocks)

    raw_request =
      payload
      |> Map.put("messages", messages)
      |> maybe_apply_followup_cache_control(context)

    %{raw_request: raw_request, request_snapshot: request_snapshot(raw_request)}
  end

  @impl true
  def request_snapshot(raw_request), do: Payload.request_snapshot(raw_request)

  defp maybe_put_temperature(parameters, nil), do: parameters

  defp maybe_put_temperature(parameters, temperature) do
    parameters
    |> RequestPayload.stringify_keys()
    |> Map.put("temperature", temperature)
  end

  defp maybe_put_reasoning_effort(parameters, nil), do: parameters

  defp maybe_put_reasoning_effort(parameters, :none) do
    parameters = RequestPayload.stringify_keys(parameters)

    parameters
    |> put_thinking_type("disabled")
    |> delete_output_effort()
  end

  defp maybe_put_reasoning_effort(parameters, effort) do
    parameters = RequestPayload.stringify_keys(parameters)

    output_config =
      parameters
      |> output_config()
      |> Map.put("effort", to_string(effort))

    parameters
    |> put_thinking_type("adaptive")
    |> Map.put("output_config", output_config)
  end

  defp put_thinking_type(parameters, type) do
    thinking =
      case Map.get(parameters, "thinking") do
        %{} = value -> Map.put(value, "type", type)
        _other -> %{"type" => type}
      end

    Map.put(parameters, "thinking", thinking)
  end

  defp output_config(parameters) do
    case Map.get(parameters, "output_config") do
      %{} = value -> value
      _other -> %{}
    end
  end

  defp delete_output_effort(parameters) do
    case Map.get(parameters, "output_config") do
      %{} = output_config ->
        Map.put(parameters, "output_config", Map.delete(output_config, "effort"))

      _other ->
        parameters
    end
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
          Map.get(context, :provider_type, type()),
          "Provider base URL is not set",
          request_payload
        )

      not is_binary(api_key) or String.trim(api_key) == "" ->
        emit_response_error(
          emit,
          Map.get(context, :provider_type, type()),
          "Provider API key is not set",
          request_payload
        )

      not is_binary(model_name) or String.trim(model_name) == "" ->
        emit_response_error(
          emit,
          Map.get(context, :provider_type, type()),
          "Configuration model_name is not set",
          request_payload
        )

      true ->
        Api.stream_generate(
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

  defp maybe_apply_followup_cache_control(raw_request, context) when is_map(context) do
    cache_control_enabled = Map.get(context, :cache_control_enabled, false)
    history_length = Map.get(context, :history_length)

    if cache_control_enabled == true and is_integer(history_length) and history_length >= 0 do
      Payload.apply_followup_cache_control(raw_request, history_length)
    else
      raw_request
    end
  end

  defp followup_tools_from_request(previous_raw_request, tools)
       when is_map(previous_raw_request) do
    RequestPayload.tools(previous_raw_request) ++ normalize_tools_list(tools)
  end

  defp normalize_tools_list(tools) when is_list(tools), do: tools
  defp normalize_tools_list(_tools), do: []

  defp put_followup_tool_choice(raw_request, previous_raw_request)
       when is_map(raw_request) and is_map(previous_raw_request) do
    case RequestPayload.tool_choice(previous_raw_request) do
      nil -> raw_request
      tool_choice -> Map.put(raw_request, "tool_choice", tool_choice)
    end
  end

  defp put_followup_tool_choice(raw_request, _previous_raw_request), do: raw_request

  defp append_steering_blocks(messages, []), do: messages

  defp append_steering_blocks(messages, steering_blocks) when is_list(messages) do
    case List.pop_at(messages, -1) do
      {nil, _messages} ->
        [%{"role" => "user", "content" => steering_blocks}]

      {%{} = last_message, preceding_messages} ->
        last_message = RequestPayload.stringify_keys(last_message)

        if Map.get(last_message, "role") == "user" do
          content = anthropic_content_blocks(Map.get(last_message, "content"))
          preceding_messages ++ [Map.put(last_message, "content", content ++ steering_blocks)]
        else
          messages ++ [%{"role" => "user", "content" => steering_blocks}]
        end

      {_last_message, _preceding_messages} ->
        messages ++ [%{"role" => "user", "content" => steering_blocks}]
    end
  end

  defp anthropic_content_blocks(content) when is_list(content),
    do: Enum.map(content, &RequestPayload.stringify_keys/1)

  defp anthropic_content_blocks(content) when is_binary(content) do
    if content == "", do: [], else: [%{"type" => "text", "text" => content}]
  end

  defp anthropic_content_blocks(_content), do: []

  defp assistant_message(%{"content" => content}, _runtime_step)
       when is_list(content) and content != [] do
    %{"role" => "assistant", "content" => content}
  end

  defp assistant_message(_raw_response, %RuntimeTrace.Step{} = runtime_step) do
    answer = RuntimeTrace.text_for_item_types(runtime_step, [:answer, :handoff_summary])

    content =
      if String.trim(answer) == "" do
        []
      else
        [%{"type" => "text", "text" => answer}]
      end

    if content == [] do
      nil
    else
      %{"role" => "assistant", "content" => content}
    end
  end

  defp apply_tool_results(%RuntimeTrace.Step{} = runtime_step, results) when is_list(results) do
    blocks =
      Enum.map(results, fn result ->
        %{
          "type" => "tool_result",
          "tool_use_id" => result.call_id,
          "content" => Payload.tool_result_content(result.text, result.media_contents)
        }
      end)

    runtime_step =
      Enum.reduce(results, runtime_step, fn result, step ->
        key = "tr:" <> to_string(result.call_id)

        opaque = %{
          "tool_call_id" => result.call_id,
          "tool_call_item_id" => Map.get(result, :tool_call_item_id),
          "name" => result.name,
          "raw" => result.result_raw
        }

        step
        |> RuntimeTrace.apply_event({:ensure_item, key, :tool_result, nil})
        |> RuntimeTrace.apply_event(
          {:set_text, key, :tool_result, 1, to_string(result.text || "")}
        )
        |> RuntimeTrace.apply_event({:set_opaque, key, :tool_result, @opaque_sequence, opaque})
        |> TraceHelpers.apply_media_contents_to_trace(
          key,
          :tool_result,
          Map.get(result, :media_contents, [])
        )
        |> TraceHelpers.apply_artifacts_to_trace(result)
      end)

    message =
      if blocks == [] do
        nil
      else
        %{"role" => "user", "content" => blocks}
      end

    {message, runtime_step}
  end

  defp apply_tool_results(runtime_step, _results), do: {nil, runtime_step}
end
