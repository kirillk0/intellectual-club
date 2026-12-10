defmodule IntellectualClub.Llm.Providers.ResponsesWss.Session do
  @moduledoc """
  Turn-scoped Responses API WebSocket session.
  """

  use GenServer

  require Mint.HTTP

  alias IntellectualClub.Llm.Providers.Responses
  alias IntellectualClub.Llm.Providers.Common.CustomHeaders
  alias IntellectualClub.Llm.Providers.Common.RequestHydration
  alias IntellectualClub.Llm.Providers.Responses.CodexHeaders
  alias IntellectualClub.Llm.Providers.Responses.Endpoint
  alias IntellectualClub.Llm.Providers.Responses.StreamEvents

  @openai_beta_header "responses_websockets=2026-02-06"
  @retryable_http_status_codes MapSet.new([429, 502, 503, 504, 507, 520])

  @type trace_event :: IntellectualClub.Generation.RuntimeTrace.trace_event()

  @type event ::
          {:trace, trace_event()}
          | {:response_complete, map()}
          | {:response_error, map()}

  @type state :: %{
          context: map(),
          connection: map() | nil,
          last_request: map() | nil,
          last_response: map() | nil,
          transport: :websocket | :http
        }

  @spec start(map()) :: GenServer.on_start()
  def start(context) when is_map(context) do
    GenServer.start(__MODULE__, context)
  end

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(context) when is_map(context) do
    GenServer.start_link(__MODULE__, context)
  end

  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _reason ->
          if Process.alive?(pid), do: Process.exit(pid, :kill)
      end
    end

    :ok
  end

  @spec stream_generate(pid(), map(), (event() -> any())) ::
          :ok | {:fallback_to_http, map(), map()}
  def stream_generate(pid, opts, emit)
      when is_pid(pid) and is_map(opts) and is_function(emit, 1) do
    caller = self()
    cache_ref = make_ref()
    on_cache = Map.get(opts, :image_cache_update)

    capture_cache = fn cache ->
      send(caller, {__MODULE__, cache_ref, cache})
      if on_cache, do: on_cache.(cache)
    end

    session_opts = Map.put(opts, :image_cache_update, capture_cache)

    try do
      case GenServer.call(pid, {:stream_generate, session_opts, emit}, :infinity) do
        {:fallback_to_http, fallback_meta} ->
          # The Session sends the cache update before its call reply. Preserve the
          # original cache too: a WSS delta may omit images needed by HTTP fallback.
          image_cache = Map.get(opts, :image_cache, %{})

          image_cache =
            receive do
              {__MODULE__, ^cache_ref, updated} -> Map.merge(image_cache, updated)
            after
              0 -> image_cache
            end

          {:fallback_to_http, fallback_meta, image_cache}

        :ok ->
          :ok
      end
    after
      receive do
        {__MODULE__, ^cache_ref, _cache} -> :ok
      after
        0 -> :ok
      end
    end
  end

  @impl true
  def init(context) when is_map(context) do
    {:ok,
     %{
       context: context,
       connection: nil,
       last_request: nil,
       last_response: nil,
       transport: :websocket
     }}
  end

  @impl true
  def handle_call({:stream_generate, _opts, _emit}, _from, %{transport: :http} = state) do
    {:reply,
     {:fallback_to_http,
      %{
        switched: false,
        failure_phase: "session",
        request_sent: false,
        response_started: false
      }}, state}
  end

  def handle_call({:stream_generate, opts, emit}, _from, state) do
    provider =
      Map.get(opts, :provider) || Map.get(state.context, :provider_type) || :responses_wss

    logical_request = Map.get(opts, :request_payload, %{}) || %{}
    timeout_ms = Map.get(opts, :timeout_ms, 300_000)

    endpoint =
      websocket_url(Map.get(opts, :base_url) || Map.get(state.context, :provider_base_url))

    session_headers = CodexHeaders.session_headers(logical_request)
    custom = Map.get(opts, :custom_headers, Map.get(state.context, :provider_custom_headers))
    headers = handshake_headers(endpoint, opts, session_headers, custom)

    headers_key =
      if custom in [nil, %{}],
        do: session_headers,
        else: :crypto.hash(:sha256, :erlang.term_to_binary(headers))

    state = prepare_connection(state, endpoint, headers_key)

    with {:ok, url} <- endpoint,
         {:ok, logical_transport_request} <- wire_payload(logical_request, state),
         {:ok, wire_payload} <-
           RequestHydration.hydrate(
             logical_transport_request,
             Map.get(opts, :request_step_id),
             Map.get(opts, :image_mapper, &Responses.map_request_images/3),
             cache: Map.get(opts, :image_cache, %{}),
             on_cache: Map.get(opts, :image_cache_update),
             on_sent: Map.get(opts, :image_sent_update),
             llm_configuration_id: Map.get(opts, :image_llm_configuration_id),
             provider: provider
           ),
         {:ok, connection, state} <- ensure_connection(state, opts, url, headers, headers_key),
         {:ok, connection} <- send_payload(connection, wire_payload) do
      state = %{state | connection: connection}

      case receive_response(connection, logical_request, provider, timeout_ms, emit) do
        {:ok, connection, %{dropped_truncated_tool_calls?: true}} ->
          # The server-side response still contains calls omitted from the logical input.
          {:reply, :ok, %{state | connection: connection, last_request: nil, last_response: nil}}

        {:ok, connection, %{raw_response: response}} ->
          {:reply, :ok, remember_completed_response(state, connection, logical_request, response)}

        {:closed_after_completion, connection} ->
          {:reply, :ok, reset_transport_state(%{state | connection: connection})}

        {:error, connection, error_meta} ->
          error_reply(
            %{state | connection: connection},
            provider,
            logical_request,
            error_meta,
            emit
          )
      end
    else
      {:error, %{error_kind: "request_hydration"} = error_meta} ->
        error_meta = failure_context(error_meta, "hydration", false, false)
        maybe_emit_response_error(emit, provider, logical_request, error_meta)
        {:reply, :ok, state}

      {:error, error_meta} when is_map(error_meta) ->
        error_reply(state, provider, logical_request, error_meta, emit)

      {:error, connection, error_meta} when is_map(error_meta) ->
        error_reply(
          %{state | connection: connection},
          provider,
          logical_request,
          error_meta,
          emit
        )
    end
  end

  @impl true
  def handle_info(message, %{connection: %{conn: conn}} = state)
      when Mint.HTTP.is_connection_message(conn, message) do
    {:noreply, handle_idle_message(state, message)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    close_connection(Map.get(state, :connection))
    :ok
  end

  @doc false
  @spec websocket_url(String.t() | nil) :: {:ok, map()} | {:error, map()}
  def websocket_url(base_url) do
    case Endpoint.resolve(base_url, force_websocket?: true) do
      {:ok, endpoint} -> endpoint.websocket_base_url |> URI.parse() |> normalize_websocket_uri()
      {:error, :invalid_base_url} -> normalize_websocket_uri(%URI{})
    end
  end

  @doc false
  @spec wire_payload(map(), state()) :: {:ok, map()}
  def wire_payload(logical_request, state) when is_map(logical_request) and is_map(state) do
    full_payload =
      logical_request
      |> stringify_keys()
      |> Map.drop(["stream", "background"])
      |> Map.put("type", "response.create")

    {:ok, maybe_put_continuation(full_payload, state)}
  end

  defp normalize_websocket_uri(%URI{scheme: scheme, host: host} = uri)
       when scheme in ["http", "https", "ws", "wss"] and is_binary(host) do
    websocket_scheme =
      case scheme do
        "http" -> "ws"
        "https" -> "wss"
        other -> other
      end

    path =
      uri.path
      |> normalize_uri_path()
      |> append_responses_path()

    uri = %{uri | scheme: websocket_scheme, path: path}
    port = uri.port || default_port(websocket_scheme)

    {:ok,
     %{
       uri: uri,
       scheme: websocket_scheme,
       connect_scheme: connect_scheme(websocket_scheme),
       upgrade_scheme: upgrade_scheme(websocket_scheme),
       host: host,
       port: port,
       path: path_with_query(uri)
     }}
  end

  defp normalize_websocket_uri(_uri) do
    {:error,
     %{
       status_code: nil,
       url: nil,
       retryable: false,
       error_kind: "transport",
       error_text: "Invalid Responses WSS base URL",
       raw_response: nil,
       fallback_safe: false,
       failure_phase: "endpoint",
       request_sent: false,
       response_started: false,
       websocket_close_code: nil
     }}
  end

  defp normalize_uri_path(nil), do: "/"
  defp normalize_uri_path(""), do: "/"
  defp normalize_uri_path(path), do: path

  defp append_responses_path(path) when is_binary(path) do
    path = String.trim_trailing(path, "/")

    cond do
      path == "" -> "/responses"
      String.ends_with?(path, "/responses") -> path
      true -> path <> "/responses"
    end
  end

  defp default_port("ws"), do: 80
  defp default_port("wss"), do: 443

  defp connect_scheme("ws"), do: :http
  defp connect_scheme("wss"), do: :https

  defp upgrade_scheme("ws"), do: :ws
  defp upgrade_scheme("wss"), do: :wss

  defp path_with_query(%URI{path: path, query: nil}), do: path
  defp path_with_query(%URI{path: path, query: ""}), do: path
  defp path_with_query(%URI{path: path, query: query}), do: path <> "?" <> query

  # A peer close may already be queued behind the call. Consume it before choosing
  # the continuation or hydrating its input: response IDs belong to one socket.
  defp prepare_connection(
         %{connection: %{url: url, headers_key: headers_key, conn: conn}} = state,
         {:ok, url} = endpoint,
         headers_key
       ) do
    receive do
      message when Mint.HTTP.is_connection_message(conn, message) ->
        state |> handle_idle_message(message) |> prepare_connection(endpoint, headers_key)
    after
      0 -> state
    end
  end

  defp prepare_connection(state, _endpoint, _headers), do: reset_transport_state(state)

  defp handle_idle_message(%{connection: connection} = state, message) do
    result = Mint.WebSocket.stream(connection.conn, message)

    case process_socket_result(result, connection, %{done?: true}, nil, nil) do
      {:ok, connection, _idle} -> %{state | connection: connection}
      {:error, connection, _error} -> reset_transport_state(%{state | connection: connection})
    end
  end

  defp ensure_connection(%{connection: %{} = connection} = state, _opts, _url, _headers, _key),
    do: {:ok, connection, state}

  defp ensure_connection(state, opts, url, headers, headers_key) do
    case connect(
           url,
           headers,
           headers_key,
           Map.get(opts, :connect_timeout_ms, 10_000)
         ) do
      {:ok, connection} ->
        {:ok, connection, %{state | connection: connection}}

      {:error, error_meta} ->
        {:error,
         Map.merge(error_meta, %{
           fallback_safe: true,
           failure_phase: "handshake",
           request_sent: false,
           response_started: false,
           websocket_close_code: nil
         })}
    end
  end

  defp connect(url, headers, headers_key, connect_timeout_ms) do
    opts = [
      mode: :active,
      protocols: [:http1],
      transport_opts: [timeout: connect_timeout_ms]
    ]

    with {:ok, conn} <- Mint.HTTP.connect(url.connect_scheme, url.host, url.port, opts),
         {:ok, conn, ref} <- upgrade_connection(conn, url, headers),
         {:ok, conn, status, headers, responses} <- receive_upgrade(conn, ref, connect_timeout_ms),
         {:ok, conn, websocket} <- Mint.WebSocket.new(conn, ref, status, headers) do
      connection = %{
        conn: conn,
        websocket: websocket,
        ref: ref,
        url: url,
        headers_key: headers_key
      }

      # Mint includes any bytes following the 101 headers in the upgrade responses.
      # A control frame or the start of a fragmented frame can arrive there.
      case decode_responses(connection, responses, %{done?: true}, nil, nil) do
        {:ok, connection, _idle} ->
          {:ok, connection}

        {:error, connection, error_meta} ->
          close_connection(connection)
          {:error, error_meta}
      end
    else
      {:error, conn, error} ->
        close_mint_connection(conn)
        {:error, connection_error_meta(error, url)}

      {:error, conn, error, _responses} ->
        close_mint_connection(conn)
        {:error, connection_error_meta(error, url)}

      {:error, error} ->
        {:error, connection_error_meta(error, url)}
    end
  end

  defp handshake_headers({:ok, url}, opts, session_headers, custom) do
    api_key = Map.fetch!(opts, :api_key)

    [
      {"authorization", "Bearer " <> api_key},
      {"openai-beta", @openai_beta_header} | session_headers
    ]
    |> CodexHeaders.put_account_id(URI.to_string(url.uri), api_key)
    |> CustomHeaders.merge(custom)
  end

  defp handshake_headers({:error, _reason}, _opts, _session_headers, _custom), do: []

  defp upgrade_connection(conn, url, headers) do
    Mint.WebSocket.upgrade(url.upgrade_scheme, conn, url.path, headers,
      extensions: [Mint.WebSocket.PerMessageDeflate]
    )
  end

  defp receive_upgrade(conn, ref, timeout_ms) do
    receive_upgrade(conn, ref, timeout_ms, nil, [])
  end

  defp receive_upgrade(conn, ref, timeout_ms, status, headers) do
    case receive_socket(conn, timeout_ms) do
      {:ok, conn, responses} ->
        {status, headers, done?} = reduce_upgrade_responses(responses, ref, status, headers)

        if done? do
          {:ok, conn, status || 0, headers, responses}
        else
          receive_upgrade(conn, ref, timeout_ms, status, headers)
        end

      {:error, conn, error, responses} ->
        {status, headers, done?} = reduce_upgrade_responses(responses, ref, status, headers)

        if done? do
          {:ok, conn, status || 0, headers, responses}
        else
          {:error, conn, error, responses}
        end
    end
  end

  defp reduce_upgrade_responses(responses, ref, status, headers) do
    Enum.reduce(responses, {status, headers, false}, fn
      {:status, ^ref, next_status}, {_status, headers, done?} ->
        {next_status, headers, done?}

      {:headers, ^ref, next_headers}, {status, _headers, done?} ->
        {status, next_headers, done?}

      {:done, ^ref}, {status, headers, _done?} ->
        {status, headers, true}

      _other, acc ->
        acc
    end)
  end

  defp send_payload(%{conn: conn, websocket: websocket, ref: ref} = connection, wire_payload) do
    case Jason.encode(wire_payload) do
      {:ok, json} ->
        case Mint.WebSocket.encode(websocket, {:text, json}) do
          {:ok, websocket, data} ->
            case Mint.WebSocket.stream_request_body(conn, ref, data) do
              {:ok, conn} ->
                {:ok, %{connection | conn: conn, websocket: websocket}}

              {:error, conn, error} ->
                {:error, %{connection | conn: conn, websocket: websocket},
                 error
                 |> send_error_meta(Map.get(connection, :url))
                 |> failure_context("send", true, false)}
            end

          {:error, websocket, error} ->
            {:error, %{connection | websocket: websocket},
             error
             |> send_error_meta(Map.get(connection, :url))
             |> failure_context("send", false, false)}
        end

      {:error, error} ->
        {:error, connection,
         error
         |> send_error_meta(Map.get(connection, :url))
         |> failure_context("encode", false, false)}
    end
  end

  defp receive_response(connection, logical_request, provider, timeout_ms, emit) do
    stream_state =
      Map.put(StreamEvents.new_state(), :last_output_at, System.monotonic_time(:millisecond))

    key = {__MODULE__, make_ref()}
    Process.delete(key)

    wrapped_emit = capture_terminal_event(emit, provider, key)

    result = receive_frames(connection, stream_state, logical_request, timeout_ms, wrapped_emit)

    case {Process.delete(key), result} do
      {{:response_complete, meta}, {:ok, connection, _stream_state}} ->
        {:ok, connection, meta}

      {{:response_complete, _meta}, {:error, connection, _error}} ->
        # A close can share the packet containing the successful terminal event.
        {:closed_after_completion, connection}

      {{:response_error, meta}, {_status, connection, _detail}} ->
        meta =
          meta
          |> Map.put_new(:retryable, retryable_terminal_error?(meta))
          |> Map.put(:already_emitted, true)
          |> failure_context("response", true, true)

        {:error, connection, meta}

      {nil, {:error, connection, error_meta}} ->
        {:error, connection, error_meta}
    end
  end

  defp capture_terminal_event(emit, provider, key) do
    fn
      {:response_complete, meta} ->
        meta = rewrite_provider(meta, provider)
        Process.put(key, {:response_complete, meta})
        emit.({:response_complete, meta})

      {:response_error, meta} ->
        meta = rewrite_provider(meta, provider)
        Process.put(key, {:response_error, meta})
        emit.({:response_error, meta})

      {:trace, _trace_event} = event ->
        emit.(event)
    end
  end

  defp rewrite_provider(meta, provider) when is_map(meta) do
    Map.put(meta, :provider, provider)
  end

  defp receive_socket(conn, timeout_ms) do
    receive do
      message when Mint.HTTP.is_connection_message(conn, message) ->
        Mint.WebSocket.stream(conn, message)
    after
      timeout_ms -> {:error, conn, :timeout, []}
    end
  end

  defp receive_frames(connection, stream_state, logical_request, timeout_ms, emit) do
    result = receive_response_socket(connection.conn, timeout_ms, stream_state.last_output_at)

    case process_socket_result(result, connection, stream_state, logical_request, emit) do
      {:ok, connection, %{done?: false} = stream_state} ->
        receive_frames(connection, stream_state, logical_request, timeout_ms, emit)

      terminal ->
        terminal
    end
  end

  defp receive_response_socket(conn, :infinity, _last_output_at),
    do: receive_socket(conn, :infinity)

  defp receive_response_socket(conn, timeout_ms, last_output_at) do
    remaining = last_output_at + timeout_ms - System.monotonic_time(:millisecond)

    if remaining > 0 do
      receive_socket(conn, remaining)
    else
      {:error, conn, :timeout, []}
    end
  end

  defp process_socket_result({:ok, conn, responses}, connection, stream_state, request, emit) do
    decode_responses(%{connection | conn: conn}, responses, stream_state, request, emit)
  end

  defp process_socket_result(
         {:error, conn, reason, responses},
         connection,
         stream_state,
         request,
         emit
       ) do
    with {:ok, connection, stream_state} <-
           decode_responses(%{connection | conn: conn}, responses, stream_state, request, emit) do
      error_meta =
        reason
        |> receive_error_meta(connection.url)
        |> failure_context("response", true, Map.get(stream_state, :response_started?, false))

      {:error, connection, error_meta}
    end
  end

  defp decode_responses(connection, responses, stream_state, logical_request, emit) do
    Enum.reduce_while(responses, {:ok, connection, stream_state}, fn
      {:data, ref, data}, {:ok, %{ref: ref} = connection, stream_state} ->
        case Mint.WebSocket.decode(connection.websocket, data) do
          {:ok, websocket, frames} ->
            connection = %{connection | websocket: websocket}

            case handle_frames(connection, frames, stream_state, logical_request, emit) do
              {:ok, connection, stream_state} -> {:cont, {:ok, connection, stream_state}}
              {:error, connection, error_meta} -> {:halt, {:error, connection, error_meta}}
            end

          {:error, websocket, error} ->
            connection = %{connection | websocket: websocket}

            error_meta =
              error
              |> frame_error_meta(Map.get(connection, :url))
              |> failure_context(
                "response",
                true,
                Map.get(stream_state, :response_started?, false)
              )

            {:halt, {:error, connection, error_meta}}
        end

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp handle_frames(connection, frames, stream_state, logical_request, emit) do
    Enum.reduce_while(frames, {:ok, connection, stream_state}, fn frame,
                                                                  {:ok, connection, stream_state} ->
      case handle_frame(connection, frame, stream_state, logical_request, emit) do
        {:ok, connection, stream_state} -> {:cont, {:ok, connection, stream_state}}
        {:error, connection, error_meta} -> {:halt, {:error, connection, error_meta}}
      end
    end)
  end

  defp handle_frame(connection, {:text, _text}, %{done?: true} = idle, _logical_request, _emit),
    do: {:ok, connection, idle}

  defp handle_frame(connection, {:text, text}, stream_state, logical_request, emit) do
    case Jason.decode(text) do
      {:ok, %{} = event} ->
        stream_state =
          if response_part?(event),
            do: %{stream_state | last_output_at: System.monotonic_time(:millisecond)},
            else: stream_state

        stream_state =
          stream_state
          |> Map.put(:response_started?, true)
          |> StreamEvents.handle_event(event, logical_request, emit)

        {:ok, connection, stream_state}

      {:ok, _other} ->
        {:ok, connection, stream_state}

      {:error, error} ->
        {:error, connection, frame_error_meta(error, Map.get(connection, :url))}
    end
  end

  defp handle_frame(connection, {:ping, payload}, stream_state, _logical_request, _emit) do
    case send_control_frame(connection, {:pong, payload}) do
      {:ok, connection} -> {:ok, connection, stream_state}
      {:error, connection, error_meta} -> {:error, connection, error_meta}
    end
  end

  defp handle_frame(connection, {:pong, _payload}, stream_state, _logical_request, _emit) do
    {:ok, connection, stream_state}
  end

  defp handle_frame(connection, {:close, code, reason}, stream_state, _logical_request, _emit) do
    response_started? = Map.get(stream_state, :response_started?, false)

    {:error, connection,
     %{
       status_code: nil,
       url: url_string(Map.get(connection, :url)),
       retryable: true,
       error_kind: "network",
       error_text: "WebSocket closed before response.completed: #{inspect({code, reason})}",
       raw_response: nil,
       fallback_safe: code == 1009 and not response_started?,
       failure_phase: "response",
       request_sent: true,
       response_started: response_started?,
       websocket_close_code: code
     }}
  end

  defp handle_frame(connection, {:binary, _data}, stream_state, _logical_request, _emit) do
    {:error, connection,
     failure_context(
       %{
         status_code: nil,
         url: url_string(Map.get(connection, :url)),
         retryable: true,
         error_kind: "transport",
         error_text: "Unexpected binary WebSocket frame",
         raw_response: nil
       },
       "response",
       true,
       Map.get(stream_state, :response_started?, false)
     )}
  end

  defp handle_frame(connection, {:error, error}, stream_state, _logical_request, _emit) do
    error_meta =
      error
      |> frame_error_meta(Map.get(connection, :url))
      |> failure_context("response", true, Map.get(stream_state, :response_started?, false))

    {:error, connection, error_meta}
  end

  defp response_part?(%{"type" => "response." <> type} = event) do
    cond do
      String.ends_with?(type, ".delta") ->
        match?(<<_, _::binary>>, event["delta"])

      String.ends_with?(type, [".added", ".done"]) ->
        Enum.any?(~w(item part annotation), &match?(%{"type" => _}, event[&1])) or
          Enum.any?(
            ~w(text refusal arguments input transcript code),
            &match?(<<_, _::binary>>, event[&1])
          )

      type == "image_generation_call.partial_image" ->
        match?(<<_, _::binary>>, event["partial_image_b64"])

      true ->
        false
    end
  end

  defp response_part?(_event), do: false

  defp send_control_frame(%{conn: conn, websocket: websocket, ref: ref} = connection, frame) do
    case Mint.WebSocket.encode(websocket, frame) do
      {:ok, websocket, data} ->
        case Mint.WebSocket.stream_request_body(conn, ref, data) do
          {:ok, conn} ->
            {:ok, %{connection | conn: conn, websocket: websocket}}

          {:error, conn, error} ->
            {:error, %{connection | conn: conn, websocket: websocket},
             error
             |> send_error_meta(Map.get(connection, :url))
             |> failure_context("control", true, true)}
        end

      {:error, websocket, error} ->
        {:error, %{connection | websocket: websocket},
         error
         |> send_error_meta(Map.get(connection, :url))
         |> failure_context("control", true, true)}
    end
  end

  defp maybe_put_continuation(full_payload, %{
         last_request: %{} = last_request,
         last_response: %{} = last_response
       }) do
    last_request_payload =
      last_request
      |> stringify_keys()
      |> Map.drop(["stream", "background"])
      |> Map.put("type", "response.create")

    response_id = Map.get(last_response, "id")
    previous_input = Map.get(last_request_payload, "input") || []
    previous_output = Map.get(last_response, "output") || []
    current_input = Map.get(full_payload, "input") || []
    prefix = previous_input ++ previous_output

    if is_binary(response_id) and response_id != "" and
         comparable_payloads?(last_request_payload, full_payload) and
         list_prefix?(current_input, prefix) do
      full_payload
      |> Map.put("previous_response_id", response_id)
      |> Map.put("input", Enum.drop(current_input, length(prefix)))
    else
      Map.delete(full_payload, "previous_response_id")
    end
  end

  defp maybe_put_continuation(full_payload, _state) do
    Map.delete(full_payload, "previous_response_id")
  end

  defp comparable_payloads?(previous_payload, current_payload)
       when is_map(previous_payload) and is_map(current_payload) do
    Map.delete(previous_payload, "input") == Map.delete(current_payload, "input")
  end

  defp list_prefix?(list, prefix) when is_list(list) and is_list(prefix) do
    length(list) >= length(prefix) and Enum.take(list, length(prefix)) == prefix
  end

  defp list_prefix?(_list, _prefix), do: false

  defp remember_completed_response(state, connection, logical_request, response) do
    %{
      state
      | connection: connection,
        last_request: logical_request,
        last_response: %{
          "id" => Map.get(response, "id"),
          "output" => Map.get(response, "output") || []
        }
    }
  end

  defp reset_transport_state(state) do
    close_connection(Map.get(state, :connection))

    %{
      state
      | connection: nil,
        last_request: nil,
        last_response: nil
    }
  end

  defp close_connection(nil), do: :ok

  defp close_connection(%{conn: conn, websocket: websocket, ref: ref}) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(websocket, :close),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(conn, ref, data) do
      _ = websocket
      close_mint_connection(conn)
    else
      _other ->
        close_mint_connection(conn)
    end
  end

  defp close_mint_connection(nil), do: :ok

  defp close_mint_connection(conn) do
    _ = Mint.HTTP.close(conn)
    :ok
  rescue
    _exception -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp emit_response_error(emit, provider, logical_request, meta)
       when is_function(emit, 1) and is_map(meta) do
    emit.(
      {:response_error,
       meta
       |> rewrite_provider(provider)
       |> Map.put(:raw_request, logical_request)
       |> Map.put_new(:raw_response, nil)}
    )
  end

  defp maybe_emit_response_error(emit, provider, logical_request, meta) do
    if Map.get(meta, :already_emitted) == true do
      :ok
    else
      emit_response_error(emit, provider, logical_request, meta)
    end
  end

  defp error_reply(state, provider, logical_request, error_meta, emit) do
    state = reset_transport_state(state)
    error_meta = failure_context(error_meta, "unknown", false, false)

    if Map.get(error_meta, :fallback_safe) == true do
      fallback_meta =
        error_meta
        |> Map.put(:switched, true)
        |> Map.put(:raw_request, logical_request)
        |> Map.put_new(:raw_response, nil)

      {:reply, {:fallback_to_http, fallback_meta}, %{state | transport: :http}}
    else
      maybe_emit_response_error(emit, provider, logical_request, error_meta)
      {:reply, :ok, state}
    end
  end

  defp connection_error_meta(%Mint.WebSocket.UpgradeFailureError{} = error, url) do
    %{
      status_code: error.status_code,
      url: url_string(url),
      retryable: MapSet.member?(@retryable_http_status_codes, error.status_code),
      error_kind: "http",
      error_text: Exception.message(error),
      raw_response: %{
        "status_code" => error.status_code,
        "headers" => normalize_headers(error.headers)
      }
    }
  end

  defp connection_error_meta(error, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: retryable_transport_error?(error),
      error_kind: transport_error_kind(error),
      error_text: error_text(error),
      raw_response: nil
    }
  end

  defp send_error_meta(error, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: true,
      error_kind: "network",
      error_text: error_text(error),
      raw_response: nil
    }
  end

  defp receive_error_meta(:timeout, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: true,
      error_kind: "timeout",
      error_text: "WebSocket receive timeout",
      raw_response: nil
    }
  end

  defp receive_error_meta(%Mint.TransportError{reason: :closed}, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: true,
      error_kind: "network",
      error_text: "WebSocket connection closed before response.completed",
      raw_response: nil
    }
  end

  defp receive_error_meta(error, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: retryable_transport_error?(error),
      error_kind: transport_error_kind(error),
      error_text: error_text(error),
      raw_response: nil
    }
  end

  defp frame_error_meta(error, url) do
    %{
      status_code: nil,
      url: url_string(url),
      retryable: true,
      error_kind: "transport",
      error_text: error_text(error),
      raw_response: nil
    }
  end

  defp retryable_terminal_error?(meta) when is_map(meta) do
    Map.get(meta, :retryable) == true
  end

  defp failure_context(meta, phase, request_sent?, response_started?) when is_map(meta) do
    meta
    |> Map.put_new(:fallback_safe, false)
    |> Map.put_new(:failure_phase, phase)
    |> Map.put_new(:request_sent, request_sent?)
    |> Map.put_new(:response_started, response_started?)
    |> Map.put_new(:websocket_close_code, nil)
  end

  defp retryable_transport_error?(%Mint.TransportError{}), do: true
  defp retryable_transport_error?(%Mint.HTTPError{}), do: true
  defp retryable_transport_error?(%Mint.WebSocketError{}), do: true
  defp retryable_transport_error?(:timeout), do: true
  defp retryable_transport_error?(:closed), do: true

  defp retryable_transport_error?(reason) when is_atom(reason) do
    reason in [:econnrefused, :econnreset, :enetunreach, :ehostunreach, :nxdomain]
  end

  defp retryable_transport_error?(_error), do: true

  defp transport_error_kind(:timeout), do: "timeout"
  defp transport_error_kind(%Mint.TransportError{}), do: "network"
  defp transport_error_kind(%Mint.HTTPError{}), do: "transport"
  defp transport_error_kind(%Mint.WebSocketError{}), do: "transport"
  defp transport_error_kind(_error), do: "network"

  defp error_text(%{__exception__: true} = exception), do: Exception.message(exception)
  defp error_text(reason), do: inspect(reason)

  defp normalize_headers(headers) when is_list(headers) do
    Enum.map(headers, fn
      {key, value} -> {to_string(key), to_string(value)}
      other -> other
    end)
  end

  defp normalize_headers(_headers), do: []

  defp url_string(%{uri: %URI{} = uri}), do: URI.to_string(uri)
  defp url_string(%URI{} = uri), do: URI.to_string(uri)
  defp url_string(_url), do: nil

  defp stringify_keys(%{} = value) do
    Map.new(value, fn {key, nested_value} ->
      {to_string(key), stringify_keys(nested_value)}
    end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value
end
