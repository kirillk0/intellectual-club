defmodule IntellectualClub.Chat.Fork do
  @moduledoc """
  Creates forked subagent chats from a persisted tool-call step.
  """

  @behaviour IntellectualClub.BackgroundTasks.Adapter

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks.BackgroundTask
  alias IntellectualClub.BackgroundTasks.TaskRef
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.ChatMessage
  alias IntellectualClub.Chat.ChatMessageItem
  alias IntellectualClub.Chat.ChatMessageStep
  alias IntellectualClub.Chat.ChatSettingsCopy
  alias IntellectualClub.Chat.ForkBoundary
  alias IntellectualClub.Chat.GenerationConfiguration
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Generation.History
  alias IntellectualClub.Generation.Persistence
  alias IntellectualClub.Generation.RequestPayload
  alias IntellectualClub.Generation.Supervisor, as: GenerationSupervisor
  alias IntellectualClub.Generation.ToolCall
  alias IntellectualClub.Repo
  alias IntellectualClub.Tools.BindingResolver
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.ToolInstance

  require Ash.Query

  @relation_kind :fork
  @parent_tool_call_unique_constraint "chats_unique_parent_tool_call_item_id_index"

  def relation_kind, do: @relation_kind

  @spec create_and_run(ToolInstance.t(), String.t(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def create_and_run(
        %ToolInstance{} = tool_instance,
        brief,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(brief) and is_binary(prompt) do
    with {:ok, reference} <- start_or_resume(tool_instance, brief, prompt, context, actor),
         {:ok, snapshot} <- await_snapshot(reference, actor),
         result =
           Subagent.sync_execution_result_from_snapshot(snapshot, actor,
             parent_chat_id: context.chat_id
           ) do
      {:ok, result}
    else
      {:error, {:fork_result, message}} ->
        {:ok, Subagent.error_result(message)}

      {:error, _reason} = error ->
        error
    end
  end

  def create_and_run(_tool_instance, _brief, _prompt, _context, _actor),
    do: {:error, :invalid_fork_context}

  @doc """
  Starts a background linked fork subchat and returns immediately with its `"chat:<id>"` handle.
  """
  @spec start_background(ToolInstance.t(), String.t(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, ExecutionResult.t()} | {:error, term()}
  def start_background(
        %ToolInstance{} = tool_instance,
        brief,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(brief) and is_binary(prompt) do
    lifecycle_parent_message_id = context.assistant_message_id || context.message_id

    with {:ok, reference} <-
           start_or_resume(tool_instance, brief, prompt, context, actor,
             lifecycle_parent_message_id: lifecycle_parent_message_id
           ) do
      ref_id = TaskRef.format_subchat(reference.chat_id)

      {:ok,
       %ExecutionResult{
         text: "Started #{ref_id} (fork).",
         raw: %{
           "subchat_id" => ref_id,
           "chat_id" => reference.chat_id,
           "generation_message_id" => reference.generation_message_id,
           "kind" => "fork",
           "status" => "running",
           "url" => reference.url
         },
         media: [],
         artifacts: []
       }}
    else
      {:error, {:fork_result, message}} ->
        {:ok, Subagent.error_result(message)}

      {:error, _reason} = error ->
        error
    end
  end

  def start_background(_tool_instance, _brief, _prompt, _context, _actor),
    do: {:error, :invalid_fork_context}

  @doc """
  Starts a forked subagent or resumes the subagent already linked to this tool call.

  Unlike `create_and_run/5`, this function never waits for the subagent to finish.
  The returned reference is durable: the generation message and its steps remain the
  source of truth across application restarts.
  """
  @spec start_or_resume(ToolInstance.t(), String.t(), String.t(), ExecutionContext.t(), User.t()) ::
          {:ok, map()} | {:error, term()}
  def start_or_resume(
        %ToolInstance{} = tool_instance,
        brief,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor
      )
      when is_binary(brief) and is_binary(prompt) do
    start_or_resume(tool_instance, brief, prompt, context, actor, [])
  end

  def start_or_resume(_tool_instance, _brief, _prompt, _context, _actor),
    do: {:error, :invalid_fork_context}

  @doc false
  @spec start_or_resume(
          ToolInstance.t(),
          String.t(),
          String.t(),
          ExecutionContext.t(),
          User.t(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def start_or_resume(
        %ToolInstance{} = tool_instance,
        brief,
        prompt,
        %ExecutionContext{} = context,
        %User{} = actor,
        opts
      )
      when is_binary(brief) and is_binary(prompt) and is_list(opts) do
    brief = String.trim(brief)
    prompt = String.trim(prompt)

    with :ok <- validate_text(brief, "brief"),
         :ok <- validate_text(prompt, "prompt"),
         :ok <- validate_context(context),
         {:ok, source} <- fetch_owned_chat(context.chat_id, actor),
         {:ok, fork_ref} <-
           find_or_prepare_subagent(tool_instance, source, brief, prompt, context, actor, opts),
         {:ok, reference} <- start_subagent_reference(fork_ref, context, actor, opts) do
      {:ok, reference}
    end
  end

  def start_or_resume(_tool_instance, _brief, _prompt, _context, _actor, _opts),
    do: {:error, :invalid_fork_context}

  @doc """
  Returns a non-blocking, answer-only snapshot for a fork reference.

  The cursor is opaque to callers. A valid cursor returns only answer text appended
  since the previous snapshot. If a provider retry rewrites already observed text,
  the snapshot returns the full answer with `mode: "replace"`.
  """
  @spec snapshot(map(), User.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def snapshot(reference, actor, cursor \\ nil)

  def snapshot(reference, %User{} = actor, cursor) when is_map(reference) do
    case Subagent.snapshot(reference, actor, cursor) do
      {:error, :invalid_subagent_reference} -> {:error, :invalid_fork_reference}
      other -> other
    end
  end

  def snapshot(_reference, _actor, _cursor), do: {:error, :invalid_fork_reference}

  @doc false
  @impl true
  def execute_background(
        task_record,
        %ToolInstance{} = tool_instance,
        "fork",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    brief = args |> Map.get("brief", "") |> to_string() |> String.trim()
    prompt = args |> Map.get("prompt", "") |> to_string() |> String.trim()

    with :ok <- validate_text(brief, "brief"),
         :ok <- validate_text(prompt, "prompt"),
         task_id when is_binary(task_id) <- task_record_value(task_record, :id),
         %User{} = actor <- actor_from_context(context),
         {:ok, reference} <-
           start_or_resume(tool_instance, brief, prompt, context, actor,
             background_task_authority: task_record,
             on_reference: &set_background_reference(task_record, &1)
           ) do
      {:waiting, reference}
    else
      nil -> {:error, "Background task context is invalid."}
      {:error, _reason} = error -> error
      _other -> {:error, "Background task context is invalid."}
    end
  end

  def execute_background(_task_record, _tool_instance, _function_name, _args, _context) do
    {:error, "Invalid background fork execution context."}
  end

  @doc false
  def await_background_snapshot(reference, actor) do
    case Subagent.await_background_snapshot(reference, actor, &snapshot/3) do
      {:error, :invalid_subagent_reference} -> {:error, :invalid_fork_reference}
      result -> result
    end
  end

  @doc false
  @impl true
  def reconcile_background(task_record) do
    case background_reference(task_record) do
      {:ok, reference, actor} ->
        Subagent.reconcile_background_wait(reference, actor, &snapshot/3)

      {:error, :target_not_ready} ->
        {:retry, :target_not_ready}

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @impl true
  def reconcile_background_read_only(task_record) do
    case background_reference(task_record) do
      {:ok, reference, actor} ->
        Subagent.reconcile_background_wait_read_only(reference, actor, &snapshot/3)

      {:error, :target_not_ready} ->
        {:retry, :target_not_ready}

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @impl true
  def snapshot_background(task_record, cursor) do
    case background_reference(task_record) do
      {:ok, reference, actor} ->
        snapshot(reference, actor, cursor)

      {:error, :target_not_ready} ->
        :default

      {:error, _reason} = error ->
        error
    end
  end

  @doc false
  @impl true
  def recover_background(_task_record), do: :restart

  @doc false
  @impl true
  def cancel_background(task_record) do
    case background_reference(task_record) do
      {:ok, reference, actor} ->
        cancel_reference_generation(reference, actor)
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  @spec ensure_handoff_allowed(ToolInstance.t(), ExecutionContext.t()) ::
          :ok | {:error, String.t()}
  def ensure_handoff_allowed(%ToolInstance{} = tool_instance, %ExecutionContext{} = context) do
    Subagent.ensure_handoff_allowed(tool_instance, context)
  end

  def ensure_handoff_allowed(_tool_instance, _context), do: :ok

  defp validate_text("", field), do: {:error, "#{field} is required"}
  defp validate_text(_value, _field), do: :ok

  defp validate_context(%ExecutionContext{} = context) do
    cond do
      not is_integer(context.chat_id) ->
        {:error, "chat_id is required"}

      not is_integer(context.assistant_message_id || context.message_id) ->
        {:error, "assistant_message_id is required"}

      not is_integer(context.step_id) ->
        {:error, "step_id is required"}

      not is_integer(context.tool_call_item_id) ->
        {:error, "tool_call_item_id is required"}

      true ->
        :ok
    end
  end

  defp find_or_prepare_subagent(tool_instance, source, brief, prompt, context, actor, opts) do
    case fetch_fork_chat_by_tool_call_item_id(context.tool_call_item_id, actor) do
      %Chat{} = chat ->
        {:ok, {:existing, chat}}

      nil ->
        with {:ok, source_context} <- build_source_context(source, brief, prompt, context, actor) do
          source_context = Map.put(source_context, :tool_instance_id, tool_instance.id)
          find_or_create_subagent(tool_instance, source_context, context, actor, opts)
        end
    end
  end

  defp build_source_context(%Chat{} = source, brief, prompt, %ExecutionContext{} = context, actor) do
    assistant_message_id = context.assistant_message_id || context.message_id

    with {:ok, %ChatMessage{} = source_message} <-
           Ash.get(ChatMessage, assistant_message_id, actor: actor),
         true <- source_message.chat_id == source.id and source_message.role == :assistant,
         {:ok, %ChatMessageStep{} = source_step} <-
           Ash.get(ChatMessageStep, context.step_id, actor: actor),
         true <-
           source_step.chat_message_id == source_message.id and source_step.response_final == true,
         followup_state = Persistence.load_step_for_followup!(context.step_id),
         {:ok, source_call} <-
           find_tool_call(followup_state.tool_calls, context.tool_call_item_id) do
      {:ok,
       %{
         source: source,
         source_message: source_message,
         source_call: source_call,
         followup_state: followup_state,
         brief: brief,
         prompt: prompt
       }}
    else
      false -> {:error, :invalid_fork_source}
      {:ok, nil} -> {:error, :invalid_fork_source}
      {:error, _reason} = error -> error
    end
  end

  defp find_or_create_subagent(
         %ToolInstance{} = tool_instance,
         source_context,
         %ExecutionContext{} = context,
         actor,
         opts
       ) do
    with nil <- fetch_fork_chat_by_tool_call_item_id(context.tool_call_item_id, actor),
         {:legacy, nil} <- {:legacy, claim_legacy_fork_chat(source_context, context, actor)},
         :ok <- ensure_fork_allowed(tool_instance, source_context.source, actor) do
      create_or_recover_subagent_state(source_context, context, actor, opts)
    else
      %Chat{} = chat ->
        {:ok, {:existing, chat}}

      {:legacy, %Chat{} = chat} ->
        {:ok, {:existing, chat}}

      {:legacy, {:ambiguous, message}} ->
        {:error, {:fork_result, message}}

      {:error, _reason} = error ->
        error
    end
  end

  defp create_or_recover_subagent_state(source_context, context, actor, opts) do
    case create_subagent_state(source_context, context, actor, opts) do
      {:ok, fork_state} ->
        {:ok, {:new, fork_state}}

      {:error, error} ->
        recover_created_subagent_race(error, context.tool_call_item_id, actor)
    end
  rescue
    exception ->
      if parent_tool_call_unique_constraint_error?(exception) do
        case fetch_fork_chat_by_tool_call_item_id(context.tool_call_item_id, actor) do
          %Chat{} = chat -> {:ok, {:existing, chat}}
          nil -> reraise exception, __STACKTRACE__
        end
      else
        reraise exception, __STACKTRACE__
      end
  end

  defp recover_created_subagent_race(error, tool_call_item_id, actor) do
    if parent_tool_call_unique_constraint_error?(error) do
      case fetch_fork_chat_by_tool_call_item_id(tool_call_item_id, actor) do
        %Chat{} = chat -> {:ok, {:existing, chat}}
        nil -> {:error, error}
      end
    else
      {:error, error}
    end
  end

  defp fetch_fork_chat_by_tool_call_item_id(tool_call_item_id, actor)
       when is_integer(tool_call_item_id) do
    Chat
    |> Ash.Query.filter(
      parent_tool_call_item_id == ^tool_call_item_id and parent_relation_kind == ^@relation_kind
    )
    |> Ash.Query.limit(1)
    |> Ash.Query.load([:last_message])
    |> Ash.read!(actor: actor)
    |> List.first()
  end

  defp fetch_fork_chat_by_tool_call_item_id(_tool_call_item_id, _actor), do: nil

  defp claim_legacy_fork_chat(source_context, %ExecutionContext{} = context, actor) do
    candidates =
      Chat
      |> Ash.Query.filter(
        parent_chat_id == ^source_context.source.id and
          parent_message_id == ^source_context.source_message.id and
          parent_relation_kind == ^@relation_kind and
          subagent == true and
          is_nil(parent_tool_call_item_id)
      )
      |> Ash.Query.sort(created_at: :asc, id: :asc)
      |> Ash.Query.load(
        [
          :last_message,
          messages: [
            steps: [
              items: [
                :tool_call_item_id,
                contents: [:content_json, :content_text, :kind]
              ]
            ]
          ]
        ],
        strict?: true
      )
      |> Ash.read!(actor: actor)
      |> Enum.filter(&legacy_fork_candidate_matches?(&1, source_context))

    case candidates do
      [] ->
        nil

      [%Chat{} = chat] ->
        claim_fork_chat!(chat, context.tool_call_item_id, actor)

      _many ->
        {:ambiguous, "Existing fork subagent is ambiguous; refusing to create a duplicate."}
    end
  end

  defp legacy_fork_candidate_matches?(%Chat{} = chat, source_context) do
    String.trim(to_string(chat.note || "")) == String.trim(to_string(source_context.prompt || "")) and
      Enum.any?(List.wrap(Map.get(chat, :messages)), fn message ->
        Enum.any?(List.wrap(Map.get(message, :steps)), fn step ->
          legacy_step_matches?(step, source_context)
        end)
      end)
  end

  defp legacy_step_matches?(step, source_context) do
    items = List.wrap(Map.get(step, :items))

    Enum.any?(items, &legacy_tool_call_matches?(&1, source_context.source_call)) and
      Enum.any?(items, &legacy_fork_instruction_matches?(&1, source_context.prompt))
  end

  defp legacy_tool_call_matches?(item, %ToolCall{} = call) do
    History.item_type(item) == :tool_call and
      History.sort_seq(item) == call.sequence and
      Enum.any?(History.opaque_payloads(item), fn opaque ->
        raw = Map.get(opaque, "raw") || %{}

        call_id =
          [
            Map.get(opaque, "tool_call_id"),
            Map.get(opaque, "call_id"),
            Map.get(raw, "call_id"),
            Map.get(raw, "id")
          ]
          |> Enum.find("", &present_string?/1)
          |> to_string()
          |> String.trim()

        name =
          [
            Map.get(opaque, "name"),
            Map.get(raw, "name"),
            get_in(raw, ["function", "name"])
          ]
          |> Enum.find("", &present_string?/1)
          |> to_string()
          |> String.trim()

        call_id == call.call_id and name == call.name
      end)
  end

  defp legacy_fork_instruction_matches?(item, task) do
    History.item_type(item) == :tool_result and
      Enum.any?(History.opaque_payloads(item), fn opaque ->
        instruction =
          case Map.get(opaque, "raw") do
            %{"fork_instruction" => %{} = value} -> value
            _other -> Map.get(opaque, "fork_instruction")
          end

        is_map(instruction) and
          instruction["subagent"] == true and
          to_string(instruction["task"] || "") == to_string(task || "")
      end)
  end

  defp claim_fork_chat!(%Chat{} = chat, tool_call_item_id, actor)
       when is_integer(tool_call_item_id) do
    changeset =
      Ash.Changeset.for_update(
        chat,
        :update,
        %{parent_tool_call_item_id: tool_call_item_id},
        actor: actor
      )

    case Ash.update(changeset, actor: actor) do
      {:ok, %Chat{} = claimed} ->
        Ash.load!(claimed, [:last_message], actor: actor)

      {:error, %Ash.Error.Invalid{} = error} ->
        recover_claim_race!(error, tool_call_item_id, actor)

      {:error, error} ->
        raise error
    end
  end

  defp recover_claim_race!(%Ash.Error.Invalid{} = error, tool_call_item_id, actor) do
    if parent_tool_call_unique_constraint_error?(error) do
      case fetch_fork_chat_by_tool_call_item_id(tool_call_item_id, actor) do
        %Chat{} = chat -> chat
        nil -> raise error
      end
    else
      raise error
    end
  end

  defp parent_tool_call_unique_constraint_error?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &parent_tool_call_unique_constraint_error?/1)
  end

  defp parent_tool_call_unique_constraint_error?(%{private_vars: vars}) when is_list(vars) do
    Keyword.get(vars, :constraint) == @parent_tool_call_unique_constraint
  end

  defp parent_tool_call_unique_constraint_error?(%{private_vars: vars}) when is_map(vars) do
    Map.get(vars, :constraint) == @parent_tool_call_unique_constraint
  end

  defp parent_tool_call_unique_constraint_error?(%{postgres: %{constraint: constraint}}) do
    constraint == @parent_tool_call_unique_constraint
  end

  defp parent_tool_call_unique_constraint_error?(%{constraint: constraint}) do
    constraint == @parent_tool_call_unique_constraint
  end

  defp parent_tool_call_unique_constraint_error?(%{error: error}) do
    parent_tool_call_unique_constraint_error?(error)
  end

  defp parent_tool_call_unique_constraint_error?(%{reason: reason}) do
    parent_tool_call_unique_constraint_error?(reason)
  end

  defp parent_tool_call_unique_constraint_error?(%RuntimeError{message: message})
       when is_binary(message) do
    String.contains?(message, @parent_tool_call_unique_constraint)
  end

  defp parent_tool_call_unique_constraint_error?(_error), do: false

  defp create_subagent_state(source_context, %ExecutionContext{} = context, actor, opts) do
    # Build the provider payload before acquiring the short parent publication fence.
    # Only the response at the fork boundary is read; no historical message is copied.
    {raw_request, request_context, unavailable_functions} =
      prepare_fork_request(source_context, context, actor)

    # The parent chat selector may have moved on while this generation runs;
    # the forked chat and its first turn keep the calling turn's configuration.
    llm_configuration_id =
      GenerationConfiguration.pinned_id(
        source_context.source_message,
        source_context.source,
        actor
      )

    source_context =
      source_context
      |> Map.put(:unavailable_functions, unavailable_functions)
      |> Map.put(:llm_configuration_id, llm_configuration_id)

    Subagent.with_invocation_authority(context, opts, fn ->
      Repo.transaction(fn ->
        chat = create_target_chat!(source_context, context.tool_call_item_id, actor)
        ChatSettingsCopy.copy_bindings!(source_context.source.id, chat.id, actor)

        lifecycle_parent_message_id = Keyword.get(opts, :lifecycle_parent_message_id)

        message_changeset =
          ChatMessage
          |> Ash.Changeset.for_create(
            :create_generating_assistant,
            %{
              chat_id: chat.id,
              parent_id: nil,
              llm_configuration_id: source_context.llm_configuration_id,
              token_count: 0
            },
            actor: actor
          )

        message_changeset =
          if is_integer(lifecycle_parent_message_id) and lifecycle_parent_message_id > 0 do
            Ash.Changeset.force_change_attribute(
              message_changeset,
              :lifecycle_parent_message_id,
              lifecycle_parent_message_id
            )
          else
            message_changeset
          end

        message = Ash.create!(message_changeset, actor: actor)

        # The source request is never repaired. Pin its exact inherited images while
        # creating the child's final compact request and step in this transaction.
        prepared =
          Persistence.create_request_step!(message, 1, raw_request,
            request_context: %{request_context | chat_id: chat.id, message_id: message.id},
            image_scope: context,
            source_step_id: source_context.followup_state.step.id,
            force_full: true
          )

        step_id = prepared.step.id

        %{
          chat: Ash.get!(Chat, chat.id, actor: actor, load: [:last_message]),
          message_id: message.id,
          generation_step_id: step_id,
          generation_step_raw_request: prepared.request
        }
      end)
      |> unwrap_transaction()
    end)
  end

  defp prepare_fork_request(source_context, %ExecutionContext{} = context, actor) do
    state = source_context.followup_state

    generation_context =
      IntellectualClub.Generation.Context.build_prepared!(
        source_context.source.id,
        source_context.source_message.id,
        state.step.id,
        state.runtime_step.raw_request || %{},
        actor: actor,
        available_file_external_ids: context.available_file_external_ids || [],
        available_secret_binding_external_ids: context.available_secret_binding_external_ids || []
      )

    results =
      ForkBoundary.results(state.tool_calls, source_context.source_call, source_context.prompt)

    tools =
      generation_context.tools_payload ||
        RequestPayload.tools(state.runtime_step.raw_request || %{})

    followup =
      generation_context.adapter_module.build_followup_request(%{
        context: generation_context,
        runtime_step: state.runtime_step,
        results: results,
        tools: tools
      })

    unavailable_functions =
      child_unavailable_functions(source_context, generation_context, tools, actor)

    steering = ForkBoundary.steering(source_context.prompt, unavailable_functions)

    injected =
      inject_fork_steering!(
        generation_context.adapter_module,
        followup,
        [%{text: steering, placement: :after_response}],
        generation_context
      )

    {injected.raw_request || %{}, generation_context, unavailable_functions}
  end

  # The child keeps the source request's tools to reuse its cached prefix, so the
  # functions its own subchat policy rejects can only be announced in steering.
  defp child_unavailable_functions(source_context, generation_context, tools, actor) do
    child = %Chat{
      owner_id: actor.id,
      parent_chat_id: source_context.source.id,
      parent_relation_kind: @relation_kind,
      parent_tool_instance_id: Map.get(source_context, :tool_instance_id),
      subagent: true
    }

    unavailable =
      generation_context.tool_instances_by_alias
      |> BindingResolver.unavailable_function_names(child, actor)
      |> MapSet.new()

    tools
    |> List.wrap()
    |> RequestPayload.stringify_keys()
    |> Enum.map(&request_tool_name/1)
    |> Enum.filter(&MapSet.member?(unavailable, &1))
    |> Enum.uniq()
    |> case do
      [] -> nil
      names -> names
    end
  end

  defp request_tool_name(%{"function" => %{"name" => name}}) when is_binary(name), do: name
  defp request_tool_name(%{"name" => name}) when is_binary(name), do: name
  defp request_tool_name(_tool), do: nil

  defp start_subagent_reference(
         {:new, fork_state},
         %ExecutionContext{} = parent_context,
         actor,
         opts
       ) do
    reference = fork_reference(fork_state.chat, fork_state.message_id, fork_state.message_id)

    Subagent.start_invocation(
      parent_context,
      reference,
      opts,
      &cancel_reference_generation(&1, actor),
      fn ->
        case start_subagent_generation(fork_state, parent_context, actor) do
          {:ok, generation} ->
            {:ok, %{reference | generation_message_id: generation.message_id}}

          {:error, _reason} = error ->
            error
        end
      end
    )
  end

  defp start_subagent_reference(
         {:existing, %Chat{} = chat},
         %ExecutionContext{} = parent_context,
         actor,
         opts
       ) do
    with {:ok, message_id} <- fork_generation_message_id(chat, actor),
         reference = fork_reference(chat, message_id, message_id) do
      Subagent.start_invocation(
        parent_context,
        reference,
        opts,
        &cancel_reference_generation(&1, actor),
        fn ->
          case resume_fork_generation_if_needed(message_id, parent_context, actor) do
            :ok -> {:ok, reference}
            {:error, _reason} = error -> error
          end
        end
      )
    end
  end

  defp cancel_reference_generation(reference, actor) when is_map(reference) do
    Subagent.cancel_reference_generation(reference, actor)
  end

  defp fork_reference(%Chat{} = chat, message_id, generation_message_id) do
    %{
      primitive: :fork,
      chat_id: chat.id,
      message_id: message_id,
      generation_message_id: generation_message_id,
      url: "/chats/#{chat.id}"
    }
  end

  defp start_subagent_generation(fork_state, %ExecutionContext{} = parent_context, actor) do
    case start_prepared_fork_generation(
           fork_state.chat.id,
           fork_state.message_id,
           fork_state.generation_step_id,
           fork_state.generation_step_raw_request,
           parent_context,
           actor
         ) do
      :ok ->
        {:ok, %{message_id: fork_state.message_id, step_id: fork_state.generation_step_id}}

      {:error, _reason} = error ->
        error
    end
  end

  defp fork_generation_message_id(%Chat{id: chat_id, fork_source_step_id: source_step_id}, actor)
       when is_integer(source_step_id) do
    # Follow-up messages are independent of the invocation that created this fork.
    message =
      ChatMessage
      |> Ash.Query.filter(chat_id == ^chat_id and role == :assistant and is_nil(parent_id))
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)

    case message do
      %ChatMessage{id: message_id} -> {:ok, message_id}
      nil -> {:error, "Existing fork subagent has no generation message."}
    end
  end

  defp fork_generation_message_id(%Chat{last_message_id: message_id}, _actor)
       when is_integer(message_id) do
    {:ok, message_id}
  end

  defp fork_generation_message_id(%Chat{id: chat_id}, actor) when is_integer(chat_id) do
    case Ash.get(Chat, chat_id, actor: actor, load: [:last_message]) do
      {:ok, %Chat{last_message_id: message_id}} when is_integer(message_id) ->
        {:ok, message_id}

      {:ok, _chat} ->
        {:error, "Existing fork subagent has no generation message."}

      {:error, _error} ->
        {:error, :not_found}
    end
  end

  defp fork_generation_message_id(_chat, _actor), do: {:error, "Invalid fork subagent."}

  defp resume_fork_generation_if_needed(
         message_id,
         %ExecutionContext{} = parent_context,
         actor
       )
       when is_integer(message_id) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{chat_id: chat_id, status: :generating}} ->
        case reusable_waiting_provider_step(message_id, actor) do
          %ChatMessageStep{} = step ->
            start_prepared_fork_generation(
              chat_id,
              message_id,
              step.id,
              %{},
              parent_context,
              actor
            )

          nil ->
            Subagent.resume_generation_if_needed(message_id, actor)
        end

      {:ok, %ChatMessage{}} ->
        :ok

      {:ok, nil} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_prepared_fork_generation(
         chat_id,
         message_id,
         step_id,
         raw_request,
         %ExecutionContext{} = parent_context,
         actor
       ) do
    case GenerationSupervisor.start_prepared_generation(
           chat_id,
           message_id,
           step_id,
           raw_request || %{},
           actor: actor,
           available_file_external_ids: parent_context.available_file_external_ids || [],
           available_secret_binding_external_ids:
             parent_context.available_secret_binding_external_ids || []
         ) do
      {:ok, _context} ->
        :ok

      {:error, :already_running} ->
        :ok

      {:error, :invalid_status} = error ->
        if canonical_generation_started_or_terminal?(message_id, actor), do: :ok, else: error

      {:error, _reason} = error ->
        error
    end
  end

  defp canonical_generation_started_or_terminal?(message_id, actor) do
    case Ash.get(ChatMessage, message_id, actor: actor) do
      {:ok, %ChatMessage{status: status}} when status in [:done, :error] ->
        true

      {:ok, %ChatMessage{status: :generating}} ->
        GenerationSupervisor.get_generation_state(message_id) != :not_found

      _other ->
        false
    end
  end

  defp reusable_waiting_provider_step(message_id, actor) when is_integer(message_id) do
    step =
      ChatMessageStep
      |> Ash.Query.filter(chat_message_id == ^message_id)
      |> Ash.Query.select([:id, :chat_message_id, :sequence, :status])
      |> Ash.Query.sort(sequence: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one!(actor: actor)

    case step do
      %ChatMessageStep{status: :waiting_provider} = step ->
        # Recovery may replace this step between reads. An existence query stays
        # safe if it disappears; start_prepared_generation rereads the canonical
        # step after acquiring the generation lease.
        steering? =
          ChatMessageItem
          |> Ash.Query.filter(chat_message_step_id == ^step.id and type == :steering)
          |> Ash.exists?(actor: actor)

        if steering?, do: nil, else: step

      _other ->
        nil
    end
  end

  defp create_target_chat!(source_context, parent_tool_call_item_id, actor) do
    source = source_context.source

    Chat
    |> Ash.Changeset.for_create(
      :create_empty,
      %{
        note: source_context.brief,
        bot_id: source.bot_id,
        llm_configuration_id: source_context.llm_configuration_id,
        parent_chat_id: source.id,
        parent_message_id: source_context.source_message.id,
        parent_tool_call_item_id: parent_tool_call_item_id,
        parent_relation_kind: @relation_kind,
        subagent: true
      },
      actor: actor
    )
    |> Ash.Changeset.force_change_attributes(%{
      fork_source_step_id: source_context.followup_state.step.id,
      fork_task: source_context.prompt,
      fork_unavailable_functions: source_context.unavailable_functions,
      parent_tool_instance_id: Map.get(source_context, :tool_instance_id)
    })
    |> Ash.create!()
  end

  defp inject_fork_steering!(adapter, followup, steering_items, context)
       when is_atom(adapter) and is_map(followup) and is_list(steering_items) do
    case adapter.inject_steering(followup.raw_request || %{}, steering_items, context) do
      %{raw_request: %{} = raw_request} = injected ->
        Map.merge(followup, Map.put(injected, :raw_request, raw_request))

      {:ok, %{raw_request: %{} = raw_request} = injected} ->
        Map.merge(followup, Map.put(injected, :raw_request, raw_request))

      other ->
        raise "Invalid fork steering request: #{inspect(other)}"
    end
  end

  @doc false
  def await_snapshot(reference, actor) do
    case Subagent.await_snapshot(reference, actor, &snapshot/3) do
      {:error, :invalid_subagent_reference} -> {:error, :invalid_fork_reference}
      result -> result
    end
  end

  @doc false
  defdelegate execution_result_from_snapshot(snapshot), to: Subagent

  @doc false
  defdelegate sync_execution_result_from_snapshot(snapshot, actor), to: Subagent

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false

  defp set_background_reference(task_record, reference) when is_map(reference) do
    case apply(IntellectualClub.BackgroundTasks, :set_fork_reference, [task_record, reference]) do
      :ok -> :ok
      {:ok, _task} -> :ok
      {:error, _reason} = error -> error
      other -> {:error, {:invalid_background_reference_result, other}}
    end
  end

  defp background_reference(task_record) do
    owner_id = task_record_value(task_record, :owner_id)
    chat_id = task_record_value(task_record, :target_chat_id)
    runner_ref = task_record_value(task_record, :runner_ref) || %{}

    cond do
      not is_integer(owner_id) or owner_id <= 0 ->
        {:error, :invalid_owner}

      true ->
        actor = %User{id: owner_id}

        case stored_background_reference(chat_id, runner_ref, actor) do
          {:ok, reference} -> {:ok, reference, actor}
          {:error, _reason} -> fallback_background_reference(task_record, actor)
        end
    end
  end

  defp stored_background_reference(chat_id, runner_ref, actor)
       when is_integer(chat_id) and chat_id > 0 and is_map(runner_ref) do
    stored_message_id =
      Map.get(runner_ref, "fork_message_id") ||
        Map.get(runner_ref, "fork_generation_message_id")

    stored_generation_message_id =
      Map.get(runner_ref, "fork_generation_message_id") || stored_message_id

    with {:ok, %Chat{} = chat} <- fetch_owned_chat(chat_id, actor),
         message_id = stored_message_id || chat.last_message_id,
         generation_message_id = stored_generation_message_id || message_id,
         true <- is_integer(message_id) and message_id > 0,
         true <- is_integer(generation_message_id) and generation_message_id > 0 do
      {:ok,
       chat
       |> fork_reference(message_id, generation_message_id)
       |> Map.put(:url, Map.get(runner_ref, "fork_url") || "/chats/#{chat.id}")}
    else
      false -> {:error, :target_not_ready}
      {:error, _reason} = error -> error
    end
  end

  defp stored_background_reference(_chat_id, _runner_ref, _actor),
    do: {:error, :target_not_ready}

  defp fallback_background_reference(task_record, actor) do
    source_tool_call_item_id = task_record_value(task_record, :source_tool_call_item_id)

    with tool_call_item_id when is_integer(tool_call_item_id) and tool_call_item_id > 0 <-
           source_tool_call_item_id,
         %Chat{} = chat <- fetch_fork_chat_by_tool_call_item_id(tool_call_item_id, actor),
         {:ok, message_id} <- fork_generation_message_id(chat, actor) do
      {:ok, fork_reference(chat, message_id, message_id), actor}
    else
      _other -> {:error, :target_not_ready}
    end
  end

  defp task_record_value(%BackgroundTask{} = task_record, key) when is_atom(key) do
    case Map.get(task_record, key) do
      %Ash.NotLoaded{} -> nil
      value -> value
    end
  end

  defp task_record_value(_task_record, _key), do: nil

  defp ensure_fork_allowed(%ToolInstance{} = tool_instance, %Chat{} = chat, actor) do
    Subagent.ensure_creation_allowed(tool_instance, chat, actor)
  end

  defp actor_from_context(%ExecutionContext{owner_id: owner_id})
       when is_integer(owner_id) and owner_id > 0 do
    %User{id: owner_id}
  end

  defp actor_from_context(_context), do: nil

  defp fetch_owned_chat(chat_id, %{id: actor_id} = actor)
       when is_integer(chat_id) and is_integer(actor_id) do
    Chat
    |> Ash.Query.filter(id == ^chat_id and owner_id == ^actor_id)
    |> Ash.Query.limit(1)
    |> Ash.Query.load([:last_message])
    |> Ash.read(actor: actor)
    |> case do
      {:ok, [%Chat{} = chat]} -> {:ok, chat}
      {:ok, []} -> {:error, :not_found}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, error} -> {:error, error}
    end
  end

  defp fetch_owned_chat(_chat_id, _actor), do: {:error, :invalid_chat_id}

  defp find_tool_call(tool_calls, item_id) when is_list(tool_calls) and is_integer(item_id) do
    case Enum.find(tool_calls, &(&1.item_id == item_id)) do
      %ToolCall{} = call -> {:ok, call}
      _other -> {:error, :tool_call_not_found}
    end
  end

  defp unwrap_transaction({:ok, result}), do: {:ok, result}
  defp unwrap_transaction({:error, reason}), do: {:error, reason}
end
