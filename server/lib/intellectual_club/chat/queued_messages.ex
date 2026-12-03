defmodule IntellectualClub.Chat.QueuedMessages do
  @moduledoc """
  Durable queue operations for follow-up and steering chat messages.

  Public mutations require the chat owner as actor. Generation orchestration may
  use the explicitly documented internal helpers with authorization disabled.
  """

  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatDraft
  alias IntellectualClub.Chat.ChatDraftAttachment
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.QueuedMessage
  alias IntellectualClub.Chat.QueuedMessageContent
  alias IntellectualClub.Chat.Threads

  require Ash.Query

  @active_statuses [:pending, :blocked]
  @transaction_resources [
    Chat,
    ChatMessage,
    QueuedMessage,
    QueuedMessageContent,
    ChatDraft,
    ChatDraftAttachment
  ]

  @type enqueue_attrs :: %{
          optional(:content) => String.t(),
          optional(:file_ids) => [integer()],
          optional(:draft_revision) => non_neg_integer() | nil,
          optional(:draft_attachments) => [map()]
        }

  @doc "Enqueues a durable follow-up anchored to the current chat leaf."
  @spec enqueue_follow_up(integer(), enqueue_attrs(), map()) ::
          {:ok, QueuedMessage.t()} | {:error, term()}
  def enqueue_follow_up(chat_id, attrs, actor)
      when is_integer(chat_id) and is_map(attrs) and is_map(actor) do
    with {:ok, content, file_ids} <- normalize_contents(attrs),
         :ok <- validate_nonempty(content, file_ids) do
      transact(fn ->
        with {:ok, %Chat{} = chat} <- lock_owned_chat(chat_id, actor) do
          queued =
            create_queued_message!(
              %{
                chat_id: chat.id,
                kind: :follow_up,
                anchor_message_id: chat.last_message_id
              },
              content,
              file_ids,
              actor
            )

          ChatDraft.consume(
            chat.id,
            content,
            Map.get(attrs, :draft_revision),
            actor,
            Map.get(attrs, :draft_attachments, [])
          )

          queued
        end
      end)
      |> publish_draft_after_accept(chat_id, actor, attrs)
    end
  end

  @doc "Enqueues steering for an active assistant generation."
  @spec enqueue_steer(integer(), map() | String.t(), map(), keyword()) ::
          {:ok, QueuedMessage.t()} | {:error, term()}
  def enqueue_steer(message_id, content_or_attrs, actor, opts \\ [])
      when is_integer(message_id) and is_map(actor) and is_list(opts) do
    attrs =
      case content_or_attrs do
        %{} = attrs -> attrs
        content when is_binary(content) -> %{content: content}
        _other -> %{}
      end

    fallback_to_follow_up? = Keyword.get(opts, :fallback_to_follow_up?, true)
    source_tool_call_item_id = positive_integer(Keyword.get(opts, :source_tool_call_item_id))

    record_canceled_on_terminal? =
      Keyword.get(opts, :record_canceled_on_terminal?, false) and
        is_integer(source_tool_call_item_id)

    allow_terminal? = fallback_to_follow_up? or record_canceled_on_terminal?

    case find_by_source_tool_call_item(source_tool_call_item_id, actor) do
      %QueuedMessage{} = existing ->
        {:ok, existing}

      nil ->
        with {:ok, content, file_ids} <- normalize_contents(attrs),
             :ok <- validate_nonempty(content, file_ids),
             {:ok, %ChatMessage{} = preliminary} <- fetch_owned_generation(message_id, actor),
             :ok <- validate_steering_target_state(preliminary, allow_terminal?) do
          transact(fn ->
            with {:ok, %Chat{} = chat} <- lock_owned_chat(preliminary.chat_id, actor),
                 {:ok, %ChatMessage{} = message} <- lock_owned_generation(message_id, actor),
                 :ok <- ensure_message_chat(message, chat) do
              case find_by_source_tool_call_item(source_tool_call_item_id, actor) do
                %QueuedMessage{} = existing ->
                  existing

                nil ->
                  with :ok <- validate_steering_target_state(message, allow_terminal?) do
                    queued =
                      enqueue_steer_for_generation_state!(
                        message,
                        content,
                        file_ids,
                        actor,
                        fallback_to_follow_up?: fallback_to_follow_up?,
                        source_tool_call_item_id: source_tool_call_item_id,
                        record_canceled_on_terminal?: record_canceled_on_terminal?
                      )

                    if match?(%QueuedMessage{status: status} when status != :canceled, queued) do
                      ChatDraft.consume(
                        chat.id,
                        content,
                        Map.get(attrs, :draft_revision),
                        actor,
                        Map.get(attrs, :draft_attachments, [])
                      )
                    end

                    queued
                  end
              end
            end
          end)
          |> recover_duplicate_steer_tool_call(source_tool_call_item_id, actor)
          |> publish_draft_after_accept(preliminary.chat_id, actor, attrs)
        end
    end
  end

  @doc "Finds an owned queued steering entry previously created for `source_tool_call_item_id`."
  @spec get_by_source_tool_call_item(integer() | nil, map()) :: QueuedMessage.t() | nil
  def get_by_source_tool_call_item(source_tool_call_item_id, actor) when is_map(actor) do
    find_by_source_tool_call_item(positive_integer(source_tool_call_item_id), actor)
  end

  defp publish_draft_after_accept({:ok, _queued} = result, chat_id, actor, attrs) do
    if is_integer(Map.get(attrs, :draft_revision)) or Map.get(attrs, :draft_attachments, []) != [] do
      ChatDraft.publish_current(chat_id, actor)
    end

    result
  end

  defp publish_draft_after_accept(result, _chat_id, _actor, _attrs), do: result

  @doc """
  Quarantines unchanged pending steering for an owned, generating assistant message.

  Each snapshot requires `:id` and exact `:text`; optional `:updated_at` must match
  the revision returned by `list_pending_steers/2`. Changed, missing, or finished
  entries are skipped, so repeating a rejection does not increment attempts again.
  The owner actor is required; generation callers must also retain their lease fence.
  """
  @spec reject_steers(integer(), [map()], map()) :: {:ok, [integer()]} | {:error, term()}
  def reject_steers(message_id, specs, %{id: actor_id} = actor)
      when is_integer(message_id) and is_list(specs) and is_integer(actor_id) do
    with :ok <- validate_steering_specs(specs),
         {:ok, %ChatMessage{} = preliminary} <- fetch_owned_generation(message_id, actor) do
      transact(fn ->
        with {:ok, %Chat{} = chat} <- lock_owned_chat(preliminary.chat_id, actor),
             {:ok, %ChatMessage{} = message} <- lock_owned_generation(message_id, actor),
             :ok <- ensure_message_chat(message, chat),
             :ok <- ensure_generating_steering_target(message),
             {:ok, queued_messages} <- lock_rejected_steering_candidates(message, specs, actor) do
          queued_messages
          |> Enum.filter(fn queued_message ->
            Enum.any?(specs, &steering_snapshot_matches?(queued_message, &1))
          end)
          |> Enum.map(fn queued_message ->
            update_steer_state!(
              queued_message,
              %{
                status: :blocked,
                blocked_reason: "steering_failed",
                attempt_count: queued_message.attempt_count + 1,
                finished_at: nil
              },
              actor
            ).id
          end)
        end
      end)
    end
  end

  def reject_steers(_message_id, _specs, _actor), do: {:error, :forbidden}

  @doc "Lists pending and blocked queue entries in FIFO order."
  @spec list_for_chat(integer(), map()) :: {:ok, [QueuedMessage.t()]} | {:error, term()}
  def list_for_chat(chat_id, actor) when is_integer(chat_id) and is_map(actor) do
    QueuedMessage
    |> Ash.Query.filter(chat_id == ^chat_id and status in ^@active_statuses)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read(actor: actor)
  end

  @doc "Returns an owned queue entry, including terminal entries."
  @spec get(integer(), map()) :: {:ok, QueuedMessage.t()} | {:error, term()}
  def get(id, actor) when is_integer(id) and is_map(actor) do
    case read_one(id, actor) do
      {:ok, %QueuedMessage{} = queued_message} -> {:ok, queued_message}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> normalize_read_error(error)
    end
  end

  @doc "Edits the text and attachment set of a pending or blocked queue entry."
  @spec update(integer(), map(), map()) :: {:ok, QueuedMessage.t()} | {:error, term()}
  def update(id, attrs, actor) when is_integer(id) and is_map(attrs) and is_map(actor) do
    with {:ok, file_ids} <- normalize_file_ids(value(attrs, :file_ids, [])),
         {:ok, remove_ids} <- normalize_remove_ids(value(attrs, :remove_content_ids, [])) do
      content_update = optional_string(attrs, :content)

      transact(fn ->
        with {:ok, %QueuedMessage{} = queued_message} <- lock_one(id, actor),
             :ok <- ensure_mutable(queued_message),
             {:ok, current_contents} <- load_contents(queued_message, actor),
             :ok <- validate_media_removals(current_contents, remove_ids),
             :ok <-
               validate_update_nonempty(
                 current_contents,
                 content_update,
                 remove_ids,
                 file_ids
               ) do
          apply_content_update!(
            queued_message,
            current_contents,
            content_update,
            remove_ids,
            file_ids,
            actor
          )

          if queued_message.kind == :steer do
            update_steer_state!(queued_message, %{}, actor)
          end

          load_one!(queued_message.id, actor)
        end
      end)
    end
  end

  @doc "Cancels an undelivered entry, optionally transferring its files to the owner's draft."
  @spec cancel(integer(), map(), keyword()) :: {:ok, QueuedMessage.t()} | {:error, term()}
  def cancel(id, actor, opts \\ []) when is_integer(id) and is_map(actor) do
    restore? = Keyword.get(opts, :restore_attachments?, false)

    with {:ok, preliminary} <- get(id, actor) do
      transact(fn ->
        with {:ok, %Chat{} = chat} <- lock_owned_chat(preliminary.chat_id, actor),
             {:ok, %QueuedMessage{} = queued_message} <- lock_one(id, actor),
             :ok <- ensure_mutable(queued_message),
             {:ok, contents} <- load_contents(queued_message, actor) do
          was_head? = follow_up_head?(queued_message, chat.id, actor)
          file_ids = for %{kind: :media, file_id: file_id} <- contents, do: file_id

          if restore?, do: ChatDraftAttachment.restore_queued_files!(chat.id, file_ids, actor)
          action = if restore?, do: :destroy_after_transfer, else: :destroy
          Enum.each(contents, &destroy_content!(&1, action, actor))

          canceled =
            queued_message
            |> update_state!(
              %{status: :canceled, blocked_reason: nil, finished_at: now()},
              actor
            )

          if was_head?, do: pause_follow_up_backlog!(chat.id, actor)
          {load_queue!(canceled, actor), restore? and file_ids != []}
        end
      end)
      |> case do
        {:ok, {canceled, draft_changed?}} ->
          if draft_changed?, do: ChatDraft.publish_current(canceled.chat_id, actor)
          {:ok, canceled}

        error ->
          error
      end
    end
  end

  @doc "Requests immediate delivery of pending steering without canceling its generation."
  def deliver_now(id, actor) when is_integer(id) and is_map(actor) do
    with {:ok, preliminary} <- get(id, actor),
         true <- preliminary.kind == :steer do
      transact(fn ->
        with {:ok, chat} <- lock_owned_chat(preliminary.chat_id, actor),
             {:ok, message} <-
               lock_owned_generation(preliminary.target_generation_message_id, actor),
             :ok <- ensure_message_chat(message, chat),
             {:ok, requested} <- lock_one(id, actor),
             :ok <- ensure_steering_retry_target(requested, message) do
          cond do
            requested.kind != :steer ->
              {:error, :queued_steering_changed}

            requested.status == :delivered ->
              load_queue!(requested, actor)

            requested.status != :pending ->
              {:error, :queued_steering_changed}

            message.status != :generating ->
              {:error, :generation_not_active}

            requested.delivery_mode == :immediate ->
              load_queue!(requested, actor)

            true ->
              requested
              |> update_steer_state!(%{delivery_mode: :immediate}, actor)
              |> load_queue!(actor)
          end
        end
      end)
    else
      false -> {:error, :queued_steering_changed}
      {:error, _reason} = error -> error
    end
  end

  @doc "Retries quarantined steering or re-anchors the idle head follow-up backlog."
  @spec send_next(integer(), map()) :: {:ok, QueuedMessage.t()} | {:error, term()}
  def send_next(id, actor) when is_integer(id) and is_map(actor) do
    with {:ok, preliminary} <- get(id, actor) do
      retry_queued_message(preliminary, actor)
    end
  end

  @doc false
  @spec list_pending_steers(integer(), map() | nil) ::
          {:ok, [QueuedMessage.t()]} | {:error, term()}
  def list_pending_steers(target_generation_message_id, actor \\ nil)
      when is_integer(target_generation_message_id) do
    QueuedMessage
    |> Ash.Query.filter(
      kind == :steer and status == :pending and
        target_generation_message_id == ^target_generation_message_id
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read(ash_opts(actor))
  end

  @doc false
  @spec head_follow_up(integer(), map() | nil) ::
          {:ok, QueuedMessage.t() | nil} | {:error, term()}
  def head_follow_up(chat_id, actor \\ nil) when is_integer(chat_id) do
    QueuedMessage
    |> Ash.Query.filter(
      chat_id == ^chat_id and kind == :follow_up and status in ^@active_statuses
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read_one(ash_opts(actor))
  end

  @doc false
  @spec pending_follow_up?(integer(), map() | nil) :: boolean()
  def pending_follow_up?(chat_id, actor \\ nil) when is_integer(chat_id) do
    match?({:ok, %QueuedMessage{}}, head_follow_up(chat_id, actor))
  end

  @doc false
  @spec mark_blocked(QueuedMessage.t() | integer(), term(), map() | nil) ::
          {:ok, QueuedMessage.t()} | {:error, term()}
  def mark_blocked(queued_message_or_id, reason, actor \\ nil) do
    mutate_internal(queued_message_or_id, actor, fn queued_message ->
      update_state!(
        queued_message,
        %{
          status: :blocked,
          blocked_reason: normalize_reason(reason),
          attempt_count: queued_message.attempt_count + 1,
          finished_at: nil
        },
        actor
      )
    end)
  end

  @doc false
  @spec mark_pending(QueuedMessage.t() | integer(), map() | nil) ::
          {:ok, QueuedMessage.t()} | {:error, term()}
  def mark_pending(queued_message_or_id, actor \\ nil) do
    mutate_internal(queued_message_or_id, actor, fn queued_message ->
      update_state!(
        queued_message,
        %{status: :pending, blocked_reason: nil, finished_at: nil},
        actor
      )
    end)
  end

  @doc false
  @spec mark_delivered(QueuedMessage.t() | integer(), map(), map() | nil) ::
          {:ok, QueuedMessage.t()} | {:error, term()}
  def mark_delivered(queued_message_or_id, delivery_attrs, actor \\ nil)
      when is_map(delivery_attrs) do
    transact(fn ->
      with {:ok, %QueuedMessage{} = queued_message} <-
             resolve_locked(queued_message_or_id, actor),
           :ok <- ensure_mutable(queued_message),
           {:ok, contents} <- load_contents(queued_message, actor) do
        delivered =
          queued_message
          |> update_state!(
            delivery_attrs
            |> Map.take([:user_message_id, :assistant_message_id, :steering_item_id])
            |> Map.merge(%{
              status: :delivered,
              blocked_reason: nil,
              finished_at: now()
            }),
            actor
          )

        Enum.each(contents, &destroy_content!(&1, :destroy_after_transfer, actor))
        load_queue!(delivered, actor)
      end
    end)
  end

  @doc false
  @spec content_specs(QueuedMessage.t()) :: [map()]
  def content_specs(%QueuedMessage{} = queued_message) do
    queued_message
    |> Map.get(:contents, [])
    |> loaded_list()
    |> Enum.sort_by(& &1.sequence)
    |> Enum.map(fn
      %QueuedMessageContent{kind: :text} = content ->
        %{kind: :text, content_text: content.content_text || ""}

      %QueuedMessageContent{kind: :media} = content ->
        %{kind: :media, file_id: content.file_id}
    end)
  end

  defp validate_steering_specs(specs) do
    if Enum.all?(specs, fn
         %{id: id, text: text} = spec when is_integer(id) and is_binary(text) ->
           not Map.has_key?(spec, :updated_at) or match?(%DateTime{}, spec.updated_at)

         _other ->
           false
       end) do
      :ok
    else
      {:error, :invalid_steering_specs}
    end
  end

  @doc false
  def steering_spec(%QueuedMessage{} = queued_message) do
    contents =
      queued_message.contents
      |> loaded_list()
      |> Enum.sort_by(& &1.sequence)
      |> Enum.map(fn content ->
        spec = Map.take(content, [:sequence, :kind, :content_text, :file_id])

        case content.file do
          %IntellectualClub.Files.File{} = file ->
            Map.merge(spec, %{file: file, external_id: file.external_id})

          _other ->
            spec
        end
      end)

    %{
      id: queued_message.id,
      text: contents |> Enum.filter(&(&1.kind == :text)) |> Enum.map_join("", & &1.content_text),
      contents: contents,
      updated_at: queued_message.updated_at
    }
  end

  defp ensure_generating_steering_target(%ChatMessage{role: :assistant, status: :generating}),
    do: :ok

  defp ensure_generating_steering_target(%ChatMessage{}),
    do: {:error, :generation_not_active}

  defp lock_rejected_steering_candidates(message, specs, actor) do
    ids = specs |> Enum.map(& &1.id) |> Enum.uniq()

    QueuedMessage
    |> Ash.Query.filter(
      id in ^ids and chat_id == ^message.chat_id and kind == :steer and status == :pending and
        target_generation_message_id == ^message.id
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.Query.load(:contents)
    |> Ash.read(actor: actor, authorize?: true)
  end

  defp steering_snapshot_matches?(queued_message, spec) do
    text =
      queued_message
      |> content_specs()
      |> Enum.filter(&(&1.kind == :text))
      |> Enum.map_join("", & &1.content_text)

    file_ids = fn contents ->
      contents |> Enum.filter(&(&1.kind == :media)) |> Enum.map(& &1.file_id)
    end

    spec.id == queued_message.id and spec.text == text and
      file_ids.(content_specs(queued_message)) == file_ids.(Map.get(spec, :contents, [])) and
      (not Map.has_key?(spec, :updated_at) or spec.updated_at == queued_message.updated_at)
  end

  defp retry_queued_message(%QueuedMessage{kind: :steer} = preliminary, actor) do
    fallback_to_follow_up? = preliminary.fallback_to_follow_up != false

    with :ok <- ensure_quarantined_steer(preliminary),
         {:ok, generation} <-
           fetch_owned_generation(preliminary.target_generation_message_id, actor),
         :ok <- validate_steering_target_state(generation, fallback_to_follow_up?) do
      transact(fn ->
        with {:ok, chat} <- lock_owned_chat(preliminary.chat_id, actor),
             {:ok, message} <- lock_owned_generation(generation.id, actor),
             :ok <- ensure_message_chat(message, chat),
             {:ok, requested} <- lock_one(preliminary.id, actor),
             :ok <- ensure_quarantined_steer(requested),
             :ok <- ensure_steering_retry_target(requested, message),
             {:ok, attrs} <-
               steering_retry_attrs(
                 message,
                 chat,
                 actor,
                 requested.fallback_to_follow_up != false
               ) do
          requested
          |> update_steer_state!(attrs, actor)
          |> load_queue!(actor)
        end
      end)
    end
  end

  defp retry_queued_message(preliminary, actor) do
    transact(fn ->
      with {:ok, %Chat{} = chat} <- lock_owned_chat(preliminary.chat_id, actor),
           :ok <- ensure_generation_idle(chat, actor),
           {:ok, %QueuedMessage{} = requested} <- lock_one(preliminary.id, actor),
           :ok <- ensure_follow_up(requested),
           :ok <- ensure_mutable(requested),
           {:ok, %QueuedMessage{} = head} <- lock_head_follow_up(chat.id, actor),
           :ok <- ensure_requested_head(requested, head),
           {:ok, backlog} <- lock_follow_up_backlog(chat.id, actor) do
        Enum.each(backlog, fn queued_message ->
          update_state!(
            queued_message,
            %{
              status: :pending,
              blocked_reason: nil,
              anchor_message_id: chat.last_message_id,
              finished_at: nil
            },
            actor
          )
        end)

        head
        |> update_state!(
          %{
            status: :pending,
            blocked_reason: nil,
            anchor_message_id: chat.last_message_id
          },
          actor
        )
        |> load_queue!(actor)
      end
    end)
  end

  defp ensure_quarantined_steer(%QueuedMessage{
         kind: :steer,
         status: :blocked,
         blocked_reason: "steering_failed"
       }),
       do: :ok

  defp ensure_quarantined_steer(%QueuedMessage{}), do: {:error, :queued_steering_changed}

  defp ensure_steering_retry_target(queued_message, message) do
    if queued_message.chat_id == message.chat_id and
         queued_message.target_generation_message_id == message.id do
      :ok
    else
      {:error, :queued_steering_changed}
    end
  end

  defp steering_retry_attrs(
         %ChatMessage{role: :assistant, status: :generating},
         _chat,
         _actor,
         _fallback?
       ) do
    {:ok, %{status: :pending, blocked_reason: nil, finished_at: nil}}
  end

  defp steering_retry_attrs(
         %ChatMessage{role: :assistant, status: status} = message,
         chat,
         actor,
         true
       )
       when status in [:done, :error, :canceled] do
    destination = late_follow_up_destination(message, actor)

    with :ok <- lock_retry_anchor(destination.anchor_message_id, message, chat, actor) do
      {:ok,
       Map.merge(destination, %{
         kind: :follow_up,
         target_generation_message_id: nil,
         finished_at: nil
       })}
    end
  end

  defp steering_retry_attrs(%ChatMessage{}, _chat, _actor, _fallback?),
    do: {:error, :generation_not_active}

  defp lock_retry_anchor(nil, _message, _chat, _actor), do: :ok
  defp lock_retry_anchor(id, %ChatMessage{id: id}, _chat, _actor), do: :ok

  defp lock_retry_anchor(id, _message, chat, actor) do
    with {:ok, anchor} <- lock_owned_generation(id, actor) do
      ensure_message_chat(anchor, chat)
    end
  end

  defp update_steer_state!(queued_message, attrs, actor) do
    timestamp = now()

    revision =
      if DateTime.compare(timestamp, queued_message.updated_at) == :gt,
        do: timestamp,
        else: DateTime.add(queued_message.updated_at, 1, :microsecond)

    queued_message
    |> Ash.Changeset.for_update(:update_state, attrs, actor: actor)
    |> Ash.Changeset.force_change_attribute(:updated_at, revision)
    |> Ash.update!(actor: actor)
  end

  defp create_queued_message!(queue_attrs, content, file_ids, actor, private_attrs \\ %{}) do
    changeset =
      QueuedMessage
      |> Ash.Changeset.for_create(:enqueue, queue_attrs, actor: actor)

    changeset =
      if map_size(private_attrs) == 0 do
        changeset
      else
        Ash.Changeset.force_change_attributes(changeset, private_attrs)
      end

    queued_message = Ash.create!(changeset, actor: actor)

    content_specs(content, file_ids)
    |> Enum.with_index(1)
    |> Enum.each(fn {attrs, sequence} ->
      QueuedMessageContent
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(attrs, %{queued_message_id: queued_message.id, sequence: sequence}),
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end)

    load_queue!(queued_message, actor)
  end

  defp content_specs(content, file_ids) do
    text_specs = if content == "", do: [], else: [%{kind: :text, content_text: content}]
    text_specs ++ Enum.map(file_ids, &%{kind: :media, file_id: &1})
  end

  defp normalize_contents(attrs) do
    content = attrs |> value(:content, "") |> to_string()

    with {:ok, file_ids} <- normalize_file_ids(value(attrs, :file_ids, [])) do
      {:ok, content, file_ids}
    end
  end

  defp normalize_file_ids(file_ids) do
    file_ids
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn
      id, {:ok, acc} when is_integer(id) and id > 0 ->
        {:cont, {:ok, Enum.uniq(acc ++ [id])}}

      _other, _acc ->
        {:halt, {:error, :invalid_file_ids}}
    end)
  end

  defp normalize_remove_ids(ids) do
    ids
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case parse_id(value) do
        id when is_integer(id) and id > 0 -> {:cont, {:ok, Enum.uniq(acc ++ [id])}}
        _other -> {:halt, {:error, :invalid_remove_content_ids}}
      end
    end)
  end

  defp parse_id(value) when is_integer(value), do: value

  defp parse_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} -> id
      _other -> nil
    end
  end

  defp parse_id(_value), do: nil

  defp validate_nonempty("", []), do: {:error, :empty_message}
  defp validate_nonempty(_content, _file_ids), do: :ok

  defp validate_update_nonempty(contents, content_update, remove_ids, file_ids) do
    current_text? = Enum.any?(contents, &(&1.kind == :text and &1.content_text != ""))

    text? =
      case content_update do
        :missing -> current_text?
        {:present, content} -> content != ""
      end

    retained_media? =
      Enum.any?(contents, fn content ->
        content.kind == :media and content.id not in remove_ids
      end)

    if text? or retained_media? or file_ids != [], do: :ok, else: {:error, :empty_message}
  end

  defp validate_media_removals(contents, remove_ids) do
    media_ids =
      contents
      |> Enum.filter(&(&1.kind == :media))
      |> MapSet.new(& &1.id)

    if Enum.all?(remove_ids, &MapSet.member?(media_ids, &1)) do
      :ok
    else
      {:error, :invalid_remove_content_ids}
    end
  end

  defp apply_content_update!(
         queued_message,
         current_contents,
         content_update,
         remove_ids,
         file_ids,
         actor
       ) do
    current_contents
    |> Enum.filter(&(&1.id in remove_ids))
    |> Enum.each(&destroy_content!(&1, :destroy, actor))

    apply_text_update!(queued_message, current_contents, content_update, actor)

    next_sequence =
      current_contents
      |> Enum.reject(&(&1.id in remove_ids))
      |> Enum.map(& &1.sequence)
      |> Enum.max(fn -> 0 end)
      |> Kernel.+(1)

    file_ids
    |> Enum.with_index(next_sequence)
    |> Enum.each(fn {file_id, sequence} ->
      QueuedMessageContent
      |> Ash.Changeset.for_create(
        :create,
        %{
          queued_message_id: queued_message.id,
          sequence: sequence,
          kind: :media,
          file_id: file_id
        },
        actor: actor
      )
      |> Ash.create!(actor: actor)
    end)

    queued_message
    |> load_contents!(actor)
    |> resequence_contents!(actor)
  end

  defp apply_text_update!(_queued_message, _contents, :missing, _actor), do: :ok

  defp apply_text_update!(_queued_message, contents, {:present, ""}, actor) do
    contents
    |> Enum.filter(&(&1.kind == :text))
    |> Enum.each(&destroy_content!(&1, :destroy, actor))

    :ok
  end

  defp apply_text_update!(queued_message, contents, {:present, text}, actor) do
    case Enum.filter(contents, &(&1.kind == :text)) do
      [first | duplicates] ->
        first
        |> Ash.Changeset.for_update(:update, %{content_text: text}, actor: actor)
        |> Ash.update!(actor: actor)

        Enum.each(duplicates, &destroy_content!(&1, :destroy, actor))

      [] ->
        QueuedMessageContent
        |> Ash.Changeset.for_create(
          :create,
          %{
            queued_message_id: queued_message.id,
            sequence: next_sequence(contents),
            kind: :text,
            content_text: text
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)
    end

    :ok
  end

  defp next_sequence(contents) do
    contents
    |> Enum.map(& &1.sequence)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp resequence_contents!(contents, actor) do
    ordered = Enum.sort_by(contents, &{if(&1.kind == :text, do: 0, else: 1), &1.sequence, &1.id})
    temporary_start = next_sequence(contents) + length(contents) + 100

    temporary =
      ordered
      |> Enum.with_index(temporary_start)
      |> Enum.map(fn {content, sequence} ->
        content
        |> Ash.Changeset.for_update(:update, %{sequence: sequence}, actor: actor)
        |> Ash.update!(actor: actor)
      end)

    temporary
    |> Enum.with_index(1)
    |> Enum.each(fn {content, sequence} ->
      content
      |> Ash.Changeset.for_update(:update, %{sequence: sequence}, actor: actor)
      |> Ash.update!(actor: actor)
    end)

    :ok
  end

  defp lock_owned_chat(chat_id, actor) do
    Chat
    |> Ash.Query.filter(id == ^chat_id)
    |> Ash.Query.limit(1)
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %Chat{owner_id: owner_id} = chat} when owner_id == actor.id -> {:ok, chat}
      {:ok, %Chat{}} -> {:error, :forbidden}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> normalize_read_error(error)
    end
  end

  defp fetch_owned_generation(message_id, actor) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{owner_id: owner_id} = message} when owner_id == actor.id ->
        {:ok, message}

      {:ok, %ChatMessage{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, error} ->
        normalize_read_error(error)
    end
  end

  defp lock_owned_generation(message_id, actor) do
    ChatMessage
    |> Ash.Query.filter(id == ^message_id)
    |> Ash.Query.limit(1)
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %ChatMessage{owner_id: owner_id} = message} when owner_id == actor.id ->
        {:ok, message}

      {:ok, %ChatMessage{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, error} ->
        normalize_read_error(error)
    end
  end

  defp validate_steering_target_state(
         %ChatMessage{role: :assistant, status: :generating},
         _fallback?
       ),
       do: :ok

  defp validate_steering_target_state(%ChatMessage{role: :assistant, status: status}, true)
       when status in [:done, :error, :canceled],
       do: :ok

  defp validate_steering_target_state(%ChatMessage{}, _fallback?),
    do: {:error, :generation_not_active}

  defp enqueue_steer_for_generation_state!(
         %ChatMessage{role: :assistant, status: :generating} = message,
         content,
         file_ids,
         actor,
         opts
       ) do
    private_attrs =
      %{fallback_to_follow_up: Keyword.get(opts, :fallback_to_follow_up?, true)}
      |> maybe_put_source_tool_call_item_id(Keyword.get(opts, :source_tool_call_item_id))

    create_queued_message!(
      %{
        chat_id: message.chat_id,
        kind: :steer,
        target_generation_message_id: message.id
      },
      content,
      file_ids,
      actor,
      private_attrs
    )
  end

  defp enqueue_steer_for_generation_state!(
         %ChatMessage{role: :assistant, status: status} = message,
         content,
         file_ids,
         actor,
         opts
       )
       when status in [:done, :error, :canceled] do
    cond do
      Keyword.get(opts, :fallback_to_follow_up?, true) ->
        destination = late_follow_up_destination(message, actor)

        queued_message =
          create_queued_message!(
            %{
              chat_id: destination.chat_id,
              kind: :follow_up,
              anchor_message_id: destination.anchor_message_id
            },
            content,
            file_ids,
            actor
          )

        case destination.status do
          :pending ->
            queued_message

          :blocked ->
            queued_message
            |> update_state!(
              %{status: :blocked, blocked_reason: destination.blocked_reason, finished_at: nil},
              actor
            )
            |> load_queue!(actor)
        end

      Keyword.get(opts, :record_canceled_on_terminal?, false) and
          is_integer(Keyword.get(opts, :source_tool_call_item_id)) ->
        private_attrs = %{
          status: :canceled,
          finished_at: DateTime.utc_now(),
          fallback_to_follow_up: false,
          source_tool_call_item_id: Keyword.get(opts, :source_tool_call_item_id)
        }

        create_queued_message!(
          %{
            chat_id: message.chat_id,
            kind: :steer,
            target_generation_message_id: message.id
          },
          content,
          file_ids,
          actor,
          private_attrs
        )

      true ->
        {:error, :generation_not_active}
    end
  end

  defp enqueue_steer_for_generation_state!(%ChatMessage{}, _content, _file_ids, _actor, _opts),
    do: {:error, :generation_not_active}

  defp maybe_put_source_tool_call_item_id(map, id) when is_integer(id) and id > 0,
    do: Map.put(map, :source_tool_call_item_id, id)

  defp maybe_put_source_tool_call_item_id(map, _other), do: map

  defp positive_integer(value) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value), do: nil

  defp find_by_source_tool_call_item(nil, _actor), do: nil

  defp find_by_source_tool_call_item(source_tool_call_item_id, actor)
       when is_integer(source_tool_call_item_id) and source_tool_call_item_id > 0 do
    QueuedMessage
    |> Ash.Query.filter(source_tool_call_item_id == ^source_tool_call_item_id)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %QueuedMessage{} = queued} -> queued
      _other -> nil
    end
  end

  defp recover_duplicate_steer_tool_call({:ok, _queued} = ok, _id, _actor), do: ok

  defp recover_duplicate_steer_tool_call({:error, error}, source_tool_call_item_id, actor)
       when is_integer(source_tool_call_item_id) and source_tool_call_item_id > 0 do
    if duplicate_steer_constraint_error?(error) do
      case find_by_source_tool_call_item(source_tool_call_item_id, actor) do
        %QueuedMessage{} = existing -> {:ok, existing}
        nil -> {:error, error}
      end
    else
      {:error, error}
    end
  end

  defp recover_duplicate_steer_tool_call(other, _id, _actor), do: other

  defp duplicate_steer_constraint_error?(error) do
    error
    |> inspect()
    |> String.contains?("chat_queued_messages_unique_source_tool_call_item_id_index")
  end

  defp late_follow_up_destination(%ChatMessage{status: :done} = message, actor) do
    checkpoint =
      ChatMessage
      |> Ash.Query.filter(
        chat_id == ^message.chat_id and parent_id == ^message.id and role == :user and
          exists(steps.items, type == :handoff_message)
      )
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)

    anchor_id = if checkpoint, do: checkpoint.id, else: message.id
    destination_for_anchor(message.chat_id, anchor_id, message.status, actor)
  end

  defp late_follow_up_destination(%ChatMessage{} = message, actor) do
    destination_for_anchor(message.chat_id, message.id, message.status, actor)
  end

  defp destination_for_anchor(chat_id, anchor_message_id, fallback_status, actor) do
    anchor_status =
      if is_integer(anchor_message_id) do
        case Ash.get(ChatMessage, anchor_message_id, actor: actor) do
          {:ok, %ChatMessage{status: status}} -> status
          _other -> fallback_status
        end
      else
        fallback_status
      end

    case anchor_status do
      :error ->
        %{
          chat_id: chat_id,
          anchor_message_id: anchor_message_id,
          status: :blocked,
          blocked_reason: "generation_error"
        }

      :canceled ->
        %{
          chat_id: chat_id,
          anchor_message_id: anchor_message_id,
          status: :blocked,
          blocked_reason: "generation_canceled"
        }

      _other ->
        %{
          chat_id: chat_id,
          anchor_message_id: anchor_message_id,
          status: :pending,
          blocked_reason: nil
        }
    end
  end

  defp ensure_message_chat(%ChatMessage{chat_id: chat_id}, %Chat{id: chat_id}), do: :ok
  defp ensure_message_chat(%ChatMessage{}, %Chat{}), do: {:error, :generation_not_active}

  defp ensure_generation_idle(chat, actor) do
    if Threads.generation_active_in_branch?(chat.id, chat.last_message_id, actor, lock?: true),
      do: {:error, :generation_active},
      else: :ok
  end

  defp ensure_follow_up(%QueuedMessage{kind: :follow_up}), do: :ok
  defp ensure_follow_up(%QueuedMessage{}), do: {:error, :follow_up_required}

  defp ensure_mutable(%QueuedMessage{status: status}) when status in @active_statuses, do: :ok
  defp ensure_mutable(%QueuedMessage{}), do: {:error, :already_dispatched}

  defp ensure_requested_head(%QueuedMessage{id: id}, %QueuedMessage{id: id}), do: :ok
  defp ensure_requested_head(%QueuedMessage{}, %QueuedMessage{}), do: {:error, :not_queue_head}

  defp follow_up_head?(%QueuedMessage{kind: :follow_up, id: id}, chat_id, actor) do
    case lock_head_follow_up(chat_id, actor) do
      {:ok, %QueuedMessage{id: ^id}} -> true
      _other -> false
    end
  end

  defp follow_up_head?(%QueuedMessage{}, _chat_id, _actor), do: false

  defp pause_follow_up_backlog!(chat_id, actor) do
    case lock_follow_up_backlog(chat_id, actor) do
      {:ok, backlog} ->
        Enum.each(backlog, fn queued_message ->
          update_state!(
            queued_message,
            %{status: :blocked, blocked_reason: "head_removed", finished_at: nil},
            actor
          )
        end)

      {:error, reason} ->
        raise "Failed to pause queued backlog after removing its head: #{inspect(reason)}"
    end
  end

  defp lock_head_follow_up(chat_id, actor) do
    QueuedMessage
    |> Ash.Query.filter(
      chat_id == ^chat_id and kind == :follow_up and status in ^@active_statuses
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %QueuedMessage{} = queued_message} -> {:ok, queued_message}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp lock_follow_up_backlog(chat_id, actor) do
    QueuedMessage
    |> Ash.Query.filter(
      chat_id == ^chat_id and kind == :follow_up and status in ^@active_statuses
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(actor: actor)
  end

  defp lock_one(id, actor) do
    QueuedMessage
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %QueuedMessage{} = queued_message} -> {:ok, queued_message}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> normalize_read_error(error)
    end
  end

  defp resolve_locked(%QueuedMessage{id: id}, actor), do: lock_one_internal(id, actor)
  defp resolve_locked(id, actor) when is_integer(id), do: lock_one_internal(id, actor)
  defp resolve_locked(_other, _actor), do: {:error, :not_found}

  defp lock_one_internal(id, actor) do
    QueuedMessage
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(ash_opts(actor))
    |> case do
      {:ok, %QueuedMessage{} = queued_message} -> {:ok, queued_message}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp mutate_internal(queued_message_or_id, actor, fun) when is_function(fun, 1) do
    transact(fn ->
      with {:ok, %QueuedMessage{} = queued_message} <-
             resolve_locked(queued_message_or_id, actor),
           :ok <- ensure_mutable(queued_message) do
        queued_message
        |> fun.()
        |> load_queue!(actor)
      end
    end)
  end

  defp read_one(id, actor) do
    QueuedMessage
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read_one(actor: actor)
  end

  defp load_one!(id, actor) do
    QueuedMessage
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(contents: [:file])
    |> Ash.read_one!(actor: actor)
  end

  defp load_queue!(%QueuedMessage{} = queued_message, actor) do
    Ash.load!(queued_message, [contents: [:file]], ash_opts(actor))
  end

  defp load_contents(%QueuedMessage{} = queued_message, actor) do
    case Ash.load(queued_message, [contents: [:file]], ash_opts(actor)) do
      {:ok, loaded} -> {:ok, loaded.contents |> loaded_list() |> Enum.sort_by(& &1.sequence)}
      {:error, error} -> {:error, error}
    end
  end

  defp load_contents!(%QueuedMessage{} = queued_message, actor) do
    queued_message
    |> Ash.load!(:contents, ash_opts(actor))
    |> Map.get(:contents)
    |> loaded_list()
  end

  defp loaded_list(%Ash.NotLoaded{}), do: []
  defp loaded_list(value) when is_list(value), do: value
  defp loaded_list(_value), do: []

  defp update_state!(queued_message, attrs, actor) do
    queued_message
    |> Ash.Changeset.for_update(:update_state, attrs, ash_opts(actor))
    |> Ash.update!(ash_opts(actor))
  end

  defp destroy_content!(content, action, actor) do
    content
    |> Ash.Changeset.for_destroy(action, %{}, ash_opts(actor))
    |> Ash.destroy!(ash_opts(actor))
  end

  defp transact(fun) when is_function(fun, 0) do
    case Ash.transaction(@transaction_resources, fun) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_read_error(%Ash.Error.Forbidden{}), do: {:error, :forbidden}
  defp normalize_read_error(%Ash.Error.Query.NotFound{}), do: {:error, :not_found}

  defp normalize_read_error(%Ash.Error.Invalid{errors: errors} = error) do
    cond do
      Enum.any?(errors, &match?(%Ash.Error.Forbidden{}, &1)) -> {:error, :forbidden}
      Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)) -> {:error, :not_found}
      true -> {:error, error}
    end
  end

  defp normalize_read_error(error), do: {:error, error}

  defp normalize_reason(reason) when is_binary(reason), do: reason
  defp normalize_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp normalize_reason(reason), do: inspect(reason)

  defp optional_string(attrs, key) do
    if Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key)) do
      {:present, attrs |> value(key, "") |> to_string()}
    else
      :missing
    end
  end

  defp value(attrs, key, default) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key), default))
  end

  defp ash_opts(nil), do: [authorize?: false]
  defp ash_opts(actor), do: [actor: actor]

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
