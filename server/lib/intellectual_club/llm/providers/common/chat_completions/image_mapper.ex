defmodule IntellectualClub.Llm.Providers.Common.ChatCompletions.ImageMapper do
  @moduledoc false

  alias IntellectualClub.Llm.Providers.Common.AudioInput
  alias IntellectualClub.Llm.Providers.Common.ImageTraversal

  def map_request_images(request, acc, mapper) when is_function(mapper, 2) do
    ImageTraversal.map(request, acc, ["messages"], &map_block(&1, &2, &3, mapper), &child_key/1)
  end

  defp map_block(
         %{
           "type" => "image_url",
           "image_url" => %{"url" => %{"$intellectual_club_file" => %{} = marker}}
         } = block,
         acc,
         path,
         mapper
       ) do
    map_media(block, marker, :image, acc, path, mapper)
  end

  defp map_block(
         %{
           "type" => "input_audio",
           "input_audio" => %{"data" => %{"$intellectual_club_file" => %{} = marker}}
         } = block,
         acc,
         path,
         mapper
       ) do
    map_media(block, marker, :audio, acc, path, mapper)
  end

  defp map_block(_block, _acc, _path, _mapper), do: :skip

  defp map_media(block, marker, modality, acc, path, mapper) do
    {encoding, format} =
      if modality == :audio, do: {:base64, &base64/2}, else: {:data_url, &data_url/2}

    reference = %{
      modality: modality,
      path: path,
      marker: marker,
      encoding: to_string(encoding),
      mime_type: Map.get(marker, "mime_type"),
      format_key: encoding,
      format: format
    }

    {change, acc} = mapper.(reference, acc)

    mapped =
      case change do
        :keep ->
          block

        {:marker, updated_marker, mime} ->
          put_media(block, %{"$intellectual_club_file" => updated_marker}, mime)

        {:wire, wire, mime} ->
          put_media(block, wire, mime)

        {:omit, text} ->
          omit(block, text)
      end

    {mapped, acc}
  end

  defp child_key(%{"role" => role}) when is_binary(role) and role != "", do: "content"

  defp child_key(%{"type" => type}) when type in ["message", "tool_result"],
    do: "content"

  defp child_key(_block), do: nil

  defp base64(base64, _mime), do: base64
  defp data_url(base64, mime), do: "data:#{mime};base64," <> base64

  defp put_media(%{"type" => "input_audio"} = block, value, mime) do
    Map.update!(block, "input_audio", fn audio ->
      audio |> Map.put("data", value) |> Map.put("format", AudioInput.chat_format(mime))
    end)
  end

  defp put_media(block, value, _mime) do
    Map.update!(block, "image_url", &Map.put(&1, "url", value))
  end

  defp omit(_block, text), do: %{"type" => "text", "text" => text}
end
