defmodule IntellectualClub.Llm.Providers.ResponsesWss.SessionTest do
  use ExUnit.Case, async: true

  import IntellectualClub.ProviderStreamHelpers
  import IntellectualClub.TestHttpServer

  alias IntellectualClub.Generation.RequestImages
  alias IntellectualClub.Generation.RuntimeTrace
  alias IntellectualClub.Llm.Providers.Common.PreparedRequest
  alias IntellectualClub.Llm.Providers.Responses
  alias IntellectualClub.Llm.Providers.ResponsesWss.RequestSender
  alias IntellectualClub.Llm.Providers.ResponsesWss.Session
  alias Mint.WebSocket

  test "first wire payload is response.create without HTTP stream fields" do
    payload = %{
      "model" => "gpt-4.1",
      "input" => [],
      "instructions" => "Be precise.",
      "stream" => true,
      "background" => false,
      "store" => false,
      "prompt_cache_key" => "intellectual-club:chat:123"
    }

    assert {:ok, wire} = Session.wire_payload(payload, base_session_state())

    assert wire == %{
             "type" => "response.create",
             "model" => "gpt-4.1",
             "input" => [],
             "instructions" => "Be precise.",
             "store" => false,
             "prompt_cache_key" => "intellectual-club:chat:123"
           }
  end

  test "follow-up wire payload uses previous_response_id and only delta input" do
    input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => "Hi"}]
      }
    ]

    output = [
      %{
        "id" => "fc_1",
        "type" => "function_call",
        "call_id" => "call_1",
        "name" => "web__read_url",
        "arguments" => "{}"
      }
    ]

    delta = [
      %{
        "type" => "function_call_output",
        "call_id" => "call_1",
        "output" => "Tool result"
      }
    ]

    previous_request = %{"model" => "gpt-4.1", "input" => input, "store" => false}

    current_request = %{
      "model" => "gpt-4.1",
      "input" => input ++ output ++ delta,
      "store" => false
    }

    state =
      base_session_state()
      |> Map.put(:last_request, previous_request)
      |> Map.put(:last_response, %{"id" => "resp_1", "output" => output})

    assert {:ok, wire} = Session.wire_payload(current_request, state)

    assert wire["previous_response_id"] == "resp_1"
    assert wire["input"] == delta
  end

  test "follow-up wire payload falls back to full input when non-input fields change" do
    input = [%{"type" => "message", "role" => "user", "content" => []}]
    output = [%{"id" => "msg_1", "type" => "message", "role" => "assistant", "content" => []}]

    delta = [
      %{"type" => "function_call_output", "call_id" => "call_1", "output" => "Tool result"}
    ]

    state =
      base_session_state()
      |> Map.put(:last_request, %{"model" => "gpt-4.1", "input" => input, "instructions" => "A"})
      |> Map.put(:last_response, %{"id" => "resp_1", "output" => output})

    current_request = %{
      "model" => "gpt-4.1",
      "input" => input ++ output ++ delta,
      "instructions" => "B"
    }

    assert {:ok, wire} = Session.wire_payload(current_request, state)

    refute Map.has_key?(wire, "previous_response_id")
    assert wire["input"] == current_request["input"]
  end

  describe "outbound WebSocket messages" do
    for compress? <- [false, true] do
      @compress? compress?
      test "short and fragmented requests share a continuation chain with compression #{compress?}" do
        scripts = for id <- ~w(first second third), do: [completed_event(id)]

        {base_url, agent} =
          start_wss_server!(scripts, compress: @compress?, max_frame_size: 300_000)

        first = %{"role" => "user", "content" => "Hello"}
        image = "data:image/png;base64," <> Base.encode64(:rand.bytes(520_000))
        large = %{"type" => "input_image", "image_url" => image}
        last = %{"role" => "user", "content" => "Continue"}

        payloads =
          for input <- [[first], [first, large], [first, large, last]], do: %{"input" => input}

        events = run_session_and_capture_events!(base_url, payloads)

        assert Enum.count(events, &match?({:response_complete, _}, &1)) == 3
        assert_received {:ws_open, _, _}
        refute_received {:ws_open, _, _}

        assert [
                 %{"input" => [^first]},
                 %{"previous_response_id" => "first", "input" => [^large]},
                 %{"previous_response_id" => "second", "input" => [^last]}
               ] = requests_for(agent)
      end
    end

    test "plain fragments preserve exact JSON bytes at length boundaries and across UTF-8 splits" do
      chunk = 256 * 1024
      overhead = byte_size(Jason.encode!(%{"input" => ""}))

      for size <- [125, 126, 65_535, 65_536, chunk, chunk + 1, 2 * chunk] do
        payload = %{"input" => String.duplicate("x", size - overhead)}
        frames = request_frames(%WebSocket{}, payload)
        assert length(frames) == div(size + chunk - 1, chunk)

        assert {:ok, _, [{:text, json}]} =
                 WebSocket.decode(%WebSocket{}, IO.iodata_to_binary(frames))

        assert json == Jason.encode!(payload)
      end

      payload = %{"input" => String.duplicate("x", chunk - overhead + 1) <> "🧪"}

      assert [<<0x01, 1::1, _::bitstring>>, <<0x80, 1::1, _::bitstring>>] =
               frames = request_frames(%WebSocket{}, payload)

      assert {:ok, _, [{:text, json}]} =
               WebSocket.decode(%WebSocket{}, IO.iodata_to_binary(frames))

      assert json == Jason.encode!(payload)
    end

    test "only the first fragment signals compression and a fresh decoder can read each reset message" do
      deflate = %WebSocket.Extension{
        module: WebSocket.PerMessageDeflate,
        params: [{"client_no_context_takeover", "true"}]
      }

      {:ok, extension} = WebSocket.PerMessageDeflate.init(deflate, [])
      ws = %WebSocket{extensions: [extension]}
      random = Base.encode64(:rand.bytes(520_000))
      suffix = binary_part(random, byte_size(random) - 1024, 1024)

      for text <- [random, suffix, String.duplicate("a", 600_000)] do
        payload = %{"input" => text}
        frames = request_frames(ws, payload)

        if text == random do
          assert [
                   <<0x41, 1::1, _::bitstring>>,
                   <<0x00, 1::1, _::bitstring>>,
                   <<0x80, 1::1, _::bitstring>>
                 ] = frames
        end

        {:ok, decoder} = WebSocket.PerMessageDeflate.init(deflate, [])

        assert {:ok, _, [{:text, json}]} =
                 WebSocket.decode(%WebSocket{extensions: [decoder]}, IO.iodata_to_binary(frames))

        assert json == Jason.encode!(payload)
      end
    end

    test "encoding fails before the first write and a failed write stops the message" do
      assert {:error, %Jason.EncodeError{}} =
               RequestSender.write(%WebSocket{}, %{"input" => <<255>>}, nil, fn _, _ ->
                 flunk()
               end)

      payload = %{"input" => String.duplicate("x", 800_000)}

      assert {:error, :closed, :econnreset} =
               RequestSender.write(%WebSocket{}, payload, :start, fn
                 :start, _frame -> {:ok, :sent_first}
                 :sent_first, _frame -> {:error, :closed, :econnreset}
               end)
    end
  end

  test "streams websocket text frames through shared Responses event reducer" do
    scripts = [
      [
        %{
          "type" => "response.output_item.added",
          "output_index" => 0,
          "item" => %{
            "id" => "msg_1",
            "type" => "message",
            "role" => "assistant",
            "status" => "in_progress",
            "content" => []
          }
        },
        %{
          "type" => "response.output_text.delta",
          "item_id" => "msg_1",
          "output_index" => 0,
          "content_index" => 0,
          "delta" => "Hello "
        },
        %{
          "type" => "response.output_text.done",
          "item_id" => "msg_1",
          "output_index" => 0,
          "content_index" => 0,
          "text" => "Hello world."
        },
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_1",
            "object" => "response",
            "model" => "gpt-4.1",
            "status" => "completed",
            "usage" => %{"input_tokens" => 3, "output_tokens" => 2}
          }
        }
      ]
    ]

    {base_url, agent} = start_wss_server!(scripts)
    payload = %{"model" => "gpt-4.1", "input" => [], "stream" => true}

    events = run_session_and_capture_events!(base_url, [payload])

    assert {:response_complete, meta} =
             Enum.find(events, fn
               {:response_complete, _meta} -> true
               _other -> false
             end)

    assert meta.provider == "responses_wss"
    assert meta.raw_request == payload

    assert meta.raw_response["output"] == [
             %{
               "id" => "msg_1",
               "type" => "message",
               "role" => "assistant",
               "status" => "in_progress",
               "content" => [%{"type" => "output_text", "text" => "Hello world."}]
             }
           ]

    runtime_step =
      Enum.reduce(events, RuntimeTrace.new_step(), fn
        {:trace, trace_event}, step -> RuntimeTrace.apply_event(step, trace_event)
        _event, step -> step
      end)

    assert RuntimeTrace.text_for_item_type(runtime_step, :answer) == "Hello world."

    [wire_request] = requests_for(agent)
    assert wire_request["type"] == "response.create"
    refute Map.has_key?(wire_request, "stream")
    assert beta_headers_for(agent) == [["responses_websockets=2026-02-06"]]
  end

  test "keepalives and empty updates cannot keep a stalled response open" do
    noise = [
      {:ping, "keepalive"},
      {:pong, ""},
      {:text, Jason.encode!(%{"type" => "response.in_progress"})},
      {:text, Jason.encode!(text_delta(""))}
    ]

    batches = List.duplicate(noise, 12) ++ [[{:text, Jason.encode!(completed_event("late"))}]]
    {base_url, _agent} = start_wss_server!([{:paced, 150, batches}])
    events = run_session_and_capture_events!(base_url, [%{"input" => []}], 1_500)

    assert_received {:pong, _, "keepalive"}
    assert {:response_error, %{error_kind: "timeout", retryable: true}} = List.last(events)
  end

  test "output deltas renew the timeout throughout a long response" do
    delta = {:text, Jason.encode!(text_delta("x"))}
    batches = List.duplicate([delta], 12) ++ [[{:text, Jason.encode!(completed_event("long"))}]]
    {base_url, _agent} = start_wss_server!([{:paced, 150, batches}])
    events = run_session_and_capture_events!(base_url, [%{"input" => []}], 1_500)

    assert {:response_complete, %{raw_response: %{"id" => "long", "output" => [message]}}} =
             List.last(events)

    assert [%{"text" => text}] = message["content"]
    assert text == String.duplicate("x", 12)
  end

  test "successful follow-up over same session sends previous_response_id and delta input" do
    input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => "Use a tool"}]
      }
    ]

    tool_call = %{
      "id" => "fc_1",
      "type" => "function_call",
      "call_id" => "call_1",
      "name" => "web__read_url",
      "arguments" => "{}"
    }

    tool_result = %{"type" => "function_call_output", "call_id" => "call_1", "output" => "Done"}

    scripts = [
      [
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_1",
            "object" => "response",
            "model" => "gpt-4.1",
            "status" => "completed",
            "output" => [tool_call]
          }
        }
      ],
      [
        %{
          "type" => "response.completed",
          "response" => %{
            "id" => "resp_2",
            "object" => "response",
            "model" => "gpt-4.1",
            "status" => "completed",
            "output" => [
              %{
                "id" => "msg_1",
                "type" => "message",
                "role" => "assistant",
                "content" => [%{"type" => "output_text", "text" => "Final."}]
              }
            ]
          }
        }
      ]
    ]

    {base_url, agent} = start_wss_server!(scripts)

    run_session_and_capture_events!(base_url, [
      %{"model" => "gpt-4.1", "input" => input, "store" => false},
      %{"model" => "gpt-4.1", "input" => input ++ [tool_call, tool_result], "store" => false}
    ])

    [first_request, second_request] = requests_for(agent)

    refute Map.has_key?(first_request, "previous_response_id")
    assert first_request["input"] == input

    assert second_request["previous_response_id"] == "resp_1"
    assert second_request["input"] == [tool_result]
  end

  test "a discarded call disables incremental input without closing the session" do
    input = [%{"role" => "user", "content" => "Start"}]
    notice = %{"role" => "user", "content" => "Continue"}

    call = %{
      "id" => "broken",
      "type" => "function_call",
      "status" => "incomplete",
      "call_id" => "call_1",
      "name" => "probe",
      "arguments" => "{"
    }

    broken = %{
      "type" => "response.incomplete",
      "response" => %{
        "id" => "broken_response",
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "output" => [call]
      }
    }

    {base_url, agent} = start_wss_server!([[broken], [completed_event("second")]])

    events =
      run_session_and_capture_events!(base_url, [
        %{"model" => "gpt-4.1", "input" => input},
        %{"model" => "gpt-4.1", "input" => input ++ [notice]}
      ])

    assert [
             {:response_complete,
              %{
                stop_reason: :max_tokens,
                dropped_truncated_tool_calls?: true,
                raw_response: %{"output" => []}
              }},
             {:response_complete, %{stop_reason: :end_turn}}
           ] = Enum.filter(events, &match?({:response_complete, _}, &1))

    assert [_first, next] = requests_for(agent)
    assert next["input"] == input ++ [notice]
    refute Map.has_key?(next, "previous_response_id")
    assert [_one_handshake] = beta_headers_for(agent)
  end

  test "idle pings keep the continuation alive and an idle close reconnects with cache affinity" do
    scripts = for id <- ["first", "second", "third"], do: [completed_event(id)]
    {base_url, agent} = start_wss_server!(scripts)
    session = start_supervised!({Session, %{}})
    parent = self()
    emit = fn event -> send(parent, {:provider_event, event}) end
    opts = %{base_url: base_url, api_key: "test-key", timeout_ms: provider_deadline_ms()}

    first = %{
      "prompt_cache_key" => "stable-key",
      "input" => [%{"role" => "user", "content" => "Hi"}]
    }

    delta = %{"role" => "user", "content" => "Continue"}
    followup = Map.update!(first, "input", &(&1 ++ [delta]))

    assert :ok = Session.stream_generate(session, Map.put(opts, :request_payload, first), emit)
    assert_receive {:ws_open, socket, ["stable-key"]}
    send(socket, {:ping, "idle-1"})
    assert_receive {:pong, ^socket, "idle-1"}, 2000
    send(socket, {:ping, "idle-2"})
    assert_receive {:pong, ^socket, "idle-2"}, 2000

    assert :ok = Session.stream_generate(session, Map.put(opts, :request_payload, followup), emit)
    monitor = Process.monitor(socket)
    send(socket, :close)
    assert_receive {:DOWN, ^monitor, :process, ^socket, _}, 2000

    next = Map.update!(followup, "input", &(&1 ++ [delta]))
    assert :ok = Session.stream_generate(session, Map.put(opts, :request_payload, next), emit)
    assert_receive {:ws_open, _new_socket, ["stable-key"]}

    assert [_, %{"previous_response_id" => "first", "input" => [^delta]}, replay] =
             requests_for(agent)

    assert replay["input"] == next["input"]
    refute Map.has_key?(replay, "previous_response_id")
    refute_received {:provider_event, {:response_error, _}}
  end

  test "a close following response.completed preserves the result and clears the continuation" do
    scripts = [
      {:frames_then_close, [completed_event("first")], 1000, "done"},
      [completed_event("second")]
    ]

    {base_url, agent} = start_wss_server!(scripts)
    payload = %{"input" => [%{"role" => "user", "content" => "Hi"}]}
    session = start_supervised!({Session, %{}})
    opts = %{base_url: base_url, api_key: "test-key", request_payload: payload}
    parent = self()
    emit = fn event -> send(parent, {:provider_event, event}) end

    assert :ok = Session.stream_generate(session, opts, emit)
    assert_receive {:ws_open, socket, []}
    monitor = Process.monitor(socket)
    assert_receive {:DOWN, ^monitor, :process, ^socket, _}, 2000
    assert :ok = Session.stream_generate(session, opts, emit)

    assert_receive {:provider_event, {:response_complete, %{raw_response: %{"id" => "first"}}}}
    assert_receive {:provider_event, {:response_complete, %{raw_response: %{"id" => "second"}}}}
    refute_received {:provider_event, {:response_error, _}}

    assert [_, replay] = requests_for(agent)
    refute Map.has_key?(replay, "previous_response_id")
    assert replay["input"] == payload["input"]
  end

  test "changing custom handshake headers opens a new connection before using a continuation" do
    {base_url, agent} =
      start_wss_server!([[completed_event("first")], [completed_event("second")]])

    session = start_supervised!({Session, %{}})
    payload = %{"input" => [%{"role" => "user", "content" => "Hi"}]}
    opts = %{base_url: base_url, api_key: "test", request_payload: payload}

    for beta <- ["first-feature", "second-feature"] do
      assert :ok =
               Session.stream_generate(
                 session,
                 Map.put(opts, :custom_headers, %{"OpenAI-Beta" => beta}),
                 fn _ -> :ok end
               )
    end

    assert beta_headers_for(agent) == [["first-feature"], ["second-feature"]]
    assert [_, replay] = requests_for(agent)
    refute Map.has_key?(replay, "previous_response_id")
    assert replay["input"] == payload["input"]
  end

  test "a change of cache key opens a connection with the new session header" do
    {base_url, agent} =
      start_wss_server!([[completed_event("first")], [completed_event("second")]])

    payload = %{"input" => [%{"role" => "user", "content" => "Hi"}]}

    run_session_and_capture_events!(base_url, [
      Map.put(payload, "prompt_cache_key", "first-key"),
      Map.put(payload, "prompt_cache_key", "second-key")
    ])

    assert_receive {:ws_open, _, ["first-key"]}
    assert_receive {:ws_open, _, ["second-key"]}
    assert [_, replay] = requests_for(agent)
    assert replay["input"] == payload["input"]
    refute Map.has_key?(replay, "previous_response_id")
  end

  test "previous_response_not_found is retryable and resets session state" do
    input = [%{"type" => "message", "role" => "user", "content" => []}]

    tool_call = %{
      "id" => "fc_1",
      "type" => "function_call",
      "call_id" => "call_1",
      "name" => "web__read_url",
      "arguments" => "{}"
    }

    tool_result = %{"type" => "function_call_output", "call_id" => "call_1", "output" => "Done"}
    followup_input = input ++ [tool_call, tool_result]

    scripts = [
      [
        %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_1", "status" => "completed", "output" => [tool_call]}
        }
      ],
      [
        %{
          "type" => "error",
          "status" => 400,
          "error" => %{
            "code" => "previous_response_not_found",
            "message" => "Previous response not found."
          }
        }
      ],
      [
        %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_2", "status" => "completed", "output" => []}
        }
      ]
    ]

    {base_url, agent} = start_wss_server!(scripts)

    events =
      run_session_and_capture_events!(base_url, [
        %{"model" => "gpt-4.1", "input" => input},
        %{"model" => "gpt-4.1", "input" => followup_input},
        %{"model" => "gpt-4.1", "input" => followup_input}
      ])

    assert {:response_error, error} =
             Enum.find(events, fn
               {:response_error, _meta} -> true
               _other -> false
             end)

    assert error.provider == "responses_wss"
    assert error.retryable == true
    assert error.raw_request["input"] == followup_input

    [_first_request, second_request, third_request] = requests_for(agent)
    assert second_request["previous_response_id"] == "resp_1"
    assert second_request["input"] == [tool_result]
    refute Map.has_key?(third_request, "previous_response_id")
    assert third_request["input"] == followup_input
  end

  test "close before response.completed emits retryable transport error" do
    {base_url, _agent} = start_wss_server!([:close])

    events = run_session_and_capture_events!(base_url, [%{"model" => "gpt-4.1", "input" => []}])

    assert {:response_error, error} =
             Enum.find(events, fn
               {:response_error, _meta} -> true
               _other -> false
             end)

    assert error.provider == "responses_wss"
    assert error.retryable == true
    assert error.error_kind in ["network", "timeout", "transport"]
  end

  test "close code 1009 before the first response event requests HTTP fallback and locks it" do
    {base_url, agent} = start_wss_server!([{:close, 1009, "message too big"}])
    parent = self()
    {:ok, session} = Session.start(%{provider_type: "responses"})
    on_exit(fn -> Session.stop(session) end)

    opts = %{
      base_url: base_url,
      api_key: "test-key",
      request_payload: %{"model" => "gpt-4.1", "input" => []},
      timeout_ms: provider_deadline_ms(),
      connect_timeout_ms: provider_deadline_ms(),
      provider: "responses"
    }

    assert {:fallback_to_http, fallback, fallback_cache} =
             Session.stream_generate(session, opts, fn event ->
               send(parent, {:provider_event, event})
             end)

    assert fallback.raw_request == opts.request_payload
    assert fallback.switched == true
    assert fallback.failure_phase == "response"
    assert fallback.request_sent == true
    assert fallback.response_started == false
    assert fallback.websocket_close_code == 1009
    assert fallback_cache == %{}
    refute_receive {:provider_event, {:response_error, _meta}}

    assert {:fallback_to_http, locked, locked_cache} =
             Session.stream_generate(session, opts, fn _event -> :ok end)

    assert locked.switched == false
    assert locked_cache == %{}
    assert length(requests_for(agent)) == 1
  end

  for status <- [504, 507, 520] do
    @status status

    test "HTTP #{status} during WebSocket handshake remains retryable during fallback" do
      handler = fn conn, _opts -> Plug.Conn.send_resp(conn, @status, "Unknown upstream error") end
      {_base_url, port} = start_http_server!(handler)
      {:ok, session} = Session.start(%{provider_type: "responses_wss"})
      on_exit(fn -> Session.stop(session) end)

      opts = %{
        base_url: "ws://127.0.0.1:#{port}",
        api_key: "test-key",
        request_payload: %{"model" => "gpt-4.1", "input" => []},
        timeout_ms: provider_deadline_ms(),
        connect_timeout_ms: provider_deadline_ms(),
        provider: "responses_wss"
      }

      assert {:fallback_to_http, fallback, _cache} =
               Session.stream_generate(session, opts, fn _event -> :ok end)

      assert fallback.status_code == @status
      assert fallback.retryable == true
      assert fallback.failure_phase == "handshake"
    end
  end

  test "handshake failure before sending requests immediate HTTP fallback" do
    port = unused_port!()
    parent = self()
    {:ok, session} = Session.start(%{provider_type: "responses"})
    on_exit(fn -> Session.stop(session) end)

    image_cache = %{{"cached-hash", "image/png", :data_url} => %{wire: "private-cache-bytes"}}

    opts = %{
      base_url: "ws://127.0.0.1:#{port}",
      api_key: "test-key",
      image_cache: image_cache,
      request_payload: %{"model" => "gpt-4.1", "input" => []},
      timeout_ms: 200,
      connect_timeout_ms: 200,
      provider: "responses"
    }

    assert {:fallback_to_http, fallback, fallback_cache} =
             Session.stream_generate(session, opts, fn event ->
               send(parent, {:provider_event, event})
             end)

    assert fallback.raw_request == opts.request_payload
    assert fallback.switched == true
    assert fallback.failure_phase == "handshake"
    assert fallback.request_sent == false
    assert fallback.response_started == false
    assert fallback_cache == image_cache
    refute inspect(fallback) =~ "private-cache-bytes"
    refute Map.has_key?(fallback, :image_cache)
    refute_receive {:provider_event, {:response_error, _meta}}

    assert {:fallback_to_http, %{switched: false}, ^image_cache} =
             Session.stream_generate(session, opts, fn _event -> :ok end)

    refute_receive {Session, _ref, _cache}, 0
  end

  test "close code 1009 after a response event stays on the common retry path" do
    scripts = [
      {:frames_then_close,
       [
         %{
           "type" => "response.output_item.added",
           "output_index" => 0,
           "item" => %{
             "id" => "msg_1",
             "type" => "message",
             "role" => "assistant",
             "status" => "in_progress",
             "content" => []
           }
         }
       ], 1009, "message too big"}
    ]

    {base_url, _agent} = start_wss_server!(scripts)
    parent = self()
    {:ok, session} = Session.start(%{provider_type: "responses"})
    on_exit(fn -> Session.stop(session) end)

    result =
      Session.stream_generate(
        session,
        %{
          base_url: base_url,
          api_key: "test-key",
          request_payload: %{"model" => "gpt-4.1", "input" => []},
          timeout_ms: provider_deadline_ms(),
          connect_timeout_ms: provider_deadline_ms(),
          provider: "responses"
        },
        fn event -> send(parent, {:provider_event, event}) end
      )

    assert result == :ok

    assert_receive {:provider_event, {:response_error, error}}
    assert error.retryable == true
    assert error.websocket_close_code == 1009
    assert error.response_started == true
  end

  test "hydration failure echoes the logical request rather than its WebSocket envelope" do
    marker = RequestImages.marker("11111111-1111-4111-8111-111111111111", "image/png")

    payload = %{
      "model" => "gpt-4.1",
      "stream" => true,
      "background" => false,
      "input" => [
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_image", "image_url" => marker}]
        }
      ]
    }

    events = run_session_and_capture_events!("ws://127.0.0.1:1", [payload])
    assert [{:response_error, error}] = events
    assert error.error_kind == "request_hydration"
    assert error.raw_request == payload
    assert error.failure_phase == "hydration"
  end

  test "continuation hydration never visits compact markers in the omitted prefix" do
    parent = self()
    marker = RequestImages.marker("11111111-1111-4111-8111-111111111111", "image/png")

    prefix = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_image", "image_url" => marker}]
      }
    ]

    delta = [%{"type" => "function_call_output", "call_id" => "call_1", "output" => "done"}]
    previous = %{"model" => "test", "input" => prefix}
    current = Map.put(previous, "input", prefix ++ delta)

    {base_url, agent} =
      start_wss_server!([[completed_event("resp_previous")], [completed_event("resp_next")]])

    session = start_supervised!({Session, %{provider_type: "responses_wss"}})

    # The scripted peer accepts the compact marker verbatim on the first request.
    assert :ok =
             Session.stream_generate(
               session,
               %{
                 base_url: base_url,
                 api_key: "test-key",
                 request_payload: previous,
                 image_mapper: fn req, acc, _map_image -> {req, acc} end
               },
               fn _ -> :ok end
             )

    mapper = fn request, acc, map_image ->
      send(parent, {:hydration_input, request["input"]})
      Responses.map_request_images(request, acc, map_image)
    end

    assert :ok =
             Session.stream_generate(
               session,
               %{
                 base_url: base_url,
                 api_key: "test-key",
                 request_payload: current,
                 image_mapper: mapper,
                 timeout_ms: provider_deadline_ms(),
                 connect_timeout_ms: provider_deadline_ms()
               },
               fn event -> send(parent, {:provider_event, event}) end
             )

    assert_receive {:hydration_input, ^delta}
    refute_receive {:hydration_input, ^prefix}, 0
    assert_receive {:provider_event, {:response_complete, %{raw_request: ^current}}}
    refute_receive {:provider_event, {:response_error, _}}, 0
    [_, wire] = requests_for(agent)
    assert wire["previous_response_id"] == "resp_previous"
    assert wire["input"] == delta
  end

  test "provider HTTP fallback sends and echoes the original prepared logical request" do
    parent = self()

    context = %{
      provider_type: Responses.type(),
      provider_auth_method: "api_key",
      provider_api_key: "test-key",
      provider_custom_headers: %{"User-Agent" => "custom-agent", "X-Gateway" => "gateway"},
      owner_id: 12
    }

    payload =
      PreparedRequest.prepare(
        Responses,
        %{model: "gpt-4.1", input: [], stream: true, store: false, background: false},
        context
      )

    handler = fn conn, _opts ->
      assert Plug.Conn.get_req_header(conn, "user-agent") == ["custom-agent"]
      assert Plug.Conn.get_req_header(conn, "x-gateway") == ["gateway"]

      if Plug.Conn.get_req_header(conn, "upgrade") == ["websocket"] do
        send(parent, :websocket_upgrade_attempted)
        Plug.Conn.send_resp(conn, 400, "WebSocket unavailable")
      else
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body) == payload
        assert Plug.Conn.get_req_header(conn, "session-id") == [payload["prompt_cache_key"]]
        send(parent, :http_fallback_sent)

        event = %{
          "type" => "response.completed",
          "response" => %{"id" => "resp_http", "status" => "completed", "output" => []}
        }

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, "data: " <> Jason.encode!(event) <> "\n\n")
      end
    end

    {_base_url, port} = start_http_server!(handler)
    context = Map.put(context, :provider_base_url, "ws://127.0.0.1:#{port}")
    session = start_supervised!({Session, context})

    assert :ok =
             Responses.stream_generate(
               %{
                 context: Map.put(context, :owner_id, 99),
                 request_payload: payload,
                 provider_session: session,
                 timeout_ms: provider_deadline_ms(),
                 connect_timeout_ms: provider_deadline_ms()
               },
               fn event -> send(parent, {:provider_event, event}) end
             )

    assert_receive :websocket_upgrade_attempted
    assert_receive :http_fallback_sent
    assert_receive {:provider_event, {:response_complete, %{raw_request: ^payload}}}
    refute_receive {:provider_event, {:response_error, _}}, 0
    refute_receive {:provider_event, {:trace, {:set_step_raw_request, _}}}, 0
  end

  defp text_delta(text) do
    %{
      "type" => "response.output_text.delta",
      "item_id" => "msg_1",
      "output_index" => 0,
      "content_index" => 0,
      "delta" => text
    }
  end

  defp completed_event(id) do
    %{
      "type" => "response.completed",
      "response" => %{"id" => id, "status" => "completed", "output" => []}
    }
  end

  defp base_session_state do
    %{
      context: %{},
      connection: nil,
      last_request: nil,
      last_response: nil
    }
  end

  defp run_session_and_capture_events!(base_url, payloads, timeout_ms \\ provider_deadline_ms())
       when is_list(payloads) do
    parent = self()
    session = start_supervised!({Session, %{provider_type: "responses_wss"}})

    Enum.flat_map(payloads, fn payload ->
      :ok =
        Session.stream_generate(
          session,
          %{
            base_url: base_url,
            api_key: "test-key",
            request_payload: payload,
            timeout_ms: timeout_ms,
            connect_timeout_ms: provider_deadline_ms(),
            provider: "responses_wss"
          },
          fn event -> send(parent, {:provider_event, event}) end
        )

      events = drain_provider_events()
      refute Enum.any?(events, &match?({:trace, {:set_step_raw_request, _}}, &1))

      for {event, meta} <- events, event in [:response_complete, :response_error] do
        assert meta.raw_request == payload
      end

      events
    end)
  end

  defp request_frames(websocket, payload) do
    {:ok, reversed} =
      RequestSender.write(websocket, payload, [], fn acc, frame ->
        {:ok, [IO.iodata_to_binary(frame) | acc]}
      end)

    Enum.reverse(reversed)
  end

  defp start_wss_server!(scripts, socket_opts \\ []) when is_list(scripts) do
    {:ok, agent} =
      start_supervised(
        {Agent,
         fn ->
           %{
             scripts: scripts,
             requests: [],
             beta_headers: []
           }
         end}
      )

    {base_url, _port} =
      start_http_server!(
        {__MODULE__.ScriptedWssPlug, agent: agent, observer: self(), socket_opts: socket_opts}
      )

    {base_url, agent}
  end

  defp requests_for(agent) do
    Agent.get(agent, & &1.requests)
  end

  defp beta_headers_for(agent) do
    Agent.get(agent, & &1.beta_headers)
  end

  defmodule ScriptedWssPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/responses"} = conn, opts) do
      agent = Keyword.fetch!(opts, :agent)

      Agent.update(agent, fn state ->
        beta =
          conn.req_headers
          |> Enum.filter(fn {key, _value} -> String.downcase(key) == "openai-beta" end)
          |> Enum.map(fn {_key, value} -> value end)

        %{state | beta_headers: state.beta_headers ++ [beta]}
      end)

      state = %{
        agent: agent,
        observer: Keyword.fetch!(opts, :observer),
        session_ids: get_req_header(conn, "session-id")
      }

      socket_opts = Keyword.get(opts, :socket_opts, [])

      conn
      |> WebSockAdapter.upgrade(
        __MODULE__.ScriptedWssSocket,
        state,
        [timeout: 60_000] ++ socket_opts
      )
      |> halt()
    end

    def call(conn, _opts) do
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(404, "not found")
    end

    defmodule ScriptedWssSocket do
      @behaviour WebSock

      @impl true
      def init(state) do
        send(state.observer, {:ws_open, self(), state.session_ids})
        {:ok, state}
      end

      @impl true
      def handle_in({payload, [opcode: :text]}, %{agent: agent} = state) do
        request = Jason.decode!(payload)

        reply =
          Agent.get_and_update(agent, fn state ->
            {script, rest} =
              case state.scripts do
                [next | rest] ->
                  {next, rest}

                [] ->
                  {[%{"type" => "error", "error" => %{"message" => "No scripted response"}}], []}
              end

            {script, %{state | scripts: rest, requests: state.requests ++ [request]}}
          end)

        case reply do
          :close ->
            {:stop, :normal, state}

          {:close, code, reason} ->
            {:stop, :normal, {code, reason}, state}

          {:frames_then_close, frames, code, reason} ->
            messages = Enum.map(frames, fn frame -> {:text, Jason.encode!(frame)} end)
            {:stop, :normal, {code, reason}, messages, state}

          {:paced, interval, batches} ->
            handle_info({:paced, interval, batches}, state)

          frames when is_list(frames) ->
            {:push, Enum.map(frames, fn frame -> {:text, Jason.encode!(frame)} end), state}
        end
      end

      @impl true
      def handle_info({:paced, interval, [frames | rest]}, state) do
        if rest != [], do: Process.send_after(self(), {:paced, interval, rest}, interval)
        {:push, frames, state}
      end

      def handle_info({:ping, payload}, state), do: {:push, {:ping, payload}, state}
      def handle_info(:close, state), do: {:stop, :normal, state}
      def handle_info(_message, state), do: {:ok, state}

      @impl true
      def handle_control({payload, [opcode: :pong]}, state) do
        send(state.observer, {:pong, self(), payload})
        {:ok, state}
      end
    end
  end
end
