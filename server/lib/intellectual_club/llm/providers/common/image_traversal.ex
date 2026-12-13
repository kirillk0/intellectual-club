defmodule IntellectualClub.Llm.Providers.Common.ImageTraversal do
  @moduledoc """
  Structural traversal for provider-owned media mappers.

  Providers supply root keys, a container-to-child-key callback, and a block
  mapper. This helper has no knowledge of provider names, images or wire shapes.
  Nested container children must be lists; arbitrary map values are never scanned.
  """

  @typep path :: [String.t() | non_neg_integer()]
  @typep change :: :skip | {map(), term()}
  @typep block_mapper :: (map(), term() -> change()) | (map(), term(), path() -> change())

  @spec map(map(), term(), [String.t()], block_mapper(), (map() -> String.t() | nil)) ::
          {map(), term()}
  def map(request, acc, roots, mapper, child_key) when is_function(mapper, 2) do
    map(request, acc, roots, fn item, acc, _path -> mapper.(item, acc) end, child_key)
  end

  def map(request, acc, roots, mapper, child_key) when is_map(request) do
    Enum.reduce(roots, {request, acc}, fn key, {request, acc} ->
      case Map.fetch(request, key) do
        {:ok, value} ->
          {value, acc} = walk_root(value, acc, mapper, child_key, [key])
          {Map.put(request, key, value), acc}

        :error ->
          {request, acc}
      end
    end)
  end

  def map(request, acc, _roots, _mapper, _child_key), do: {request, acc}

  defp walk_root(items, acc, mapper, child_key, path) when is_list(items) do
    {items, {_, acc}} =
      Enum.map_reduce(items, {0, acc}, fn item, {index, acc} ->
        {item, acc} = walk_item(item, acc, mapper, child_key, [index | path])
        {item, {index + 1, acc}}
      end)

    {items, acc}
  end

  defp walk_root(item, acc, mapper, child_key, path),
    do: walk_item(item, acc, mapper, child_key, path)

  defp walk_item(%{} = item, acc, mapper, child_key, path) do
    case mapper.(item, acc, Enum.reverse(path)) do
      :skip ->
        key = child_key.(item)

        case key && Map.get(item, key) do
          children when is_list(children) ->
            {children, acc} =
              walk_root(children, acc, mapper, child_key, [key | path])

            {Map.put(item, key, children), acc}

          _other ->
            {item, acc}
        end

      {mapped, acc} ->
        {mapped, acc}
    end
  end

  defp walk_item(other, acc, _mapper, _child_key, _path), do: {other, acc}
end
