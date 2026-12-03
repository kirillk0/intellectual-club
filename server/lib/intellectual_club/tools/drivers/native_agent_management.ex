defmodule IntellectualClub.Tools.Drivers.NativeAgentManagement do
  @moduledoc """
  Native agent management driver.

  This fixed-function tool exposes chat-level orchestration operations that an
  agent may invoke during generation.
  """

  @behaviour IntellectualClub.Tools.Driver

  @impl true
  def interruptible?, do: false

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.Chat.Fork, as: AgentFork
  alias IntellectualClub.Chat.Spawn, as: AgentSpawn
  alias IntellectualClub.Chat.Subagent
  alias IntellectualClub.Tools.Drivers.SubagentArguments
  alias IntellectualClub.Tools.ExecutionContext
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.ToolInstance

  @impl true
  def type, do: "native-agent-management"

  @impl true
  def title, do: "Agent Management"

  @impl true
  def description, do: "Native tools for continuing agent work across chats."

  @impl true
  def functions_mode, do: :fixed

  @impl true
  def supports_discovery?, do: false

  @impl true
  def supports_artifacts?, do: false

  @impl true
  def supports_handoff?, do: true

  @impl true
  def default_config do
    %{
      "nested_subchats_limit" => 0,
      "allow_handoff_in_subchats" => false
    }
  end

  @impl true
  def config_schema do
    %{
      "type" => "object",
      "properties" => %{
        "nested_subchats_limit" => %{
          "type" => "integer",
          "minimum" => 0,
          "default" => 0,
          "title" => "Nested subchats limit",
          "description" =>
            "How many additional subchats a subagent may create. " <>
              "0 disables fork and spawn inside subchats."
        },
        "allow_handoff_in_subchats" => %{
          "type" => "boolean",
          "default" => false,
          "title" => "Allow handoff in subchats",
          "description" => "Allow subagents to compact context and continue work."
        }
      },
      "additionalProperties" => false
    }
  end

  @impl true
  def secrets_schema, do: nil

  @impl true
  def fixed_functions(%ToolInstance{} = _tool_instance) do
    [
      %{
        "name" => "handoff",
        "description" =>
          "Call this tool by itself to compact context and continue work in the same chat and " <>
            "generation, especially when context is approaching its limit. The summary must " <>
            "be sufficient to continue without the old context. Near the beginning, list " <>
            "every active background id (\"chat:<id>\", \"task:<uuid>\") and any subchat id " <>
            "you may need for follow-ups together with its purpose and current status; active " <>
            "background subchats and tasks remain attached to this generation.",
        "schema" => %{
          "type" => "object",
          "properties" => %{
            "summary" => %{
              "type" => "string",
              "description" =>
                "Continuation prompt with the goal, current state, decisions, constraints, " <>
                  "touched files or tools, blockers, and next steps."
            }
          },
          "required" => ["summary"],
          "additionalProperties" => false
        },
        "enabled" => true,
        "enabled_by_default" => true
      },
      %{
        "name" => "fork",
        "description" =>
          "IMPORTANT: isolated delegation, not a continuation. Call this tool by itself to " <>
            "delegate exactly one task and wait for the answer. The current model state and " <>
            "full conversation are copied into a new branch, where the copied model becomes " <>
            "the subagent. In that branch it must discard every pending intention from the " <>
            "parent turn, including plans and tool calls before or after this fork; perform " <>
            "only the prompt argument; write one final answer; and stop. It must not continue " <>
            "the parent agent's task. The parent alone continues the original work, using the " <>
            "subagent's final answer, which becomes this tool call's result.",
        "schema" => fork_schema(),
        "enabled" => false,
        "enabled_by_default" => false
      },
      %{
        "name" => "fork_background",
        "description" =>
          "IMPORTANT: isolated delegation, not a continuation. Call this tool by itself to " <>
            "delegate exactly one task without waiting for the answer. The current model state " <>
            "and full conversation are copied into a new branch, where the copied model becomes " <>
            "the subagent. In that branch it must discard every pending intention from the " <>
            "parent turn, including plans and tool calls before or after this fork; perform " <>
            "only the prompt argument; write one final answer; and stop. It must not continue " <>
            "the parent agent's task. The parent alone continues the original work. This call " <>
            "returns a \"chat:<id>\" handle; use background_tasks__wait to wait for or check " <>
            "progress and retrieve the subagent's answer.",
        "schema" => fork_schema(),
        "is_background_function" => true,
        "enabled" => false,
        "enabled_by_default" => false
      },
      %{
        "name" => "spawn",
        "description" =>
          "Start a linked subagent chat with the same bot and chat settings but no copied " <>
            "conversation history, and wait for it to finish.",
        "schema" => spawn_schema(),
        "enabled" => false,
        "enabled_by_default" => false
      },
      %{
        "name" => "spawn_background",
        "description" =>
          "Start a linked subagent chat with an empty conversation without waiting for it to " <>
            "finish. Save the returned \"chat:<id>\" handle and use background_tasks__wait to " <>
            "check progress and retrieve the answer.",
        "schema" => spawn_schema(),
        "is_background_function" => true,
        "enabled" => false,
        "enabled_by_default" => false
      }
    ] ++
      SubagentArguments.management_fixed_functions() ++
      [
        %{
          "name" => "sleep",
          "safe_to_interrupt" => true,
          "description" =>
            "Pause agent execution for the requested number of seconds before continuing. " <>
              "Use this when waiting for time to pass.",
          "schema" => %{
            "type" => "object",
            "properties" => %{
              "seconds" => %{
                "type" => "number",
                "description" =>
                  "Non-negative pause duration in seconds. Fractional seconds are allowed.",
                "minimum" => 0
              }
            },
            "required" => ["seconds"],
            "additionalProperties" => false
          },
          "enabled" => true,
          "enabled_by_default" => true
        }
      ]
  end

  @impl true
  def unavailable_functions(%ToolInstance{} = tool_instance, chat, actor) do
    Subagent.unavailable_functions(tool_instance, chat, actor)
  end

  @impl true
  def discover(%ToolInstance{} = _tool_instance) do
    {:error, "Discovery is not supported for this tool type."}
  end

  @impl true
  def execute(%ToolInstance{} = tool_instance, "handoff", args, %ExecutionContext{} = context)
      when is_map(args) do
    with {:ok, summary} <- required_summary(args),
         :ok <- Subagent.ensure_handoff_allowed(tool_instance, context),
         {:ok, _owner_id} <- required_integer(context.owner_id, "owner_id"),
         {:ok, _chat_id} <- required_integer(context.chat_id, "chat_id"),
         {:ok, _message_id} <-
           required_integer(context.assistant_message_id || context.message_id, "message_id"),
         {:ok, _tool_call_item_id} <-
           required_integer(context.tool_call_item_id, "tool_call_item_id"),
         {:ok, result} <-
           Subagent.with_parent_generation_fence(context, fn ->
             {:ok,
              %ExecutionResult{
                text: "Context compaction requested. Work continues in the same message.",
                raw: %{"compaction" => %{"summary" => summary}},
                media: [],
                artifacts: []
              }}
           end) do
      {:ok, result}
    else
      {:error, reason} ->
        {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "handoff", _args, _context) do
    {:error, "Handoff requires generation execution context."}
  end

  def execute(%ToolInstance{} = tool_instance, "fork", args, %ExecutionContext{} = context)
      when is_map(args) do
    with {:ok, brief, prompt} <- SubagentArguments.parse(args, "fork"),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <- AgentFork.create_and_run(tool_instance, brief, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} ->
        {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "fork", _args, _context) do
    {:error, "Fork requires generation execution context."}
  end

  def execute(
        %ToolInstance{} = tool_instance,
        "fork_background",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    with {:ok, brief, prompt} <- SubagentArguments.parse(args, "fork"),
         :ok <- Subagent.preflight_creation_allowed(tool_instance, context),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <- AgentFork.start_background(tool_instance, brief, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "fork_background", _args, _context) do
    {:error, "Background fork requires generation execution context."}
  end

  def execute(%ToolInstance{} = tool_instance, "spawn", args, %ExecutionContext{} = context)
      when is_map(args) do
    with {:ok, brief, prompt} <- SubagentArguments.parse(args, "spawn"),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <- AgentSpawn.create_and_run(tool_instance, brief, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "spawn", _args, _context) do
    {:error, "Spawn requires generation execution context."}
  end

  def execute(
        %ToolInstance{} = tool_instance,
        "spawn_background",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    with {:ok, brief, prompt} <- SubagentArguments.parse(args, "spawn"),
         :ok <- Subagent.preflight_creation_allowed(tool_instance, context),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <-
           AgentSpawn.start_background(tool_instance, brief, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "spawn_background", _args, _context) do
    {:error, "Background spawn requires generation execution context."}
  end

  def execute(
        %ToolInstance{} = tool_instance,
        "followup_subchat",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    with {:ok, subchat_id, prompt} <- SubagentArguments.parse_followup(args, "followup_subchat"),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <- Subagent.followup(tool_instance, subchat_id, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "followup_subchat", _args, _context) do
    {:error, "Subchat follow-up requires generation execution context."}
  end

  def execute(
        %ToolInstance{} = tool_instance,
        "followup_subchat_background",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    with {:ok, subchat_id, prompt} <-
           SubagentArguments.parse_followup(args, "followup_subchat_background"),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <-
           Subagent.followup_background(tool_instance, subchat_id, prompt, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "followup_subchat_background", _args, _context) do
    {:error, "Background subchat follow-up requires generation execution context."}
  end

  def execute(
        %ToolInstance{} = tool_instance,
        "steer_subchat",
        args,
        %ExecutionContext{} = context
      )
      when is_map(args) do
    with {:ok, subchat_id, message} <- SubagentArguments.parse_steer(args),
         {:ok, owner_id} <- required_integer(context.owner_id, "owner_id"),
         actor = %User{id: owner_id},
         {:ok, result} <- Subagent.steer(tool_instance, subchat_id, message, context, actor) do
      {:ok, result}
    else
      {:error, reason} -> {:error, error_message(reason)}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "steer_subchat", _args, _context) do
    {:error, "Subchat steering requires generation execution context."}
  end

  def execute(%ToolInstance{} = _tool_instance, "sleep", args, context) when is_map(args) do
    with {:ok, seconds, timeout_ms} <- read_sleep_seconds(args) do
      {elapsed_ms, remaining_ms} = sleep_timing(timeout_ms, context)

      IntellectualClub.Generation.ToolExecution.interruptible(fn ->
        Process.sleep(remaining_ms)
      end)

      {:ok,
       %ExecutionResult{
         text: "Paused for #{format_seconds(seconds)}.",
         raw: %{
           "sleep" => %{
             "seconds" => seconds,
             "milliseconds" => timeout_ms,
             "elapsed_milliseconds" => elapsed_ms,
             "remaining_milliseconds" => remaining_ms
           }
         },
         media: [],
         artifacts: []
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  def execute(%ToolInstance{} = _tool_instance, "sleep", _args, _context) do
    {:error, "Sleep arguments must be an object."}
  end

  def execute(%ToolInstance{} = _tool_instance, function_name, _args, _context)
      when is_binary(function_name) do
    {:error, "Unknown function: #{function_name}"}
  end

  defp required_summary(args) when is_map(args) do
    args
    |> Map.get("summary", "")
    |> to_string()
    |> String.trim()
    |> case do
      "" -> {:error, "summary is required"}
      summary -> {:ok, summary}
    end
  end

  defp fork_schema do
    SubagentArguments.schema(
      "Complete instructions for the only task the copied subagent must perform. " <>
        "When this prompt appears in the copied branch, abandon the parent turn's plan, " <>
        "complete only these instructions, answer once, and stop."
    )
  end

  defp spawn_schema do
    SubagentArguments.schema("First user message sent to the spawned subagent.")
  end

  defp required_integer(value, _field) when is_integer(value) and value > 0, do: {:ok, value}

  defp required_integer(_value, field), do: {:error, "#{field} is required"}

  defp read_sleep_seconds(args) when is_map(args) do
    case Map.get(args, "seconds") do
      value when is_integer(value) and value >= 0 ->
        {:ok, value, value * 1000}

      value when is_float(value) and value >= 0 ->
        milliseconds = value |> Kernel.*(1000) |> Float.ceil() |> trunc()
        {:ok, value, milliseconds}

      _other ->
        {:error, "Argument `seconds` must be a non-negative number."}
    end
  end

  defp sleep_timing(timeout_ms, %ExecutionContext{tool_call_created_at: %DateTime{} = started_at})
       when is_integer(timeout_ms) and timeout_ms >= 0 do
    elapsed_ms =
      DateTime.utc_now()
      |> DateTime.diff(started_at, :millisecond)
      |> clamp_milliseconds(0, timeout_ms)

    {elapsed_ms, max(timeout_ms - elapsed_ms, 0)}
  end

  defp sleep_timing(timeout_ms, _context) when is_integer(timeout_ms) and timeout_ms >= 0 do
    {0, timeout_ms}
  end

  defp clamp_milliseconds(value, min_value, max_value) when is_integer(value) do
    value
    |> max(min_value)
    |> min(max_value)
  end

  defp format_seconds(seconds) when is_integer(seconds), do: "#{seconds} seconds"

  defp format_seconds(seconds) when is_float(seconds) do
    "#{:erlang.float_to_binary(seconds, [:compact, decimals: 6])} seconds"
  end

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_message(reason), do: inspect(reason)
end
