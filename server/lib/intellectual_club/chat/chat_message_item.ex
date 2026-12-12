defmodule IntellectualClub.Chat.ChatMessageItem do
  @moduledoc """
  An item inside a `ChatMessageStep`.

  Items represent high-level pieces of the model output such as reasoning,
  final answer text, tool calls, tool results, and errors.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Chat,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Chat.Changes.ValidateToolResultItemLink
  alias IntellectualClub.Ownership.Changes.RequireRelatedOwnedByActor

  postgres do
    table("chat_message_items")
    repo(IntellectualClub.Repo)

    references do
      reference(:chat_message_step,
        on_delete: :delete,
        match_with: [owner_id: :owner_id],
        deferrable: true
      )
    end

    custom_indexes do
      index([:id, :owner_id], unique: true, name: "chat_message_items_id_owner_id_index")

      index([:tool_call_item_id], name: "chat_message_items_tool_call_item_id_index")
    end
  end

  attributes do
    integer_primary_key(:id)

    attribute :sequence, :integer do
      allow_nil?(false)
      public?(true)
      constraints(min: 1)
    end

    attribute :type, :atom do
      allow_nil?(false)
      public?(true)

      constraints(
        one_of: [
          :input,
          :handoff_request,
          :handoff_history,
          :handoff_message,
          :steering,
          :reasoning,
          :answer,
          :handoff_summary,
          :tool_call,
          :tool_result,
          :artifact,
          :error,
          :other
        ]
      )
    end

    attribute :steering_interruption, :atom do
      allow_nil?(true)
      constraints(one_of: [:safe, :unknown])
    end

    create_timestamp(:created_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :owner, IntellectualClub.Accounts.User,
      allow_nil?: false,
      attribute_type: :integer

    belongs_to :chat_message_step, IntellectualClub.Chat.ChatMessageStep,
      allow_nil?: false,
      attribute_type: :integer

    belongs_to :tool_call_item, __MODULE__,
      allow_nil?: true,
      attribute_type: :integer,
      public?: true

    has_many :tool_result_items, __MODULE__ do
      destination_attribute(:tool_call_item_id)
    end

    has_many :contents, IntellectualClub.Chat.ChatMessageContent do
      destination_attribute(:chat_message_item_id)
    end
  end

  identities do
    identity(:unique_step_sequence, [:chat_message_step_id, :sequence])
  end

  json_api do
    type "chat-message-items"
  end

  actions do
    defaults([:read])

    read :for_step_deletion do
      public?(false)
      pagination(keyset?: true, required?: false)
      # Receipts point to calls in the same step. Stream all referencing items
      # first so even an immediate self-FK remains valid between batch deletes.
      prepare(build(sort: [tool_call_item_id: :asc_nils_last, id: :asc]))
    end

    destroy :destroy do
      primary?(true)
      require_atomic?(false)
      change(IntellectualClub.Chat.Changes.DestroyItemContents)
    end

    create :create do
      accept([:chat_message_step_id, :sequence, :type, :tool_call_item_id])
      change(relate_actor(:owner))
      change({RequireRelatedOwnedByActor, relationships: [:chat_message_step]})
      change({ValidateToolResultItemLink, []})
    end

    create :copy do
      public?(false)
      accept([:chat_message_step_id, :sequence, :type, :tool_call_item_id])
      change(relate_actor(:owner))

      change(
        {IntellectualClub.Chat.Changes.RequireOwnedTraceParent, relationship: :chat_message_step}
      )

      change(ValidateToolResultItemLink)
    end

    update :request_steering_interruption do
      accept([:steering_interruption])
      require_atomic?(false)
    end

    update :update do
      accept([:sequence, :type, :tool_call_item_id])
      require_atomic?(false)
      change({ValidateToolResultItemLink, []})
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if relates_to_actor_via(:owner)

      authorize_if expr(chat_message_step.chat_message.chat.shared_incoming == true)
    end

    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type([:update, :destroy]) do
      authorize_if relates_to_actor_via(:owner)
    end
  end
end
