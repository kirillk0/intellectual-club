defmodule IntellectualClub.Generation.NativeModalities do
  @moduledoc """
  Projects canonical media contents into compact provider-native modalities.

  File bytes are deliberately not read here. Validation, request limits and
  pinning happen in `RequestImages.prepare/3` before the final request is inserted.
  """

  require Logger

  alias IntellectualClub.Files.File, as: StoredFile
  alias IntellectualClub.Generation.RequestImages

  @fallbacks %{
    image: "[Image omitted: attached file could not be validated as an image.]",
    audio: "[Audio omitted: attached file could not be validated as audio.]"
  }

  @type projection :: %{
          modality: :image | :audio,
          mime_type: String.t(),
          data_url: map()
        }

  @spec project_media_content(map(), keyword()) ::
          {:ok, projection()} | {:error, String.t()} | :skip
  def project_media_content(content, opts \\ [])

  def project_media_content(content, opts) when is_map(content) and is_list(opts) do
    file = file_for_content(content)
    declared_mime_type = Map.get(file, :mime_type) || Map.get(content, :mime_type)
    mime_type = normalize_mime_type(declared_mime_type)

    case modality(mime_type, opts) do
      nil ->
        :skip

      kind ->
        file_id = normalize_integer(Map.get(content, :file_id) || Map.get(file, :id))

        case resolve_file(file, file_id) do
          {:ok, %StoredFile{external_id: id}} ->
            marker = marker(kind, to_string(id), mime_type, opts)
            {:ok, %{modality: kind, mime_type: mime_type, data_url: marker}}

          {:error, _reason} ->
            Logger.warning(
              "Skipping native #{kind} projection without a canonical file " <>
                "file_id=#{inspect(file_id)} filename=#{inspect(Map.get(file, :filename) || Map.get(content, :filename))} " <>
                "sha256=#{inspect(Map.get(file, :sha256) || Map.get(content, :sha256))} " <>
                "declared_mime_type=#{inspect(declared_mime_type)} " <>
                "provider_type=#{inspect(Keyword.get(opts, :provider_type))}"
            )

            {:error, Map.fetch!(@fallbacks, kind)}
        end
    end
  end

  def project_media_content(_other, _opts), do: :skip

  defp modality("image/" <> _, opts), do: if(opts[:supports_image_input] == true, do: :image)
  defp modality("audio/" <> _, opts), do: if(opts[:supports_audio_input] == true, do: :audio)
  defp modality(_, _opts), do: nil

  defp marker(:image, id, mime_type, opts),
    do: RequestImages.marker(id, mime_type, opts[:encoding] || :data_url)

  defp marker(:audio, id, mime_type, opts),
    do:
      RequestImages.audio_marker(
        id,
        mime_type,
        opts[:audio_encoding] || opts[:encoding] || :data_url
      )

  defp resolve_file(%StoredFile{external_id: external_id} = file, _id)
       when not is_nil(external_id), do: {:ok, file}

  defp resolve_file(_file, id) when is_integer(id), do: Ash.get(StoredFile, id, authorize?: false)
  defp resolve_file(_file, _id), do: {:error, :file_not_found}

  defp normalize_mime_type(mime_type) when is_binary(mime_type) do
    mime_type
    |> String.split(";", parts: 2)
    |> List.first()
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> canonical_audio_mime()
  end

  defp normalize_mime_type(_), do: nil

  defp canonical_audio_mime("audio/x-wav"), do: "audio/wav"
  defp canonical_audio_mime("audio/mp3"), do: "audio/mpeg"
  defp canonical_audio_mime("audio/x-flac"), do: "audio/flac"
  defp canonical_audio_mime("audio/x-aiff"), do: "audio/aiff"
  defp canonical_audio_mime(mime) when mime in ["audio/x-m4a", "audio/m4a"], do: "audio/mp4"
  defp canonical_audio_mime(mime), do: mime

  defp file_for_content(content) do
    case Map.get(content, :file) do
      %Ash.NotLoaded{} -> %{}
      %{} = file -> file
      _other -> %{}
    end
  end

  defp normalize_integer(value) when is_integer(value), do: value
  defp normalize_integer(_other), do: nil
end
