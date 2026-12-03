defmodule IntellectualClub.Chat.ChatMessage do
  @moduledoc """
  A message inside a chat.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Chat,
    extensions: [AshJsonApi.Resource],
    notifiers: [IntellectualClub.Chat.ChatActivityNotifier],
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Chat.Changes.CleanupLinkedForks
  alias IntellectualClub.Chat.Changes.RestrictLinkedForkMutations
  alias IntellectualClub.Chat.Changes.SetFinishedAtFromStatus
  alias IntellectualClub.Chat.Changes.SetChatLastMessage
  alias IntellectualClub.Chat.Changes.SetDefaultParentFromChatLastMessage
  alias IntellectualClub.Chat.Changes.ValidateParentMessage
  alias IntellectualClub.Chat.Changes.UnarchiveOnGenerationStart
  alias IntellectualClub.Chat.Validations.PreventDestroyWithChildren
  alias IntellectualClub.Ownership.Changes.RequireRelatedAccessByActor
  alias IntellectualClub.TokenCounter

  defp prepare_user_message_contents(changeset, _context) do
    contents =
      changeset
      |> Ash.Changeset.get_argument(:contents)
      |> List.wrap()
      |> Threads.normalize_content_specs()

    if contents == [] do
      Ash.Changeset.add_error(changeset, field: :contents, message: "must not be empty")
    else
      changeset
      |> Ash.Changeset.change_attribute(
        :token_count,
        TokenCounter.estimate(Threads.text_from_contents(contents))
      )
      |> Ash.Changeset.put_context(:normalized_contents, contents)
    end
  end

  defp maybe_set_active_leaf_parent(changeset, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      use_active_leaf_parent? =
        Ash.Changeset.get_argument(changeset, :use_active_leaf_parent) != false

      parent_id = Ash.Changeset.get_attribute(changeset, :parent_id)
      chat_id = Ash.Changeset.get_attribute(changeset, :chat_id)
      actor = changeset.context[:private][:actor]

      cond do
        not use_active_leaf_parent? ->
          changeset

        not is_nil(parent_id) ->
          changeset

        not is_integer(chat_id) ->
          changeset

        true ->
          chat = Ash.get!(IntellectualClub.Chat.Chat, chat_id, actor: actor)
          Ash.Changeset.force_change_attribute(changeset, :parent_id, chat.last_message_id)
      end
    end)
  end

  defp persist_user_message_contents(changeset, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, message ->
      actor = changeset.context[:private][:actor]
      contents = List.wrap(changeset.context[:normalized_contents])

      case Threads.persist_message_trace!(message, :user, contents, actor) do
        {:ok, _item} -> {:ok, message}
        {:error, error} -> {:error, error}
      end
    end)
  end

  postgres do
    table("chat_messages")
    repo(IntellectualClub.Repo)

    references do
      reference(:chat, on_delete: :delete, match_with: [owner_id: :owner_id], deferrable: true)
      reference(:llm_configuration, on_delete: :nilify)
      reference(:lifecycle_parent_message, on_delete: :nilify)
      reference(:source_tool_call_item, on_delete: :nilify)
    end

    custom_indexes do
      index([:id, :owner_id], unique: true, name: "chat_messages_id_owner_id_index")

      index([:chat_id, :created_at, :id], name: "chat_messages_chat_created_id_index")
      index([:chat_id, :parent_id], name: "chat_messages_chat_parent_id_index")
      index([:owner_id, :chat_id], name: "chat_messages_owner_chat_id_index")
      index([:owner_id, :created_at, :id], name: "chat_messages_owner_created_id_index")

      index([:chat_id, :id],
        name: "chat_messages_active_generation_index",
        where: "status = 'generating'"
      )

      index([:lifecycle_parent_message_id],
        name: "chat_messages_active_lifecycle_parent_index",
        where: "lifecycle_parent_message_id IS NOT NULL AND status = 'generating'"
      )

      index([:chat_id],
        name: "chat_messages_chat_lifecycle_parent_index",
        where: "lifecycle_parent_message_id IS NOT NULL"
      )

      index([:source_tool_call_item_id],
        unique: true,
        name: "chat_messages_unique_source_tool_call_item_id_index",
        where: "source_tool_call_item_id IS NOT NULL"
      )

      index([:id],
        name: "chat_messages_active_lifecycle_cancel_requested_index",
        where: "lifecycle_cancel_requested = true AND status = 'generating'"
      )
    end
  end

  attributes do
    integer_primary_key(:id)

    attribute :role, :atom do
      allow_nil?(false)
      public?(true)
      constraints(one_of: [:user, :assistant])
    end

    attribute :status, :atom do
      allow_nil?(false)
      public?(true)
      default(:done)
      constraints(one_of: [:generating, :done, :canceled, :error])
    end

    attribute :llm_configuration_label_snapshot, :string do
      allow_nil?(true)
      public?(true)
    end

    attribute :error_detail, :string do
      allow_nil?(true)
      public?(true)
    end

    attribute :token_count, :integer do
      allow_nil?(false)
      public?(true)
      default(0)
    end

    attribute :finished_at, :utc_datetime_usec do
      allow_nil?(true)
      public?(true)
    end

    attribute :generation_fence_token, :uuid do
      allow_nil?(true)
      public?(false)
    end

    attribute :generation_recovery, :map do
      allow_nil?(true)
      public?(false)
      select_by_default?(false)
    end

    attribute :lifecycle_cancel_requested, :boolean do
      allow_nil?(false)
      default(false)
      public?(false)
    end

    create_timestamp(:created_at, public?: true)
    update_timestamp(:updated_at)
  end

  relationships do
    has_one :poll_revision, IntellectualClub.Chat.ChatMessagePollRevision do
      destination_attribute(:chat_message_id)
    end

    belongs_to :owner, IntellectualClub.Accounts.User,
      allow_nil?: false,
      attribute_type: :integer

    belongs_to :chat, IntellectualClub.Chat.Chat,
      allow_nil?: false,
      attribute_type: :integer,
      attribute_public?: true

    belongs_to :parent, IntellectualClub.Chat.ChatMessage,
      allow_nil?: true,
      attribute_type: :integer,
      attribute_public?: true

    belongs_to :llm_configuration, IntellectualClub.Llm.LlmConfiguration,
      allow_nil?: true,
      attribute_type: :integer

    belongs_to :lifecycle_parent_message, __MODULE__,
      allow_nil?: true,
      public?: false,
      attribute_type: :integer

    belongs_to :source_tool_call_item, IntellectualClub.Chat.ChatMessageItem,
      allow_nil?: true,
      public?: false,
      attribute_type: :integer

    has_many :steps, IntellectualClub.Chat.ChatMessageStep do
      destination_attribute(:chat_message_id)
    end

    has_many :children, __MODULE__ do
      destination_attribute(:parent_id)
    end
  end

  calculations do
    calculate :text, :string, IntellectualClub.Chat.Calculations.MessageText do
      public?(true)
      allow_nil?(false)
      description("User input or assistant answer text, without reasoning or tool traces.")
    end

    calculate :active_branch, :boolean, IntellectualClub.Chat.Calculations.MessageActiveBranch do
      public?(true)
      allow_nil?(false)
      description("Whether this stored message belongs to its own chat's active local branch.")
    end
  end

  json_api do
    type "chat-messages"
  end

  actions do
    defaults([:read])

    read :list_search_window do
      description("Select the newest eligible messages before testing their search vectors.")
      filter(expr(owner_id == ^actor(:id) and role in [:user, :assistant]))
    end

    read :list_search do
      description("Owner-only chat-list text search; callers add order, cursor and limit.")
      argument :q, :string, allow_nil?: false
      argument :exact, :boolean, default: false

      argument :strategy, :atom do
        constraints(one_of: [:recent, :indexed])
        default(:indexed)
      end

      prepare IntellectualClub.Chat.Preparations.ListSearch
    end

    read :search do
      description(
        "Search visible message text for all word prefixes (at least three letters or digits); `exact` requires consecutive word positions. Includes inactive branches without UI ranking or grouping."
      )

      argument :q, :string do
        allow_nil?(false)
        constraints(min_length: 1)
      end

      argument :exact, :boolean do
        default(false)

        description(
          "Match consecutive word prefixes in input order. Short words in the sequence match whole words."
        )
      end

      argument :chat_id, :integer
      argument :bot_id, :integer

      argument :role, :atom do
        constraints(one_of: [:user, :assistant])
      end

      pagination do
        offset?(true)
        keyset?(true)
        required?(false)
        default_limit(25)
        max_page_size(100)
        countable(true)
      end

      prepare IntellectualClub.Chat.Preparations.SearchMessages
    end

    destroy :destroy do
      primary?(true)
      require_atomic?(false)
      validate(PreventDestroyWithChildren)
      change({RestrictLinkedForkMutations, mode: :destroy})
      change({CleanupLinkedForks, []})
      change({IntellectualClub.Chat.Changes.CascadePlannedDestroy, relationship: :steps})
    end

    destroy :destroy_with_children do
      require_atomic?(false)
      change({CleanupLinkedForks, []})

      change(
        {IntellectualClub.Chat.Changes.CascadePlannedDestroy,
         relationship: :children, action: :destroy_with_children}
      )

      change({IntellectualClub.Chat.Changes.CascadePlannedDestroy, relationship: :steps})
    end

    create :add_message do
      accept([
        :chat_id,
        :role,
        :parent_id,
        :llm_configuration_id,
        :status,
        :error_detail,
        :token_count
      ])

      change(relate_actor(:owner))
      change({RequireRelatedAccessByActor, relationships: [:chat], access: :writable})

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent, :llm_configuration], access: :readable, required?: false}
      )

      change({IntellectualClub.Chat.Changes.SnapshotMessageConfiguration, []})
      change({ValidateParentMessage, []})
      change({SetFinishedAtFromStatus, []})
      change({SetChatLastMessage, []})
      change(UnarchiveOnGenerationStart)
    end

    create :add_user_message do
      accept([:chat_id, :parent_id, :token_count])
      change(relate_actor(:owner))
      change({RequireRelatedAccessByActor, relationships: [:chat], access: :writable})
      change({SetDefaultParentFromChatLastMessage, []})

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent], access: :readable, required?: false}
      )

      change({ValidateParentMessage, []})
      change(set_attribute(:role, :user))
      change(set_attribute(:status, :done))
      change({SetFinishedAtFromStatus, []})
      change({SetChatLastMessage, []})
    end

    create :add_user_message_with_contents do
      accept([:chat_id, :parent_id])

      argument :contents, {:array, :map} do
        allow_nil?(true)
        public?(true)
      end

      argument :use_active_leaf_parent, :boolean do
        allow_nil?(false)
        public?(true)
        default(true)
      end

      change(relate_actor(:owner))
      change({RequireRelatedAccessByActor, relationships: [:chat], access: :writable})
      change(&prepare_user_message_contents/2)
      change({RestrictLinkedForkMutations, mode: :append})
      change(&maybe_set_active_leaf_parent/2)

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent], access: :readable, required?: false}
      )

      change({ValidateParentMessage, []})
      change(set_attribute(:role, :user))
      change(set_attribute(:status, :done))
      change({SetFinishedAtFromStatus, []})
      change({SetChatLastMessage, []})
      change(&persist_user_message_contents/2)
    end

    create :create_generating_assistant do
      accept([:chat_id, :parent_id, :llm_configuration_id, :token_count])
      change(relate_actor(:owner))
      change({RequireRelatedAccessByActor, relationships: [:chat], access: :writable})

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent, :llm_configuration], access: :readable, required?: false}
      )

      change({IntellectualClub.Chat.Changes.SnapshotMessageConfiguration, []})
      change({ValidateParentMessage, []})
      change(set_attribute(:role, :assistant))
      change(set_attribute(:status, :generating))
      change({SetFinishedAtFromStatus, []})
      change({SetChatLastMessage, []})
      change(UnarchiveOnGenerationStart)
    end

    update :reparent do
      accept([:parent_id])
      require_atomic?(false)

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent], access: :readable, required?: false}
      )

      change({ValidateParentMessage, []})
    end

    update :move_to_chat do
      accept([:chat_id, :parent_id])
      require_atomic?(false)

      change({RequireRelatedAccessByActor, relationships: [:chat], access: :writable})

      change(
        {RequireRelatedAccessByActor,
         relationships: [:parent], access: :readable, required?: false}
      )

      change({ValidateParentMessage, []})
    end

    update :update_token_count do
      accept([:token_count])
      require_atomic?(false)
    end

    update :set_generation_state do
      accept([
        :status,
        :error_detail,
        :token_count,
        :finished_at,
        :generation_fence_token
      ])

      require_atomic?(false)
      change(UnarchiveOnGenerationStart)

      change(fn changeset, _context ->
        case Ash.Changeset.get_attribute(changeset, :status) do
          :done when changeset.data.lifecycle_cancel_requested == true ->
            Ash.Changeset.add_error(changeset,
              field: :status,
              message:
                "cannot complete a generation with a pending lifecycle cancellation request"
            )

          status when status in [:done, :canceled, :error] ->
            Ash.Changeset.force_change_attribute(changeset, :lifecycle_cancel_requested, false)

          _other ->
            changeset
        end
      end)
    end

    update :set_generation_recovery do
      accept([])
      require_atomic?(false)

      argument :recovery, :map do
        allow_nil?(true)
        public?(false)
      end

      change(fn changeset, _context ->
        case Ash.Changeset.fetch_argument(changeset, :recovery) do
          {:ok, recovery} ->
            Ash.Changeset.change_attribute(changeset, :generation_recovery, recovery)

          :error ->
            Ash.Changeset.add_error(changeset,
              field: :recovery,
              message: "must be explicitly set internally"
            )
        end
      end)
    end

    update :set_generation_fence do
      accept([:generation_fence_token])
      require_atomic?(false)
    end

    update :detach_deleted_lifecycle_references do
      public?(false)
      accept([])
      argument :message_ids, {:array, :integer}, allow_nil?: false, default: []
      argument :item_ids, {:array, :integer}, allow_nil?: false, default: []

      change(
        atomic_update(
          :lifecycle_parent_message_id,
          expr(
            if lifecycle_parent_message_id in ^arg(:message_ids),
              do: nil,
              else: lifecycle_parent_message_id
          )
        )
      )

      change(
        atomic_update(
          :source_tool_call_item_id,
          expr(
            if source_tool_call_item_id in ^arg(:item_ids),
              do: nil,
              else: source_tool_call_item_id
          )
        )
      )

      change(
        atomic_update(
          :lifecycle_cancel_requested,
          expr(lifecycle_cancel_requested or status == :generating)
        )
      )
    end
  end

  policies do
    policy action([:list_search, :list_search_window]) do
      forbid_unless actor_present()
      authorize_if expr(owner_id == ^actor(:id))
    end

    policy action([:read, :search]) do
      authorize_if relates_to_actor_via(:owner)

      authorize_if expr(chat.shared_incoming == true)
    end

    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type(:destroy) do
      authorize_if relates_to_actor_via(:owner)
    end

    policy action_type(:update) do
      authorize_if relates_to_actor_via(:owner)
    end
  end
end
