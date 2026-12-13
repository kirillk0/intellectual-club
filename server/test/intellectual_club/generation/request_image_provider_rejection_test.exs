defmodule IntellectualClub.Generation.RequestImageProviderRejectionTest do
  @moduledoc """
  `IntellectualClub.Generation.RequestImages.ProviderRejection`: recognizing
  provider errors that reject request media, selecting the images to blame
  among those an attempt sent and the diagnostic stored with the rejection.
  """

  use ExUnit.Case, async: true

  alias IntellectualClub.Generation.RequestImages.ProviderRejection
  alias IntellectualClub.TestSupport.ProviderImageRejections

  describe "classify/1" do
    test "distinguishes invalid audio from model support and overall limits" do
      for {text, reason} <- [
            {"Unable to process input audio.", :content},
            {"Failed to decode the audio file", :content},
            {"Unsupported audio format: AAC", :content},
            {"Invalid MIME type: audio/foo", :content},
            {"MIME type 'audio/mp4' is not supported", :content},
            {"The audio data you provided does not represent a valid audio file.", :content},
            {"Audio input modality is not enabled for this model", :unsupported},
            {"This model does not support audio input", :unsupported},
            {"Unsupported input modality: audio", :unsupported},
            {"unsupported_input_audio", :unsupported},
            {"Too many audio files", :limit},
            {"The total audio duration exceeds the limit", :limit}
          ] do
        meta = %{status_code: 400, error_text: text}
        assert ProviderRejection.classify(meta) == %{modality: :audio, reason: reason, path: nil}
        refute ProviderRejection.image_rejection?(meta)
      end
    end

    test "resource limits, unsupported endpoints and contradictory paths do not poison the file" do
      alias IntellectualClub.Generation.RequestImages.Recovery

      sent = [
        %{
          modality: :image,
          source_file_external_id: Ash.UUID.generate(),
          sha256: "hash",
          accepted?: false,
          path: ["messages", 12, "content", 0, "content", 2]
        }
      ]

      assert %{reason: :limit} =
               ProviderRejection.classify(%{
                 status_code: 400,
                 error_text: "input_image image_url could not parse image: Memory limit exceeded"
               })

      assert %{reason: :unsupported} =
               ProviderRejection.classify(%{
                 status_code: 404,
                 error_text: "No endpoints found that support audio input"
               })

      path = ["messages", 12, "content", 0, "tool_result", "content", 2, "image", "source"]
      error = %{modality: :image, reason: :content, path: path}
      assert %{reason: :provider_rejected} = Recovery.plan(sent, error)

      assert %{reason: :suspected} =
               Recovery.plan(sent, %{error | path: ["input", 4, "content", 1]})
    end

    test "names the broader media category when no modality can be singled out" do
      meta = %{status_code: 422, error_text: "Failed to process one or more media inputs."}
      assert ProviderRejection.classify(meta) == %{modality: :media, reason: :content, path: nil}
    end

    test "a specific media code cannot override a model support error or cumulative limit" do
      meta = %{
        status_code: 400,
        raw_response: %{"error" => %{"code" => "invalid_audio"}},
        error_text: "Audio input is not supported by this model"
      }

      assert %{modality: :audio, reason: :unsupported} = ProviderRejection.classify(meta)

      assert %{modality: :audio, reason: :limit} =
               ProviderRejection.classify(%{meta | error_text: "Audio data exceeds 64 MiB"})
    end

    test "a 413 requires an explicit media limit, not just a bad file or large request" do
      meta = %{status_code: 413, error_text: "Request entity too large"}
      refute ProviderRejection.classify(meta)
      refute ProviderRejection.classify(%{meta | error_text: "Could not process image"})

      assert %{modality: :audio, reason: :limit} =
               ProviderRejection.classify(%{meta | error_text: "Audio payload too large"})
    end

    test "uses structured provider error codes in the absence of an HTTP status" do
      meta = %{
        error_kind: "provider",
        raw_response: %{"error" => %{"code" => "audio_too_large", "message" => "Bad input"}}
      }

      assert %{modality: :audio, reason: :limit} = ProviderRejection.classify(meta)
      refute ProviderRejection.classify(%{meta | error_kind: "network"})

      meta = %{
        error_kind: "provider",
        raw_response: %{
          "error" => %{"type" => "invalid_request_error", "code" => "invalid_audio"}
        }
      }

      assert %{modality: :audio, reason: :content} = ProviderRejection.classify(meta)
    end

    test "keeps an indexed param, not a root-only param" do
      error = %{"message" => "Invalid audio data", "param" => "input[0].content[1].audio_url"}
      meta = %{status_code: 400, raw_response: %{"error" => error}}

      assert %{modality: :audio, path: ["input", 0, "content", 1, "audio_url"]} =
               ProviderRejection.classify(meta)

      for param <- [
            nil,
            "input",
            "input[0]",
            "tools[0].parameters",
            "input[0].content[99999999999]"
          ] do
        assert %{path: nil} =
                 ProviderRejection.classify(
                   put_in(meta, [:raw_response, "error", "param"], param)
                 )
      end
    end

    test "accepts dotted paths in native error text, never paths in upstream errors" do
      text =
        "messages.12.content.0.tool_result.content.2.image.source.base64: image exceeds 10 MB maximum"

      meta = %{status_code: 400, error_text: text}

      assert %{
               reason: :limit,
               modality: :image,
               path: [
                 "messages",
                 12,
                 "content",
                 0,
                 "tool_result",
                 "content",
                 2,
                 "image",
                 "source",
                 "base64"
               ]
             } =
               ProviderRejection.classify(meta)

      assert %{path: nil} =
               ProviderRejection.classify(Map.put(meta, :provider, :openrouter_chat_completion))

      raw = %{"error" => %{"metadata" => %{"raw" => text}}}
      assert %{path: nil} = ProviderRejection.classify(Map.put(meta, :raw_response, raw))
    end

    test "only a unique field violation can identify a block" do
      first = %{"field" => "input[3].result[0].data", "description" => "Invalid audio data"}
      second = %{first | "field" => "input[3].result[1].data"}
      fields = %{"fieldViolations" => [first]}
      raw = %{"error" => %{"status" => "INVALID_ARGUMENT", "details" => [fields]}}
      meta = %{error_kind: "provider", raw_response: raw}

      assert %{modality: :audio, reason: :content, path: ["input", 3, "result", 0, "data"]} =
               ProviderRejection.classify(meta)

      both =
        put_in(meta, [:raw_response, "error", "details"], [
          %{"fieldViolations" => [first, second]}
        ])

      assert %{modality: :audio, path: nil} = ProviderRejection.classify(both)
    end

    test "does not recover policy, technical, unrelated or generic errors" do
      for {status, text} <- [
            {400, "Invalid request"},
            {400, "Invalid audio output format"},
            {400, "Could not process image generation request"},
            {422, "Unable to process audio: internal server error"},
            {422, "Unable to process audio: content policy violation"},
            {400, "Could not process audio: context length exceeded"},
            {400, "Could not process audio: invalid API key"},
            {400, "Cannot decode input video"},
            {401, "Bad credentials: invalid audio"},
            {429, "Invalid audio"},
            {500, "Invalid audio"}
          ] do
        refute ProviderRejection.classify(%{status_code: status, error_text: text})
      end

      refute ProviderRejection.classify(nil)

      refute ProviderRejection.classify(%{
               status_code: 400,
               raw_response: %{"output" => [%{"message" => "Invalid audio"}]}
             })
    end

    test "limits scanning of large strings and omits inline data from diagnostics" do
      payload = String.duplicate("A", 8_000)

      refute ProviderRejection.classify(%{
               status_code: 400,
               error_text: payload <> " Invalid audio"
             })

      meta = %{
        status_code: 400,
        error_text: "Invalid audio data: data:audio/mpeg;base64," <> payload
      }

      assert ProviderRejection.details("responses", meta) ==
               "responses: Invalid audio data: [media]"
    end
  end

  describe "image_rejection?/1" do
    for {name, meta} <- ProviderImageRejections.rejections() do
      @meta meta
      test "recognizes #{name}" do
        assert ProviderRejection.image_rejection?(@meta)
      end
    end

    for {name, meta} <- ProviderImageRejections.unrelated() do
      @meta meta
      test "ignores #{name}" do
        refute ProviderRejection.image_rejection?(@meta)
      end
    end

    test "an error inside a completed response is recognized from its raw message" do
      raw =
        ~s({"type":"error","error":{"type":"invalid_request_error","message":"Could not process image"}})

      meta = %{
        status_code: nil,
        error_kind: "provider",
        error_text: "Provider returned error",
        raw_response: %{
          "error" => %{"code" => "invalid_request_error", "metadata" => %{"raw" => raw}}
        }
      }

      assert ProviderRejection.image_rejection?(meta)
      refute ProviderRejection.image_rejection?(%{meta | error_kind: "network"})
    end

    test "rate limits, missing statuses and malformed metadata are not image rejections" do
      {_name, meta} = hd(ProviderImageRejections.rejections())

      refute ProviderRejection.image_rejection?(%{meta | status_code: 429})
      refute ProviderRejection.image_rejection?(%{meta | raw_response: nil})
      refute ProviderRejection.image_rejection?(%{meta | raw_response: "plain text"})
      refute ProviderRejection.image_rejection?(%{})
      refute ProviderRejection.image_rejection?(nil)
    end
  end

  describe "suspects/1" do
    test "blames the sent images the configuration has not accepted before" do
      sent = [sent("cc", false), sent("aa", true), sent("bb", false), sent("cc", false)]
      assert ProviderRejection.suspects(sent) == {["bb", "cc"], false}
    end

    test "blames every sent image as a fallback when all were accepted before" do
      sent = [sent("bb", true), sent("aa", true)]
      assert ProviderRejection.suspects(sent) == {["aa", "bb"], true}
    end

    test "blames nothing when nothing was sent" do
      assert ProviderRejection.suspects([]) == {[], false}
    end
  end

  describe "details/2" do
    test "names the provider and the image error rather than a generic message" do
      raw = "messages.0.content.1.image.source.base64:\n  image exceeds 10 MB maximum"

      meta = %{
        status_code: 400,
        error_text: "Provider returned error",
        raw_response: %{"error" => %{"metadata" => %{"raw" => raw}}}
      }

      assert ProviderRejection.details("openrouter", meta) ==
               "openrouter: messages.0.content.1.image.source.base64: image exceeds 10 MB maximum"

      long = %{error_text: "Could not process image " <> String.duplicate("x", 1_000)}

      assert "anthropic: Could not process image x" <> _rest =
               details = ProviderRejection.details("anthropic", long)

      assert String.length(details) == String.length("anthropic: ") + 300
    end
  end

  defp sent(sha256, accepted?), do: %{sha256: sha256, accepted?: accepted?}
end
