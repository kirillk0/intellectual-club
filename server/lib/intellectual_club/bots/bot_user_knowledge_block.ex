defmodule IntellectualClub.Bots.BotUserKnowledgeBlock do
  @moduledoc """
  A knowledge block added to a bot by and for one user.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Bots,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Ownership.Changes.RequireRelatedAccessByActor

  postgres do
    table("bot_user_knowledge_blocks")
    repo(IntellectualClub.Repo)

    references do
      reference(:bot, on_delete: :delete)
      reference(:owner, on_delete: :delete)
      reference(:knowledge_block, on_delete: :delete)
    end

    custom_indexes do
      index([:bot_id])
      index([:knowledge_block_id])
    end
  end

  attributes do
    integer_primary_key(:id)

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
    identity(:unique_owner_bot_block, [:owner_id, :bot_id, :knowledge_block_id])
  end

  json_api do
    type "bot-user-knowledge-blocks"
    includes([:bot, :knowledge_block])
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      accept([:bot_id, :knowledge_block_id, :enabled, :sequence])

      change(relate_actor(:owner))

      change(
        {RequireRelatedAccessByActor,
         relationships: [:bot, :knowledge_block],
         access: [bot: :readable, knowledge_block: :writable]}
      )
    end

    update :update do
      accept([:enabled, :sequence])
    end
  end

  policies do
    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type([:read, :update, :destroy]) do
      authorize_if expr(
                     owner_id == ^actor(:id) and
                       (bot.owner_id == ^actor(:id) or
                          exists(bot.shares.user_group.memberships, user_id == ^actor(:id)))
                   )
    end
  end
end
