defmodule IntellectualClub.Generation.RequestImages.Recovery do
  @moduledoc """
  Selects only media actually sent by the failing provider request. A decoder
  error for several files is not evidence that every one of those files is bad.
  Only unambiguous content rejections apply to future reads of identical bytes.
  """

  alias IntellectualClub.Files.ImageProviderVerdicts
  alias IntellectualClub.Generation.RequestImages.ProviderRejection

  def plan(sent, %{modality: modality} = rejection) do
    with [_ | _] = candidates <-
           Enum.filter(sent, &(modality == :media or &1.modality == modality)) do
      target = exact_target(candidates, rejection.path)
      select(candidates, target, rejection.reason)
    else
      _ -> nil
    end
  end

  # Paths refer to the wire request of this attempt (possibly a WSS delta),
  # not to an immutable full request or a previous upstream's indices.
  defp exact_target(_sent, nil), do: nil

  defp exact_target(sent, path) do
    # Anthropic flattens the tool_result variant into its human-readable path.
    path = List.delete(path, "tool_result")

    case Enum.filter(
           sent,
           &(is_list(&1.path) and &1.path != [] and List.starts_with?(path, &1.path))
         ) do
      [media] -> media
      _ -> :unmatched
    end
  end

  defp select(sent, _target, :unsupported), do: build(sent, :unsupported)
  defp select(_sent, %{} = target, :limit), do: build([target], :limit)
  defp select(sent, _target, :limit), do: build(sent, :limit)
  defp select(_sent, %{} = target, :content), do: build([target], :provider_rejected)

  defp select(sent, target, :content) do
    {hashes, fallback?} = ProviderRejection.suspects(sent)
    hashes = MapSet.new(hashes)
    chosen = Enum.filter(sent, &MapSet.member?(hashes, &1.sha256))

    reason =
      if is_nil(target) and Enum.all?(sent, &(&1.sha256 == hd(sent).sha256)),
        do: :provider_rejected,
        else: :suspected

    build(chosen, reason, fallback?)
  end

  defp build(chosen, reason, fallback? \\ false) do
    %{
      items: chosen,
      reason: reason,
      fallback?: fallback?,
      omissions: Map.new(chosen, &{&1.source_file_external_id, reason})
    }
  end

  def remember(%{reason: :provider_rejected, items: items}, id, details),
    do: ImageProviderVerdicts.mark_rejected(Enum.map(items, & &1.sha256), id, details)

  def remember(%{reason: :suspected, items: items}, id, details),
    do: ImageProviderVerdicts.mark_suspected(items, id, details)

  # Limits and model capabilities say nothing about the contents of a file.
  def remember(%{reason: reason}, _id, _details) when reason in [:limit, :unsupported], do: :ok
end
