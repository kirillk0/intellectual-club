defmodule IntellectualClub.Tools.Executor do
  @moduledoc """
  Tool execution utilities for generation.

  This module resolves `alias__function` names into tool instances and executes
  them via the appropriate driver. Outputs are truncated to `max_output_tokens`.
  """

  alias IntellectualClub.Accounts.User
  alias IntellectualClub.BackgroundTasks
  alias IntellectualClub.Generation.ToolExecution
  alias IntellectualClub.Secrets.DriverSecrets
  alias IntellectualClub.TokenCounter
  alias IntellectualClub.Tools.BackgroundTasksTool
  alias IntellectualClub.Tools.ExecutionResult
  alias IntellectualClub.Tools.MediaInput
  alias IntellectualClub.Tools.RateLimiter
  alias IntellectualClub.Tools.Registry
  alias IntellectualClub.Tools.ToolFunction

  @null_byte <<0>>
  @truncation_notice "Truncated because length limit"

  require Ash.Query

  @spec execute_llm_tool(
          map(),
          String.t(),
          map(),
          IntellectualClub.Tools.ExecutionContext.t() | nil
        ) ::
          ExecutionResult.t()
  def execute_llm_tool(tool_instances_by_alias, llm_tool_name, args, execution_context \\ nil)
      when is_map(tool_instances_by_alias) and is_binary(llm_tool_name) and is_map(args) do
    args = stringify_argument_keys(args)

    with {:ok, {alias_value, function_name}} <- parse_llm_tool_name(llm_tool_name) do
      case resolve_alias(tool_instances_by_alias, alias_value) do
        {:ok, tool_instance} ->
          if alias_value == BackgroundTasksTool.alias_name() and
               BackgroundTasksTool.builtin_marker?(tool_instance) do
            execute_background_tasks_tool(function_name, args, execution_context)
          else
            kind = MediaInput.required_modality(tool_instance, function_name)

            case MediaInput.ensure_supported(kind, execution_context) do
              :ok ->
                tool_instance
                |> execute_tool_instance(function_name, args, execution_context)
                |> MediaInput.check_result(kind)

              {:error, message} ->
                MediaInput.unsupported_error(message)
            end
          end

        {:error, message} ->
          error_execution_result(message)
      end
    else
      {:error, message} ->
        error_execution_result(message)
    end
  end

  defp error_execution_result(message) do
    error_text = to_string(message)

    sanitize_execution_result(%ExecutionResult{
      text: error_text,
      raw: %{"isError" => true, "error" => error_text},
      media: [],
      artifacts: []
    })
  end

  defp execute_background_tasks_tool(function_name, args, execution_context) do
    case BackgroundTasksTool.execute(function_name, args, execution_context) do
      {:ok, %ExecutionResult{} = result, max_output_tokens} ->
        result
        |> sanitize_execution_result()
        |> limit_execution_result(max_output_tokens)

      {:error, message} ->
        error_execution_result(message)
    end
  end

  @doc "Whether this function explicitly permits automatic steering interruption."
  def safe_to_interrupt?(tool_instances_by_alias, name, execution_context) do
    with {:ok, {alias_value, function_name}} <- parse_llm_tool_name(name),
         {:ok, tool_instance} <- resolve_alias(tool_instances_by_alias, alias_value) do
      if alias_value == BackgroundTasksTool.alias_name() and
           BackgroundTasksTool.builtin_marker?(tool_instance) do
        BackgroundTasksTool.safe_to_interrupt?(function_name)
      else
        tool_instance_safe_to_interrupt?(
          tool_instances_by_alias,
          alias_value,
          function_name,
          execution_context
        )
      end
    else
      _other ->
        false
    end
  end

  defp tool_instance_safe_to_interrupt?(
         tool_instances_by_alias,
         alias_value,
         function_name,
         execution_context
       ) do
    with {:ok, tool_instance} <- resolve_alias(tool_instances_by_alias, alias_value) do
      driver = Registry.driver_for_type!(to_string(tool_instance.type))

      case driver.functions_mode() do
        :fixed ->
          apply(driver, :fixed_functions, [tool_instance])
          |> Enum.any?(fn spec ->
            fixed_function_name(spec) == function_name and
              Map.get(spec, "safe_to_interrupt") == true and
              Map.get(spec, "is_background_function") != true
          end)

        :stored ->
          actor = execution_actor(execution_context)

          if actor do
            ToolFunction
            |> Ash.Query.filter(tool_instance_id == ^tool_instance.id and name == ^function_name)
            |> Ash.Query.select([:safe_to_interrupt, :execution_mode])
            |> Ash.read_one(actor: actor)
            |> case do
              {:ok, %ToolFunction{safe_to_interrupt: true, execution_mode: :direct}} -> true
              _other -> false
            end
          else
            false
          end
      end
    else
      _other -> false
    end
  end

  defp parse_llm_tool_name(value) do
    value = String.trim(value || "")

    case String.split(value, "__", parts: 2) do
      [alias_value, function_name] when alias_value != "" and function_name != "" ->
        {:ok, {alias_value, function_name}}

      _ ->
        {:error, "Invalid tool name"}
    end
  end

  defp resolve_alias(tool_instances_by_alias, alias_value) when is_map(tool_instances_by_alias) do
    case Map.get(tool_instances_by_alias, alias_value) do
      nil -> {:error, "Unknown tool alias"}
      tool_instance -> {:ok, tool_instance}
    end
  end

  defp stringify_argument_keys(%{} = value) do
    Enum.reduce(value, %{}, fn {key, nested}, normalized ->
      string_key = argument_key_to_string(key)
      nested = stringify_argument_value(nested)

      if is_binary(key) or not Map.has_key?(normalized, string_key) do
        Map.put(normalized, string_key, nested)
      else
        normalized
      end
    end)
  end

  defp stringify_argument_value(%{} = value), do: stringify_argument_keys(value)

  defp stringify_argument_value(value) when is_list(value),
    do: Enum.map(value, &stringify_argument_value/1)

  defp stringify_argument_value(value), do: value

  defp argument_key_to_string(key) when is_binary(key), do: key
  defp argument_key_to_string(key) when is_atom(key), do: Atom.to_string(key)
  defp argument_key_to_string(key) when is_integer(key), do: Integer.to_string(key)
  defp argument_key_to_string(key), do: inspect(key)

  defp execute_tool_instance(tool_instance, function_name, args, execution_context) do
    case DriverSecrets.hydrate(tool_instance, query?: false) do
      {:ok, hydrated} ->
        do_execute_tool_instance(hydrated, function_name, args, execution_context)

      {:error, message} ->
        execution_error(message)
        |> sanitize_execution_result()
        |> limit_execution_result(20_000)
    end
  end

  defp do_execute_tool_instance(tool_instance, function_name, args, execution_context) do
    result =
      case function_execution_spec(tool_instance, function_name, execution_context) do
        {:ok, execution_spec} ->
          case ToolExecution.interruptible(fn -> RateLimiter.await_slot(tool_instance) end) do
            :ok ->
              execute_by_mode(
                execution_spec,
                tool_instance,
                function_name,
                args,
                execution_context
              )

            {:error, :busy} ->
              busy_result()
          end

        {:error, message} ->
          %ExecutionResult{
            text: message,
            raw: %{"isError" => true, "error" => message, "code" => "tool_function_disabled"},
            media: [],
            artifacts: []
          }
      end
      |> sanitize_execution_result()

    max_output_tokens =
      case Map.get(tool_instance, :max_output_tokens) do
        value when is_integer(value) and value >= 0 -> value
        _ -> 20_000
      end

    limit_execution_result(result, max_output_tokens)
  end

  defp execute_by_mode(
         %{execution_mode: :background, target_function_name: target_function_name},
         tool_instance,
         _function_name,
         args,
         execution_context
       )
       when is_binary(target_function_name) and target_function_name != "" do
    case BackgroundTasks.start_tool(
           tool_instance,
           target_function_name,
           args || %{},
           execution_context
         ) do
      {:ok, value} -> ExecutionResult.normalize(value)
      {:error, reason} -> execution_error(reason)
    end
  end

  defp execute_by_mode(
         %{execution_mode: :background},
         _tool_instance,
         function_name,
         _args,
         _execution_context
       ) do
    message =
      "Background tool function `#{function_name}` has no valid target function metadata."

    %ExecutionResult{
      text: message,
      raw: %{
        "isError" => true,
        "error" => message,
        "code" => "invalid_background_function_metadata"
      },
      media: [],
      artifacts: []
    }
  end

  defp execute_by_mode(
         _execution_spec,
         tool_instance,
         function_name,
         args,
         execution_context
       ) do
    execute_driver(tool_instance, function_name, args, execution_context)
  end

  defp execute_driver(tool_instance, function_name, args, execution_context) do
    tool_type = tool_instance.type |> to_string() |> String.trim()

    result =
      try do
        driver = Registry.driver_for_type!(tool_type)

        execute = fn ->
          driver.execute(tool_instance, function_name, args || %{}, execution_context)
        end

        if function_exported?(driver, :interruptible?, 0) and
             not apply(driver, :interruptible?, []) do
          execute.()
        else
          ToolExecution.interruptible(execute)
        end
      rescue
        exception -> {:error, Exception.message(exception)}
      catch
        :exit, reason -> {:error, Exception.format_exit(reason)}
      end

    case result do
      {:ok, value} ->
        ExecutionResult.normalize(value)

      {:error, reason} ->
        %ExecutionResult{
          text: to_string(reason || "Tool execution failed"),
          raw: %{"isError" => true},
          media: [],
          artifacts: []
        }

      other ->
        %ExecutionResult{
          text: "Tool execution failed",
          raw: %{"isError" => true, "raw" => inspect(other)},
          media: [],
          artifacts: []
        }
    end
  end

  defp function_execution_spec(tool_instance, function_name, execution_context) do
    tool_type = tool_instance.type |> to_string() |> String.trim()
    driver = Registry.driver_for_type!(tool_type)

    case driver.functions_mode() do
      :fixed ->
        fixed_function_execution_spec(
          driver,
          tool_instance,
          function_name,
          execution_context
        )

      :stored ->
        stored_function_execution_spec(tool_instance, function_name, execution_context)
    end
  rescue
    _exception ->
      if is_nil(execution_actor(execution_context)) do
        {:ok, %{execution_mode: :direct, target_function_name: nil}}
      else
        {:error, "Tool function `#{function_name}` is unavailable."}
      end
  end

  defp fixed_function_execution_spec(
         driver,
         tool_instance,
         function_name,
         execution_context
       ) do
    fixed =
      if function_exported?(driver, :fixed_functions, 1) do
        driver.fixed_functions(tool_instance)
        |> List.wrap()
        |> Enum.find(&(fixed_function_name(&1) == function_name))
      end

    case fixed do
      nil ->
        {:ok, %{execution_mode: :direct, target_function_name: nil}}

      fixed ->
        default_enabled = fixed_function_default_enabled?(fixed)

        enabled =
          case fixed_function_override(tool_instance, function_name, execution_context) do
            value when is_boolean(value) -> value
            _other -> default_enabled
          end

        if enabled do
          {:ok, fixed_execution_spec(fixed)}
        else
          {:error, "Tool function `#{function_name}` is disabled."}
        end
    end
  end

  defp stored_function_execution_spec(
         %{id: tool_instance_id},
         function_name,
         execution_context
       )
       when is_integer(tool_instance_id) and is_binary(function_name) do
    actor = execution_actor(execution_context)

    if is_nil(actor) do
      {:ok, %{execution_mode: :direct, target_function_name: nil}}
    else
      ToolFunction
      |> Ash.Query.filter(tool_instance_id == ^tool_instance_id and name == ^function_name)
      |> Ash.Query.select([
        :enabled,
        :discovery_available,
        :safe_to_interrupt,
        :execution_mode,
        :target_function_name
      ])
      |> Ash.Query.limit(1)
      |> Ash.read_one(actor: actor)
      |> case do
        {:ok, %ToolFunction{enabled: true, discovery_available: true} = function} ->
          {:ok,
           %{
             execution_mode: function.execution_mode,
             safe_to_interrupt: function.safe_to_interrupt,
             target_function_name: normalize_target_function_name(function.target_function_name)
           }}

        _other ->
          {:error, "Tool function `#{function_name}` is disabled."}
      end
    end
  end

  defp stored_function_execution_spec(_tool_instance, function_name, _execution_context) do
    {:error, "Tool function `#{function_name}` is disabled."}
  end

  defp fixed_execution_spec(raw) when is_map(raw) do
    execution_mode =
      case Map.get(raw, "execution_mode") do
        "background" -> :background
        _other -> :direct
      end

    target_function_name = normalize_target_function_name(Map.get(raw, "target_function_name"))

    %{
      execution_mode: execution_mode,
      target_function_name: target_function_name,
      safe_to_interrupt: Map.get(raw, "safe_to_interrupt") == true
    }
  end

  defp normalize_target_function_name(value) when is_binary(value), do: String.trim(value)
  defp normalize_target_function_name(_value), do: nil

  defp fixed_function_override(%{id: tool_instance_id}, function_name, execution_context)
       when is_integer(tool_instance_id) and is_binary(function_name) do
    actor = execution_actor(execution_context)

    ToolFunction
    |> Ash.Query.filter(tool_instance_id == ^tool_instance_id and name == ^function_name)
    |> Ash.Query.select([:enabled])
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor)
    |> case do
      {:ok, %ToolFunction{enabled: enabled}} when is_boolean(enabled) -> enabled
      _other -> nil
    end
  end

  defp fixed_function_override(_tool_instance, _function_name, _execution_context), do: nil

  defp execution_actor(%{owner_id: owner_id}) when is_integer(owner_id) and owner_id > 0 do
    %User{id: owner_id}
  end

  defp execution_actor(_context), do: nil

  defp fixed_function_name(raw) when is_map(raw) do
    raw
    |> Map.get("name", "")
    |> to_string()
    |> String.trim()
  end

  defp fixed_function_name(_raw), do: ""

  defp fixed_function_default_enabled?(raw) when is_map(raw) do
    case Map.get(raw, "enabled_by_default") do
      value when is_boolean(value) ->
        value

      _other ->
        case Map.get(raw, "enabled") do
          false -> false
          _ -> true
        end
    end
  end

  defp fixed_function_default_enabled?(_raw), do: true

  defp busy_result do
    %ExecutionResult{
      text: "Tool is busy. Try again later.",
      raw: %{"isError" => true, "error" => "tool is busy", "code" => "tool_busy"},
      media: [],
      artifacts: []
    }
  end

  defp execution_error(reason) do
    error_text = to_string(reason || "Tool execution failed")

    %ExecutionResult{
      text: error_text,
      raw: %{"isError" => true, "error" => error_text},
      media: [],
      artifacts: []
    }
  end

  @doc false
  @spec sanitize_execution_result(ExecutionResult.t()) :: ExecutionResult.t()
  def sanitize_execution_result(%ExecutionResult{} = result) do
    %ExecutionResult{
      text: sanitize_term(result.text),
      raw: sanitize_term(result.raw),
      media: sanitize_term(result.media),
      artifacts: sanitize_term(result.artifacts),
      file_references: sanitize_term(result.file_references)
    }
  end

  @doc false
  @spec limit_execution_result(ExecutionResult.t(), non_neg_integer()) :: ExecutionResult.t()
  def limit_execution_result(%ExecutionResult{} = result, max_output_tokens)
      when is_integer(max_output_tokens) and max_output_tokens >= 0 do
    {truncated_text, truncated?} = truncate_text(result.text, max_output_tokens)

    {text, raw} =
      if truncated? do
        {truncated_text, truncate_raw(result.raw, truncated_text)}
      else
        {result.text, result.raw}
      end

    %ExecutionResult{
      text: text,
      raw: raw,
      media: result.media,
      artifacts: result.artifacts,
      file_references: result.file_references
    }
  end

  defp truncate_text(text, max_tokens) when is_binary(text) and is_integer(max_tokens) do
    limit = max(0, max_tokens)

    cond do
      limit == 0 ->
        {@truncation_notice, true}

      TokenCounter.estimate(text) <= limit ->
        {text, false}

      true ->
        notice = "\n\n" <> @truncation_notice
        notice_tokens = TokenCounter.estimate(notice)

        if notice_tokens >= limit do
          {take_tokens(notice, limit), true}
        else
          body = take_tokens(text, limit - notice_tokens)
          {body <> notice, true}
        end
    end
  end

  defp take_tokens(text, max_tokens) when is_binary(text) and is_integer(max_tokens) do
    max_tokens = max(0, max_tokens)

    max_bytes =
      max_tokens
      |> Kernel.*(4)
      |> trunc()
      |> max(0)

    if byte_size(text) <= max_bytes do
      text
    else
      take_valid_prefix(text, max_bytes)
    end
  end

  defp take_valid_prefix(text, max_bytes) when is_binary(text) and is_integer(max_bytes) do
    max_bytes = max(0, max_bytes)
    prefix = :binary.part(text, 0, max_bytes)

    if String.valid?(prefix) do
      prefix
    else
      # Trim a few bytes to avoid cutting a UTF-8 codepoint.
      prefix =
        Enum.reduce_while(1..4, prefix, fn i, _acc ->
          n = max_bytes - i

          if n <= 0 do
            {:halt, ""}
          else
            candidate = :binary.part(text, 0, n)
            if String.valid?(candidate), do: {:halt, candidate}, else: {:cont, candidate}
          end
        end)

      prefix
    end
  end

  defp truncate_raw(raw, truncated_text) when is_map(raw) do
    out = %{
      "content" => [%{"type" => "text", "text" => truncated_text}],
      "truncated" => true,
      "truncation_notice" => @truncation_notice
    }

    out =
      if raw["operation"] in ["web_search", "web_fetch"] do
        out
        |> Map.put("operation", raw["operation"])
        |> Map.put("warnings", Enum.take(List.wrap(raw["warnings"]), 40))
        |> Map.put("attempts", Enum.take(List.wrap(raw["attempts"]), 30))
        |> Map.put("errors", Enum.take(List.wrap(raw["errors"]), 10))
        |> Map.merge(Map.take(raw, ["provider"]))
      else
        out
      end

    case Map.get(raw, "isError") do
      value when is_boolean(value) -> Map.put(out, "isError", value)
      _ -> out
    end
  end

  defp sanitize_term(value) when is_binary(value) do
    value
    |> :binary.replace(@null_byte, "", [:global])
    |> ensure_valid_utf8()
  end

  defp sanitize_term(value) when is_list(value) do
    Enum.map(value, &sanitize_term/1)
  end

  defp sanitize_term(value) when is_map(value) do
    Map.new(value, fn {key, nested_value} ->
      {sanitize_term(key), sanitize_term(nested_value)}
    end)
  end

  defp sanitize_term(value) when is_tuple(value) do
    value
    |> Tuple.to_list()
    |> Enum.map(&sanitize_term/1)
    |> List.to_tuple()
  end

  defp sanitize_term(value), do: value

  defp ensure_valid_utf8(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      :unicode.characters_to_binary(value, :latin1, :utf8)
    end
  end
end
