defmodule IntellectualClub.Chat.BindingOverrides do
  @moduledoc """
  Sparse, chat-local pins of bot and personal bindings. Absence means inherit.

  The only write action accepts a delta, not a replacement collection. It locks
  the current chat and authorizes each affected set of bindings through Ash
  before applying its upserts and resets in the same transaction.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Chat,
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Bots.{Bot, BotKnowledgeBlock, BotUserKnowledgeBlock}
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Repo
  alias IntellectualClub.Tools.{BotToolBinding, BotUserToolBinding}

  require Ash.Query
  import Ecto.Query, only: [from: 2]

  @targets %{
    bot_block: {:bot_block_id, BotKnowledgeBlock},
    personal_block: {:personal_block_id, BotUserKnowledgeBlock},
    bot_tool: {:bot_tool_id, BotToolBinding},
    personal_tool: {:personal_tool_id, BotUserToolBinding}
  }
  @wire_kinds Enum.into(@targets, %{}, fn {kind, _} -> {Atom.to_string(kind), kind} end)
              |> Map.merge(Map.new(@targets, fn {kind, _} -> {kind, kind} end))

  postgres do
    table("chat_binding_overrides")
    repo(Repo)

    references do
      reference(:chat, on_delete: :delete)
      reference(:bot_block, on_delete: :delete)
      reference(:personal_block, on_delete: :delete)
      reference(:bot_tool, on_delete: :delete)
      reference(:personal_tool, on_delete: :delete)
    end

    check_constraints do
      check_constraint(
        [:bot_block_id, :personal_block_id, :bot_tool_id, :personal_tool_id],
        "chat_binding_overrides_one_target",
        check: "num_nonnulls(bot_block_id, personal_block_id, bot_tool_id, personal_tool_id) = 1"
      )
    end

    custom_indexes do
      index([:chat_id])
    end

    custom_statements do
      statement :clear_chat_binding_overrides_on_bot_change do
        up("""
        CREATE FUNCTION clear_chat_binding_overrides_on_bot_change() RETURNS trigger AS $$
        BEGIN
          DELETE FROM chat_binding_overrides WHERE chat_id = NEW.id;
          RETURN NULL;
        END;
        $$ LANGUAGE plpgsql;
        """)

        down("DROP FUNCTION clear_chat_binding_overrides_on_bot_change()")
      end

      statement :chat_binding_overrides_bot_change do
        up("""
        CREATE TRIGGER chat_binding_overrides_bot_change AFTER UPDATE OF bot_id ON chats
        FOR EACH ROW WHEN (OLD.bot_id IS DISTINCT FROM NEW.bot_id)
        EXECUTE FUNCTION clear_chat_binding_overrides_on_bot_change()
        """)

        down("DROP TRIGGER chat_binding_overrides_bot_change ON chats")
      end
    end
  end

  attributes do
    integer_primary_key(:id)
    attribute(:enabled, :boolean, allow_nil?: false)
  end

  relationships do
    belongs_to(:chat, Chat, allow_nil?: false, attribute_type: :integer)
    belongs_to(:bot_block, BotKnowledgeBlock, attribute_type: :integer)
    belongs_to(:personal_block, BotUserKnowledgeBlock, attribute_type: :integer)
    belongs_to(:bot_tool, BotToolBinding, attribute_type: :integer)
    belongs_to(:personal_tool, BotUserToolBinding, attribute_type: :integer)
  end

  # The target leads each unique index, also supporting cascades across chats.
  identities do
    identity(:bot_block_chat, [:bot_block_id, :chat_id])
    identity(:personal_block_chat, [:personal_block_id, :chat_id])
    identity(:bot_tool_chat, [:bot_tool_id, :chat_id])
    identity(:personal_tool_chat, [:personal_tool_id, :chat_id])
  end

  actions do
    defaults([:read])

    action :patch, :boolean do
      transaction?(true)
      argument(:chat_id, :integer, allow_nil?: false)
      argument(:binding_overrides, {:array, :map}, allow_nil?: false)

      run fn input, context ->
        patch_locked(input.arguments.chat_id, input.arguments.binding_overrides, context.actor)
      end
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if(expr(chat.owner_id == ^actor(:id)))
      authorize_if(expr(chat.shared_incoming == true))
    end

    policy action_type(:read) do
      authorize_if(expr(chat.bot.owner_id == ^actor(:id)))
      authorize_if(expr(exists(chat.bot.shares.user_group.memberships, user_id == ^actor(:id))))
    end

    policy action_type(:read) do
      authorize_if(
        expr(
          bot_block.bot_id == chat.bot_id and
            (bot_block.shared == true or
               (chat.owner_id == ^actor(:id) and bot_block.owner_id == ^actor(:id)))
        )
      )

      authorize_if(
        expr(
          bot_tool.bot_id == chat.bot_id and
            (bot_tool.shared == true or
               (chat.owner_id == ^actor(:id) and bot_tool.owner_id == ^actor(:id)))
        )
      )

      authorize_if(
        expr(
          chat.owner_id == ^actor(:id) and personal_block.owner_id == ^actor(:id) and
            personal_block.bot_id == chat.bot_id
        )
      )

      authorize_if(
        expr(
          chat.owner_id == ^actor(:id) and personal_tool.owner_id == ^actor(:id) and
            personal_tool.bot_id == chat.bot_id
        )
      )
    end

    policy action(:patch) do
      authorize_if(actor_present())
    end
  end

  @doc "Returns only explicit pins visible to this reader in this chat."
  def for_chat(%{bot_id: nil}, _actor), do: %{}

  def for_chat(%{id: id}, %{id: _} = actor) when is_integer(id) do
    __MODULE__
    |> Ash.Query.filter(chat_id == ^id)
    |> Ash.read!(actor: actor, authorize?: true)
    |> Map.new(fn row ->
      key =
        Enum.find_value(@targets, fn {kind, {field, _}} ->
          if binding_id = Map.fetch!(row, field), do: {kind, binding_id}
        end)

      {key, row.enabled}
    end)
  end

  def for_chat(_chat, _actor), do: %{}

  @doc false
  def change_chat(changeset, %{actor: actor}) do
    case Ash.Changeset.get_argument(changeset, :binding_overrides) do
      [_ | _] = rows ->
        changeset
        |> Ash.Changeset.force_change_attribute(:updated_at, DateTime.utc_now())
        |> Ash.Changeset.after_action(fn _changeset, chat ->
          with {:ok, true} <- patch(chat.id, rows, actor), do: {:ok, chat}
        end)

      _ ->
        changeset
    end
  end

  @doc false
  def copy!(source_chat_id, target_chat_id, actor) do
    pins = for_chat(%{id: source_chat_id}, actor)

    if map_size(pins) > 0 do
      source = Ash.get!(Chat, source_chat_id, actor: actor)
      target = Ash.get!(Chat, target_chat_id, actor: actor)

      if source.bot_id == target.bot_id do
        rows =
          Enum.map(pins, fn {{kind, id}, enabled} ->
            %{kind: Atom.to_string(kind), binding_id: id, enabled: enabled}
          end)

        patch_input(target_chat_id, rows, actor)
        |> Ash.run_action!(actor: actor, authorize?: true)
      end
    end

    :ok
  end

  defp patch(chat_id, rows, actor) do
    patch_input(chat_id, rows, actor) |> Ash.run_action(actor: actor, authorize?: true)
  end

  defp patch_input(chat_id, rows, actor) do
    Ash.ActionInput.for_action(__MODULE__, :patch, %{chat_id: chat_id, binding_overrides: rows},
      actor: actor
    )
  end

  defp patch_locked(chat_id, rows, actor) do
    # Take the lock even for an argument-only update. The Chat struct passed
    # into an action may predate a bot switch committed by another writer.
    owned =
      Chat
      |> Ash.Query.filter(id == ^chat_id and owner_id == ^actor.id)
      |> Ash.Query.select([:id, :bot_id])
      |> Ash.Query.lock("FOR NO KEY UPDATE")

    with {:ok, pins} <- parse_rows(rows),
         {:ok, %{bot_id: bot_id}} when is_integer(bot_id) <- Ash.read_one(owned, actor: actor),
         {:ok, %Bot{}} <- Ash.get(Bot, bot_id, actor: actor, not_found_error?: false),
         groups =
           Enum.group_by(pins, fn {{kind, _}, _} -> kind end, fn {{_, id}, enabled} ->
             {id, enabled}
           end),
         :ok <- validate_targets(groups, bot_id, actor) do
      Enum.each(groups, fn {kind, changes} -> write_delta(chat_id, kind, changes) end)
      {:ok, true}
    else
      {:error, _} = error -> error
      _unavailable -> invalid("a binding is no longer available in this chat")
    end
  end

  defp parse_rows(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, acc} ->
      with {:ok, wire_kind} <- fetch(row, :kind),
           {:ok, kind} <- Map.fetch(@wire_kinds, wire_kind),
           {:ok, id} when is_integer(id) and id > 0 and id <= 9_223_372_036_854_775_807 <-
             fetch(row, :binding_id),
           {:ok, enabled} when is_boolean(enabled) or is_nil(enabled) <- fetch(row, :enabled),
           false <- Map.has_key?(acc, {kind, id}) do
        {:cont, {:ok, Map.put(acc, {kind, id}, enabled)}}
      else
        _ ->
          {:halt,
           invalid("expected unique bindings with kind, binding_id and boolean or null enabled")}
      end
    end)
  end

  defp fetch(row, key) when is_map(row) do
    case Map.fetch(row, key) do
      :error -> Map.fetch(row, Atom.to_string(key))
      result -> result
    end
  end

  defp fetch(_, _), do: :error

  defp validate_targets(groups, bot_id, actor) do
    Enum.reduce_while(groups, :ok, fn {kind, changes}, :ok ->
      {_field, resource} = Map.fetch!(@targets, kind)
      ids = Enum.map(changes, &elem(&1, 0))

      # The resource's read policy enforces publication or personal ownership.
      # Lock these exact rows so removal/unpublication cannot interleave with the pin.
      query =
        resource
        |> Ash.Query.filter(bot_id == ^bot_id and id in ^ids)
        |> Ash.Query.select(:id)
        |> Ash.Query.sort(:id)
        |> Ash.Query.lock("FOR SHARE")

      case Ash.read(query, actor: actor, authorize?: true) do
        {:ok, found} when length(found) == length(ids) -> {:cont, :ok}
        {:ok, _} -> {:halt, invalid("a binding is no longer available in this chat")}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # One atomic upsert per source: the unique conflict target depends on which
  # of the four mutually exclusive FKs was authorized above. No target ids or
  # arbitrary filters from the caller reach these writes without that check.
  defp write_delta(chat_id, kind, changes) do
    {target, _resource} = Map.fetch!(@targets, kind)
    {resets, pins} = Enum.split_with(changes, fn {_, value} -> is_nil(value) end)

    if resets != [] do
      ids = Enum.map(resets, &elem(&1, 0))

      Repo.delete_all(
        from(row in __MODULE__, where: row.chat_id == ^chat_id and field(row, ^target) in ^ids)
      )
    end

    if pins != [] do
      attrs =
        Enum.map(pins, fn {id, enabled} -> %{target => id, chat_id: chat_id, enabled: enabled} end)

      Repo.insert_all(__MODULE__, attrs,
        on_conflict: {:replace, [:enabled]},
        conflict_target: [target, :chat_id]
      )
    end
  end

  defp invalid(message) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(field: :binding_overrides, message: message)}
  end
end
