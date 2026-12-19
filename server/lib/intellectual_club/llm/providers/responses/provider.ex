defmodule IntellectualClub.Llm.Providers.Responses do
  @moduledoc """
  Responses API provider package.
  """

  @behaviour IntellectualClub.Llm.Providers.Common.ProviderType

  require Logger

  alias IntellectualClub.Llm.Providers.Responses.ImageMapper
  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Llm.Providers.Common.TraceHelpers
  alias IntellectualClub.Llm.Providers.Common.RequestBuilder
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Generation.RequestPayload
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Llm.Auth
  alias IntellectualClub.Llm.Providers.Common.AuthValidation
  alias IntellectualClub.Llm.Providers.Common.HostedWebSearch
  alias IntellectualClub.Llm.Providers.Common.Steering
  alias IntellectualClub.Llm.Providers.Responses.Api
  alias IntellectualClub.Llm.Providers.Responses.Endpoint
  alias IntellectualClub.Llm.Providers.Responses.HistoryInput
  alias IntellectualClub.Llm.Providers.Responses.ModelDiscovery
  alias IntellectualClub.Llm.Providers.ResponsesWss.Session

  @type_id "responses"
  @opaque_sequence 10_000
  @responses_include ["reasoning.encrypted_content"]

  @impl true
  def type, do: @type_id

  @impl true
  def label, do: "Responses API"

  @impl true
  def metadata do
    %{
      type: type(),
      label: label(),
      default_auth_method: "api_key",
      auth_methods: [
        %{value: "api_key", label: "API key", credential: "api_key", required: true},
        %{
          value: "openai_oauth_refresh_token",
          label: "OpenAI OAuth (Codex)",
          credential: "auth_data",
          required: true
        },
        %{
          value: "chatgpt_oauth",
          label: "Sign in with ChatGPT",
          credential: "auth_data",
          required: true
        }
      ],
      base_url_options: [
        "https://api.openai.com/v1",
        "wss://api.openai.com/v1",
        "https://chatgpt.com/backend-api/codex",
        "wss://chatgpt.com/backend-api/codex"
      ],
      base_url_hints: %{
        "https://api.openai.com/v1" => "OpenAI API key or Sign in with ChatGPT · HTTP",
        "wss://api.openai.com/v1" => "OpenAI API key or Sign in with ChatGPT · WebSocket",
        "https://chatgpt.com/backend-api/codex" => "OpenAI OAuth (Codex) · HTTP",
        "wss://chatgpt.com/backend-api/codex" => "OpenAI OAuth (Codex) · WebSocket"
      },
      default_base_url: "https://api.openai.com/v1",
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
  def supports_cache_control?, do: false

  @impl true
  def apply_standard_parameters(parameters, settings)
      when is_map(parameters) and is_map(settings) do
    parameters
    |> maybe_put_temperature(Map.get(settings, :temperature))
    |> maybe_put_reasoning_effort(Map.get(settings, :reasoning_effort))
    |> HostedWebSearch.maybe_put_tool(
      Map.get(settings, :web_search_enabled, false),
      %{"type" => "web_search"},
      "type"
    )
  end

  @impl true
  def map_request_images(request, acc, mapper),
    do: ImageMapper.map_request_images(request, acc, mapper)

  @impl true
  def prepare_request(request, context) when is_map(request) do
    apply_prompt_cache_key(request, context)
  end

  @impl true
  def build_initial_request(opts) when is_map(opts) do
    input_items =
      HistoryInput.build_input_items(
        Map.get(opts, :history, []),
        Steering.media_options(opts, type())
      )

    raw_request =
      RequestBuilder.build_responses_payload_from_input_items(
        Map.get(opts, :model_name),
        Map.get(opts, :parameters, %{}) || %{},
        input_items,
        include: @responses_include,
        system_prompt: Map.get(opts, :system_prompt),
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

    output_items =
      case runtime_step.raw_response do
        %{} = raw -> Map.get(raw, "output") || []
        _other -> []
      end

    artifacts = Map.get(opts, :artifacts, [])
    media_opts = Steering.media_options(context, type())

    sanitized_output_items =
      sanitize_responses_output_items(output_items,
        imported_image_ids: imported_image_ids(artifacts),
        provider_base_url: Map.get(context, :provider_base_url)
      )

    {fco_items, runtime_step} =
      apply_tool_results_to_trace(runtime_step, Map.get(opts, :results, []))

    media_input_items =
      opts
      |> Map.get(:results, [])
      |> Enum.map(&Map.get(&1, :media_contents, []))
      |> Media.media_followup_input_items(media_opts)

    artifact_input_items = Media.artifact_followup_input_items(artifacts, media_opts)

    next_input_items =
      RequestPayload.input(previous_raw_request) ++
        sanitized_output_items ++ fco_items ++ media_input_items ++ artifact_input_items

    raw_request =
      RequestBuilder.build_responses_payload_from_input_items(
        RequestPayload.model_name(previous_raw_request, Map.get(context, :model_name)),
        RequestPayload.parameters(previous_raw_request, Map.get(context, :parameters, %{}))
        |> Map.delete("instructions"),
        next_input_items,
        include: include_from_request(previous_raw_request),
        tools: followup_tools_from_request(previous_raw_request, Map.get(opts, :tools, []))
      )

    %{
      runtime_step: runtime_step,
      raw_request: raw_request,
      request_snapshot: request_snapshot(raw_request)
    }
  end

  @impl true
  def inject_steering(raw_request, steering_items, context)
      when is_map(raw_request) and is_list(steering_items) do
    payload = RequestPayload.stringify_keys(raw_request)

    steering_input_items =
      steering_items
      |> Steering.history()
      |> HistoryInput.build_input_items(Steering.media_options(context, type()))

    raw_request =
      payload
      |> Map.put(
        "input",
        Steering.append_input(
          RequestPayload.input(payload),
          steering_input_items,
          steering_items,
          :responses
        )
      )

    %{raw_request: raw_request, request_snapshot: request_snapshot(raw_request)}
  end

  @impl true
  def request_snapshot(raw_request) when is_map(raw_request) do
    payload = RequestPayload.stringify_keys(raw_request)

    input = RequestPayload.input(payload)
    %{model_input: input, system_prompt: system_prompt_from_input(input)}
  end

  def request_snapshot(_raw_request), do: %{model_input: [], system_prompt: ""}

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

    Map.put(parameters, "reasoning", Map.put(reasoning, "effort", to_string(effort)))
  end

  @impl true
  def start_session(context) when is_map(context) do
    with {:ok, endpoint} <- endpoint_for_context(context) do
      if endpoint.transport == :websocket do
        Session.start(context)
      else
        :ignore
      end
    end
  end

  @impl true
  def stop_session(session), do: Session.stop(session)

  @impl true
  def stream_generate(opts, emit) when is_map(opts) and is_function(emit, 1) do
    context = Map.get(opts, :context, %{})

    request_payload = Map.get(opts, :request_payload, %{}) || %{}

    token_result =
      Auth.get_bearer_token_with_meta(%{
        provider_id: Map.get(context, :provider_id),
        auth_method: Map.get(context, :provider_auth_method),
        api_key: Map.get(context, :provider_api_key),
        actor_id: Map.get(context, :owner_id)
      })

    case token_result do
      {:ok, token} ->
        case endpoint_for_context(context) do
          {:ok, %{transport: :http} = endpoint} ->
            stream_http(endpoint, token, request_payload, opts, context, emit)

          {:ok, %{transport: :websocket} = endpoint} ->
            stream_websocket(endpoint, token, request_payload, opts, context, emit)

          {:error, :invalid_base_url} ->
            emit_invalid_base_url_error(context, request_payload, emit)
        end

      {:error, error_text, error_meta} ->
        error_meta = if is_map(error_meta), do: error_meta, else: %{}

        emit.(
          {:response_error,
           Map.merge(
             error_meta,
             %{
               provider: Map.get(context, :provider_type, type()),
               error_text: error_text,
               raw_request: request_payload,
               raw_response: nil
             }
           )}
        )

        :ok

      {:error, error_text} ->
        emit.(
          {:response_error,
           %{
             provider: Map.get(context, :provider_type, type()),
             error_text: error_text,
             raw_request: request_payload,
             raw_response: nil
           }}
        )

        :ok
    end
  end

  defp endpoint_for_context(context) when is_map(context) do
    Endpoint.resolve(Map.get(context, :provider_base_url),
      force_websocket?: legacy_wss_provider?(context)
    )
  end

  defp legacy_wss_provider?(context) when is_map(context) do
    to_string(Map.get(context, :provider_type) || "") == "responses_wss"
  end

  defp stream_websocket(endpoint, token, request_payload, opts, context, emit) do
    case session_from_opts(opts, context) do
      {:ok, session, stop_after?} ->
        try do
          case Session.stream_generate(
                 session,
                 %{
                   base_url: endpoint.websocket_base_url,
                   api_key: token,
                   custom_headers: Map.get(context, :provider_custom_headers),
                   request_payload: request_payload,
                   request_step_id: Map.get(opts, :request_step_id),
                   image_mapper: &map_request_images/3,
                   image_cache: Map.get(opts, :image_cache, %{}),
                   image_cache_update: Map.get(opts, :image_cache_update),
                   image_sent_update: Map.get(opts, :image_sent_update),
                   image_llm_configuration_id: Map.get(opts, :image_llm_configuration_id),
                   timeout_ms: Map.get(opts, :timeout_ms, 300_000),
                   connect_timeout_ms: Map.get(opts, :connect_timeout_ms, 10_000),
                   provider: Map.get(context, :provider_type, type())
                 },
                 emit
               ) do
            :ok ->
              :ok

            {:fallback_to_http, fallback_meta, image_cache} ->
              maybe_log_transport_fallback(fallback_meta, opts, context)
              opts = Map.put(opts, :image_cache, image_cache)
              stream_http(endpoint, token, request_payload, opts, context, emit)
          end
        after
          if stop_after?, do: Session.stop(session)
        end

      {:error, error_text} ->
        emit_unavailable_error(context, request_payload, error_text, emit)
    end
  end

  defp stream_http(endpoint, token, request_payload, opts, context, emit) do
    Api.stream_generate(
      %{
        base_url: endpoint.http_base_url,
        api_key: token,
        custom_headers: Map.get(context, :provider_custom_headers),
        request_payload: request_payload,
        request_step_id: Map.get(opts, :request_step_id),
        image_mapper: &map_request_images/3,
        image_cache: Map.get(opts, :image_cache, %{}),
        image_cache_update: Map.get(opts, :image_cache_update),
        image_sent_update: Map.get(opts, :image_sent_update),
        image_llm_configuration_id: Map.get(opts, :image_llm_configuration_id),
        timeout_ms: Map.get(opts, :timeout_ms, 300_000),
        connect_timeout_ms: Map.get(opts, :connect_timeout_ms, 10_000),
        provider: Map.get(context, :provider_type, type())
      },
      emit
    )
  end

  defp session_from_opts(opts, context) do
    case Map.get(opts, :provider_session) do
      pid when is_pid(pid) ->
        {:ok, pid, false}

      _other ->
        case Session.start(context) do
          {:ok, pid} ->
            {:ok, pid, true}

          :ignore ->
            {:error, "Responses WebSocket session is not available."}

          {:error, reason} ->
            {:error, "Failed to start Responses WebSocket session: #{inspect(reason)}"}
        end
    end
  end

  defp maybe_log_transport_fallback(%{switched: true} = meta, opts, context) do
    Logger.warning(
      "Responses WebSocket transport fell back to HTTP",
      provider: Map.get(context, :provider_type, type()),
      message_id: Map.get(context, :message_id),
      request_step_id: Map.get(opts, :request_step_id),
      source_transport: :websocket,
      target_transport: :http,
      fallback_reason: fallback_reason(meta),
      failure_phase: Map.get(meta, :failure_phase),
      websocket_close_code: Map.get(meta, :websocket_close_code)
    )
  end

  defp maybe_log_transport_fallback(_meta, _opts, _context), do: :ok

  defp fallback_reason(%{websocket_close_code: 1009}), do: :websocket_close_1009
  defp fallback_reason(%{failure_phase: "handshake"}), do: :websocket_handshake_failed
  defp fallback_reason(_meta), do: :websocket_transport_failed

  defp emit_invalid_base_url_error(context, request_payload, emit) do
    emit.(
      {:response_error,
       %{
         provider: Map.get(context, :provider_type, type()),
         error_text: "Invalid Responses API base URL",
         retryable: false,
         error_kind: "transport",
         raw_request: request_payload,
         raw_response: nil
       }}
    )

    :ok
  end

  defp emit_unavailable_error(context, request_payload, error_text, emit) do
    emit.(
      {:response_error,
       %{
         provider: Map.get(context, :provider_type, type()),
         error_text: error_text,
         retryable: false,
         error_kind: "transport",
         raw_request: request_payload,
         raw_response: nil
       }}
    )

    :ok
  end

  @doc false
  def apply_prompt_cache_key(%{} = raw_request, source) do
    case prompt_cache_key_from_source(source) do
      nil -> raw_request
      prompt_cache_key -> Map.put(raw_request, "prompt_cache_key", prompt_cache_key)
    end
  end

  def apply_prompt_cache_key(raw_request, _source), do: raw_request

  defp prompt_cache_key_from_source(%{} = source) do
    source
    |> Map.get(:owner_id)
    |> user_prompt_cache_key()
  end

  defp prompt_cache_key_from_source(_source), do: nil

  defp user_prompt_cache_key(owner_id) when is_integer(owner_id) and owner_id > 0 do
    "intellectual-club:user:#{owner_id}"
  end

  defp user_prompt_cache_key(_owner_id), do: nil

  defp system_prompt_from_input([%{"role" => "developer", "content" => content} | _])
       when is_list(content) do
    for %{"type" => "input_text", "text" => text} <- content, is_binary(text), into: "", do: text
  end

  defp system_prompt_from_input([%{"role" => "developer", "content" => text} | _])
       when is_binary(text), do: text

  defp system_prompt_from_input(_input), do: ""

  defp include_from_request(payload) when is_map(payload) do
    case RequestPayload.include(payload) do
      [] -> @responses_include
      include -> include
    end
  end

  defp followup_tools_from_request(previous_raw_request, tools)
       when is_map(previous_raw_request) do
    (hosted_tools_from_request(previous_raw_request) ++ normalize_tools_list(tools))
    |> dedupe_tools()
  end

  defp hosted_tools_from_request(payload) when is_map(payload) do
    payload
    |> RequestPayload.tools()
    |> Enum.flat_map(fn
      %{} = tool ->
        tool = RequestPayload.stringify_keys(tool)
        type = tool |> Map.get("type") |> to_string() |> String.trim()

        if type != "" and type != "function" do
          [Map.put(tool, "type", type)]
        else
          []
        end

      _other ->
        []
    end)
  end

  defp normalize_tools_list(tools) when is_list(tools), do: tools
  defp normalize_tools_list(_tools), do: []

  defp dedupe_tools(tools) when is_list(tools) do
    {tools, _seen_functions, _seen_hosted} =
      Enum.reduce(tools, {[], MapSet.new(), MapSet.new()}, fn
        %{} = tool, {acc, seen_functions, seen_hosted} ->
          tool = RequestPayload.stringify_keys(tool)
          function_name = get_in(tool, ["function", "name"])

          cond do
            Map.get(tool, "type") == "function" and is_binary(function_name) and
                function_name != "" ->
              if MapSet.member?(seen_functions, function_name) do
                {acc, seen_functions, seen_hosted}
              else
                {acc ++ [tool], MapSet.put(seen_functions, function_name), seen_hosted}
              end

            MapSet.member?(seen_hosted, tool) ->
              {acc, seen_functions, seen_hosted}

            true ->
              {acc ++ [tool], seen_functions, MapSet.put(seen_hosted, tool)}
          end

        _tool, acc ->
          acc
      end)

    tools
  end

  defp apply_tool_results_to_trace(%RuntimeTrace.Step{} = runtime_step, results)
       when is_list(results) do
    fco_items =
      Enum.map(results, fn result ->
        case result_value(result, :responses_item) do
          %{} = responses_item ->
            RequestPayload.stringify_keys(responses_item)

          _other ->
            %{
              "type" => "function_call_output",
              "id" => "fco_" <> Ash.UUID.generate(),
              "call_id" => result_value(result, :call_id),
              "output" => result_value(result, :text)
            }
        end
      end)

    runtime_step =
      Enum.zip(fco_items, results)
      |> Enum.reduce(runtime_step, fn {fco_item, result}, step ->
        item_id = Map.get(fco_item, "id") |> to_string()
        output_text = Map.get(fco_item, "output") |> to_string()

        opaque = %{
          "responses_item" => fco_item,
          "raw" => result_value(result, :result_raw)
        }

        step
        |> RuntimeTrace.apply_event({:ensure_item, item_id, :tool_result, nil})
        |> RuntimeTrace.apply_event({:set_text, item_id, :tool_result, 1, output_text})
        |> RuntimeTrace.apply_event(
          {:set_opaque, item_id, :tool_result, @opaque_sequence, opaque}
        )
        |> TraceHelpers.apply_media_contents_to_trace(
          item_id,
          :tool_result,
          result_value(result, :media_contents)
        )
        |> TraceHelpers.apply_artifacts_to_trace(result)
      end)

    {fco_items, runtime_step}
  end

  defp result_value(%{} = result, key) when is_atom(key) do
    Map.get(result, key)
  end

  defp result_value(_result, :media_contents), do: []
  defp result_value(_result, _key), do: nil

  # Match only persisted image artifacts from this step. A missing import must
  # not silently discard the provider's only copy of the image.
  defp imported_image_ids(artifacts) do
    for artifact <- artifacts,
        Enum.any?(
          History.contents(artifact),
          &match?(%{is_image: true}, Media.media_descriptor(&1))
        ),
        %{"image_generation_call" => %{"id" => id}} <- History.opaque_payloads(artifact),
        is_binary(id) and id != "",
        into: MapSet.new(),
        do: id
  end

  defp sanitize_responses_output_items(output_items, opts)
       when is_list(output_items) and is_list(opts) do
    base_url =
      opts
      |> Keyword.get(:provider_base_url)
      |> to_string()
      |> String.downcase()
      |> String.trim()

    drop_reasoning_ids? = base_url != "" and String.contains?(base_url, "openrouter.ai")
    imported_image_ids = Keyword.fetch!(opts, :imported_image_ids)

    output_items
    |> Enum.filter(&is_map/1)
    |> Enum.map(&RequestPayload.stringify_keys/1)
    |> Enum.reject(fn
      %{"type" => "message", "role" => "assistant", "content" => []} -> true
      %{"type" => "image_generation_call", "id" => id} -> MapSet.member?(imported_image_ids, id)
      _other -> false
    end)
    |> Enum.map(fn item ->
      case {drop_reasoning_ids?, Map.get(item, "type"), Map.get(item, "id")} do
        {true, "reasoning", id} when is_binary(id) ->
          if String.starts_with?(id, "rs_") do
            Map.delete(item, "id")
          else
            item
          end

        _other ->
          item
      end
    end)
  end

  defp sanitize_responses_output_items(_other, _opts), do: []
end
