defmodule IntellectualClub.Bots.BotKnowledgeBlock do
  @moduledoc """
  Binds a knowledge block to a bot with ordering and enable flags.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Bots,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Ownership.Changes.RequireRelatedAccessByActor

  postgres do
    table("bot_knowledge_blocks")
    repo(IntellectualClub.Repo)

    custom_indexes do
      index([:bot_id, :enabled], name: "bot_knowledge_blocks_bot_enabled_index")
    end
  end

  attributes do
    integer_primary_key(:id)

    attribute :shared, :boolean do
      allow_nil?(false)
      public?(true)
      default(false)
    end

    attribute :enabled, :boolean do
      allow_nil?(false)
      public?(true)
      default(true)
    end

    attribute :sequence, :integer do
      allow_nil?(false)
      public?(true)
      default(0)
    end

    create_timestamp(:created_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :owner, IntellectualClub.Accounts.User,
      allow_nil?: false,
      attribute_type: :integer

    belongs_to :bot, IntellectualClub.Bots.Bot,
      allow_nil?: false,
      public?: true,
      attribute_type: :integer

    belongs_to :knowledge_block, IntellectualClub.Knowledge.KnowledgeBlock,
      allow_nil?: false,
      public?: true,
      attribute_type: :integer
  end

  identities do
    identity(:unique_pair, [:bot_id, :knowledge_block_id])
  end

  json_api do
    type "bot-knowledge-blocks"
    includes([:bot, :knowledge_block])
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:bot_id, :knowledge_block_id, :shared, :enabled, :sequence])
      change(relate_actor(:owner))

      change(
        {RequireRelatedAccessByActor,
         relationships: [:bot, :knowledge_block],
         access: [bot: :writable, knowledge_block: :readable]}
      )
    end

    update :update do
      accept([:shared, :enabled, :sequence])
      require_atomic?(false)
    end
  end

  changes do
    change(
      {RequireRelatedAccessByActor, relationships: [:knowledge_block], access: :directly_shared},
      on: [:create, :update],
      where: [changing(:shared, to: true)]
    )
  end

  policies do
    policy action_type(:read) do
      authorize_if relates_to_actor_via(:owner)

      authorize_if expr(
                     shared == true and
                       exists(bot.shares.user_group.memberships, user_id == ^actor(:id))
                   )
    end

    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type([:update, :destroy]) do
      authorize_if relates_to_actor_via(:owner)
    end
  end
end
