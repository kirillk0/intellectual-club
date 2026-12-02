defmodule IntellectualClub.Tools.Changes.RequireToolInstanceUsableByActor do
  @moduledoc """
  Requires a tool instance to be owned by or directly shared with the actor.

  Transitive visibility through another shared bot does not make a tool reusable
  in a different bot or chat.
  """

  use Ash.Resource.Change

  alias IntellectualClub.Ownership.Changes.RequireRelatedAccessByActor

  @impl true
  def change(changeset, _opts, context) do
    RequireRelatedAccessByActor.change(
      changeset,
      [relationships: [:tool_instance], access: :directly_shared],
      context
    )
  end
end
