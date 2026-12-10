defmodule IntellectualClub.Generation.Continuation do
  @moduledoc """
  Identifies output-limit continuation boundaries in canonical message history.
  No synthetic message or item is persisted.
  """

  @notice "[System notice: the previous response reached the output token limit. Continue the task. If a tool call was cut off, reissue it with smaller arguments or split the work into smaller calls.]"

  def notice, do: @notice

  def truncated?(%{stop_reason: :max_tokens}), do: true
  def truncated?(_step), do: false

  @doc "Preserves both sides of real transitions even when their model-visible items are filtered out."
  def filter_steps(steps, project_items) do
    steps
    |> Enum.sort_by(&Map.get(&1, :sequence, 0))
    |> Enum.chunk_every(2, 1, [nil])
    |> Enum.map_reduce(false, fn [step, next], continued? ->
      continues? = truncated?(step) and not is_nil(next)
      items = project_items.(step)

      kept =
        if items != [] or continued? or continues?, do: [Map.put(step, :items, items)], else: []

      {kept, continues?}
    end)
    |> elem(0)
    |> List.flatten()
  end

  @doc "Splits a turn only at actual continuation boundaries, preserving ordinary multi-step turns."
  def segments(%{role: :assistant, steps: [_ | _] = steps} = message) do
    if Enum.any?(steps, &truncated?/1) do
      steps
      |> Enum.sort_by(&Map.get(&1, :sequence, 0))
      |> Enum.chunk_while(
        [],
        fn step, acc ->
          if truncated?(step),
            do: {:cont, Enum.reverse([step | acc]), []},
            else: {:cont, [step | acc]}
        end,
        fn
          [] -> {:cont, []}
          acc -> {:cont, Enum.reverse(acc), []}
        end
      )
      |> Enum.map(&%{message | steps: &1})
      |> Enum.intersperse(:continuation)
    else
      [message]
    end
  end

  def segments(message), do: [message]
end
