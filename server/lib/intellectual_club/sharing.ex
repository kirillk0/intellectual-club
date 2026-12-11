defmodule IntellectualClub.Sharing do
  @moduledoc """
  High-level sharing operations for bots, chats, LLM configurations, knowledge blocks, and tools.
  """

  alias IntellectualClub.Accounts.UserGroup
  alias IntellectualClub.Bots.Bot
  alias IntellectualClub.Bots.BotKnowledgeBlock
  alias IntellectualClub.Bots.BotShare
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatKnowledgeBlock
  alias IntellectualClub.Chat.ChatShare
  alias IntellectualClub.Knowledge.KnowledgeBlock
  alias IntellectualClub.Knowledge.KnowledgeBlockShare
  alias IntellectualClub.Llm.LlmConfiguration
  alias IntellectualClub.Llm.LlmConfigurationShare
  alias IntellectualClub.Tools.BotToolBinding
  alias IntellectualClub.Tools.ChatToolBinding
  alias IntellectualClub.Tools.ToolInstance
  alias IntellectualClub.Tools.ToolInstanceShare

  require Ash.Expr
  require Ash.Query

  @max_binding_id 9_223_372_036_854_775_807
  @transaction_resources [
    Bot,
    BotShare,
    BotKnowledgeBlock,
    BotToolBinding,
    ChatShare,
    KnowledgeBlockShare,
    LlmConfigurationShare,
    ToolInstanceShare
  ]
  @transaction_error_key {__MODULE__, :transaction_error}

  def list_actor_groups(actor) do
    actor_groups_query(actor)
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> Ash.read(actor: actor)
  end

  defp actor_groups_query(actor) do
    Ash.Query.filter(UserGroup, exists(memberships, user_id == ^actor.id))
  end

  def list_group_resources(group_id, actor) do
    group_query = actor |> actor_groups_query() |> Ash.Query.filter(id == ^group_id)

    with {:ok, %UserGroup{}} <- Ash.read_one(group_query, actor: actor) do
      read_group_resources(group_id, actor)
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp read_group_resources(group_id, actor) do
    group_share =
      Ash.Expr.expr(
        user_group_id == ^group_id and exists(user_group.memberships, user_id == ^actor.id)
      )

    direct = Ash.Expr.expr(exists(shares, ^group_share))

    via_bot =
      Ash.Expr.expr(exists(bot_bindings, shared == true and exists(bot.shares, ^group_share)))

    tools = Ash.Expr.expr(^direct or ^via_bot)

    blocks =
      Ash.Expr.expr(
        ^direct or ^via_bot or exists(handoff_message_bots.shares, ^group_share) or
          exists(
            llm_configuration_bindings,
            enabled == true and exists(llm_configuration.shares, ^group_share)
          )
      )

    [
      {Bot, [:name], direct},
      {Chat, [:note], direct},
      {LlmConfiguration, [:model_name, :note], direct},
      {KnowledgeBlock, [:name], blocks},
      {ToolInstance, [:name], tools}
    ]
    |> Enum.reduce_while({:ok, []}, fn {resource, fields, filter}, {:ok, batches} ->
      query =
        resource
        |> Ash.Query.filter(^filter)
        |> Ash.Query.select([:id, :owner_id | fields])
        |> Ash.Query.sort(fields ++ [:id])

      case Ash.read(query, actor: actor) do
        {:ok, records} -> {:cont, {:ok, [records | batches]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, batches} -> {:ok, batches |> Enum.reverse() |> List.flatten()}
      {:error, _} = error -> error
    end
  end

  def get_bot_share_state(bot_id, actor) when is_integer(bot_id) do
    with {:ok, bot} <- fetch_owned_bot(bot_id, actor) do
      {:ok, load_bot_share_state(bot, actor)}
    end
  end

  def replace_bot_share_state(
        bot_id,
        group_ids,
        tool_sharing,
        block_sharing,
        actor,
        expected_groups \\ nil
      )
      when is_integer(bot_id) and (is_list(group_ids) or is_nil(group_ids)) do
    transaction(fn ->
      with {:ok, bot} <- fetch_owned_bot(bot_id, actor, true),
           {:ok, tools} <- validate_binding_sharing(tool_sharing, "tool_sharing"),
           {:ok, blocks} <- validate_binding_sharing(block_sharing, "block_sharing"),
           :ok <- replace_bot_shares(bot, group_ids, expected_groups, actor),
           :ok <- set_binding_sharing(BotToolBinding, bot, tools, actor),
           :ok <- set_binding_sharing(BotKnowledgeBlock, bot, blocks, actor) do
        load_bot_share_state(bot, actor)
      end
    end)
  end

  def get_llm_configuration_share_state(configuration_id, actor)
      when is_integer(configuration_id) do
    with {:ok, configuration} <- fetch_owned_llm_configuration(configuration_id, actor) do
      {:ok, load_llm_configuration_share_state(configuration, actor)}
    end
  end

  def get_chat_share_state(chat_id, actor) when is_integer(chat_id) do
    with {:ok, chat} <- fetch_owned_chat(chat_id, actor) do
      {:ok, load_chat_share_state(chat, actor)}
    end
  end

  def get_knowledge_block_share_state(knowledge_block_id, actor)
      when is_integer(knowledge_block_id) do
    with {:ok, knowledge_block} <- fetch_owned_knowledge_block(knowledge_block_id, actor) do
      {:ok, load_knowledge_block_share_state(knowledge_block, actor)}
    end
  end

  def get_tool_instance_share_state(tool_instance_id, actor)
      when is_integer(tool_instance_id) do
    with {:ok, tool_instance} <- fetch_owned_tool_instance(tool_instance_id, actor) do
      {:ok, load_tool_instance_share_state(tool_instance, actor)}
    end
  end

  def replace_chat_share_state(chat_id, group_ids, actor)
      when is_integer(chat_id) and is_list(group_ids) do
    with {:ok, chat} <- fetch_owned_chat(chat_id, actor),
         {:ok, allowed_group_ids} <- validate_group_ids(group_ids, actor),
         :ok <- validate_chat_share_request(chat, allowed_group_ids, actor) do
      transaction(fn ->
        with :ok <- replace_chat_shares(chat, allowed_group_ids, actor) do
          load_chat_share_state(chat, actor)
        else
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  def replace_llm_configuration_share_state(configuration_id, group_ids, actor)
      when is_integer(configuration_id) and is_list(group_ids) do
    with {:ok, configuration} <- fetch_owned_llm_configuration(configuration_id, actor),
         {:ok, allowed_group_ids} <- validate_group_ids(group_ids, actor) do
      transaction(fn ->
        with :ok <- replace_llm_configuration_shares(configuration, allowed_group_ids, actor) do
          load_llm_configuration_share_state(configuration, actor)
        else
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  def replace_knowledge_block_share_state(knowledge_block_id, group_ids, actor)
      when is_integer(knowledge_block_id) and is_list(group_ids) do
    with {:ok, knowledge_block} <- fetch_owned_knowledge_block(knowledge_block_id, actor),
         {:ok, allowed_group_ids} <- validate_group_ids(group_ids, actor) do
      transaction(fn ->
        with :ok <-
               replace_knowledge_block_shares(knowledge_block, allowed_group_ids, actor) do
          load_knowledge_block_share_state(knowledge_block, actor)
        else
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  def replace_tool_instance_share_state(tool_instance_id, group_ids, actor)
      when is_integer(tool_instance_id) and is_list(group_ids) do
    with {:ok, tool_instance} <- fetch_owned_tool_instance(tool_instance_id, actor),
         {:ok, allowed_group_ids} <- validate_group_ids(group_ids, actor) do
      transaction(fn ->
        with :ok <- replace_tool_instance_shares(tool_instance, allowed_group_ids, actor) do
          load_tool_instance_share_state(tool_instance, actor)
        else
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  defp transaction(fun) when is_function(fun, 0) do
    Process.delete(@transaction_error_key)

    try do
      case Ash.transact(@transaction_resources, fn -> rollback_on_error(fun.()) end) do
        {:ok, value} -> {:ok, value}
        {:error, reason} -> {:error, Process.get(@transaction_error_key) || reason}
      end
    after
      Process.delete(@transaction_error_key)
    end
  end

  defp rollback_on_error({:error, reason}) do
    Process.put(@transaction_error_key, reason)
    {:error, "sharing transaction failed"}
  end

  defp rollback_on_error(value), do: value

  defp fetch_owned_bot(bot_id, actor, lock? \\ false) do
    query = Bot |> Ash.Query.filter(id == ^bot_id) |> Ash.Query.select([:id, :owner_id])
    query = if lock?, do: Ash.Query.lock(query, "FOR NO KEY UPDATE"), else: query

    case Ash.read_one(query, actor: actor) do
      {:ok, %Bot{owner_id: owner_id} = bot} when owner_id == actor.id -> {:ok, bot}
      {:ok, %Bot{}} -> {:error, :forbidden}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_owned_llm_configuration(configuration_id, actor) do
    case Ash.get(LlmConfiguration, configuration_id, actor: actor) do
      {:ok, %LlmConfiguration{owner_id: owner_id} = configuration} when owner_id == actor.id ->
        {:ok, configuration}

      {:ok, %LlmConfiguration{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp fetch_owned_chat(chat_id, actor) do
    case Ash.get(Chat, chat_id, actor: actor) do
      {:ok, %Chat{owner_id: owner_id} = chat} when owner_id == actor.id -> {:ok, chat}
      {:ok, %Chat{}} -> {:error, :forbidden}
      {:ok, nil} -> {:error, :not_found}
      {:error, %Ash.Error.Query.NotFound{}} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_owned_knowledge_block(knowledge_block_id, actor) do
    case Ash.get(KnowledgeBlock, knowledge_block_id, actor: actor) do
      {:ok, %KnowledgeBlock{owner_id: owner_id} = knowledge_block} when owner_id == actor.id ->
        {:ok, knowledge_block}

      {:ok, %KnowledgeBlock{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp fetch_owned_tool_instance(tool_instance_id, actor) do
    case Ash.get(ToolInstance, tool_instance_id, actor: actor) do
      {:ok, %ToolInstance{owner_id: owner_id} = tool_instance} when owner_id == actor.id ->
        {:ok, tool_instance}

      {:ok, %ToolInstance{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp validate_group_ids(group_ids, actor) do
    requested_group_ids =
      group_ids
      |> Enum.filter(&is_integer/1)
      |> Enum.filter(&(&1 > 0))
      |> Enum.uniq()

    case requested_group_ids do
      [] ->
        {:ok, []}

      _group_ids ->
        groups =
          UserGroup
          |> Ash.Query.filter(id in ^requested_group_ids)
          |> Ash.Query.filter(exists(memberships, user_id == ^actor.id))
          |> Ash.read!(actor: actor)

        readable_group_ids = groups |> Enum.map(& &1.id) |> MapSet.new()
        requested_group_ids_set = MapSet.new(requested_group_ids)

        if MapSet.equal?(requested_group_ids_set, readable_group_ids) do
          {:ok, Enum.sort(requested_group_ids)}
        else
          {:error, {:validation, "You can only share to your own groups."}}
        end
    end
  end

  defp validate_binding_sharing(values, field) when is_map(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn {key, shared}, {:ok, result} ->
      case parse_binding_id(key) do
        id when is_integer(id) and is_boolean(shared) ->
          {:cont, {:ok, Map.put(result, id, shared)}}

        _other ->
          {:halt, {:error, {:validation, "#{field} must map positive binding IDs to booleans."}}}
      end
    end)
  end

  defp validate_binding_sharing(_values, field),
    do: {:error, {:validation, "#{field} must be an object."}}

  defp parse_binding_id(id) when is_integer(id) and id > 0 and id <= @max_binding_id, do: id

  defp parse_binding_id(id) when is_binary(id) and byte_size(id) <= 19 do
    case Integer.parse(id) do
      {value, ""} -> parse_binding_id(value)
      _other -> nil
    end
  end

  defp parse_binding_id(_other), do: nil

  defp load_bot_share_state(bot, actor) do
    shares =
      BotShare
      |> Ash.Query.filter(bot_id == ^bot.id)
      |> Ash.Query.sort(user_group_id: :asc)
      |> Ash.read!(actor: actor)

    {tool_flags, tools} =
      sharing_bindings(BotToolBinding, bot, :tool_instance, [:name, :alias], actor)

    {block_flags, blocks} =
      sharing_bindings(BotKnowledgeBlock, bot, :knowledge_block, [:name], actor)

    %{
      group_ids: Enum.map(shares, & &1.user_group_id),
      tool_sharing: tool_flags,
      block_sharing: block_flags,
      tool_bindings: tools,
      block_bindings: blocks
    }
  end

  defp sharing_bindings(resource, bot, target, fields, actor) do
    bindings =
      resource
      |> Ash.Query.filter(bot_id == ^bot.id)
      |> Ash.Query.select([:id, :enabled, :shared])
      |> Ash.Query.sort(sequence: :asc, id: :asc)
      |> Ash.Query.load([{target, fields}], strict?: true)
      |> Ash.read!(actor: actor)

    options =
      Enum.map(bindings, fn binding ->
        item = Map.get(binding, target) || %{}

        %{
          id: binding.id,
          name: Map.get(item, :name),
          alias: Map.get(item, :alias),
          enabled: binding.enabled
        }
      end)

    {Map.new(bindings, &{Integer.to_string(&1.id), &1.shared}), options}
  end

  defp load_llm_configuration_share_state(configuration, actor) do
    shares =
      LlmConfigurationShare
      |> Ash.Query.filter(llm_configuration_id == ^configuration.id)
      |> Ash.Query.sort(user_group_id: :asc)
      |> Ash.read!(actor: actor)

    %{
      group_ids: Enum.map(shares, & &1.user_group_id)
    }
  end

  defp load_chat_share_state(chat, actor) do
    shares =
      ChatShare
      |> Ash.Query.filter(chat_id == ^chat.id)
      |> Ash.Query.sort(user_group_id: :asc)
      |> Ash.read!(actor: actor)

    eligibility = chat_share_group_eligibility(chat, actor)

    %{
      group_ids: Enum.map(shares, & &1.user_group_id),
      eligible_group_ids:
        eligibility
        |> Enum.filter(& &1.eligible)
        |> Enum.map(& &1.id),
      group_eligibility: eligibility
    }
  end

  defp load_knowledge_block_share_state(knowledge_block, actor) do
    shares =
      KnowledgeBlockShare
      |> Ash.Query.filter(knowledge_block_id == ^knowledge_block.id)
      |> Ash.Query.sort(user_group_id: :asc)
      |> Ash.read!(actor: actor)

    %{
      group_ids: Enum.map(shares, & &1.user_group_id)
    }
  end

  defp load_tool_instance_share_state(tool_instance, actor) do
    shares =
      ToolInstanceShare
      |> Ash.Query.filter(tool_instance_id == ^tool_instance.id)
      |> Ash.Query.sort(user_group_id: :asc)
      |> Ash.read!(actor: actor)

    %{
      group_ids: Enum.map(shares, & &1.user_group_id)
    }
  end

  defp replace_bot_shares(_bot, nil, nil, _actor), do: :ok

  defp replace_bot_shares(_bot, nil, _expected_groups, _actor),
    do: {:error, {:validation, "expected_group_ids requires group_ids."}}

  defp replace_bot_shares(bot, requested_group_ids, expected_groups, actor) do
    existing_shares =
      BotShare
      |> Ash.Query.filter(bot_id == ^bot.id)
      |> Ash.read!(actor: actor)

    if expected_groups != nil and
         MapSet.new(existing_shares, & &1.user_group_id) != MapSet.new(expected_groups) do
      {:error, :group_conflict}
    else
      with {:ok, group_ids} <- validate_group_ids(requested_group_ids, actor) do
        write_bot_shares(bot, existing_shares, group_ids, actor)
      end
    end
  end

  defp write_bot_shares(bot, existing_shares, requested_group_ids, actor) do
    existing_by_group_id = Map.new(existing_shares, &{&1.user_group_id, &1})
    requested_group_ids_set = MapSet.new(requested_group_ids)

    existing_shares
    |> Enum.reject(&MapSet.member?(requested_group_ids_set, &1.user_group_id))
    |> Enum.reduce_while(:ok, fn share, :ok ->
      case share
           |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor)
           |> Ash.destroy() do
        :ok -> {:cont, :ok}
        {:ok, _share} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      :ok ->
        requested_group_ids
        |> Enum.reject(&Map.has_key?(existing_by_group_id, &1))
        |> Enum.reduce_while(:ok, fn group_id, :ok ->
          case BotShare
               |> Ash.Changeset.for_create(
                 :create,
                 %{bot_id: bot.id, user_group_id: group_id},
                 actor: actor
               )
               |> Ash.create() do
            {:ok, _share} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp replace_llm_configuration_shares(configuration, requested_group_ids, actor) do
    existing_shares =
      LlmConfigurationShare
      |> Ash.Query.filter(llm_configuration_id == ^configuration.id)
      |> Ash.read!(actor: actor)

    existing_by_group_id = Map.new(existing_shares, &{&1.user_group_id, &1})
    requested_group_ids_set = MapSet.new(requested_group_ids)

    existing_shares
    |> Enum.reject(&MapSet.member?(requested_group_ids_set, &1.user_group_id))
    |> Enum.reduce_while(:ok, fn share, :ok ->
      case share
           |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor)
           |> Ash.destroy() do
        :ok -> {:cont, :ok}
        {:ok, _share} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      :ok ->
        requested_group_ids
        |> Enum.reject(&Map.has_key?(existing_by_group_id, &1))
        |> Enum.reduce_while(:ok, fn group_id, :ok ->
          case LlmConfigurationShare
               |> Ash.Changeset.for_create(
                 :create,
                 %{llm_configuration_id: configuration.id, user_group_id: group_id},
                 actor: actor
               )
               |> Ash.create() do
            {:ok, _share} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp replace_knowledge_block_shares(knowledge_block, requested_group_ids, actor) do
    existing_shares =
      KnowledgeBlockShare
      |> Ash.Query.filter(knowledge_block_id == ^knowledge_block.id)
      |> Ash.read!(actor: actor)

    existing_by_group_id = Map.new(existing_shares, &{&1.user_group_id, &1})
    requested_group_ids_set = MapSet.new(requested_group_ids)

    existing_shares
    |> Enum.reject(&MapSet.member?(requested_group_ids_set, &1.user_group_id))
    |> destroy_shares(actor)
    |> case do
      :ok ->
        requested_group_ids
        |> Enum.reject(&Map.has_key?(existing_by_group_id, &1))
        |> Enum.reduce_while(:ok, fn group_id, :ok ->
          case KnowledgeBlockShare
               |> Ash.Changeset.for_create(
                 :create,
                 %{knowledge_block_id: knowledge_block.id, user_group_id: group_id},
                 actor: actor
               )
               |> Ash.create() do
            {:ok, _share} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp replace_tool_instance_shares(tool_instance, requested_group_ids, actor) do
    existing_shares =
      ToolInstanceShare
      |> Ash.Query.filter(tool_instance_id == ^tool_instance.id)
      |> Ash.read!(actor: actor)

    existing_by_group_id = Map.new(existing_shares, &{&1.user_group_id, &1})
    requested_group_ids_set = MapSet.new(requested_group_ids)

    existing_shares
    |> Enum.reject(&MapSet.member?(requested_group_ids_set, &1.user_group_id))
    |> destroy_shares(actor)
    |> case do
      :ok ->
        requested_group_ids
        |> Enum.reject(&Map.has_key?(existing_by_group_id, &1))
        |> Enum.reduce_while(:ok, fn group_id, :ok ->
          case ToolInstanceShare
               |> Ash.Changeset.for_create(
                 :create,
                 %{tool_instance_id: tool_instance.id, user_group_id: group_id},
                 actor: actor
               )
               |> Ash.create() do
            {:ok, _share} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp destroy_shares(shares, actor) do
    Enum.reduce_while(shares, :ok, fn share, :ok ->
      case share
           |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor)
           |> Ash.destroy() do
        :ok -> {:cont, :ok}
        {:ok, _share} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp validate_chat_share_request(_chat, [], _actor), do: :ok

  defp validate_chat_share_request(chat, group_ids, actor) do
    with :ok <- validate_chat_shareable(chat, actor),
         :ok <- validate_chat_dependencies_shared(chat, group_ids, actor) do
      :ok
    end
  end

  defp validate_chat_shareable(%Chat{bot_id: bot_id}, _actor) when not is_integer(bot_id) do
    {:error, {:validation, "Chat must have a bot before it can be shared."}}
  end

  defp validate_chat_shareable(%Chat{llm_configuration_id: configuration_id}, _actor)
       when not is_integer(configuration_id) do
    {:error, {:validation, "Chat must have a configuration before it can be shared."}}
  end

  defp validate_chat_shareable(%Chat{} = chat, actor) do
    cond do
      chat_has_knowledge_blocks?(chat, actor) ->
        {:error, {:validation, "Chats with chat blocks cannot be shared yet."}}

      chat_has_tool_bindings?(chat, actor) ->
        {:error, {:validation, "Chats with chat tools cannot be shared yet."}}

      true ->
        :ok
    end
  end

  defp validate_chat_dependencies_shared(%Chat{} = chat, group_ids, actor) do
    bot_group_ids =
      BotShare
      |> Ash.Query.filter(bot_id == ^chat.bot_id and user_group_id in ^group_ids)
      |> Ash.read!(actor: actor)
      |> Enum.map(& &1.user_group_id)
      |> MapSet.new()

    configuration_group_ids =
      LlmConfigurationShare
      |> Ash.Query.filter(
        llm_configuration_id == ^chat.llm_configuration_id and user_group_id in ^group_ids
      )
      |> Ash.read!(actor: actor)
      |> Enum.map(& &1.user_group_id)
      |> MapSet.new()

    requested = MapSet.new(group_ids)

    if MapSet.subset?(requested, bot_group_ids) and
         MapSet.subset?(requested, configuration_group_ids) do
      :ok
    else
      {:error,
       {:validation,
        "You can only share this chat with groups that already have access to its bot and configuration."}}
    end
  end

  defp replace_chat_shares(chat, requested_group_ids, actor) do
    existing_shares =
      ChatShare
      |> Ash.Query.filter(chat_id == ^chat.id)
      |> Ash.read!(actor: actor)

    requested_group_ids_set = MapSet.new(requested_group_ids)

    {stale_or_removed, reusable} =
      Enum.split_with(existing_shares, fn share ->
        not MapSet.member?(requested_group_ids_set, share.user_group_id) or
          share.bot_id != chat.bot_id or
          share.llm_configuration_id != chat.llm_configuration_id
      end)

    reusable_by_group_id = Map.new(reusable, &{&1.user_group_id, &1})

    stale_or_removed
    |> Enum.reduce_while(:ok, fn share, :ok ->
      case share
           |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor)
           |> Ash.destroy() do
        :ok -> {:cont, :ok}
        {:ok, _share} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      :ok ->
        requested_group_ids
        |> Enum.reject(&Map.has_key?(reusable_by_group_id, &1))
        |> Enum.reduce_while(:ok, fn group_id, :ok ->
          case ChatShare
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   chat_id: chat.id,
                   user_group_id: group_id,
                   bot_id: chat.bot_id,
                   llm_configuration_id: chat.llm_configuration_id
                 },
                 actor: actor
               )
               |> Ash.create() do
            {:ok, _share} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  defp chat_share_group_eligibility(%Chat{} = chat, actor) do
    groups = list_actor_groups(actor) |> elem_or_empty()
    bot_group_ids = shared_bot_group_id_set(chat.bot_id, actor)
    configuration_group_ids = shared_configuration_group_id_set(chat.llm_configuration_id, actor)
    shareable_result = validate_chat_shareable(chat, actor)

    Enum.map(groups, fn group ->
      reason =
        cond do
          shareable_result != :ok ->
            validation_message(shareable_result)

          not MapSet.member?(bot_group_ids, group.id) ->
            "Share the chat bot with this group first."

          not MapSet.member?(configuration_group_ids, group.id) ->
            "Share the chat configuration with this group first."

          true ->
            nil
        end

      %{
        id: group.id,
        eligible: is_nil(reason),
        disabled_reason: reason
      }
    end)
  end

  defp elem_or_empty({:ok, values}) when is_list(values), do: values
  defp elem_or_empty(_other), do: []

  defp shared_bot_group_id_set(bot_id, actor) when is_integer(bot_id) do
    BotShare
    |> Ash.Query.filter(bot_id == ^bot_id)
    |> Ash.read!(actor: actor)
    |> Enum.map(& &1.user_group_id)
    |> MapSet.new()
  end

  defp shared_bot_group_id_set(_bot_id, _actor), do: MapSet.new()

  defp shared_configuration_group_id_set(configuration_id, actor)
       when is_integer(configuration_id) do
    LlmConfigurationShare
    |> Ash.Query.filter(llm_configuration_id == ^configuration_id)
    |> Ash.read!(actor: actor)
    |> Enum.map(& &1.user_group_id)
    |> MapSet.new()
  end

  defp shared_configuration_group_id_set(_configuration_id, _actor), do: MapSet.new()

  defp chat_has_knowledge_blocks?(%Chat{} = chat, actor) do
    ChatKnowledgeBlock
    |> Ash.Query.filter(chat_id == ^chat.id)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: actor)
    |> Enum.any?()
  end

  defp chat_has_tool_bindings?(%Chat{} = chat, actor) do
    ChatToolBinding
    |> Ash.Query.filter(chat_id == ^chat.id)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: actor)
    |> Enum.any?()
  end

  defp validation_message({:error, {:validation, message}}) when is_binary(message), do: message

  defp set_binding_sharing(_resource, _bot, flags, _actor) when map_size(flags) == 0, do: :ok

  defp set_binding_sharing(resource, bot, flags, actor) do
    ids = Map.keys(flags)

    bindings =
      resource
      |> Ash.Query.filter(bot_id == ^bot.id and id in ^ids)
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.lock("FOR UPDATE")
      |> Ash.read!(actor: actor)

    if length(bindings) == map_size(flags) do
      Enum.reduce_while(bindings, :ok, fn binding, :ok ->
        shared = Map.fetch!(flags, binding.id)

        if binding.shared == shared do
          {:cont, :ok}
        else
          case Ash.update(binding, %{shared: shared}, action: :update, actor: actor) do
            {:ok, _binding} -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end
      end)
    else
      {:error, {:validation, "Unknown binding for this bot."}}
    end
  end
end
