defmodule IntellectualClub.Chat.Media do
  @moduledoc """
  Shared helpers for persisted media contents and LLM projection.
  """

  alias IntellectualClub.Generation.NativeModalities
  alias IntellectualClub.Llm.Providers.Common.AudioInput

  @type media_descriptor :: %{
          required(:external_id) => String.t(),
          required(:file_external_id) => String.t(),
          required(:filename) => String.t(),
          required(:mime_type) => String.t(),
          required(:size_bytes) => non_neg_integer(),
          required(:sha256) => String.t(),
          required(:is_image) => boolean(),
          optional(:file_id) => integer() | nil
        }

  @spec media_descriptor(map()) :: media_descriptor() | nil
  def media_descriptor(content) when is_map(content) do
    if media_content?(content) do
      file = file_for_content(content)
      external_id = Map.get(content, :external_id)
      file_external_id = Map.get(file, :external_id)
      filename = Map.get(file, :filename) || Map.get(content, :filename)

      mime_type =
        Map.get(file, :mime_type) || Map.get(content, :mime_type)

      sha256 = Map.get(file, :sha256) || Map.get(content, :sha256)

      size_bytes =
        Map.get(file, :size_bytes) || Map.get(content, :size_bytes)

      file_id = Map.get(content, :file_id) || Map.get(file, :id)

      if blank?(external_id) or blank?(file_external_id) or blank?(filename) or
           blank?(mime_type) or blank?(sha256) do
        nil
      else
        %{
          external_id: to_string(external_id),
          file_external_id: to_string(file_external_id),
          filename: to_string(filename),
          mime_type: to_string(mime_type),
          size_bytes: normalize_size_bytes(size_bytes),
          sha256: to_string(sha256),
          is_image: image_mime_type?(mime_type),
          file_id: normalize_integer(file_id)
        }
      end
    else
      nil
    end
  end

  def media_descriptor(_other), do: nil

  @spec placeholder_text(map()) :: String.t()
  def placeholder_text(content) when is_map(content) do
    case media_descriptor(content) do
      %{} = media ->
        [
          "[Attached file",
          "file_id=#{media.file_external_id}",
          "filename=#{inspect(media.filename)}",
          "mime_type=#{inspect(media.mime_type)}",
          "size_bytes=#{media.size_bytes}]"
        ]
        |> Enum.join(" ")

      nil ->
        "[Attached file]"
    end
  end

  def placeholder_text(_other), do: "[Attached file]"

  @spec chat_message_content(list(), keyword()) :: String.t() | list(map())
  def chat_message_content(contents, opts \\ [])

  def chat_message_content(contents, opts) when is_list(contents) and is_list(opts) do
    blocks =
      contents
      |> Enum.filter(&is_map/1)
      |> order_contents(opts)
      |> Enum.flat_map(fn content ->
        case Map.get(content, :kind) do
          :text ->
            text = Map.get(content, :content_text, "") |> to_string()
            if text == "", do: [], else: [%{"type" => "text", "text" => text}]

          :media ->
            build_chat_media_blocks(content, opts)

          _other ->
            []
        end
      end)

    cond do
      blocks == [] ->
        ""

      Enum.any?(blocks, &(&1["type"] != "text")) ->
        blocks

      true ->
        blocks
        |> Enum.map(&Map.get(&1, "text", ""))
        |> Enum.join("")
    end
  end

  def chat_message_content(_other, _opts), do: ""

  @spec responses_message_content(list(), keyword()) :: list(map())
  def responses_message_content(contents, opts \\ [])

  def responses_message_content(contents, opts) when is_list(contents) and is_list(opts) do
    text_type = Keyword.get(opts, :text_type, "input_text")

    contents
    |> Enum.filter(&is_map/1)
    |> order_contents(opts)
    |> Enum.flat_map(fn content ->
      case Map.get(content, :kind) do
        :text ->
          text = Map.get(content, :content_text, "") |> to_string()
          if text == "", do: [], else: [%{"type" => text_type, "text" => text}]

        :media ->
          build_responses_media_blocks(content, text_type, opts)

        _other ->
          []
      end
    end)
  end

  def responses_message_content(_other, _opts), do: []

  @spec media_followup_messages(list(), keyword()) :: list(map())
  def media_followup_messages(contents, opts \\ []) when is_list(contents) and is_list(opts) do
    content =
      contents
      |> ordered_media_contents()
      |> chat_message_content(Keyword.merge(opts, preserve_order: true, tool_followup: true))

    if content in ["", []] do
      []
    else
      [%{"role" => "user", "content" => content}]
    end
  end

  @spec media_followup_input_items(list(), keyword()) :: list(map())
  def media_followup_input_items(contents, opts \\ []) when is_list(contents) and is_list(opts) do
    content =
      contents
      |> ordered_media_contents()
      |> responses_message_content(Keyword.merge(opts, preserve_order: true, tool_followup: true))

    if content == [] do
      []
    else
      [%{"type" => "message", "role" => "user", "content" => content}]
    end
  end

  @doc "Projects only assistant image artifacts, not unrelated downloads or tool payloads."
  @spec artifact_followup_input_items(list(), keyword()) :: list(map())
  def artifact_followup_input_items(artifacts, opts) do
    artifacts
    |> Enum.map(fn artifact ->
      artifact
      |> Map.get(:contents, [])
      |> Enum.filter(&match?(%{is_image: true}, media_descriptor(&1)))
    end)
    |> media_followup_input_items(Keyword.put(opts, :assistant_artifact, true))
  end

  @spec image_mime_type?(String.t() | nil) :: boolean()
  def image_mime_type?(mime_type) when is_binary(mime_type) do
    String.starts_with?(String.downcase(String.trim(mime_type)), "image/")
  end

  def image_mime_type?(_mime_type), do: false

  @spec media_content?(map()) :: boolean()
  def media_content?(content) when is_map(content) do
    Map.get(content, :kind) == :media
  end

  def media_content?(_other), do: false

  # Other than Google, these APIs require a synthetic user message after
  # plain-text tool results. Avoid implying a fresh request to read the file.
  defp media_label(content, opts) do
    text = placeholder_text(content)

    if opts[:tool_followup] &&
         String.starts_with?(to_string(Map.get(file_for_content(content), :mime_type)), "audio/") do
      "[Audio from the completed tool call, not a new user request.] " <> text
    else
      text
    end
  end

  defp build_chat_media_blocks(content, opts) do
    placeholder = %{"type" => "text", "text" => media_label(content, opts)}

    case native_chat_block(content, opts) do
      :skip -> [placeholder]
      {:fallback, text} -> [placeholder, %{"type" => "text", "text" => "\n" <> text}]
      {:ok, block} -> [placeholder, block]
    end
  end

  defp build_responses_media_blocks(content, text_type, opts) do
    text = media_label(content, opts)

    text =
      if opts[:assistant_artifact] do
        "[Image artifact created by the assistant. This is a completed result, not a new user request.] " <>
          text
      else
        text
      end

    placeholder = %{"type" => text_type, "text" => text}

    case native_responses_block(content, text_type, opts) do
      :skip -> [placeholder]
      {:fallback, text} -> [placeholder, %{"type" => text_type, "text" => text}]
      {:ok, block} -> [placeholder, block]
    end
  end

  @unsupported_audio "[Audio omitted: this audio format is not supported by the API.]"

  defp native_chat_block(content, opts) do
    case NativeModalities.project_media_content(
           content,
           Keyword.put(opts, :audio_encoding, :base64)
         ) do
      {:ok, %{modality: :image, data_url: marker}} ->
        {:ok, %{"type" => "image_url", "image_url" => %{"url" => marker}}}

      {:ok, %{modality: :audio, mime_type: mime, data_url: marker}} ->
        format = AudioInput.chat_format(mime)

        if AudioInput.supported?(opts[:provider_type] || "openrouter_chat_completion", mime) do
          {:ok,
           %{"type" => "input_audio", "input_audio" => %{"data" => marker, "format" => format}}}
        else
          {:fallback, @unsupported_audio}
        end

      {:error, text} ->
        {:fallback, text}

      :skip ->
        :skip
    end
  end

  defp native_responses_block(content, "input_text", opts) do
    case NativeModalities.project_media_content(content, Keyword.put(opts, :encoding, :data_url)) do
      {:ok, %{modality: :image, data_url: marker}} ->
        {:ok, %{"type" => "input_image", "image_url" => marker}}

      {:ok, %{modality: :audio, mime_type: mime, data_url: marker}} ->
        if AudioInput.supported?("responses", mime) do
          {:ok, %{"type" => "input_audio", "audio_url" => marker}}
        else
          {:fallback, @unsupported_audio}
        end

      {:error, text} ->
        {:fallback, text}

      :skip ->
        :skip
    end
  end

  defp native_responses_block(_content, _text_type, _opts), do: :skip

  defp file_for_content(content) do
    case Map.get(content, :file) do
      %Ash.NotLoaded{} -> %{}
      %{} = file -> file
      _other -> %{}
    end
  end

  defp ordered_media_contents(contents) do
    contents
    |> content_groups()
    |> Enum.flat_map(fn group ->
      group
      |> Enum.filter(&media_content?/1)
      |> Enum.sort_by(&sort_seq/1)
    end)
  end

  defp content_groups(contents) do
    if Enum.any?(contents, &is_list/1) do
      Enum.map(contents, fn
        group when is_list(group) -> group
        content when is_map(content) -> [content]
        _other -> []
      end)
    else
      [contents]
    end
  end

  defp order_contents(contents, opts) do
    if Keyword.get(opts, :preserve_order, false) do
      contents
    else
      Enum.sort_by(contents, &sort_seq/1)
    end
  end

  defp sort_seq(%{sequence: sequence}) when is_integer(sequence), do: sequence
  defp sort_seq(_other), do: 0

  defp blank?(value), do: to_string(value || "") |> String.trim() == ""

  defp normalize_integer(value) when is_integer(value), do: value
  defp normalize_integer(_other), do: nil

  defp normalize_size_bytes(value) when is_integer(value) and value >= 0, do: value
  defp normalize_size_bytes(_other), do: 0
end
