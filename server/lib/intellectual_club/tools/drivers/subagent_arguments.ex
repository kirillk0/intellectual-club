defmodule IntellectualClub.Tools.Drivers.SubagentArguments do
  @moduledoc """
  Shared argument schemas, validation, and fixed function specs for subagent
  creation, follow-up, and steering functions across drivers.
  """

  @keys ["brief", "prompt"]
  @followup_keys ["subchat_id", "prompt"]
  @steer_keys ["subchat_id", "message"]

  @spec schema(String.t()) :: map()
  def schema(prompt_description) when is_binary(prompt_description) do
    %{
      "type" => "object",
      "properties" => %{
        "brief" => %{
          "type" => "string",
          "description" => "Short task description stored as the new chat note."
        },
        "prompt" => %{
          "type" => "string",
          "description" => prompt_description
        }
      },
      "required" => @keys,
      "additionalProperties" => false
    }
  end

  @spec followup_schema() :: map()
  def followup_schema do
    %{
      "type" => "object",
      "properties" => %{
        "subchat_id" => %{
          "type" => "string",
          "description" => "Subchat id returned by a prior fork or spawn call, e.g. \"chat:123\"."
        },
        "prompt" => %{
          "type" => "string",
          "description" => "Follow-up message to send to the subchat."
        }
      },
      "required" => @followup_keys,
      "additionalProperties" => false
    }
  end

  @spec steer_schema() :: map()
  def steer_schema do
    %{
      "type" => "object",
      "properties" => %{
        "subchat_id" => %{
          "type" => "string",
          "description" =>
            "Running subchat id returned by a background fork, spawn, or follow-up call, e.g. \"chat:123\"."
        },
        "message" => %{
          "type" => "string",
          "description" => "Steering instruction to inject into the subchat's active generation."
        }
      },
      "required" => @steer_keys,
      "additionalProperties" => false
    }
  end

  @spec management_fixed_functions() :: [map()]
  def management_fixed_functions do
    [
      %{
        "name" => "followup_subchat",
        "description" =>
          "Send a follow-up message to an existing finished subchat created by this tool and wait " <>
            "for the subagent's reply. Works across turns and after handoff.",
        "schema" => followup_schema(),
        "enabled" => false,
        "enabled_by_default" => false
      },
      %{
        "name" => "followup_subchat_background",
        "description" =>
          "Send a follow-up message to an existing finished subchat created by this tool without " <>
            "waiting for it to finish. Use background_tasks__wait with the same \"chat:<id>\" to " <>
            "retrieve progress and the final answer.",
        "schema" => followup_schema(),
        "is_background_function" => true,
        "enabled" => false,
        "enabled_by_default" => false
      },
      %{
        "name" => "steer_subchat",
        "description" =>
          "Send a steering instruction to an actively running subchat created by this tool. " <>
            "If the subchat already finished before steering was delivered, no new turn is " <>
            "started and its unread final answer is returned immediately.",
        "schema" => steer_schema(),
        "requires_background_on_instance" => true,
        "enabled" => false,
        "enabled_by_default" => false
      }
    ]
  end

  @doc """
  Returns trimmed `brief` and `prompt`, rejecting missing, blank, non-string or
  extra fields. `primitive` names the function in error messages.
  """
  @spec parse(map(), String.t()) :: {:ok, String.t(), String.t()} | {:error, String.t()}
  def parse(args, primitive) when is_map(args) and is_binary(primitive) do
    with :ok <- reject_extra_args(args, @keys, primitive),
         {:ok, brief} <- required_trimmed_string(args, "brief"),
         {:ok, prompt} <- required_trimmed_string(args, "prompt") do
      {:ok, brief, prompt}
    end
  end

  @spec parse_followup(map(), String.t()) :: {:ok, term(), String.t()} | {:error, String.t()}
  def parse_followup(args, primitive) when is_map(args) and is_binary(primitive) do
    with :ok <- reject_extra_args(args, @followup_keys, primitive),
         {:ok, subchat_id} <- required_subchat_id(args),
         {:ok, prompt} <- required_trimmed_string(args, "prompt") do
      {:ok, subchat_id, prompt}
    end
  end

  @spec parse_steer(map()) :: {:ok, term(), String.t()} | {:error, String.t()}
  def parse_steer(args) when is_map(args) do
    with :ok <- reject_extra_args(args, @steer_keys, "steer_subchat"),
         {:ok, subchat_id} <- required_subchat_id(args),
         {:ok, message} <- required_trimmed_string(args, "message") do
      {:ok, subchat_id, message}
    end
  end

  defp reject_extra_args(args, allowed_keys, primitive) do
    case Map.keys(args) -- allowed_keys do
      [] -> :ok
      _other -> {:error, "#{primitive} arguments contain unsupported fields"}
    end
  end

  defp required_subchat_id(args) do
    case Map.get(args, "subchat_id") do
      nil ->
        {:error, "subchat_id is required"}

      value when is_integer(value) and value > 0 ->
        {:ok, value}

      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "subchat_id is required"}
          trimmed -> {:ok, trimmed}
        end

      _other ->
        {:error, "subchat_id must be a string such as \"chat:123\""}
    end
  end

  defp required_trimmed_string(args, key) do
    case Map.get(args, key) do
      nil ->
        {:error, "#{key} is required"}

      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, "#{key} is required"}
          trimmed -> {:ok, trimmed}
        end

      _other ->
        {:error, "#{key} must be a string"}
    end
  end
end
