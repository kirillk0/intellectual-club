defmodule IntellectualClub.Tools.MediaInput do
  @moduledoc """
  Native reader capabilities shared by tool discovery, dispatch and result handling.
  Names are scoped to built-in readers, not arbitrary MCP or user-defined tools.
  """

  alias IntellectualClub.AudioProcessor
  alias IntellectualClub.Llm.Providers.Common.AudioInput
  alias IntellectualClub.Outlets.Runtime
  alias IntellectualClub.Tools.ExecutionResult

  def label(:audio), do: "Audio"
  def label(:image), do: "Image"

  def detect_mime(kind, payload, context) do
    with {:ok, mime} <- detect_mime(kind, payload) do
      if kind != :audio or AudioInput.supported?(Map.get(context || %{}, :provider_type), mime) do
        {:ok, mime}
      else
        {:error, "The selected API does not support #{mime} audio input. Use WAV or MP3 instead."}
      end
    end
  end

  def detect_mime(:audio, payload) do
    case AudioProcessor.validate(payload) do
      {:ok, %{mime_type: mime_type}} -> {:ok, mime_type}
      {:error, _reason} -> {:error, "File content is not a valid or supported audio recording."}
    end
  end

  def detect_mime(:image, payload) when is_binary(payload) do
    case ExImageInfo.info(payload) do
      {mime_type, _width, _height, _variant} -> {:ok, mime_type}
      nil -> {:error, "File content is not a valid image."}
    end
  end

  def detect_mime(:image, _payload), do: {:error, "File content is not a valid image."}

  def required_modality(tool, name, schema \\ nil)

  def required_modality(tool, name, schema) when name in ["read_image", "read_audio"] do
    if built_in_reader?(tool, schema) do
      if name == "read_audio", do: :audio, else: :image
    end
  end

  def required_modality(_tool, _name, _schema), do: nil

  defp built_in_reader?(%{type: type}, _) when type in ["native-artifact-reader", "ssh"], do: true

  defp built_in_reader?(%{type: "outlet"} = instance, schema) do
    metadata = Runtime.runner_metadata(instance)

    metadata["runner_kind"] in ["shell-outlet", "task-container"] or
      (is_nil(metadata["runner_kind"]) and is_binary(metadata["shell_kind"])) or
      (metadata == %{} and
         match?(%{"required" => ["local_path"], "properties" => %{"local_path" => _}}, schema))
  end

  defp built_in_reader?(_, _), do: false

  # Legacy non-generation callers may have no capability context. A generation
  # always supplies explicit booleans, including when a saved tool list is reused.
  def ensure_supported(:audio, %{supports_audio_input: false}),
    do: {:error, "The current model does not support audio input."}

  def ensure_supported(:image, %{supports_image_input: false}),
    do: {:error, "The current model does not support image input."}

  def ensure_supported(_kind, _context), do: :ok

  # Non-reader tools can also return text and publish artifacts. Unsupported
  # files from such a result remain descriptors, never native input. Rejecting
  # the entire result would both lose the text and undo publication.
  def check_result(%ExecutionResult{} = result, nil), do: result

  def check_result(%ExecutionResult{media: media} = result, kind) do
    if Enum.all?(media, &String.starts_with?(to_string(&1[:mime_type]), "#{kind}/")) do
      result
    else
      unsupported_error("Expected #{kind} input, received a different kind of file.")
    end
  end

  def unsupported_error(message) do
    %ExecutionResult{
      text: message,
      raw: %{"isError" => true, "code" => "unsupported_media_modality", "error" => message}
    }
  end
end
