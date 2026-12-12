defmodule IntellectualClubWeb.Bff.ChatMessagesController do
  @moduledoc """
  Message-oriented BFF endpoints for the SPA.
  """

  use IntellectualClubWeb, :controller

  require Ash.Query
  require Logger

  alias IntellectualClub.Generation.Context.ConfigurationRequiredError
  alias IntellectualClub.Chat.ContentFiles
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageContent
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Chat.QueuedMessages
  alias IntellectualClub.Chat.Revisions
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Generation.QueueDispatcher
  alias IntellectualClub.Generation.StepRequests
  alias IntellectualClub.Generation.Supervisor, as: GenerationSupervisor
  alias IntellectualClub.TokenCounter
  alias IntellectualClubWeb.Bff.ChatAccess
  alias IntellectualClubWeb.Bff.ChatAttachments
  alias IntellectualClubWeb.Bff.ChatBranchPayload
  alias IntellectualClubWeb.Bff.ChatParams
  alias IntellectualClubWeb.Bff.ChatPollPayload
  alias IntellectualClubWeb.Bff.ChatQueuedMessagePayload
  alias IntellectualClubWeb.Bff.ChatUploadPolicy
  alias IntellectualClubWeb.Bff.Helpers
  alias IntellectualClubWeb.Bff.ImageControllerHelpers
  alias IntellectualClubWeb.Bff.Loads

  def poll(conn, %{"id" => id} = params) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, message_id} <- ChatParams.resource_id(id),
         {:ok, %ChatMessage{} = message} <-
           Ash.get(ChatMessage, message_id, actor: actor, load: [:poll_revision]) do
      cursor? = params["poll_protocol"] == "cursor"

      runtime =
        if cursor? do
          cursor =
            if params["content_revision"] == ChatPollPayload.persisted_revision(message),
              do: decode_runtime_cursor(params["runtime_cursor"]),
              else: %{}

          runtime_for_cursor(message, cursor)
        else
          runtime_for_message(message)
        end

      runtime = maybe_recover_absent(runtime, message, actor)

      meta = %{
        queued_messages: ChatQueuedMessagePayload.list_for_chat(message.chat_id, actor),
        active_generation_message_id: active_generation_message_id(message.chat_id, actor)
      }

      conn = put_resp_header(conn, "cache-control", "no-store")

      result =
        if cursor?,
          do: ChatPollPayload.cursor_response(message, actor, runtime, params, meta),
          else: ChatPollPayload.response(message, actor, runtime, params, meta)

      case result do
        :unchanged -> send_resp(conn, :no_content, "")
        {:ok, payload} -> json(conn, payload)
      end
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, error} -> render_access_error(conn, error)
      _other -> render_access_error(conn, :not_found)
    end
  end

  def working(conn, %{"id" => id} = params) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, message_id} <- ChatParams.resource_id(id),
         {:ok, step_id} <- parse_working_step_id(Map.get(params, "step_id")),
         {:ok, %ChatMessage{} = message} <- Ash.get(ChatMessage, message_id, actor: actor),
         {:ok, payload} <-
           ChatPollPayload.working(message, actor, step_id, runtime_for_message(message)) do
      conn |> put_resp_header("cache-control", "no-store") |> json(payload)
    else
      {:error, %Plug.Conn{} = conn} ->
        conn

      {:error, :invalid_step_id} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "step_id must be an integer or latest"})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: "Working step not found"})

      {:error, error} ->
        render_access_error(conn, error)

      _other ->
        render_access_error(conn, :not_found)
    end
  end

  def cancel(conn, %{"id" => id}) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(id)

      with {:ok, _message} <- fetch_owned_message(message_id, actor) do
        case GenerationSupervisor.cancel_generation(message_id) do
          :not_found -> json(conn, %{status: "not_found"})
          _other -> json(conn, %{status: "ok"})
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def steer(conn, %{"id" => id} = params) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(id)
      content = params |> Map.get("content", "") |> to_string()

      with {:ok, message} <- fetch_owned_message(message_id, actor) do
        result =
          with {:ok, uploads} <- ChatAttachments.parse_prepared_uploads(params) do
            ChatAttachments.with_prepared_file_ids(
              message.chat_id,
              actor,
              ChatUploadPolicy.load_for_chat(message.chat_id, actor),
              uploads,
              fn file_ids ->
                QueuedMessages.enqueue_steer(
                  message_id,
                  %{
                    content: content,
                    file_ids: file_ids,
                    draft_revision: params["draft_revision"],
                    draft_attachments: params["draft_attachments"] || []
                  },
                  actor
                )
              end
            )
          end

        case result do
          {:ok, queued_message} ->
            notify_queued_message_changed(queued_message)

            conn
            |> put_status(:created)
            |> json(%{
              queued_message: ChatQueuedMessagePayload.queued_message(queued_message)
            })

          {:error, :empty_message} ->
            render_steering_error(conn, :unprocessable_entity, :empty_steering)

          {:error, :generation_not_active} ->
            render_steering_error(conn, :conflict, :generation_not_active)

          {:error, reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{
              code: "steering_failed",
              error: "Failed to queue steering: #{inspect(reason)}"
            })
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def retry_last_step(conn, %{"id" => id}) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(id)

      with {:ok, _message} <- fetch_history_mutable_message(message_id, actor) do
        case GenerationSupervisor.retry_last_step(message_id, actor: actor) do
          {:ok, context} ->
            render_retry_generation(conn, context, actor)

          {:error, :not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Message not found"})

          {:error, :assistant_only} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Only assistant messages can be retried."})

          {:error, :invalid_status} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Message must be in error or canceled state."})

          {:error, :no_steps_to_retry} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "No steps to retry."})

          {:error, :invalid_step_request} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Step request payload is unavailable."})

          {:error, %ConfigurationRequiredError{} = error} ->
            ChatAccess.render_error(conn, error)

          {:error, :configuration_not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Configuration not found."})

          {:error, :already_running} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Message generation is already running."})

          {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidChanges{} = error]}} ->
            ChatAccess.render_error(conn, {:validation, Exception.message(error)})

          {:error, reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to retry generation: #{inspect(reason)}"})

          other ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to retry generation: #{inspect(other)}"})
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def retry_from_step(conn, %{"message_id" => message_id, "step_id" => step_id}) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(message_id)
      step_id = String.to_integer(step_id)

      with {:ok, _message} <- fetch_history_mutable_message(message_id, actor) do
        case GenerationSupervisor.retry_from_step(message_id, step_id, actor: actor) do
          {:ok, context} ->
            render_retry_generation(conn, context, actor)

          {:error, :not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Message not found"})

          {:error, :step_not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Step not found"})

          {:error, :assistant_only} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Only assistant messages can be retried."})

          {:error, :invalid_status} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Retry from this step is available after generation stops."})

          {:error, :no_steps_to_retry} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "No steps to retry."})

          {:error, :invalid_step_request} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Step request payload is unavailable."})

          {:error, %ConfigurationRequiredError{} = error} ->
            ChatAccess.render_error(conn, error)

          {:error, :configuration_not_found} ->
            conn
            |> put_status(:not_found)
            |> json(%{error: "Configuration not found."})

          {:error, :already_running} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Message generation is already running."})

          {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidChanges{} = error]}} ->
            ChatAccess.render_error(conn, {:validation, Exception.message(error)})

          {:error, reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to retry generation: #{inspect(reason)}"})

          other ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to retry generation: #{inspect(other)}"})
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(id)

      with {:ok, message} <- fetch_history_mutable_message(message_id, actor) do
        case Threads.delete_message_keep_children(message.chat_id, message_id, actor) do
          {:ok, _meta} ->
            {messages, branch_meta_by_id} = load_branch(message.chat_id, actor)

            json(conn, %{
              branch: serialize_branch(messages, branch_meta_by_id, actor)
            })

          {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidChanges{} = error]}} ->
            ChatAccess.render_error(conn, {:validation, Exception.message(error)})

          {:error, reason} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: "Failed to delete message: #{inspect(reason)}"})
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(id)

      with {:ok, _owned_message} <- fetch_history_mutable_message(message_id, actor) do
        message =
          Ash.get!(ChatMessage, message_id,
            actor: actor,
            load: Loads.message_tree(),
            strict?: true
          )

        if message.status == :generating do
          conn
          |> put_status(:unprocessable_entity)
          |> json(%{error: "Cannot edit a generating message."})
        else
          wanted_types = wanted_item_types(message.role)
          editable_contents = editable_text_contents(message, wanted_types)

          editable_media = editable_media_contents(message, media_item_types(message.role))
          upload_policy = ChatUploadPolicy.load_for_chat(message.chat_id, actor)

          with {:ok, text_updates} <-
                 parse_message_text_update(params, editable_contents, allow_legacy?: true),
               {:ok, media_removals, prepared_uploads} <-
                 parse_message_media_update(params, editable_media),
               {:ok, :updated} <-
                 ChatAttachments.with_prepared_file_ids(
                   message.chat_id,
                   actor,
                   upload_policy,
                   prepared_uploads,
                   fn media_additions ->
                     apply_message_update(
                       message_id,
                       message,
                       actor,
                       text_updates,
                       media_removals,
                       media_additions
                     )
                   end
                 ) do
            {messages, branch_meta_by_id} = load_branch(message.chat_id, actor)

            json(conn, %{
              branch: serialize_branch(messages, branch_meta_by_id, actor)
            })
          else
            {:error, error_message} ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: error_message})
          end
        end
      else
        {:error, error} -> render_access_error(conn, error)
      end
    end
  end

  def step_raw(conn, %{"message_id" => message_id, "step_id" => step_id} = params) do
    kind = Map.get(params, "kind", "both")

    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, message_id} <- ChatParams.resource_id(message_id),
         {:ok, step_id} <- ChatParams.resource_id(step_id),
         {:ok, %ChatMessageStep{chat_message_id: ^message_id} = step} <-
           ChatMessageStep
           |> Ash.Query.filter(id == ^step_id)
           |> Ash.Query.select([:id, :chat_message_id, :sequence, :raw_response])
           |> Ash.read_one(actor: actor),
         :ok <- authorize_inherited_raw_request(step, kind, actor),
         {:ok, raw_request} <- raw_request_for_inspector(step, kind, actor) do
      payload =
        case kind do
          "request" ->
            %{id: step.id, sequence: step.sequence, raw_request: raw_request}

          "response" ->
            %{id: step.id, sequence: step.sequence, raw_response: step.raw_response}

          _ ->
            %{
              id: step.id,
              sequence: step.sequence,
              raw_request: raw_request,
              raw_response: step.raw_response
            }
        end

      json(conn, %{step: payload})
    else
      {:error, %Plug.Conn{} = conn} ->
        conn

      {:error, :forbidden} ->
        ChatAccess.render_error(conn, :forbidden)

      {:error, {:request_unavailable, _reason}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          code: "request_unavailable",
          error: "Stored request could not be reconstructed"
        })

      _other ->
        ChatAccess.render_error(conn, :not_found)
    end
  end

  defp raw_request_for_inspector(_step, "response", _actor), do: {:ok, nil}

  defp raw_request_for_inspector(step, _kind, actor) do
    {:ok, StepRequests.request_for_step!(step.id, actor: actor)}
  rescue
    error -> {:error, {:request_unavailable, error}}
  end

  defp authorize_inherited_raw_request(_step, "response", _actor), do: :ok

  defp authorize_inherited_raw_request(step, _kind, actor) do
    with {:ok, %ChatMessage{} = message} <-
           Ash.get(ChatMessage, step.chat_message_id, actor: actor),
         {:ok, %Chat{} = chat} <- Ash.get(Chat, message.chat_id, actor: actor) do
      # A child's stored request also contains its inherited source. Sharing the
      # child alone must not expose that source via the raw-request inspector.
      if is_nil(chat.fork_task) do
        :ok
      else
        case IntellectualClub.Chat.ForkHistory.prefix(chat, actor) do
          {:ok, _prefix} -> :ok
          {:error, _reason} -> {:error, :forbidden}
        end
      end
    else
      _other -> {:error, :forbidden}
    end
  end

  def content_full(conn, %{"message_id" => message_id, "content_id" => content_id}) do
    with {:ok, actor} <- Helpers.require_actor(conn) do
      message_id = String.to_integer(message_id)
      content_id = String.to_integer(content_id)

      load = [chat_message_item: [chat_message_step: [:chat_message]]]
      content = Ash.get!(ChatMessageContent, content_id, actor: actor, load: load)

      step =
        case Map.get(content, :chat_message_item) do
          %{chat_message_step: chat_message_step} -> chat_message_step
          _other -> nil
        end

      if step && step.chat_message_id == message_id do
        json(conn, %{
          content: %{
            id: content.id,
            kind: Atom.to_string(content.kind),
            content_text: to_string(content.content_text || "")
          }
        })
      else
        conn
        |> put_status(:not_found)
        |> json(%{error: "Content not found"})
      end
    end
  end

  def content_file(conn, %{"message_id" => message_id, "content_id" => content_id}) do
    load = [:file, chat_message_item: [chat_message_step: [:chat_message]]]

    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, message_id} <- ChatParams.resource_id(message_id),
         {:ok, content_id} <- ChatParams.resource_id(content_id),
         {:ok, %ChatMessageContent{} = content} <-
           Ash.get(ChatMessageContent, content_id, actor: actor, load: load),
         %{chat_message_step: %{chat_message_id: ^message_id}} <- content.chat_message_item,
         true <- Media.media_content?(content),
         {:ok, {_content, file, path}} <- ContentFiles.load_path_for_content(content) do
      ImageControllerHelpers.send_file_path(conn, file, path,
        disposition: ImageControllerHelpers.preview_disposition(file.mime_type)
      )
    else
      {:error, %Plug.Conn{} = conn} -> conn
      _other -> conn |> put_status(:not_found) |> json(%{error: "Content not found"})
    end
  end

  defp load_branch(chat_id, actor) when is_integer(chat_id) do
    {messages, branch_meta} =
      Threads.active_branch_with_meta(chat_id, actor, strict?: true)

    branch_meta_by_id = Map.new(branch_meta, fn node -> {node.id, node} end)
    {messages, branch_meta_by_id}
  end

  defp render_retry_generation(conn, context, actor) when is_map(context) do
    {messages, branch_meta_by_id} = load_branch(context.chat_id, actor)

    json(conn, %{
      branch: serialize_branch(messages, branch_meta_by_id, actor),
      generation: %{message_id: context.message_id}
    })
  end

  defp serialize_branch(messages, branch_meta_by_id, actor) do
    ChatBranchPayload.branch(messages, branch_meta_by_id, actor)
  end

  defp wanted_item_types(:user),
    do: [:input, :handoff_request, :handoff_history, :handoff_message]

  defp wanted_item_types(:assistant), do: [:answer, :handoff_summary]
  defp wanted_item_types(_other), do: [:other]

  defp media_item_types(:user),
    do: [:input, :handoff_request, :handoff_history, :handoff_message]

  defp media_item_types(:assistant), do: [:artifact, :handoff_summary]
  defp media_item_types(_other), do: [:other]

  defp editable_text_contents(message, wanted_types)
       when is_map(message) and is_list(wanted_types) do
    steps = Map.get(message, :steps) || []

    steps
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(fn step ->
      items = Map.get(step, :items) || []

      items
      |> Enum.sort_by(&sort_seq/1)
      |> Enum.filter(fn item ->
        Map.get(item, :type) in wanted_types
      end)
    end)
    |> Enum.flat_map(fn item ->
      contents = Map.get(item, :contents) || []

      contents
      |> Enum.filter(&(&1.kind == :text))
      |> Enum.sort_by(&sort_seq/1)
    end)
  end

  defp editable_media_contents(message, wanted_types)
       when is_map(message) and is_list(wanted_types) do
    steps = Map.get(message, :steps) || []

    steps
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(fn step ->
      items = Map.get(step, :items) || []

      items
      |> Enum.sort_by(&sort_seq/1)
      |> Enum.filter(fn item ->
        Map.get(item, :type) in wanted_types
      end)
    end)
    |> Enum.flat_map(fn item ->
      contents = Map.get(item, :contents) || []

      contents
      |> Enum.filter(&(&1.kind == :media))
      |> Enum.sort_by(&sort_seq/1)
    end)
  end

  defp sort_seq(%{sequence: sequence}) when is_integer(sequence), do: sequence
  defp sort_seq(_other), do: 0

  defp parse_message_text_update(params, editable_contents, opts)
       when is_map(params) and is_list(editable_contents) and is_list(opts) do
    allow_legacy? = Keyword.get(opts, :allow_legacy?, false)

    editable_contents =
      editable_contents
      |> Enum.filter(fn content ->
        case Map.get(content, :id) do
          id when is_integer(id) and id > 0 -> true
          _ -> false
        end
      end)

    editable_by_id = Map.new(editable_contents, &{&1.id, &1})
    editable_ids = Map.keys(editable_by_id) |> MapSet.new()

    cond do
      Map.has_key?(params, "contents") ->
        updates =
          params
          |> Map.get("contents")
          |> List.wrap()
          |> Enum.map(&normalize_content_update/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq_by(fn {id, _text} -> id end)

        if updates == [] do
          {:error, "Missing contents update payload."}
        else
          unknown =
            updates
            |> Enum.map(fn {id, _text} -> id end)
            |> Enum.reject(&MapSet.member?(editable_ids, &1))

          if unknown != [] do
            {:error, "Some content ids cannot be edited."}
          else
            {:ok,
             Enum.map(updates, fn {id, text} ->
               {Map.fetch!(editable_by_id, id), text}
             end)}
          end
        end

      Map.has_key?(params, "contents_json") ->
        params
        |> Map.get("contents_json")
        |> decode_json_list()
        |> Enum.map(&normalize_content_update/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(fn {id, _text} -> id end)
        |> case do
          [] ->
            {:error, "Missing contents update payload."}

          updates ->
            unknown =
              updates
              |> Enum.map(fn {id, _text} -> id end)
              |> Enum.reject(&MapSet.member?(editable_ids, &1))

            if unknown != [] do
              {:error, "Some content ids cannot be edited."}
            else
              {:ok,
               Enum.map(updates, fn {id, text} ->
                 {Map.fetch!(editable_by_id, id), text}
               end)}
            end
        end

      allow_legacy? and Map.has_key?(params, "content") ->
        content_text = params |> Map.get("content", "") |> to_string()

        case editable_contents do
          [%ChatMessageContent{} = single] ->
            {:ok, [{single, content_text}]}

          [] ->
            {:error, "No editable text content found for this message."}

          _many ->
            {:error, "This message has multiple text contents; use contents[] payload."}
        end

      true ->
        {:ok, []}
    end
  end

  defp parse_message_media_update(params, editable_media)
       when is_map(params) and is_list(editable_media) do
    editable_media =
      editable_media
      |> Enum.filter(fn content ->
        case Map.get(content, :id) do
          id when is_integer(id) and id > 0 -> true
          _ -> false
        end
      end)

    editable_by_id = Map.new(editable_media, &{&1.id, &1})
    editable_ids = Map.keys(editable_by_id) |> MapSet.new()

    remove_ids =
      params
      |> media_removal_ids_param()
      |> Enum.map(&Helpers.parse_optional_integer/1)
      |> Enum.filter(&(is_integer(&1) and &1 > 0))
      |> Enum.uniq()

    with {:ok, prepared_uploads} <- ChatAttachments.parse_prepared_uploads(params),
         [] <-
           Enum.reject(remove_ids, fn id ->
             MapSet.member?(editable_ids, id)
           end) do
      removals = Enum.map(remove_ids, &Map.fetch!(editable_by_id, &1))
      {:ok, removals, prepared_uploads}
    else
      unknown when is_list(unknown) and unknown != [] ->
        {:error, "Some attachments cannot be edited."}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end

  defp normalize_content_update(%{} = raw) do
    id =
      raw
      |> Map.get("id")
      |> Helpers.parse_optional_integer()

    text =
      raw
      |> Map.get("content_text", Map.get(raw, "text", ""))
      |> to_string()

    if is_integer(id) and id > 0 do
      {id, text}
    else
      nil
    end
  end

  defp normalize_content_update(_other), do: nil

  defp media_removal_ids_param(params) when is_map(params) do
    cond do
      Map.has_key?(params, "remove_content_ids") ->
        List.wrap(Map.get(params, "remove_content_ids"))

      Map.has_key?(params, "remove_content_ids_json") ->
        params
        |> Map.get("remove_content_ids_json")
        |> decode_json_list()

      true ->
        []
    end
  end

  defp decode_json_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, list} when is_list(list) -> list
      _other -> []
    end
  end

  defp decode_json_list(value) when is_list(value), do: value
  defp decode_json_list(_other), do: []

  defp ensure_media_item!(%ChatMessage{} = message, actor) do
    item_types = media_item_types(message.role)
    item_type = List.first(item_types) || :other
    steps = (message.steps || []) |> Enum.sort_by(&sort_seq/1)

    step =
      List.last(steps) ||
        create_message_step!(message.id, Enum.max([0 | Enum.map(steps, &sort_seq/1)]) + 1, actor)

    existing_item =
      (step.items || [])
      |> Enum.sort_by(&sort_seq/1)
      |> Enum.find(fn item -> Map.get(item, :type) in item_types end)

    existing_item ||
      create_message_item!(
        step.id,
        Enum.max([0 | Enum.map(step.items || [], &sort_seq/1)]) + 1,
        item_type,
        actor
      )
  end

  defp create_message_step!(message_id, sequence, actor) do
    ChatMessageStep
    |> Ash.Changeset.for_create(:create, %{chat_message_id: message_id, sequence: sequence},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp create_message_item!(step_id, sequence, type, actor) do
    ChatMessageItem
    |> Ash.Changeset.for_create(
      :create,
      %{chat_message_step_id: step_id, sequence: sequence, type: type},
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp next_content_sequence(item) when is_map(item) do
    item
    |> Map.get(:contents)
    |> case do
      contents when is_list(contents) -> contents
      _other -> []
    end
    |> Enum.map(&sort_seq/1)
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp apply_message_update(
         message_id,
         %ChatMessage{} = message,
         actor,
         text_updates,
         media_removals,
         media_additions
       ) do
    Enum.each(text_updates, fn {content, text} ->
      content
      |> Ash.Changeset.for_update(:update, %{content_text: text}, actor: actor)
      |> Ash.update!(actor: actor)
    end)

    Enum.each(media_removals, fn content ->
      Ash.destroy!(content, actor: actor)
    end)

    if media_additions != [] do
      target_item = ensure_media_item!(message, actor)
      next_sequence = next_content_sequence(target_item)

      Enum.with_index(media_additions, next_sequence)
      |> Enum.each(fn {file_id, sequence} ->
        ChatMessageContent
        |> Ash.Changeset.for_create(
          :create,
          %{
            chat_message_item_id: target_item.id,
            sequence: sequence,
            kind: :media,
            file_id: file_id
          },
          actor: actor
        )
        |> Ash.create!(actor: actor)
      end)
    end

    message =
      Ash.get!(ChatMessage, message_id,
        actor: actor,
        load: Loads.message_tree(),
        strict?: true
      )

    token_count =
      message
      |> message_primary_text()
      |> TokenCounter.estimate()

    _message =
      message
      |> Ash.Changeset.for_update(:update_token_count, %{token_count: token_count}, actor: actor)
      |> Ash.update!(actor: actor)

    {:ok, :updated}
  end

  defp message_primary_text(%ChatMessage{} = message) do
    wanted_types = wanted_item_types(message.role)
    steps = message.steps || []

    steps
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(fn step ->
      items = Map.get(step, :items) || []
      Enum.sort_by(items, &sort_seq/1)
    end)
    |> Enum.filter(fn item -> Map.get(item, :type) in wanted_types end)
    |> Enum.map(&item_text/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp message_primary_text(_other), do: ""

  defp item_text(item) do
    contents = Map.get(item, :contents) || []

    contents
    |> Enum.filter(&(&1.kind == :text))
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.map(fn content -> to_string(Map.get(content, :content_text) || "") end)
    |> Enum.join("")
  end

  defp decode_runtime_cursor(value) when is_binary(value) and byte_size(value) <= 2048 do
    case Jason.decode(value) do
      {:ok, cursor} when is_map(cursor) ->
        Map.take(
          cursor,
          ~w(epoch step sequence structure item content id generation offset retired)
        )

      _ ->
        %{}
    end
  end

  defp decode_runtime_cursor(_), do: %{}

  defp runtime_for_cursor(%ChatMessage{status: :generating, id: id}, cursor),
    do: GenerationSupervisor.poll_generation(id, cursor, protocol: :cursor)

  defp runtime_for_cursor(_message, _cursor), do: :not_found

  defp runtime_for_message(%ChatMessage{status: :generating, id: id}),
    do: GenerationSupervisor.poll_generation(id)

  defp runtime_for_message(_message), do: :not_found

  # Only confirmed absence allows recovery. A timeout, missing snapshot or remote
  # node failure is busy; neither that path nor recovery errors cancel a worker.
  defp maybe_recover_absent(:not_found, %{status: :generating} = message, actor) do
    if actor_owns_message?(message, actor) do
      case GenerationSupervisor.resume_orphaned_message(message.id, actor: actor) do
        {:ok, _context} ->
          GenerationSupervisor.poll_generation(message.id)

        {:error, :already_running} ->
          GenerationSupervisor.poll_generation(message.id)

        {:error, reason} ->
          Logger.warning("Poll recovery deferred message_id=#{message.id}: #{inspect(reason)}")
          :not_found
      end
    else
      :not_found
    end
  end

  defp maybe_recover_absent(runtime, _message, _actor), do: runtime

  defp active_generation_message_id(chat_id, actor) when is_integer(chat_id) do
    case Ash.get(Chat, chat_id, actor: actor, load: [:last_message]) do
      {:ok, %Chat{} = chat} -> Revisions.active_generation_message_id(chat)
      {:ok, nil} -> nil
      {:error, _error} -> nil
    end
  end

  defp parse_working_step_id(nil), do: {:ok, nil}
  defp parse_working_step_id(""), do: {:ok, nil}
  defp parse_working_step_id("latest"), do: {:ok, nil}
  defp parse_working_step_id(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_working_step_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {step_id, ""} when step_id > 0 -> {:ok, step_id}
      _other -> {:error, :invalid_step_id}
    end
  end

  defp parse_working_step_id(_value), do: {:error, :invalid_step_id}

  defp fetch_history_mutable_message(message_id, actor) do
    with {:ok, message} <- fetch_owned_message(message_id, actor),
         {:ok, chat} <- ChatAccess.fetch_owned_chat(message.chat_id, actor),
         :ok <- ChatAccess.ensure_history_mutable(chat) do
      {:ok, message}
    end
  end

  defp fetch_owned_message(message_id, actor) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{owner_id: owner_id} = message} when owner_id == actor.id ->
        {:ok, message}

      {:ok, %ChatMessage{}} ->
        {:error, :forbidden}

      {:ok, nil} ->
        {:error, :not_found}

      {:error, %Ash.Error.Query.NotFound{}} ->
        {:error, :not_found}

      {:error, %Ash.Error.Forbidden{}} ->
        {:error, :forbidden}

      {:error, error} ->
        {:error, error}
    end
  end

  defp actor_owns_message?(%ChatMessage{owner_id: owner_id}, %{id: actor_id}),
    do: is_integer(owner_id) and owner_id == actor_id

  defp actor_owns_message?(_message, _actor), do: false

  defp notify_queued_message_changed(%{kind: :steer, target_generation_message_id: message_id})
       when is_integer(message_id) do
    GenerationSupervisor.queue_changed(message_id)
    :ok
  end

  defp notify_queued_message_changed(%{kind: :follow_up, chat_id: chat_id})
       when is_integer(chat_id) do
    QueueDispatcher.kick(chat_id)
    :ok
  end

  defp notify_queued_message_changed(_queued_message), do: :ok

  defp render_access_error(conn, :fork_history_read_only),
    do: ChatAccess.render_error(conn, :fork_history_read_only)

  defp render_access_error(conn, :forbidden) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "Forbidden"})
  end

  defp render_access_error(conn, :not_found) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "Message not found"})
  end

  defp render_access_error(conn, %Ash.Error.Forbidden{}) do
    render_access_error(conn, :forbidden)
  end

  defp render_access_error(conn, %Ash.Error.Query.NotFound{}) do
    render_access_error(conn, :not_found)
  end

  defp render_access_error(conn, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}) do
    render_access_error(conn, :not_found)
  end

  defp render_access_error(conn, error) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: Exception.message(error)})
  end

  defp render_steering_error(conn, status, code) when is_atom(code) do
    conn
    |> put_status(status)
    |> json(%{code: Atom.to_string(code), error: steering_error_message(code)})
  end

  defp steering_error_message(:empty_steering), do: "Steering content must not be empty."
  defp steering_error_message(:generation_not_active), do: "Generation is not active."
end
