defmodule IntellectualClub.Sharing.AccessTest do
  use IntellectualClub.DataCase, async: false

  alias IntellectualClub.Bots.{
    Bot,
    BotCompatibleConfigurationTag,
    BotKnowledgeBlock,
    BotUserKnowledgeBlock
  }

  alias IntellectualClub.Chat.{Chat, Threads}
  alias IntellectualClub.Generation.Context
  alias IntellectualClub.Knowledge.{KnowledgeBlock, KnowledgeBlockFile, KnowledgeBlockShare}
  alias IntellectualClub.Secrets.{KnowledgeBlockSecret, Secret, ToolInstanceSecret}

  alias IntellectualClub.Llm.{
    LlmConfiguration,
    LlmConfigurationKnowledgeBlock,
    LlmConfigurationTag,
    LlmConfigurationTagBinding,
    LlmProvider
  }

  alias IntellectualClub.Tools.{
    BotToolBinding,
    BotUserToolBinding,
    ToolFunction,
    ToolInstance,
    ToolInstanceShare
  }

  test "direct shares grant read-only access to knowledge blocks, tools, and tool functions" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{user: outsider} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})
    block = create_knowledge_block!(owner, name: "Direct block", content: "Direct block content")

    tool =
      create_tool_instance!(owner,
        name: "Direct tool",
        alias: "direct_tool",
        max_output_tokens: 2000
      )

    function = create_tool_function!(owner, tool, name: "direct_search", description: "Search")

    block_share =
      KnowledgeBlockShare
      |> Ash.Changeset.for_create(
        :create,
        %{knowledge_block_id: block.id, user_group_id: group.id},
        actor: owner
      )
      |> Ash.create!()

    tool_share =
      ToolInstanceShare
      |> Ash.Changeset.for_create(
        :create,
        %{tool_instance_id: tool.id, user_group_id: group.id},
        actor: owner
      )
      |> Ash.create!()

    recipient_block =
      Ash.get!(KnowledgeBlock, block.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    recipient_tool =
      Ash.get!(ToolInstance, tool.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    owner_block = Ash.get!(KnowledgeBlock, block.id, actor: owner, load: [:shared_outgoing])
    owner_tool = Ash.get!(ToolInstance, tool.id, actor: owner, load: [:shared_outgoing])

    assert recipient_block.content == "Direct block content"
    assert recipient_block.can_edit == false
    assert recipient_block.shared_incoming == true
    assert recipient_block.shared_outgoing == true
    assert recipient_tool.can_edit == false
    assert recipient_tool.shared_incoming == true
    assert recipient_tool.shared_outgoing == true
    assert owner_block.shared_outgoing == true
    assert owner_tool.shared_outgoing == true
    assert Ash.get!(ToolFunction, function.id, actor: recipient).name == "direct_search"
    assert {:error, _error} = Ash.get(KnowledgeBlock, block.id, actor: outsider)
    assert {:error, _error} = Ash.get(ToolInstance, tool.id, actor: outsider)

    recipient_bot = create_bot!(recipient, name: "Recipient bot")

    direct_tool_binding =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: recipient_bot.id,
          tool_instance_id: tool.id,
          shared: true,
          enabled: true,
          sequence: 10
        },
        actor: recipient
      )
      |> Ash.create!()

    assert direct_tool_binding.tool_instance_id == tool.id

    assert {:error, _error} =
             recipient_block
             |> Ash.Changeset.for_update(:update, %{content: "Recipient edit"}, actor: recipient)
             |> Ash.update()

    block_share
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: owner)
    |> Ash.destroy!()

    tool_share
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: owner)
    |> Ash.destroy!()

    assert {:error, _error} = Ash.get(KnowledgeBlock, block.id, actor: recipient)
    assert {:error, _error} = Ash.get(ToolInstance, tool.id, actor: recipient)
    assert {:error, _error} = Ash.get(ToolFunction, function.id, actor: recipient)
  end

  test "publishing a binding requires ownership or a direct share, not visibility through another bot" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{user: reader} = user_fixture()
    %{group: upstream} = user_group_fixture(%{users: [owner, recipient]})
    %{group: downstream} = user_group_fixture(%{users: [recipient, reader]})
    source = create_bot!(owner)
    destination = create_bot!(recipient)
    share_bot!(owner, source, upstream)
    share_bot!(recipient, destination, downstream)
    block = create_knowledge_block!(owner)

    attachment =
      create!(
        KnowledgeBlockFile,
        %{knowledge_block_id: block.id, file_id: create_file!().id},
        owner
      )

    secret = create!(Secret, %{name: "Block key", value: "test-value"}, owner)

    create!(
      KnowledgeBlockSecret,
      %{knowledge_block_id: block.id, secret_id: secret.id, env_name: "BLOCK_KEY"},
      owner
    )

    create!(
      BotKnowledgeBlock,
      %{bot_id: source.id, knowledge_block_id: block.id, shared: true},
      owner
    )

    # Duplicating a published bot also creates bindings as the real recipient.
    assert {:error, _} = Ash.create(Bot, %{id: source.id}, action: :duplicate, actor: recipient)
    tool = create_tool_instance!(owner)
    create_bot_tool_binding!(owner, source, tool, shared: true)
    block_attrs = %{bot_id: destination.id, knowledge_block_id: block.id}
    tool_attrs = %{bot_id: destination.id, tool_instance_id: tool.id}

    for {binding, attrs} <- [{BotKnowledgeBlock, block_attrs}, {BotToolBinding, tool_attrs}] do
      assert {:error, _} =
               Ash.create(binding, Map.put(attrs, :shared, true),
                 action: :create,
                 actor: recipient
               )
    end

    # Blocks still support private, read-only reuse. Tools require a direct grant to attach at all.
    local_block = create!(BotKnowledgeBlock, block_attrs, recipient)

    assert {:error, _} =
             Ash.update(local_block, %{shared: true}, action: :update, actor: recipient)

    assert {:error, _} = Ash.create(BotToolBinding, tool_attrs, action: :create, actor: recipient)

    for resource <- [block, attachment, secret, tool] do
      assert Ash.get!(resource.__struct__, resource.id, actor: recipient).id == resource.id
      assert {:error, _} = Ash.get(resource.__struct__, resource.id, actor: reader)
    end

    block_grant =
      create!(
        KnowledgeBlockShare,
        %{knowledge_block_id: block.id, user_group_id: upstream.id},
        owner
      )

    tool_grant =
      create!(ToolInstanceShare, %{tool_instance_id: tool.id, user_group_id: upstream.id}, owner)

    local_tool = create!(BotToolBinding, tool_attrs, recipient)

    locals =
      for local <- [local_block, local_tool] do
        published = Ash.update!(local, %{shared: true}, action: :update, actor: recipient)
        assert Ash.get!(local.__struct__, local.id, actor: reader).id == local.id
        Ash.update!(published, %{shared: false}, action: :update, actor: recipient)
      end

    Ash.destroy!(block_grant, actor: owner)
    Ash.destroy!(tool_grant, actor: owner)

    for local <- locals do
      assert {:error, _} = Ash.update(local, %{shared: true}, action: :update, actor: recipient)
    end
  end

  test "shared recipients get transitive read access but not write access" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})

    bot = create_bot!(owner, name: "Shared bot")
    provider = create_provider!(owner, name: "Shared provider")
    configuration = create_configuration!(owner, provider: provider, model_name: "shared-model")
    bot_block = create_knowledge_block!(owner, name: "Bot block", content: "Bot block content")

    config_block =
      create_knowledge_block!(owner, name: "Config block", content: "Config block content")

    tool =
      create_tool_instance!(owner,
        name: "Shared MCP tool",
        alias: "team_web",
        max_output_tokens: 2000
      )

    tool_function = create_tool_function!(owner, tool, name: "search", description: "Search")

    _ =
      BotKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          knowledge_block_id: bot_block.id,
          shared: true,
          enabled: false,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      LlmConfigurationKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          llm_configuration_id: configuration.id,
          knowledge_block_id: config_block.id,
          enabled: true,
          sequence: 20
        },
        actor: owner
      )
      |> Ash.create!()

    shared_binding =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: tool.id,
          alias: "team_web",
          shared: true,
          enabled: false,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    share_bot!(owner, bot, group)
    share_configuration!(owner, configuration, group)

    owner_view =
      Ash.get!(Bot, bot.id,
        actor: owner,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    recipient_view =
      Ash.get!(Bot, bot.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_configuration =
      Ash.get!(LlmConfiguration, configuration.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_bot_block =
      Ash.get!(KnowledgeBlock, bot_block.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_config_block =
      Ash.get!(KnowledgeBlock, config_block.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_provider =
      Ash.get!(LlmProvider, provider.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_tool =
      Ash.get!(ToolInstance, tool.id,
        actor: recipient,
        load: [:can_edit, :shared_incoming, :shared_outgoing]
      )

    shared_function = Ash.get!(ToolFunction, tool_function.id, actor: recipient)

    shared_bot_binding =
      BotToolBinding
      |> Ash.get!(shared_binding.id, actor: recipient)
      |> Ash.load!(:alias, actor: recipient)

    assert owner_view.can_edit == true
    assert owner_view.shared_incoming == false
    assert owner_view.shared_outgoing == true

    assert recipient_view.can_edit == false
    assert recipient_view.shared_incoming == true
    assert recipient_view.shared_outgoing == true

    assert shared_configuration.can_edit == false
    assert shared_configuration.shared_incoming == true
    assert shared_configuration.shared_outgoing == true

    assert shared_bot_block.can_edit == false
    assert shared_bot_block.shared_incoming == true
    assert shared_bot_block.shared_outgoing == true

    assert shared_config_block.can_edit == false
    assert shared_config_block.shared_incoming == true
    assert shared_config_block.shared_outgoing == true

    assert shared_provider.can_edit == false
    assert shared_provider.shared_incoming == true
    assert shared_provider.shared_outgoing == true

    assert shared_tool.can_edit == false
    assert shared_tool.shared_incoming == true
    assert shared_tool.shared_outgoing == true

    assert shared_function.name == "search"
    assert shared_bot_binding.alias == "team_web"

    assert {:error, _} =
             recipient_view
             |> Ash.Changeset.for_update(:update, %{name: "Recipient edit"}, actor: recipient)
             |> Ash.update()

    assert {:error, _} =
             shared_configuration
             |> Ash.Changeset.for_update(:update, %{model_name: "recipient-model"},
               actor: recipient
             )
             |> Ash.update()

    assert {:error, _} =
             shared_bot_block
             |> Ash.Changeset.for_update(:update, %{content: "mutated"}, actor: recipient)
             |> Ash.update()

    assert {:error, _} =
             shared_provider
             |> Ash.Changeset.for_update(:update, %{name: "Recipient provider"}, actor: recipient)
             |> Ash.update()

    assert {:error, _} =
             shared_tool
             |> Ash.Changeset.for_update(:update, %{name: "Recipient tool"}, actor: recipient)
             |> Ash.update()

    assert {:error, _} =
             shared_function
             |> Ash.Changeset.for_update(:update, %{description: "recipient"}, actor: recipient)
             |> Ash.update()
  end

  test "withdrawing publication revokes bot-derived access to optional resources and their dependencies" do
    %{user: owner} = user_fixture()
    %{user: member} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, member]})
    bot = create_bot!(owner)
    share_bot!(owner, bot, group)
    block = create_knowledge_block!(owner)
    tool = create_tool_instance!(owner)

    block_binding =
      create!(
        BotKnowledgeBlock,
        %{bot_id: bot.id, knowledge_block_id: block.id, shared: true, enabled: false},
        owner
      )

    tool_binding = create_bot_tool_binding!(owner, bot, tool, shared: true, enabled: false)
    function = create_tool_function!(owner, tool)

    attachment =
      create!(
        KnowledgeBlockFile,
        %{knowledge_block_id: block.id, file_id: create_file!().id},
        owner
      )

    block_secret = create!(Secret, %{name: "Block key", value: "block-value"}, owner)
    tool_secret = create!(Secret, %{name: "Tool key", value: "tool-value"}, owner)

    block_secret_link =
      create!(
        KnowledgeBlockSecret,
        %{knowledge_block_id: block.id, secret_id: block_secret.id, env_name: "BLOCK_KEY"},
        owner
      )

    tool_secret_link =
      create!(
        ToolInstanceSecret,
        %{tool_instance_id: tool.id, secret_id: tool_secret.id, env_name: "TOOL_KEY"},
        owner
      )

    granted = [
      block_binding,
      tool_binding,
      block,
      tool,
      function,
      attachment,
      block_secret,
      tool_secret,
      block_secret_link,
      tool_secret_link
    ]

    for row <- granted do
      assert Ash.get!(row.__struct__, row.id, actor: member).id == row.id
    end

    # Transitive read access does not make another user's resource a personal addition.
    assert {:error, _} =
             Ash.create(BotUserKnowledgeBlock, %{bot_id: bot.id, knowledge_block_id: block.id},
               action: :create,
               actor: member
             )

    assert {:error, _} =
             Ash.create(BotUserToolBinding, %{bot_id: bot.id, tool_instance_id: tool.id},
               action: :create,
               actor: member
             )

    Ash.update!(block_binding, %{shared: false}, action: :update, actor: owner)
    Ash.update!(tool_binding, %{shared: false}, action: :update, actor: owner)

    for row <- granted do
      assert {:error, _} = Ash.get(row.__struct__, row.id, actor: member)
    end
  end

  test "private bindings are hidden and personal additions do not require an alias contract" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})

    bot = create_bot!(owner, name: "Private tool bot")

    owner_tool =
      create_tool_instance!(owner,
        name: "Owner private tool",
        alias: "personal_web",
        max_output_tokens: 2000
      )

    private_binding =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: owner_tool.id,
          shared: false,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    share = share_bot!(owner, bot, group)

    assert {:error, _} = Ash.get(BotToolBinding, private_binding.id, actor: recipient)
    assert {:error, _} = Ash.get(ToolInstance, owner_tool.id, actor: recipient)

    recipient_tool =
      create_tool_instance!(recipient,
        name: "Recipient own tool",
        alias: "my_own_alias",
        max_output_tokens: 2000
      )

    recipient_block =
      create_knowledge_block!(recipient,
        name: "Recipient block",
        content: "Recipient block content"
      )

    user_binding =
      BotUserToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: recipient_tool.id,
          enabled: true,
          sequence: 10
        },
        actor: recipient
      )
      |> Ash.create!()
      |> then(&Ash.get!(BotUserToolBinding, &1.id, actor: recipient))
      |> Ash.load!(:alias, actor: recipient)

    assert user_binding.alias == "my_own_alias"
    assert user_binding.owner_id == recipient.id
    assert {:error, _} = Ash.get(BotUserToolBinding, user_binding.id, actor: owner)

    personal_block =
      create!(
        BotUserKnowledgeBlock,
        %{bot_id: bot.id, knowledge_block_id: recipient_block.id},
        recipient
      )

    assert Ash.get!(BotUserKnowledgeBlock, personal_block.id, actor: recipient).knowledge_block_id ==
             recipient_block.id

    assert {:error, _} = Ash.get(BotUserKnowledgeBlock, personal_block.id, actor: owner)
    assert {:error, _} = Ash.get(KnowledgeBlock, recipient_block.id, actor: owner)

    assert {:error, _} =
             BotToolBinding
             |> Ash.Changeset.for_create(
               :create,
               %{
                 bot_id: bot.id,
                 tool_instance_id: recipient_tool.id,
                 alias: "illegal",
                 shared: true,
                 enabled: true,
                 sequence: 20
               },
               actor: recipient
             )
             |> Ash.create()

    assert {:error, _} =
             BotKnowledgeBlock
             |> Ash.Changeset.for_create(
               :create,
               %{
                 bot_id: bot.id,
                 knowledge_block_id: recipient_block.id,
                 enabled: true,
                 sequence: 20
               },
               actor: recipient
             )
             |> Ash.create()

    Ash.destroy!(share, actor: owner)
    assert {:error, _} = Ash.get(BotUserKnowledgeBlock, personal_block.id, actor: recipient)
    assert {:error, _} = Ash.get(BotUserToolBinding, user_binding.id, actor: recipient)
  end

  test "private resources do not become shared_outgoing because unrelated records are shared" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})

    shared_bot = create_bot!(owner, name: "Shared bot")
    private_bot = create_bot!(owner, name: "Private bot")

    shared_provider = create_provider!(owner, name: "Shared provider")
    private_provider = create_provider!(owner, name: "Private provider")

    shared_configuration =
      create_configuration!(owner, provider: shared_provider, model_name: "shared-model")

    private_configuration =
      create_configuration!(owner, provider: private_provider, model_name: "private-model")

    shared_tool =
      create_tool_instance!(owner, name: "Shared tool", alias: nil, max_output_tokens: 2000)

    private_tool =
      create_tool_instance!(owner, name: "Private tool", alias: nil, max_output_tokens: 2000)

    private_bot_block =
      create_knowledge_block!(owner,
        name: "Private bot block",
        content: "Private bot block content"
      )

    private_config_block =
      create_knowledge_block!(owner,
        name: "Private config block",
        content: "Private config block content"
      )

    _ =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: shared_bot.id,
          tool_instance_id: shared_tool.id,
          alias: "shared_tool",
          shared: true,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: private_bot.id,
          tool_instance_id: private_tool.id,
          alias: "private_tool",
          shared: true,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      BotKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: private_bot.id,
          knowledge_block_id: private_bot_block.id,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      LlmConfigurationKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          llm_configuration_id: private_configuration.id,
          knowledge_block_id: private_config_block.id,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    share_bot!(owner, shared_bot, group)
    share_configuration!(owner, shared_configuration, group)

    shared_tool_view =
      Ash.get!(ToolInstance, shared_tool.id, actor: owner, load: [:shared_outgoing])

    private_tool_view =
      Ash.get!(ToolInstance, private_tool.id, actor: owner, load: [:shared_outgoing])

    shared_provider_view =
      Ash.get!(LlmProvider, shared_provider.id, actor: owner, load: [:shared_outgoing])

    private_provider_view =
      Ash.get!(LlmProvider, private_provider.id, actor: owner, load: [:shared_outgoing])

    private_bot_block_view =
      Ash.get!(KnowledgeBlock, private_bot_block.id, actor: owner, load: [:shared_outgoing])

    private_config_block_view =
      Ash.get!(KnowledgeBlock, private_config_block.id, actor: owner, load: [:shared_outgoing])

    assert shared_tool_view.shared_outgoing == true
    assert private_tool_view.shared_outgoing == false

    assert shared_provider_view.shared_outgoing == true
    assert private_provider_view.shared_outgoing == false

    assert private_bot_block_view.shared_outgoing == false
    assert private_config_block_view.shared_outgoing == false
  end

  test "shared recipients can read nested configuration tags through shared bots and configurations" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})

    bot = create_bot!(owner, name: "Tagged shared bot")
    provider = create_provider!(owner, name: "Tagged provider")
    configuration = create_configuration!(owner, provider: provider, model_name: "tagged-model")
    tag = create_configuration_tag!(owner, name: "shared-tag")

    configuration_binding =
      LlmConfigurationTagBinding
      |> Ash.Changeset.for_create(
        :create,
        %{llm_configuration_id: configuration.id, llm_configuration_tag_id: tag.id},
        actor: owner
      )
      |> Ash.create!()

    bot_binding =
      BotCompatibleConfigurationTag
      |> Ash.Changeset.for_create(
        :create,
        %{bot_id: bot.id, llm_configuration_tag_id: tag.id},
        actor: owner
      )
      |> Ash.create!()

    share_bot!(owner, bot, group)
    share_configuration!(owner, configuration, group)

    shared_tag = Ash.get!(LlmConfigurationTag, tag.id, actor: recipient)

    shared_configuration_binding =
      Ash.get!(LlmConfigurationTagBinding, configuration_binding.id,
        actor: recipient,
        load: [:tag_name]
      )

    shared_bot_binding =
      Ash.get!(BotCompatibleConfigurationTag, bot_binding.id,
        actor: recipient,
        load: [:tag_name]
      )

    assert shared_tag.name == "shared-tag"
    assert shared_configuration_binding.tag_name == "shared-tag"
    assert shared_bot_binding.tag_name == "shared-tag"
  end

  test "generation uses shared bot settings plus personal tools without disclosing private settings" do
    %{user: owner} = user_fixture()
    %{user: recipient} = user_fixture()
    %{group: group} = user_group_fixture(%{users: [owner, recipient]})

    bot = create_bot!(owner, name: "Generation bot")
    provider = create_provider!(owner, name: "Demo provider")
    configuration = create_configuration!(owner, provider: provider, model_name: "demo-model")
    bot_block = create_knowledge_block!(owner, name: "Bot prompt", content: "Bot prompt content")

    config_block =
      create_knowledge_block!(owner, name: "Config prompt", content: "Config prompt content")

    shared_tool = create_fixed_tool!(owner, "Shared search tool", "team_web")
    private_tool = create_fixed_tool!(owner, "Per-user search tool", "personal_web")

    _ =
      BotKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          knowledge_block_id: bot_block.id,
          shared: true,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      LlmConfigurationKnowledgeBlock
      |> Ash.Changeset.for_create(
        :create,
        %{
          llm_configuration_id: configuration.id,
          knowledge_block_id: config_block.id,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: shared_tool.id,
          shared: true,
          enabled: true,
          sequence: 10
        },
        actor: owner
      )
      |> Ash.create!()

    _ =
      BotToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: private_tool.id,
          shared: false,
          enabled: true,
          sequence: 20
        },
        actor: owner
      )
      |> Ash.create!()

    share_bot!(owner, bot, group)
    share_configuration!(owner, configuration, group)

    chat_without_override =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{
          note: "",
          bot_id: bot.id,
          llm_configuration_id: configuration.id
        },
        actor: recipient
      )
      |> Ash.create!(actor: recipient)

    {:ok, _} =
      Threads.add_message_to_end(chat_without_override, :user, "hello", actor: recipient)

    context_without_override =
      Context.build!(chat_without_override.id, actor: recipient, chunk_delay_ms: 0)

    assert context_without_override.provider_id == provider.id
    assert String.contains?(context_without_override.system_prompt, "Bot prompt content")
    assert String.contains?(context_without_override.system_prompt, "Config prompt content")

    refute Enum.any?(context_without_override.tools_payload, fn item ->
             get_in(item, ["function", "name"]) == "personal_web__web_search"
           end)

    assert Enum.any?(context_without_override.tools_payload, fn item ->
             get_in(item, ["function", "name"]) == "team_web__web_search"
           end)

    recipient_tool = create_fixed_tool!(recipient, "Recipient override tool", "personal_web")

    _ =
      BotUserToolBinding
      |> Ash.Changeset.for_create(
        :create,
        %{
          bot_id: bot.id,
          tool_instance_id: recipient_tool.id,
          enabled: true,
          sequence: 20
        },
        actor: recipient
      )
      |> Ash.create!()

    chat_with_override =
      Chat
      |> Ash.Changeset.for_create(
        :create,
        %{
          note: "",
          bot_id: bot.id,
          llm_configuration_id: configuration.id
        },
        actor: recipient
      )
      |> Ash.create!(actor: recipient)

    {:ok, _} =
      Threads.add_message_to_end(chat_with_override, :user, "hello again", actor: recipient)

    context_with_override =
      Context.build!(chat_with_override.id, actor: recipient, chunk_delay_ms: 0)

    assert context_with_override.tool_instances_by_alias["team_web"].id == shared_tool.id
    assert context_with_override.tool_instances_by_alias["personal_web"].id == recipient_tool.id

    assert Enum.any?(context_with_override.tools_payload, fn item ->
             get_in(item, ["function", "name"]) == "personal_web__web_search"
           end)
  end

  defp create_fixed_tool!(actor, name, alias_value) do
    ToolInstance
    |> Ash.Changeset.for_create(
      :create,
      %{
        type: "native-web-search",
        name: name,
        alias: alias_value,
        config: %{},
        secrets: %{"token" => "token"},
        max_output_tokens: 2000
      },
      actor: actor
    )
    |> Ash.create!()
  end
end
