defmodule IntellectualClub.Llm.Providers.CompactImageProjectionTest do
  use ExUnit.Case, async: true

  alias IntellectualClub.Files.File, as: StoredFile
  alias IntellectualClub.Llm.Providers.Demo
  alias IntellectualClub.Llm.Providers.ResponsesWss
  alias IntellectualClub.Llm.Providers.AnthropicMessages.Payload, as: AnthropicPayload
  alias IntellectualClub.Llm.Providers.Common.RequestHydration
  alias IntellectualClub.Llm.Providers.Common.PreparedRequest
  alias IntellectualClub.Llm.Providers.AnthropicMessages
  alias IntellectualClub.Llm.Providers.GoogleInteractions
  alias IntellectualClub.Llm.Providers.NvidiaBuildChatCompletion
  alias IntellectualClub.Llm.Providers.OpenRouterChatCompletion
  alias IntellectualClub.Llm.Providers.Responses
  alias IntellectualClub.Llm.Providers.GoogleInteractions.Payload, as: GooglePayload
  alias IntellectualClub.Llm.Providers.ResponsesWss.Session

  @marker %{
    "$intellectual_club_file" => %{
      "version" => 1,
      "reference_key" => "11111111-1111-4111-8111-111111111111",
      "source_file_external_id" => "22222222-2222-4222-8222-222222222222",
      "rendition" => %{
        "kind" => "fit",
        "max_edge_px" => 2_000,
        "format" => "preserve"
      },
      "encoding" => "data_url",
      "mime_type" => "image/png"
    }
  }

  test "Anthropic projection keeps compact image markers in source.data" do
    cache_control = %{"type" => "ephemeral"}
    base64_marker = put_in(@marker, ["$intellectual_club_file", "encoding"], "base64")

    {_system, messages} =
      AnthropicPayload.from_chat_messages([
        %{
          "role" => "user",
          "content" => [
            %{
              "type" => "image_url",
              "image_url" => %{"url" => @marker},
              "cache_control" => cache_control
            }
          ]
        }
      ])

    assert messages == [
             %{
               "role" => "user",
               "content" => [
                 %{
                   "type" => "image",
                   "source" => %{
                     "type" => "base64",
                     "media_type" => "image/png",
                     "data" => base64_marker
                   },
                   "cache_control" => cache_control
                 }
               ]
             }
           ]
  end

  test "Anthropic tool result projection includes compact image media" do
    source_file_external_id =
      get_in(@marker, ["$intellectual_club_file", "source_file_external_id"])

    content = %{
      kind: :media,
      sequence: 2,
      external_id: "33333333-3333-4333-8333-333333333333",
      file_id: 42,
      file: %StoredFile{
        id: 42,
        external_id: source_file_external_id,
        filename: "image.png",
        mime_type: "image/png",
        size_bytes: 3,
        sha256: String.duplicate("a", 64)
      }
    }

    blocks = AnthropicPayload.tool_result_content("Image attached", [content])

    assert [
             %{"type" => "text", "text" => "Image attached"},
             %{"type" => "text"},
             %{
               "type" => "image",
               "source" => %{
                 "type" => "base64",
                 "media_type" => "image/png",
                 "data" => marker
               }
             }
           ] = blocks

    assert get_in(marker, ["$intellectual_club_file", "encoding"]) == "base64"

    assert get_in(marker, ["$intellectual_club_file", "source_file_external_id"]) ==
             source_file_external_id
  end

  test "Google projection keeps compact image markers in image.data" do
    source_file_external_id =
      get_in(@marker, ["$intellectual_club_file", "source_file_external_id"])

    content = %{
      kind: :media,
      sequence: 1,
      external_id: "33333333-3333-4333-8333-333333333333",
      file_id: 42,
      file: %StoredFile{
        id: 42,
        external_id: source_file_external_id,
        filename: "image.png",
        mime_type: "image/png",
        size_bytes: 3,
        sha256: String.duplicate("a", 64)
      }
    }

    blocks =
      GooglePayload.tool_result_content("", [content],
        supports_image_input: true,
        provider_type: "google_interactions"
      )

    assert [%{"type" => "text"}, %{"type" => "image", "data" => marker}] = blocks
    assert get_in(marker, ["$intellectual_club_file", "encoding"]) == "base64"

    assert get_in(marker, ["$intellectual_club_file", "source_file_external_id"]) ==
             source_file_external_id
  end

  @audio_adapters [
    Responses,
    ResponsesWss,
    OpenRouterChatCompletion,
    NvidiaBuildChatCompletion,
    GoogleInteractions
  ]

  test "audio input is independent from images in user history, steering and snapshots" do
    media = audio_content()

    context = %{
      supports_audio_input: true,
      supports_image_input: false,
      model_name: "test",
      tools: [],
      parameters: %{}
    }

    history = [
      %{
        role: :user,
        steps: [%{sequence: 1, items: [%{type: :input, sequence: 1, contents: [media]}]}]
      }
    ]

    for adapter <- @audio_adapters do
      assert adapter.metadata().supports_audio_input

      root =
        if adapter in [OpenRouterChatCompletion, NvidiaBuildChatCompletion],
          do: "messages",
          else: "input"

      initial = adapter.build_initial_request(Map.put(context, :history, history))
      [user] = initial.raw_request[root]
      assert initial.request_snapshot.model_input == [user]
      [placeholder, block] = user["content"]
      assert placeholder["text"] =~ media.file.external_id
      assert_audio_marker(adapter, block, media.file.external_id)

      spec = %{type: :steering, sequence: 1, contents: [media]}
      injected = adapter.inject_steering(%{root => []}, [spec], context)
      assert injected.raw_request[root] == [user]
      assert injected.request_snapshot.model_input == [user]
      replay = [%{role: :assistant, steps: [%{sequence: 1, items: [spec]}]}]

      assert adapter.build_initial_request(Map.put(context, :history, replay)).raw_request[root] ==
               [user]
    end

    for adapter <- @audio_adapters ++ [Demo, AnthropicMessages] do
      supports_audio_input = adapter in [Demo, AnthropicMessages]
      opts = %{context | supports_audio_input: supports_audio_input, supports_image_input: true}

      initial = adapter.build_initial_request(Map.put(opts, :history, history))
      json = Jason.encode!(initial.raw_request)
      assert json =~ media.file.external_id
      refute json =~ "$intellectual_club_file"
    end
  end

  test "Google reprojects opaque function-result media according to the current configuration" do
    media = audio_content()
    result = %{name: "read_audio", call_id: "call_1", text: "Retrieved", media_contents: [media]}
    old_step = GooglePayload.function_result_step(result, supports_audio_input: true)

    opaque = %{
      kind: :opaque,
      sequence: 10_000,
      content_json: %{"google_interaction_step" => old_step}
    }

    text = %{kind: :text, sequence: 1, content_text: "Retrieved"}
    item = %{type: :tool_result, sequence: 1, contents: [text, media, opaque]}
    history = [%{role: :assistant, steps: [%{sequence: 1, items: [item]}]}]

    assert GooglePayload.build_input_steps(history, supports_audio_input: true) == [old_step]

    assert [%{"result" => [%{"text" => "Retrieved"}, %{"text" => placeholder}]}] =
             GooglePayload.build_input_steps(history, supports_audio_input: false)

    assert placeholder =~ media.file.external_id

    assert %{"is_error" => true} =
             GooglePayload.function_result_step(
               Map.put(result, :result_raw, %{"isError" => true})
             )
  end

  test "audio formats unsupported by an API are omitted and audio artifacts are never user input" do
    media = audio_content("audio/flac")
    context = %{supports_audio_input: true}
    spec = %{contents: [media]}

    for adapter <- [NvidiaBuildChatCompletion, Responses] do
      request = adapter.inject_steering(%{}, [spec], context).raw_request
      assert Jason.encode!(request) =~ "Audio omitted"
      refute Jason.encode!(request) =~ "$intellectual_club_file"
    end

    assert [] ==
             IntellectualClub.Chat.Media.artifact_followup_input_items([spec],
               supports_audio_input: true
             )
  end

  defp audio_content(mime \\ "audio/x-wav;rate=16000") do
    file = %StoredFile{
      id: 42,
      external_id: Ash.UUID.generate(),
      filename: "clip.wav",
      mime_type: mime,
      size_bytes: 64,
      sha256: String.duplicate("a", 64)
    }

    %{kind: :media, sequence: 2, external_id: Ash.UUID.generate(), file_id: file.id, file: file}
  end

  defp assert_audio_marker(adapter, block, external_id) do
    {reference, encoding} =
      case adapter do
        GoogleInteractions ->
          assert %{"type" => "audio", "mime_type" => "audio/wav", "data" => reference} = block
          {reference, "base64"}

        adapter when adapter in [Responses, ResponsesWss] ->
          assert %{"type" => "input_audio", "audio_url" => reference} = block
          {reference, "data_url"}

        _ ->
          assert %{
                   "type" => "input_audio",
                   "input_audio" => %{"format" => "wav", "data" => reference}
                 } = block

          {reference, "base64"}
      end

    assert %{
             "$intellectual_club_file" => %{
               "mime_type" => "audio/wav",
               "encoding" => ^encoding,
               "source_file_external_id" => ^external_id,
               "rendition" => %{"kind" => "identity"}
             }
           } = reference
  end

  test "Responses WSS computes continuation prefixes before marker hydration" do
    initial_input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_image", "image_url" => @marker}]
      }
    ]

    output = [%{"id" => "msg_1", "type" => "message", "role" => "assistant", "content" => []}]
    delta = [%{"type" => "function_call_output", "call_id" => "call_1", "output" => "ok"}]

    state = %{
      context: %{},
      connection: nil,
      last_request: %{"model" => "gpt-test", "input" => initial_input},
      last_response: %{"id" => "resp_1", "output" => output}
    }

    current = %{"model" => "gpt-test", "input" => initial_input ++ output ++ delta}

    assert {:ok, logical_transport_request} = Session.wire_payload(current, state)
    assert logical_transport_request["previous_response_id"] == "resp_1"
    assert logical_transport_request["input"] == delta
  end

  test "transport hydration reports a controlled error for a compact marker without a step" do
    logical_request = %{
      "input" => [
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_image", "image_url" => @marker}]
        }
      ]
    }

    assert {:error, error} =
             RequestHydration.hydrate(logical_request, nil, &Responses.map_request_images/3,
               provider: :responses
             )

    assert error.error_kind == "request_hydration"
    assert error.retryable == false
    assert error.raw_request == logical_request
    assert error.raw_response == nil
  end

  test "HTTP senders echo logical image markers on hydration failure without a request setter" do
    parent = self()
    base64_marker = put_in(@marker, ["$intellectual_club_file", "encoding"], "base64")

    for {adapter, block, container} <- [
          {Responses, %{"type" => "input_image", "image_url" => @marker}, "input"},
          {OpenRouterChatCompletion, %{"type" => "image_url", "image_url" => %{"url" => @marker}},
           "messages"},
          {NvidiaBuildChatCompletion,
           %{"type" => "image_url", "image_url" => %{"url" => @marker}}, "messages"},
          {AnthropicMessages,
           %{
             "type" => "image",
             "source" => %{
               "type" => "base64",
               "media_type" => "image/png",
               "data" => base64_marker
             }
           }, "messages"},
          {GoogleInteractions,
           %{"type" => "image", "mime_type" => "image/png", "data" => base64_marker}, "input"}
        ] do
      context = %{
        provider_type: adapter.type(),
        provider_base_url: "http://127.0.0.1:1",
        provider_auth_method: "api_key",
        provider_api_key: "test-key",
        owner_id: 12,
        chat_id: 34
      }

      request = %{
        "model" => "test",
        "anthropic_beta" => ["beta-a"],
        container => [%{"role" => "user", "content" => [block]}]
      }

      prepared = PreparedRequest.prepare(adapter, request, context)

      assert :ok =
               adapter.stream_generate(
                 %{context: context, request_payload: prepared},
                 fn event -> send(parent, {:provider_event, event}) end
               )

      assert_receive {:provider_event, {:response_error, error}}
      assert error.error_kind == "request_hydration"
      assert error.raw_request == prepared
      refute_receive {:provider_event, {:trace, {:set_step_raw_request, _}}}, 0
    end
  end

  test "transport hydration leaves legacy payloads untouched without a step" do
    legacy_request = %{
      "input" => [
        %{
          "type" => "message",
          "role" => "user",
          "content" => [
            %{"type" => "input_image", "image_url" => "data:image/png;base64,cG5n"}
          ]
        }
      ]
    }

    assert {:ok, ^legacy_request} =
             RequestHydration.hydrate(legacy_request, nil, &Responses.map_request_images/3,
               provider: :responses
             )
  end
end
