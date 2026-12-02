defmodule IntellectualClub.Chat.BotBindings do
  @moduledoc """
  Reads bot and personal bindings in the scope of a chat. An override changes
  selection, never visibility. Apply selection before loading prompt content or
  execution credentials; the settings panel requests only lightweight metadata.
  """

  alias IntellectualClub.Bots.{BotKnowledgeBlock, BotUserKnowledgeBlock}
  alias IntellectualClub.Tools.{BotToolBinding, BotUserToolBinding, DriverMetadata}
  require Ash.Query

  @resources %{
    bot_block: BotKnowledgeBlock,
    personal_block: BotUserKnowledgeBlock,
    bot_tool: BotToolBinding,
    personal_tool: BotUserToolBinding
  }
  @kinds [:bot_block, :personal_block, :bot_tool, :personal_tool]
  @personal [:personal_block, :personal_tool]

  def list(%{bot_id: bot_id} = chat, %{id: actor_id} = actor, kind, selection, load)
      when is_integer(bot_id) and is_integer(actor_id) and kind in @kinds do
    if kind in @personal and Map.get(chat, :owner_id) != actor_id do
      []
    else
      @resources
      |> Map.fetch!(kind)
      |> Ash.Query.filter(bot_id == ^bot_id)
      |> for_reader(chat, actor_id, kind)
      |> select_active(kind, selection)
      |> Ash.Query.sort(sequence: :asc, id: :asc)
      |> Ash.Query.load(load, strict?: true)
      |> Ash.read!(actor: actor)
    end
  end

  def list(_chat, _actor, _kind, _selection, _load), do: []

  # Even the bot owner viewing someone else's shared conversation must not
  # project a private base binding into a chat that cannot use it.
  defp for_reader(query, %{owner_id: owner_id}, actor_id, kind)
       when owner_id != actor_id and kind in [:bot_block, :bot_tool],
       do: Ash.Query.filter(query, shared == true)

  defp for_reader(query, _chat, _actor_id, _kind), do: query

  defp select_active(query, _kind, :all), do: query

  defp select_active(query, kind, {:active, overrides}) do
    on = for {{^kind, id}, true} <- overrides, do: id
    off = for {{^kind, id}, false} <- overrides, do: id

    query =
      if on == [],
        do: Ash.Query.filter(query, enabled == true),
        else: Ash.Query.filter(query, enabled == true or id in ^on)

    if off == [], do: query, else: Ash.Query.filter(query, id not in ^off)
  end

  def options(chat, actor, overrides, active_tools) do
    winners = MapSet.new(active_tools, &{&1.source, &1.id})

    Enum.flat_map(@kinds, fn kind ->
      {relation, fields} =
        if kind in [:bot_block, :personal_block],
          do: {:knowledge_block, [:id, :name]},
          else: {:tool_instance, [:id, :name, :alias, :type]}

      bindings = list(chat, actor, kind, :all, [{relation, fields}])
      online = outlet_statuses(bindings, actor)

      for binding <- bindings,
          %{name: name} = target <- [Map.get(binding, relation)] do
        override = Map.get(overrides, {kind, binding.id})
        enabled = if is_nil(override), do: binding.enabled, else: override
        source = if kind == :personal_tool, do: :user, else: :bot

        %{
          kind: kind,
          binding_id: binding.id,
          target: card_target(relation, target, online),
          name: name,
          alias: Map.get(target, :alias),
          sequence: binding.sequence,
          base_enabled: binding.enabled,
          override_enabled: override,
          effective_enabled: enabled,
          shadowed:
            enabled and relation == :tool_instance and
              not MapSet.member?(winners, {source, binding.id})
        }
      end
    end)
  end

  defp card_target(:knowledge_block, block, _online), do: %{id: block.id}

  defp card_target(:tool_instance, tool, online) do
    %{
      id: tool.id,
      type: tool.type,
      type_title: DriverMetadata.type_title(tool.type),
      outlet_online: Map.get(online, tool.id, false)
    }
  end

  defp outlet_statuses(bindings, actor) do
    # The calculation needs outlet configuration. Do not load unrelated tools'
    # execution settings or scripts just to display their cards.
    outlets = for %{tool_instance: %{type: "outlet"} = tool} <- bindings, do: tool

    outlets
    |> Ash.load!(:outlet_online, actor: actor, strict?: true)
    |> Map.new(&{&1.id, &1.outlet_online})
  end
end
