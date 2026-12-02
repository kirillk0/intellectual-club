defmodule IntellectualClub.Generation.Context do
  @moduledoc """
  Builds a self-contained context for generation.

  This module builds the prompt and retry context boundary for generation using
  Ash resources and queries.
  """

  alias IntellectualClub.Accounts.UserKnowledgeBlock
  alias IntellectualClub.Chat.{BindingOverrides, BotBindings}
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatKnowledgeBlock
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.Relations
  alias IntellectualClub.Chat.Threads
  alias IntellectualClub.Chat.ForkHistory
  alias IntellectualClub.Generation.Context.{Preparation, StalePreparationError}
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Generation.Persistence
  alias IntellectualClub.Generation.StepRequests
  alias IntellectualClub.Generation.RequestPayload
  alias IntellectualClub.Generation.SystemPrompt
  alias IntellectualClub.Llm.LlmConfiguration
  alias IntellectualClub.Llm.LlmConfigurationKnowledgeBlock
  alias IntellectualClub.Llm.Providers.Common.Registry, as: ProviderRegistry
  alias IntellectualClub.Tools.BindingResolver
  alias IntellectualClub.Tools.Drivers.NativeKnowledgeLibrary

  require Ash.Query

  @turn_aborted_user_interrupt_reason "The user interrupted the previous turn on purpose"
  @turn_aborted_error_reason "The move was interrupted due to an error."

  @derive {Inspect,
           except: [:provider_api_key, :provider_oauth_refresh_token, :provider_custom_headers]}
  defstruct [
    :owner_id,
    :chat_id,
    :conversation_affinity_id,
    :bot_id,
    :message_id,
    :parent_message_id,
    :step_id,
    :llm_configuration_id,
    :history_mode,
    :history,
    :system_prompt,
    :provider_id,
    :provider_type,
    :provider_base_url,
    :provider_custom_headers,
    :provider_api_key,
    :provider_auth_method,
    :provider_oauth_refresh_token,
    :adapter_module,
    :model_name,
    :parameters,
    :timeout_ms,
    :context_length,
    :cold_input_price_per_million_tokens,
    :cached_input_price_per_million_tokens,
    :output_price_per_million_tokens,
    :supports_image_input,
    :fix_role_alteration,
    :messages,
    :request_payload,
    :request_images,
    :chunk_delay_ms,
    :tools_payload,
    :tool_instances_by_alias,
    :available_file_external_ids,
    :available_secret_binding_external_ids,
    :max_tool_rounds,
    :context_soft_limit_percent,
    :cache_control_enabled,
    :history_length,
    :initial_step_sequence,
    :initial_step_status,
    :initial_resume_mode,
    :completion_effect,
    # Set by the supervisor for a manual retry by the user: a new run of the
    # message rather than the continuation of an interrupted one.
    manual_retry?: false
  ]

  def authorize_chat!(chat_id, actor) do
    _chat = Ash.get!(Chat, chat_id, actor: actor)
    :ok
  end

  @doc """
  Builds a side-effect-free snapshot of the prompt blocks and rendered system prompt.
  """
  def prompt_snapshot!(chat_or_id, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    chat = load_prompt_snapshot_chat!(chat_or_id, actor)

    overrides =
      Keyword.get_lazy(opts, :binding_overrides, fn -> BindingOverrides.for_chat(chat, actor) end)

    prompt_sources = load_prompt_sources(chat, chat.llm_configuration_id, actor, overrides)
    prompt_blocks = ordered_prompt_blocks(prompt_sources)

    tool_resolution =
      Keyword.get_lazy(opts, :tool_resolution, fn ->
        BindingResolver.resolve_for_chat(chat, actor, overrides)
      end)

    system_prompt =
      SystemPrompt.build(
        prompt_blocks: Enum.map(prompt_blocks, & &1.knowledge_block),
        tool_context: Map.get(tool_resolution, :tool_context, "")
      )

    %{
      prompt_sources: prompt_sources,
      prompt_blocks: prompt_blocks,
      system_prompt: system_prompt,
      available_file_external_ids: available_file_external_ids(prompt_blocks, tool_resolution),
      available_secret_binding_external_ids: available_secret_binding_external_ids(prompt_blocks)
    }
  end

  @doc """
  Builds the model-visible active branch history without creating generation records.
  """
  def history_for_generation!(chat_or_id, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    chat = load_history_chat!(chat_or_id, actor)

    target_parent_id = generation_parent_id(opts, chat)

    source_branch = effective_history_branch!(chat, target_parent_id, actor)

    source_branch
    |> History.after_compaction()
    |> history_branch_for_generation()
    |> History.for_mode(history_mode_for_chat(chat), chat.llm_configuration_id)
    |> Enum.map(fn message ->
      %{
        role: history_message_role(message),
        content: project_history_message_text(message)
      }
    end)
  end

  @doc "Replaces model history while retaining the turn's original immutable request envelope."
  def build_compaction_request(context, history) when is_map(context) and is_list(history) do
    actor = %{id: context.owner_id}

    first_step =
      ChatMessageStep
      |> Ash.Query.filter(chat_message_id == ^context.message_id)
      |> Ash.Query.sort(sequence: :asc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)

    if is_nil(first_step), do: raise(ArgumentError, "Generation has no pinned request")

    pinned = StepRequests.request_for_step!(first_step.id, actor: actor)
    adapter = context.adapter_module
    snapshot = adapter.request_snapshot(pinned)

    initial =
      context
      |> Map.take([
        :supports_image_input,
        :provider_type,
        :chat_id,
        :owner_id,
        :conversation_affinity_id
      ])
      |> Map.merge(%{
        history: history,
        system_prompt: snapshot.system_prompt,
        model_name: RequestPayload.model_name(pinned, context.model_name),
        parameters: %{},
        tools: [],
        cache_control_enabled: not is_nil(Map.get(snapshot, :history_length))
      })
      |> adapter.build_initial_request()

    # A recovered turn may resolve changed tool bindings, and the last request
    # may temporarily expose only handoff. Neither is the pinned tool contract.
    # Keep provider-native/hosted tools and every request option from the first
    # request; rebuild only canonical model input and discard remote prefixes.
    request =
      pinned
      |> Map.drop(["previous_response_id", "previous_interaction_id"])
      |> Map.merge(Map.take(initial.raw_request, ["input", "messages"]))

    %{raw_request: request, request_snapshot: adapter.request_snapshot(request)}
  end

  def prepare_retry(message_id, opts \\ []) when is_integer(message_id) and is_list(opts) do
    actor = Keyword.get(opts, :actor)

    allowed_statuses =
      opts
      |> Keyword.get(:allowed_statuses, [:error, :canceled])
      |> normalize_allowed_statuses()

    with {:ok, message} <- load_retry_message(message_id, actor),
         :ok <- validate_retry_message(message, allowed_statuses),
         {:ok, retry_step} <- load_retry_step(message, opts),
         {:ok, request_payload} <- retry_request_payload(retry_step.id, actor),
         {:ok, chat} <- load_retry_chat(message),
         {:ok, llm_configuration} <- resolve_retry_configuration(message, chat, actor) do
      overrides = BindingOverrides.for_chat(chat, actor)
      tool_resolution = BindingResolver.resolve_for_chat(chat, actor, overrides)
      tool_instances_by_alias = tool_resolution.tool_instances_by_alias

      tools_payload =
        maybe_disable_tools_for_retry(request_payload, tool_resolution.tools_payload)

      # Retries and recovery keep the generation's pinned configuration even when
      # the chat selector has moved on, so prompt-block grants must follow it too.
      configuration_id = llm_configuration && llm_configuration.id

      prompt_blocks =
        chat |> load_prompt_sources(configuration_id, actor, overrides) |> ordered_prompt_blocks()

      available_file_external_ids = available_file_external_ids(prompt_blocks, tool_resolution)
      available_secret_binding_external_ids = available_secret_binding_external_ids(prompt_blocks)

      provider = llm_configuration && Map.get(llm_configuration, :provider)

      provider_id =
        case provider do
          %{} = value -> Map.get(value, :id)
          _other -> nil
        end

      provider_base_url =
        case provider do
          %{} = value -> Map.get(value, :base_url)
          _other -> nil
        end

      provider_api_key =
        case provider do
          %{} = value -> Map.get(value, :api_key)
          _other -> nil
        end

      provider_auth_method =
        case provider do
          %{} = value -> Map.get(value, :auth_method)
          _other -> nil
        end

      provider_oauth_refresh_token =
        case provider do
          %{} = value -> Map.get(value, :oauth_refresh_token)
          _other -> nil
        end

      provider_type = provider_type_for_configuration(llm_configuration)
      adapter_module = ProviderRegistry.fetch_or_missing(provider_type)
      request_snapshot = adapter_module.request_snapshot(request_payload)

      cache_control_enabled =
        adapter_module.supports_cache_control?() and
          ash_boolean_true?(llm_configuration && llm_configuration.supports_cache_control) and
          is_integer(Map.get(request_snapshot, :history_length))

      context = %__MODULE__{
        owner_id: actor && actor.id,
        chat_id: chat.id,
        conversation_affinity_id: Relations.lineage_root_id(chat, actor),
        bot_id: chat.bot_id,
        message_id: message.id,
        parent_message_id: message.parent_id,
        step_id: retry_step.id,
        llm_configuration_id: llm_configuration && llm_configuration.id,
        history_mode: history_mode_for_chat(chat),
        history: [],
        system_prompt: request_snapshot.system_prompt,
        provider_id: provider_id,
        provider_type: provider_type,
        provider_base_url: provider_base_url,
        provider_custom_headers: custom_headers(provider),
        provider_api_key: provider_api_key,
        provider_auth_method: provider_auth_method,
        provider_oauth_refresh_token: provider_oauth_refresh_token,
        adapter_module: adapter_module,
        model_name: payload_model_name(request_payload, llm_configuration),
        parameters: payload_parameters(request_payload, llm_configuration),
        timeout_ms: configuration_timeout_ms(llm_configuration),
        context_length: configuration_context_length(llm_configuration),
        cold_input_price_per_million_tokens:
          configuration_price(llm_configuration, :cold_input_price_per_million_tokens),
        cached_input_price_per_million_tokens:
          configuration_price(llm_configuration, :cached_input_price_per_million_tokens),
        output_price_per_million_tokens:
          configuration_price(llm_configuration, :output_price_per_million_tokens),
        supports_image_input:
          ash_boolean_true?(llm_configuration && llm_configuration.supports_image_input),
        fix_role_alteration:
          ash_boolean_true?(llm_configuration && llm_configuration.fix_role_alteration),
        messages: request_snapshot.model_input,
        request_payload: request_payload,
        tools_payload: tools_payload,
        tool_instances_by_alias: tool_instances_by_alias,
        available_file_external_ids: available_file_external_ids,
        available_secret_binding_external_ids: available_secret_binding_external_ids,
        max_tool_rounds: max_tool_rounds_for_chat(chat),
        context_soft_limit_percent: context_soft_limit_percent_for_chat(chat),
        cache_control_enabled: cache_control_enabled,
        history_length: Map.get(request_snapshot, :history_length),
        initial_step_sequence: retry_step.sequence,
        initial_step_status: retry_step.status,
        completion_effect: retry_completion_effect(message, actor),
        chunk_delay_ms:
          Keyword.get(
            opts,
            :chunk_delay_ms,
            Application.get_env(:intellectual_club, :demo_chunk_delay_ms, 40)
          )
      }

      {:ok, context}
    end
  end

  def build_prepared!(chat_id, message_id, step_id, raw_request, opts \\ [])
      when is_integer(chat_id) and is_integer(message_id) and is_integer(step_id) and
             is_list(opts) do
    actor = Keyword.get(opts, :actor)
    request_payload = RequestPayload.stringify_keys(raw_request || %{})

    chat =
      Ash.get!(Chat, chat_id,
        actor: actor,
        load: [:bot, :last_message, llm_configuration: [:provider]]
      )

    message =
      Ash.get!(ChatMessage, message_id,
        actor: actor,
        load: [llm_configuration: [:provider]]
      )

    step =
      ChatMessageStep
      |> Ash.Query.filter(id == ^step_id and chat_message_id == ^message_id)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)

    unless message.chat_id == chat.id and not is_nil(step) do
      raise ArgumentError, "Prepared generation does not belong to the chat"
    end

    llm_configuration =
      case resolve_retry_configuration(message, chat, actor) do
        {:ok, configuration} ->
          configuration

        {:error, reason} ->
          raise "Failed to resolve prepared generation configuration: #{inspect(reason)}"
      end

    overrides = BindingOverrides.for_chat(chat, actor)
    tool_resolution = BindingResolver.resolve_for_chat(chat, actor, overrides)
    provider = llm_configuration && Map.get(llm_configuration, :provider)
    provider_type = provider_type_for_configuration(llm_configuration)
    adapter_module = ProviderRegistry.fetch_or_missing(provider_type)
    request_snapshot = adapter_module.request_snapshot(request_payload)

    cache_control_enabled =
      adapter_module.supports_cache_control?() and
        ash_boolean_true?(llm_configuration && llm_configuration.supports_cache_control) and
        is_integer(Map.get(request_snapshot, :history_length))

    available_file_external_ids =
      case Keyword.get(opts, :available_file_external_ids) do
        value when is_list(value) ->
          value
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        _other ->
          available_file_external_ids_for_chat(
            chat,
            llm_configuration && llm_configuration.id,
            actor,
            tool_resolution,
            overrides
          )
      end

    available_secret_binding_external_ids =
      case Keyword.get(opts, :available_secret_binding_external_ids) do
        value when is_list(value) ->
          value
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        _other ->
          available_secret_binding_external_ids_for_chat(
            chat,
            llm_configuration && llm_configuration.id,
            actor,
            overrides
          )
      end

    %__MODULE__{
      owner_id: actor && actor.id,
      chat_id: chat.id,
      conversation_affinity_id: Relations.lineage_root_id(chat, actor),
      bot_id: chat.bot_id,
      message_id: message.id,
      parent_message_id: message.parent_id,
      step_id: step.id,
      llm_configuration_id: llm_configuration && llm_configuration.id,
      history_mode: :prepared_raw,
      history: [],
      system_prompt: Map.get(request_snapshot, :system_prompt) || "",
      provider_id: provider && Map.get(provider, :id),
      provider_type: provider_type,
      provider_base_url: provider && Map.get(provider, :base_url),
      provider_custom_headers: custom_headers(provider),
      provider_api_key: provider && Map.get(provider, :api_key),
      provider_auth_method: provider && Map.get(provider, :auth_method),
      provider_oauth_refresh_token: provider && Map.get(provider, :oauth_refresh_token),
      adapter_module: adapter_module,
      model_name: payload_model_name(request_payload, llm_configuration),
      parameters: payload_parameters(request_payload, llm_configuration),
      timeout_ms: configuration_timeout_ms(llm_configuration),
      context_length: configuration_context_length(llm_configuration),
      cold_input_price_per_million_tokens:
        configuration_price(llm_configuration, :cold_input_price_per_million_tokens),
      cached_input_price_per_million_tokens:
        configuration_price(llm_configuration, :cached_input_price_per_million_tokens),
      output_price_per_million_tokens:
        configuration_price(llm_configuration, :output_price_per_million_tokens),
      supports_image_input:
        ash_boolean_true?(llm_configuration && Map.get(llm_configuration, :supports_image_input)),
      fix_role_alteration:
        ash_boolean_true?(llm_configuration && Map.get(llm_configuration, :fix_role_alteration)),
      messages: Map.get(request_snapshot, :model_input, []),
      request_payload: request_payload,
      tools_payload: RequestPayload.tools(request_payload),
      tool_instances_by_alias: tool_resolution.tool_instances_by_alias,
      available_file_external_ids: available_file_external_ids,
      available_secret_binding_external_ids: available_secret_binding_external_ids,
      max_tool_rounds: max_tool_rounds_for_chat(chat),
      context_soft_limit_percent: context_soft_limit_percent_for_chat(chat),
      cache_control_enabled: cache_control_enabled,
      history_length: Map.get(request_snapshot, :history_length),
      initial_step_sequence: step.sequence,
      initial_step_status: step.status,
      completion_effect: Keyword.get(opts, :completion_effect),
      chunk_delay_ms:
        Keyword.get(
          opts,
          :chunk_delay_ms,
          Application.get_env(:intellectual_club, :demo_chunk_delay_ms, 40)
        )
    }
  end

  @doc """
  Prepares an authorized request without creating messages, steps or image pins.

  Content and settings are read best-effort and may become stale before publication.
  Only publication identity and branch state are revalidated. Existing transactions
  and native images use the protected build! fallback; text-only pending user
  contents are supported for queue orchestration.
  """
  def prepare(chat_id, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    with :ok <- validate_pending_user(opts),
         false <- Ash.DataLayer.in_transaction?(Chat),
         {:ok, chat} <- preparation_chat(chat_id, actor) do
      context = build_draft!(chat, opts)

      if native_image_marker?(context.request_payload) do
        {:fallback, :native_request_images}
      else
        preparation = %Preparation{
          context: context,
          actor_id: actor.id,
          chat_id: chat.id,
          parent_id: context.parent_message_id,
          last_message_id: chat.last_message_id,
          intent: publication_intent(opts),
          opts: opts
        }

        :telemetry.execute([:intellectual_club, :generation, :context, :prepared], %{}, %{
          chat_id: chat_id
        })

        {:ok, preparation}
      end
    else
      true -> {:fallback, :existing_transaction}
      result -> result
    end
  rescue
    _error in Ash.Error.Forbidden -> {:error, :forbidden}
    exception -> {:error, exception}
  end

  defp preparation_chat(chat_id, %{id: actor_id} = actor) when is_integer(actor_id) do
    chat = load_draft_chat!(chat_id, actor)
    if chat.owner_id == actor_id, do: {:ok, chat}, else: {:error, :forbidden}
  end

  defp preparation_chat(_chat_id, _actor), do: {:error, :forbidden}

  @doc "Publishes a prepared request after authorization and branch-state validation."
  def publish!(%Preparation{} = preparation, opts \\ []) do
    actor = Keyword.get(opts, :actor)

    publication_transaction!(fn ->
      chat = lock_owned_chat!(preparation.chat_id, actor)

      if actor.id != preparation.actor_id or
           preparation.context.owner_id != actor.id or
           preparation.context.chat_id != preparation.chat_id or
           preparation.context.parent_message_id != preparation.parent_id do
        raise ArgumentError, "Generation preparation identity mismatch"
      end

      if chat.last_message_id != preparation.last_message_id or
           publication_intent(preparation.opts) != preparation.intent or
           preparation.parent_id != generation_parent_id(preparation.opts, chat) do
        raise StalePreparationError, chat_id: preparation.chat_id
      end

      validate_prepared_parent!(preparation, actor)

      parent_id =
        create_pending_user!(preparation.chat_id, preparation.parent_id, preparation.opts, actor)

      persist_initial_generation!(preparation.context, parent_id, actor, preparation.opts)
    end)
  end

  defp publication_intent(opts) do
    opts
    |> Keyword.take([
      :parent_id,
      :pending_user_contents,
      :tools_payload_override,
      :completion_effect,
      :chunk_delay_ms,
      :lifecycle_parent_message_id,
      :source_tool_call_item_id
    ])
    |> Map.new()
  end

  defp validate_prepared_parent!(%Preparation{parent_id: nil}, _actor), do: :ok

  defp validate_prepared_parent!(preparation, actor) do
    parent =
      ChatMessage
      |> Ash.Query.filter(id == ^preparation.parent_id and chat_id == ^preparation.chat_id)
      |> Ash.Query.select([:id])
      |> Ash.read_one!(actor: actor, authorize?: true)

    if is_nil(parent), do: raise(StalePreparationError, chat_id: preparation.chat_id)
    :ok
  end

  @doc "Builds and atomically publishes a generation; existing transactional callers remain valid."
  def build!(chat_id, opts \\ []) do
    if Ash.DataLayer.in_transaction?(Chat),
      do: build_locked!(chat_id, opts),
      else: build_with_retries!(chat_id, opts, 2)
  end

  defp build_with_retries!(chat_id, opts, attempts) do
    case prepare(chat_id, opts) do
      {:ok, preparation} ->
        publish!(preparation, actor: Keyword.get(opts, :actor))

      {:fallback, _reason} ->
        build_locked!(chat_id, opts)

      {:error, %StalePreparationError{}} when attempts > 0 ->
        build_with_retries!(chat_id, opts, attempts - 1)

      {:error, %StalePreparationError{}} ->
        build_locked!(chat_id, opts)

      {:error, reason} ->
        raise_preparation_error(reason)
    end
  rescue
    _error in StalePreparationError ->
      if attempts > 0,
        do: build_with_retries!(chat_id, opts, attempts - 1),
        else: build_locked!(chat_id, opts)
  end

  defp build_locked!(chat_id, opts) do
    actor = Keyword.get(opts, :actor)

    publication_transaction!(fn ->
      chat = lock_owned_chat!(chat_id, actor)
      parent_id = create_pending_user!(chat_id, generation_parent_id(opts, chat), opts, actor)

      draft_opts =
        opts |> Keyword.delete(:pending_user_contents) |> Keyword.put(:parent_id, parent_id)

      persist_initial_generation!(build_draft!(chat_id, draft_opts), parent_id, actor, opts)
    end)
  end

  defp publication_transaction!(fun) do
    case Ash.transaction(
           [
             Chat,
             ChatMessage,
             ChatMessageStep,
             ChatMessageItem,
             IntellectualClub.Chat.ChatMessageContent
           ],
           fun
         ) do
      {:ok, result} -> result
      {:error, reason} -> raise_preparation_error(reason)
    end
  end

  defp lock_owned_chat!(chat_id, actor) do
    chat =
      Chat
      |> Ash.Query.filter(id == ^chat_id)
      |> Ash.Query.lock("FOR NO KEY UPDATE")
      |> Ash.read_one!(actor: actor, authorize?: true)

    if is_nil(chat) or is_nil(actor) or chat.owner_id != Map.get(actor, :id) do
      raise ArgumentError, "Generation requires the chat owner"
    end

    chat
  end

  defp raise_preparation_error(%{__exception__: true} = error), do: raise(error)

  defp raise_preparation_error(reason),
    do: raise("Failed to prepare generation: #{inspect(reason)}")

  defp validate_pending_user(opts) do
    case Keyword.fetch(opts, :pending_user_contents) do
      :error ->
        :ok

      {:ok, [_ | _] = contents} ->
        cond do
          not Enum.all?(
            contents,
            &match?(%{kind: :text, content_text: text} when is_binary(text), &1)
          ) ->
            {:fallback, :pending_user_media}

          Threads.normalize_content_specs(contents) == [] ->
            {:error, :invalid_pending_user_contents}

          true ->
            :ok
        end

      _other ->
        {:error, :invalid_pending_user_contents}
    end
  end

  defp append_pending_user(branch, opts) do
    case Keyword.fetch(opts, :pending_user_contents) do
      :error ->
        branch

      {:ok, contents} ->
        branch ++
          [
            %{
              role: :user,
              status: :done,
              steps: [
                %{
                  sequence: 1,
                  status: :done,
                  items: [
                    %{
                      sequence: 1,
                      type: :input,
                      contents: Threads.normalize_content_specs(contents)
                    }
                  ]
                }
              ]
            }
          ]
    end
  end

  defp maybe_put_private_id(attrs, key, value) when is_integer(value) and value > 0 do
    Map.put(attrs, key, value)
  end

  defp maybe_put_private_id(attrs, _key, _value), do: attrs

  defp create_pending_user!(chat_id, parent_id, opts, actor) do
    case Keyword.fetch(opts, :pending_user_contents) do
      :error ->
        parent_id

      {:ok, contents} ->
        message =
          ChatMessage
          |> Ash.Changeset.for_create(
            :add_user_message_with_contents,
            %{
              chat_id: chat_id,
              parent_id: parent_id,
              contents: contents,
              use_active_leaf_parent: false
            },
            actor: actor
          )
          |> Ash.create!(actor: actor)

        message.id
    end
  end

  defp native_image_marker?(%{} = value) do
    Map.has_key?(value, "$intellectual_club_file") or
      Enum.any?(Map.values(value), &native_image_marker?/1)
  end

  defp native_image_marker?(value) when is_list(value),
    do: Enum.any?(value, &native_image_marker?/1)

  defp native_image_marker?(_value), do: false

  defp load_draft_chat!(chat_id, actor) do
    Ash.get!(Chat, chat_id,
      actor: actor,
      authorize?: true,
      load: [:bot, :last_message, llm_configuration: [:provider]]
    )
  end

  defp build_draft!(chat_id, opts) when is_integer(chat_id) do
    chat_id
    |> load_draft_chat!(Keyword.get(opts, :actor))
    |> build_draft!(opts)
  end

  defp build_draft!(%Chat{} = chat, opts) do
    chat_id = chat.id
    actor = Keyword.get(opts, :actor)

    owner_id = actor && actor.id
    conversation_affinity_id = Relations.lineage_root_id(chat, actor)

    target_parent_id = generation_parent_id(opts, chat)

    source_branch = effective_history_branch!(chat, target_parent_id, actor)
    source_branch = append_pending_user(source_branch, opts)

    history_mode = history_mode_for_chat(chat)

    history =
      source_branch
      |> History.after_compaction()
      |> history_branch_for_generation()
      |> History.for_mode(history_mode, chat.llm_configuration_id)

    fix_role_alteration =
      ash_boolean_true?(
        chat.llm_configuration && Map.get(chat.llm_configuration, :fix_role_alteration)
      )

    history =
      if fix_role_alteration do
        History.fix_role_alteration(history)
      else
        history
      end

    history_entries =
      Enum.map(history, fn message ->
        %{
          role: history_message_role(message),
          content: project_history_message_text(message)
        }
      end)

    overrides = BindingOverrides.for_chat(chat, actor)
    tool_resolution = BindingResolver.resolve_for_chat(chat, actor, overrides)
    tools_payload = generation_tools_payload(tool_resolution, opts)
    tool_instances_by_alias = tool_resolution.tool_instances_by_alias

    prompt_snapshot =
      prompt_snapshot!(chat,
        actor: actor,
        tool_resolution: tool_resolution,
        binding_overrides: overrides
      )

    system_prompt = prompt_snapshot.system_prompt
    available_file_external_ids = prompt_snapshot.available_file_external_ids

    available_secret_binding_external_ids =
      prompt_snapshot.available_secret_binding_external_ids

    supports_image_input =
      ash_boolean_true?(
        chat.llm_configuration && Map.get(chat.llm_configuration, :supports_image_input)
      )

    {provider_id, provider_type, provider_base_url, provider_api_key, provider_auth_method,
     provider_oauth_refresh_token, model_name, parameters, timeout_ms, request_payload, messages,
     cache_control_enabled, history_length, adapter_module} =
      case chat.llm_configuration do
        nil ->
          provider_type = "demo"
          adapter_module = ProviderRegistry.fetch_or_missing(provider_type)

          initial_request =
            adapter_module.build_initial_request(%{
              history: history,
              system_prompt: system_prompt,
              model_name: nil,
              parameters: %{},
              tools: tools_payload,
              supports_image_input: supports_image_input,
              provider_type: provider_type,
              chat_id: chat_id,
              owner_id: owner_id,
              conversation_affinity_id: conversation_affinity_id,
              cache_control_enabled: false
            })

          {nil, provider_type, nil, nil, nil, nil, nil, %{}, nil, initial_request.raw_request,
           initial_request.request_snapshot.model_input, false, nil, adapter_module}

        configuration ->
          provider = configuration.provider

          provider_id = provider.id
          provider_type = normalize_provider_type(provider.type)
          adapter_module = ProviderRegistry.fetch_or_missing(provider_type)
          provider_base_url = provider.base_url
          provider_api_key = provider.api_key
          provider_auth_method = provider.auth_method
          provider_oauth_refresh_token = provider.oauth_refresh_token
          model_name = configuration.model_name
          raw_parameters = configuration.parameters || %{}

          parameters =
            adapter_module.apply_standard_parameters(raw_parameters, %{
              temperature: Map.get(configuration, :temperature),
              reasoning_effort: Map.get(configuration, :reasoning_effort),
              web_search_enabled: Map.get(configuration, :web_search_enabled, false)
            })

          timeout_ms = max(1, configuration.timeout_seconds || 120) * 1000

          cache_control_enabled =
            adapter_module.supports_cache_control?() and
              ash_boolean_true?(Map.get(configuration, :supports_cache_control))

          initial_request =
            adapter_module.build_initial_request(%{
              history: history,
              system_prompt: system_prompt,
              model_name: model_name,
              parameters: parameters,
              tools: tools_payload,
              supports_image_input: supports_image_input,
              provider_type: provider_type,
              chat_id: chat_id,
              owner_id: owner_id,
              conversation_affinity_id: conversation_affinity_id,
              cache_control_enabled: cache_control_enabled
            })

          request_payload = initial_request.raw_request
          request_snapshot = initial_request.request_snapshot
          messages = request_snapshot.model_input

          history_length =
            if cache_control_enabled do
              length(messages)
            else
              nil
            end

          {provider_id, provider_type, provider_base_url, provider_api_key, provider_auth_method,
           provider_oauth_refresh_token, model_name, parameters, timeout_ms, request_payload,
           messages, cache_control_enabled, history_length, adapter_module}
      end

    %__MODULE__{
      owner_id: owner_id,
      chat_id: chat_id,
      conversation_affinity_id: conversation_affinity_id,
      bot_id: chat.bot_id,
      parent_message_id: target_parent_id,
      llm_configuration_id: chat.llm_configuration_id,
      history_mode: history_mode,
      history: history_entries,
      system_prompt: system_prompt,
      provider_id: provider_id,
      provider_type: provider_type,
      provider_base_url: provider_base_url,
      provider_custom_headers:
        custom_headers(chat.llm_configuration && chat.llm_configuration.provider),
      provider_api_key: provider_api_key,
      provider_auth_method: provider_auth_method,
      provider_oauth_refresh_token: provider_oauth_refresh_token,
      adapter_module: adapter_module,
      model_name: model_name,
      parameters: parameters,
      timeout_ms: timeout_ms,
      context_length: configuration_context_length(chat.llm_configuration),
      cold_input_price_per_million_tokens:
        configuration_price(
          chat.llm_configuration,
          :cold_input_price_per_million_tokens
        ),
      cached_input_price_per_million_tokens:
        configuration_price(
          chat.llm_configuration,
          :cached_input_price_per_million_tokens
        ),
      output_price_per_million_tokens:
        configuration_price(chat.llm_configuration, :output_price_per_million_tokens),
      supports_image_input: supports_image_input,
      fix_role_alteration: fix_role_alteration,
      messages: messages,
      request_payload: request_payload,
      tools_payload: tools_payload,
      tool_instances_by_alias: tool_instances_by_alias,
      available_file_external_ids: available_file_external_ids,
      available_secret_binding_external_ids: available_secret_binding_external_ids,
      max_tool_rounds: max_tool_rounds_for_chat(chat),
      context_soft_limit_percent: context_soft_limit_percent_for_chat(chat),
      cache_control_enabled: cache_control_enabled,
      history_length: history_length,
      initial_step_sequence: 1,
      initial_step_status: :waiting_provider,
      completion_effect: Keyword.get(opts, :completion_effect),
      chunk_delay_ms:
        Keyword.get(
          opts,
          :chunk_delay_ms,
          Application.get_env(:intellectual_club, :demo_chunk_delay_ms, 40)
        )
    }
  end

  defp persist_initial_generation!(%__MODULE__{} = draft, parent_id, actor, opts) do
    private_attrs =
      %{}
      |> maybe_put_private_id(
        :lifecycle_parent_message_id,
        Keyword.get(opts, :lifecycle_parent_message_id)
      )
      |> maybe_put_private_id(
        :source_tool_call_item_id,
        Keyword.get(opts, :source_tool_call_item_id)
      )

    generating_message =
      ChatMessage
      |> Ash.Changeset.for_create(
        :create_generating_assistant,
        %{
          chat_id: draft.chat_id,
          parent_id: parent_id,
          llm_configuration_id: draft.llm_configuration_id,
          token_count: 0
        },
        actor: actor
      )
      |> then(fn changeset ->
        if map_size(private_attrs) == 0,
          do: changeset,
          else: Ash.Changeset.force_change_attributes(changeset, private_attrs)
      end)
      |> Ash.create!(actor: actor)

    request_context = %{draft | message_id: generating_message.id, parent_message_id: parent_id}

    %{step: step, request: request} =
      created =
      Persistence.create_request_step!(generating_message, 1, draft.request_payload,
        request_context: request_context,
        force_full: true
      )

    snapshot = draft.adapter_module.request_snapshot(request)

    %{
      request_context
      | step_id: step.id,
        request_images: Map.get(created, :request_images),
        request_payload: request,
        messages: Map.get(snapshot, :model_input, []),
        system_prompt: Map.get(snapshot, :system_prompt) || draft.system_prompt,
        history_length: Map.get(snapshot, :history_length, draft.history_length),
        initial_step_sequence: step.sequence,
        initial_step_status: step.status
    }
  end

  defp project_message_text(message) do
    role = Map.get(message, :role)

    if role == :user do
      History.project_user_input_text(message)
    else
      project_regular_message_text(message, role)
    end
  end

  defp project_regular_message_text(message, role) do
    wanted_types =
      case role do
        :assistant -> History.assistant_answer_item_types()
        _ -> []
      end

    steps = Map.get(message, :steps) || []

    steps
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.flat_map(fn step ->
      items = Map.get(step, :items) || []
      items |> Enum.sort_by(&sort_seq/1)
    end)
    |> Enum.filter(fn item ->
      History.item_type(item) in wanted_types
    end)
    |> Enum.map(&item_text/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.join("\n\n")
  end

  defp history_message_role(message) when is_map(message) do
    Map.get(message, :role)
  end

  defp history_message_role(_other), do: nil

  defp project_history_message_text(message) when is_map(message) do
    if trace_history_message?(message) do
      project_message_text(message)
    else
      message
      |> Map.get(:content, "")
      |> to_string()
    end
  end

  defp project_history_message_text(_other), do: ""

  defp item_text(item) do
    contents = Map.get(item, :contents) || []

    contents
    |> Enum.filter(fn content ->
      Map.get(content, :kind) == :text
    end)
    |> Enum.sort_by(&sort_seq/1)
    |> Enum.map(fn content -> to_string(Map.get(content, :content_text) || "") end)
    |> Enum.join("")
  end

  defp sort_seq(%{sequence: sequence}) when is_integer(sequence), do: sequence
  defp sort_seq(_other), do: 0

  defp ash_boolean_true?(value), do: value == true

  defp load_retry_message(message_id, actor) when is_integer(message_id) do
    load = [
      chat: [:bot, llm_configuration: [:provider]],
      llm_configuration: [:provider]
    ]

    case Ash.get(ChatMessage, message_id, actor: actor, load: load) do
      {:ok, message} -> {:ok, message}
      {:error, _error} -> {:error, :not_found}
    end
  end

  defp validate_retry_message(message, allowed_statuses)
       when is_map(message) and is_list(allowed_statuses) do
    role = Map.get(message, :role)

    if role == :assistant do
      status = Map.get(message, :status)

      if status in allowed_statuses do
        :ok
      else
        {:error, :invalid_status}
      end
    else
      {:error, :assistant_only}
    end
  end

  defp normalize_allowed_statuses(statuses) when is_list(statuses) do
    statuses
    |> Enum.filter(&(&1 in [:generating, :error, :canceled, :done]))
    |> Enum.uniq()
  end

  defp normalize_allowed_statuses(_other), do: [:error, :canceled]

  defp retry_completion_effect(%ChatMessage{parent_id: parent_id}, actor)
       when is_integer(parent_id) do
    ChatMessageItem
    |> Ash.Query.filter(
      chat_message_step.chat_message_id == ^parent_id and type == :handoff_request
    )
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %ChatMessageItem{}} -> :manual_handoff
      _other -> nil
    end
  end

  defp retry_completion_effect(_message, _actor), do: nil

  defp load_retry_step(message, opts) when is_map(message) and is_list(opts) do
    actor = Keyword.get(opts, :actor)

    case Keyword.fetch(opts, :step_id) do
      {:ok, step_id} -> load_retry_step_by_id(message, step_id, actor)
      :error -> load_last_retry_step(message, actor)
    end
  end

  defp load_retry_step_by_id(message, step_id, actor)
       when is_map(message) and is_integer(step_id) and step_id > 0 do
    case read_retry_step(
           retry_step_query(message.id)
           |> Ash.Query.filter(id == ^step_id),
           actor
         ) do
      {:ok, %ChatMessageStep{} = step} -> {:ok, step}
      {:ok, nil} -> {:error, :step_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp load_retry_step_by_id(_message, _step_id, _actor), do: {:error, :step_not_found}

  defp load_last_retry_step(message, actor) when is_map(message) do
    case read_retry_step(
           retry_step_query(message.id)
           |> Ash.Query.sort(sequence: :desc, id: :desc)
           |> Ash.Query.limit(1),
           actor
         ) do
      {:ok, %ChatMessageStep{} = step} -> {:ok, step}
      {:ok, nil} -> {:error, :no_steps_to_retry}
      {:error, error} -> {:error, error}
    end
  end

  defp retry_step_query(message_id) when is_integer(message_id) and message_id > 0 do
    ChatMessageStep
    |> Ash.Query.filter(chat_message_id == ^message_id)
    |> Ash.Query.select([:id, :chat_message_id, :sequence, :status])
  end

  defp read_retry_step(query, actor) do
    Ash.read_one(query, actor: actor)
  end

  defp retry_request_payload(step_id, actor) do
    step_id
    |> StepRequests.request_for_step!(actor: actor)
    |> normalize_retry_request_payload()
  rescue
    _exception -> {:error, :invalid_step_request}
  end

  defp normalize_retry_request_payload(%{} = raw_request) do
    payload = RequestPayload.stringify_keys(raw_request)

    if map_size(payload) > 0 do
      {:ok, payload}
    else
      {:error, :invalid_step_request}
    end
  end

  defp normalize_retry_request_payload(raw_request) when is_binary(raw_request) do
    case Jason.decode(raw_request) do
      {:ok, %{} = payload} -> normalize_retry_request_payload(payload)
      _other -> {:error, :invalid_step_request}
    end
  end

  defp normalize_retry_request_payload(_other), do: {:error, :invalid_step_request}

  defp load_retry_chat(message) when is_map(message) do
    case Map.get(message, :chat) do
      %{} = chat -> {:ok, chat}
      _other -> {:error, :not_found}
    end
  end

  defp resolve_retry_configuration(message, chat, actor)
       when is_map(message) and is_map(chat) do
    config_id =
      cond do
        is_integer(Map.get(message, :llm_configuration_id)) ->
          Map.get(message, :llm_configuration_id)

        is_integer(Map.get(chat, :llm_configuration_id)) ->
          Map.get(chat, :llm_configuration_id)

        true ->
          nil
      end

    cond do
      is_map(Map.get(message, :llm_configuration)) ->
        {:ok, Map.get(message, :llm_configuration)}

      is_map(Map.get(chat, :llm_configuration)) ->
        {:ok, Map.get(chat, :llm_configuration)}

      is_integer(config_id) ->
        case Ash.get(LlmConfiguration, config_id, actor: actor, load: [:provider]) do
          {:ok, configuration} -> {:ok, configuration}
          {:error, _error} -> {:error, :configuration_not_found}
        end

      true ->
        {:ok, nil}
    end
  end

  defp payload_model_name(payload, llm_configuration)
       when is_map(payload) do
    fallback_model_name =
      case llm_configuration do
        %{} = cfg -> Map.get(cfg, :model_name)
        _other -> nil
      end

    RequestPayload.model_name(payload, fallback_model_name)
  end

  defp payload_model_name(_payload, llm_configuration) do
    case llm_configuration do
      %{} = cfg -> Map.get(cfg, :model_name)
      _other -> nil
    end
  end

  defp payload_parameters(payload, llm_configuration)
       when is_map(payload) do
    fallback_parameters =
      if is_map(llm_configuration) and is_map(Map.get(llm_configuration, :parameters)) do
        RequestPayload.stringify_keys(Map.get(llm_configuration, :parameters))
      else
        %{}
      end

    RequestPayload.parameters(payload, fallback_parameters)
  end

  defp payload_parameters(_payload, llm_configuration) do
    if is_map(llm_configuration) and is_map(Map.get(llm_configuration, :parameters)) do
      RequestPayload.stringify_keys(Map.get(llm_configuration, :parameters))
    else
      %{}
    end
  end

  defp custom_headers(%{custom_headers: headers}) when is_map(headers), do: headers
  defp custom_headers(_provider), do: %{}

  defp configuration_timeout_ms(%{} = llm_configuration) do
    timeout_seconds =
      case Map.get(llm_configuration, :timeout_seconds) do
        value when is_integer(value) and value > 0 -> value
        _other -> 120
      end

    timeout_seconds * 1000
  end

  defp configuration_timeout_ms(_other), do: nil

  defp configuration_context_length(%{} = llm_configuration) do
    case Map.get(llm_configuration, :context_length) do
      value when is_integer(value) and value > 0 -> value
      _other -> nil
    end
  end

  defp configuration_context_length(_other), do: nil

  defp configuration_price(%{} = llm_configuration, field) when is_atom(field) do
    case Map.get(llm_configuration, field) do
      value when is_integer(value) and value >= 0 -> value * 1.0
      value when is_float(value) and value >= 0.0 -> value
      _other -> nil
    end
  end

  defp configuration_price(_llm_configuration, _field), do: nil

  defp maybe_disable_tools_for_retry(request_payload, tools_payload)
       when is_map(request_payload) and is_list(tools_payload) do
    payload = RequestPayload.stringify_keys(request_payload)
    tools = RequestPayload.tools(payload)
    tool_choice = RequestPayload.tool_choice(payload)

    has_tools? = tools != []
    has_tool_choice? = not is_nil(tool_choice)

    if has_tools? or has_tool_choice? do
      tools_payload
    else
      []
    end
  end

  defp maybe_disable_tools_for_retry(_request_payload, _tools_payload), do: []

  defp generation_tools_payload(tool_resolution, opts) when is_map(tool_resolution) do
    case Keyword.fetch(opts, :tools_payload_override) do
      {:ok, tools} when is_list(tools) -> tools
      {:ok, nil} -> []
      {:ok, _other} -> []
      :error -> Map.get(tool_resolution, :tools_payload, [])
    end
  end

  defp effective_history_branch!(chat, target_parent_id, actor) do
    case ForkHistory.effective_branch(chat, target_parent_id, actor,
           load: generation_history_load(),
           strict?: true
         ) do
      {:ok, branch} -> branch
      {:error, :message_not_found} -> raise ArgumentError, "Parent message not found in chat"
      {:error, reason} -> raise ArgumentError, "Chat history unavailable: #{inspect(reason)}"
    end
  end

  defp generation_history_load do
    [
      steps: [
        :status,
        :sequence,
        items: [
          :id,
          :type,
          :sequence,
          :tool_call_item_id,
          contents: [
            :external_id,
            :sequence,
            :kind,
            :content_text,
            :content_json,
            :file_id,
            file: [:id, :external_id, :filename, :mime_type, :size_bytes, :sha256]
          ]
        ]
      ]
    ]
  end

  defp history_branch_for_generation(branch) when is_list(branch) do
    branch
    |> Enum.reduce({[], nil}, fn message, {acc, previous_message} ->
      acc = maybe_insert_turn_aborted_marker(acc, previous_message, message)

      acc =
        case history_message_for_generation(message) do
          nil -> acc
          history_message -> [history_message | acc]
        end

      {acc, message}
    end)
    |> then(fn {acc, previous_message} ->
      {maybe_insert_terminal_turn_aborted_marker(acc, previous_message), previous_message}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp maybe_insert_turn_aborted_marker(acc, previous_message, current_message)
       when is_list(acc) and is_map(previous_message) and is_map(current_message) do
    if turn_aborted_marker_required?(previous_message, current_message) do
      [turn_aborted_marker(previous_message) | acc]
    else
      acc
    end
  end

  defp maybe_insert_turn_aborted_marker(acc, _previous_message, _current_message), do: acc

  defp maybe_insert_terminal_turn_aborted_marker(acc, previous_message)
       when is_list(acc) and is_map(previous_message) do
    if assistant_role?(Map.get(previous_message, :role)) and
         aborted_status?(Map.get(previous_message, :status)) do
      [turn_aborted_marker(previous_message) | acc]
    else
      acc
    end
  end

  defp maybe_insert_terminal_turn_aborted_marker(acc, _previous_message), do: acc

  defp history_message_for_generation(%{} = message) do
    case Map.get(message, :role) do
      :user ->
        if done_status?(Map.get(message, :status)), do: message, else: nil

      :assistant ->
        assistant_message_for_generation(message)

      _other ->
        nil
    end
  end

  defp history_message_for_generation(_other), do: nil

  defp assistant_message_for_generation(%{} = message) do
    message_status = Map.get(message, :status)

    if done_status?(message_status) do
      message
    else
      visible_steps =
        message
        |> Map.get(:steps, [])
        |> Enum.flat_map(fn step ->
          if done_status?(Map.get(step, :status)) do
            [step]
          else
            visible_items = incomplete_history_items(step, message_status)

            if visible_items == [] do
              []
            else
              [Map.put(step, :items, visible_items)]
            end
          end
        end)

      if visible_steps == [] do
        nil
      else
        %{message | steps: visible_steps}
      end
    end
  end

  defp incomplete_history_items(step, message_status) when is_map(step) do
    allowed_types =
      if aborted_status?(message_status) do
        [:answer, :handoff_summary, :steering]
      else
        [:steering]
      end

    step
    |> Map.get(:items, [])
    |> Enum.flat_map(fn item ->
      if History.item_type(item) in allowed_types and History.item_text(item) != "" do
        [sanitize_incomplete_history_item(item)]
      else
        []
      end
    end)
  end

  defp sanitize_incomplete_history_item(item) when is_map(item) do
    if History.assistant_answer_item?(item) do
      text_contents =
        item
        |> History.contents()
        |> Enum.filter(&(History.content_kind(&1) == :text))

      Map.put(item, :contents, text_contents)
    else
      item
    end
  end

  defp turn_aborted_marker_required?(previous_message, current_message)
       when is_map(previous_message) and is_map(current_message) do
    user_role?(Map.get(current_message, :role)) and
      assistant_role?(Map.get(previous_message, :role)) and
      aborted_status?(Map.get(previous_message, :status))
  end

  defp turn_aborted_marker_required?(_previous_message, _current_message), do: false

  defp turn_aborted_marker(previous_message) when is_map(previous_message) do
    %{
      role: :user,
      history_marker: :turn_aborted,
      content: turn_aborted_marker_text(previous_message)
    }
  end

  defp turn_aborted_marker_text(previous_message) when is_map(previous_message) do
    case Map.get(previous_message, :status) do
      :error ->
        previous_message
        |> turn_aborted_error_lines()
        |> build_turn_aborted_marker()

      _other ->
        build_turn_aborted_marker([@turn_aborted_user_interrupt_reason])
    end
  end

  defp turn_aborted_error_lines(previous_message) when is_map(previous_message) do
    error_detail =
      previous_message
      |> Map.get(:error_detail)
      |> case do
        value when is_binary(value) -> String.trim(value)
        _other -> ""
      end

    [@turn_aborted_error_reason, error_detail]
    |> Enum.reject(&(&1 == ""))
  end

  defp build_turn_aborted_marker(lines) when is_list(lines) do
    "<turn_aborted>\n" <> Enum.join(lines, "\n") <> "\n</turn_aborted>"
  end

  defp done_status?(:done), do: true
  defp done_status?(_other), do: false

  defp aborted_status?(:canceled), do: true
  defp aborted_status?(:error), do: true
  defp aborted_status?(_other), do: false

  defp user_role?(:user), do: true
  defp user_role?(_other), do: false

  defp assistant_role?(:assistant), do: true
  defp assistant_role?(_other), do: false

  defp trace_history_message?(%{steps: steps}), do: is_list(steps)
  defp trace_history_message?(_other), do: false

  defp provider_type_for_configuration(%{provider: %{type: type}}) when is_binary(type),
    do: normalize_provider_type(type)

  defp provider_type_for_configuration(_other), do: "demo"

  defp normalize_provider_type(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> "demo"
      type -> type
    end
  end

  defp normalize_provider_type(_value), do: "demo"

  defp max_tool_rounds_for_chat(chat) do
    case Map.get(chat, :bot) do
      %{max_tool_rounds: value} when is_integer(value) and value >= 0 -> value
      _ -> 20
    end
  end

  defp context_soft_limit_percent_for_chat(chat) do
    case Map.get(chat, :bot) do
      %{context_soft_limit_percent: value} when is_integer(value) and value > 0 -> value
      _ -> nil
    end
  end

  defp load_prompt_snapshot_chat!(%Chat{} = chat, actor) do
    Ash.load!(chat, [:bot], actor: actor, strict?: true)
  end

  defp load_prompt_snapshot_chat!(chat_id, actor) when is_integer(chat_id) do
    Ash.get!(Chat, chat_id, actor: actor, load: [:bot])
  end

  defp load_history_chat!(%Chat{} = chat, actor) do
    Ash.load!(chat, [:bot, :last_message], actor: actor, strict?: true)
  end

  defp load_history_chat!(chat_id, actor) when is_integer(chat_id) do
    Ash.get!(Chat, chat_id, actor: actor, load: [:bot, :last_message])
  end

  defp history_mode_for_chat(%{bot: %{history_mode: mode}})
       when mode in [:chat, :agent, :full],
       do: mode

  defp history_mode_for_chat(_chat), do: :agent

  defp generation_parent_id(opts, chat) do
    case Keyword.fetch(opts, :parent_id) do
      {:ok, parent_id} when is_integer(parent_id) -> parent_id
      {:ok, nil} -> nil
      :error -> chat.last_message_id
      {:ok, _other} -> chat.last_message_id
    end
  end

  # Recovery reads the pinned generation's configuration, not the current selector.
  defp load_prompt_sources(chat, configuration_id, actor, overrides) do
    selection = {:active, overrides}
    load = prompt_source_binding_load()

    %{
      bot: BotBindings.list(chat, actor, :bot_block, selection, load),
      personal: BotBindings.list(chat, actor, :personal_block, selection, load),
      chat: load_chat_prompt_bindings(chat.id, actor),
      configuration: load_configuration_prompt_bindings(configuration_id, actor),
      user: load_user_prompt_bindings(chat, actor)
    }
  end

  defp load_chat_prompt_bindings(chat_id, actor) when is_integer(chat_id) do
    ChatKnowledgeBlock
    |> Ash.Query.filter(chat_id == ^chat_id and enabled == true)
    |> Ash.Query.sort(sequence: :asc, id: :asc)
    |> Ash.Query.select([:id, :chat_id, :knowledge_block_id, :enabled, :sequence])
    |> Ash.Query.load(prompt_source_binding_load(), strict?: true)
    |> Ash.read!(actor: actor)
  end

  defp load_chat_prompt_bindings(_chat_id, _actor), do: []

  defp load_configuration_prompt_bindings(configuration_id, actor)
       when is_integer(configuration_id) do
    LlmConfigurationKnowledgeBlock
    |> Ash.Query.filter(llm_configuration_id == ^configuration_id and enabled == true)
    |> Ash.Query.sort(sequence: :asc, id: :asc)
    |> Ash.Query.select([
      :id,
      :llm_configuration_id,
      :knowledge_block_id,
      :selection,
      :enabled,
      :sequence
    ])
    |> Ash.Query.load(prompt_source_binding_load(), strict?: true)
    |> Ash.read!(actor: actor)
  end

  defp load_configuration_prompt_bindings(_configuration_id, _actor), do: []

  defp load_user_prompt_bindings(%{owner_id: owner_id}, %{id: owner_id} = actor)
       when is_integer(owner_id) do
    UserKnowledgeBlock
    |> Ash.Query.filter(owner_id == ^owner_id and enabled == true)
    |> Ash.Query.sort(sequence: :asc, id: :asc)
    |> Ash.Query.select([:id, :knowledge_block_id, :enabled, :sequence])
    |> Ash.Query.load(prompt_source_binding_load(), strict?: true)
    |> Ash.read!(actor: actor)
  end

  defp load_user_prompt_bindings(_chat, _actor), do: []

  defp prompt_source_binding_load do
    [knowledge_block: prompt_source_knowledge_block_load()]
  end

  defp prompt_source_knowledge_block_load do
    [
      :id,
      :name,
      :version,
      :token_count,
      :content,
      :image,
      :can_edit,
      :shared_incoming,
      :shared_outgoing,
      file_bindings: [
        :id,
        :external_id,
        :sequence,
        :enabled,
        :file_id,
        file: [:id, :external_id, :filename, :mime_type, :size_bytes, :sha256]
      ],
      secret_bindings: [
        :id,
        :external_id,
        :env_name,
        :sequence,
        :enabled,
        secret: [:id, :name, :description]
      ]
    ]
  end

  defp ordered_prompt_blocks(prompt_sources) when is_map(prompt_sources) do
    {config_top, config_bottom} =
      split_configuration_prompt_bindings(Map.get(prompt_sources, :configuration, []))

    [
      prompt_block_entries(config_top, :config),
      prompt_block_entries(Map.get(prompt_sources, :bot, []), :bot),
      prompt_block_entries(Map.get(prompt_sources, :personal, []), :personal),
      prompt_block_entries(Map.get(prompt_sources, :chat, []), :chat),
      prompt_block_entries(config_bottom, :config),
      prompt_block_entries(Map.get(prompt_sources, :user, []), :user)
    ]
    |> List.flatten()
    |> Enum.with_index()
    |> Enum.map(fn {entry, index} -> Map.put(entry, :prompt_order, index) end)
  end

  defp split_configuration_prompt_bindings(bindings) when is_list(bindings) do
    Enum.reduce(bindings, {[], []}, fn binding, {top, bottom} ->
      block = Map.get(binding, :knowledge_block)

      cond do
        is_nil(block) ->
          {top, bottom}

        binding_selection(binding) == :top ->
          {[binding | top], bottom}

        true ->
          {top, [binding | bottom]}
      end
    end)
    |> then(fn {top, bottom} -> {Enum.reverse(top), Enum.reverse(bottom)} end)
  end

  defp split_configuration_prompt_bindings(_other), do: {[], []}

  defp prompt_block_entries(bindings, source) when is_list(bindings) do
    bindings
    |> Enum.flat_map(fn binding ->
      block = Map.get(binding, :knowledge_block)

      if is_nil(block) do
        []
      else
        [
          %{
            id: Map.get(binding, :id),
            source: source,
            selection: prompt_block_selection(source, binding),
            sequence: Map.get(binding, :sequence) || 0,
            knowledge_block: block
          }
        ]
      end
    end)
  end

  defp prompt_block_entries(_bindings, _source), do: []

  defp available_secret_binding_external_ids_for_chat(chat, configuration_id, actor, overrides) do
    chat
    |> load_prompt_sources(configuration_id, actor, overrides)
    |> ordered_prompt_blocks()
    |> available_secret_binding_external_ids()
  end

  defp available_secret_binding_external_ids(prompt_blocks) when is_list(prompt_blocks) do
    prompt_blocks
    |> Enum.flat_map(fn
      %{knowledge_block: block} -> block_secret_binding_external_ids(block)
      _other -> []
    end)
    |> Enum.uniq()
  end

  defp available_secret_binding_external_ids(_prompt_blocks), do: []

  defp block_secret_binding_external_ids(block) when is_map(block) do
    block
    |> Map.get(:secret_bindings, [])
    |> case do
      %Ash.NotLoaded{} -> []
      bindings when is_list(bindings) -> bindings
      _other -> []
    end
    |> Enum.filter(&(Map.get(&1, :enabled, true) != false))
    |> Enum.flat_map(fn binding ->
      case Map.get(binding, :external_id) do
        value when is_binary(value) and value != "" -> [value]
        _other -> []
      end
    end)
  end

  defp block_secret_binding_external_ids(_block), do: []

  defp available_file_external_ids_for_chat(
         chat,
         configuration_id,
         actor,
         tool_resolution,
         overrides
       ) do
    chat
    |> load_prompt_sources(configuration_id, actor, overrides)
    |> ordered_prompt_blocks()
    |> available_file_external_ids(tool_resolution)
  end

  defp available_file_external_ids(prompt_blocks, tool_resolution) do
    (prompt_block_file_external_ids(prompt_blocks) ++ library_file_external_ids(tool_resolution))
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp prompt_block_file_external_ids(prompt_blocks) when is_list(prompt_blocks) do
    Enum.flat_map(prompt_blocks, fn
      %{knowledge_block: block} -> block_file_external_ids(block)
      _other -> []
    end)
  end

  defp prompt_block_file_external_ids(_prompt_blocks), do: []

  defp block_file_external_ids(block) when is_map(block) do
    block
    |> Map.get(:file_bindings, [])
    |> case do
      %Ash.NotLoaded{} -> []
      bindings when is_list(bindings) -> bindings
      _other -> []
    end
    |> Enum.filter(&file_binding_enabled?/1)
    |> Enum.flat_map(&file_external_id_from_binding/1)
  end

  defp block_file_external_ids(_block), do: []

  defp file_binding_enabled?(binding) when is_map(binding),
    do: Map.get(binding, :enabled, true) != false

  defp file_binding_enabled?(_binding), do: false

  defp file_external_id_from_binding(binding) when is_map(binding) do
    case Map.get(binding, :file) do
      %Ash.NotLoaded{} ->
        []

      %{external_id: external_id} when is_binary(external_id) ->
        [external_id]

      _other ->
        []
    end
  end

  defp file_external_id_from_binding(_binding), do: []

  defp library_file_external_ids(%{active_tool_instances: tool_instances})
       when is_list(tool_instances) do
    Enum.flat_map(tool_instances, fn
      %{type: type} = tool_instance when is_binary(type) ->
        if type == NativeKnowledgeLibrary.type() do
          NativeKnowledgeLibrary.available_file_external_ids(tool_instance)
        else
          []
        end

      _other ->
        []
    end)
  end

  defp library_file_external_ids(_tool_resolution), do: []

  defp prompt_block_selection(:config, binding), do: binding_selection(binding)
  defp prompt_block_selection(_source, _binding), do: nil

  defp binding_selection(binding) when is_map(binding) do
    case Map.get(binding, :selection) do
      :top -> :top
      _ -> :bottom
    end
  end
end
