defmodule IntellectualClub.BackgroundTasks.TaskRef do
  @moduledoc """
  Parses and formats typed identifiers shared by `background_tasks` and subchat tools.

  Subchats use `"chat:<id>"` and background tool tasks use `"task:<uuid>"`.
  """

  @type parsed_ref :: {:subchat, pos_integer()} | {:task, Ecto.UUID.t()}

  @spec format_subchat(pos_integer()) :: String.t()
  def format_subchat(chat_id) when is_integer(chat_id) and chat_id > 0, do: "chat:#{chat_id}"

  @spec format_task(Ecto.UUID.t()) :: String.t()
  def format_task(task_id) when is_binary(task_id), do: "task:#{task_id}"

  @spec parse(term()) :: {:ok, parsed_ref()} | :error
  def parse(value) when is_binary(value) do
    trimmed = String.trim(value)

    case trimmed do
      "chat:" <> rest ->
        parse_positive_integer(rest) |> wrap_tagged(:subchat)

      "task:" <> rest ->
        parse_uuid(rest) |> wrap_tagged(:task)

      bare ->
        parse_uuid(bare) |> wrap_tagged(:task)
    end
  end

  def parse(_value), do: :error

  @doc """
  Parses a subchat identifier for subchat-only tools (`followup_subchat`, `steer_subchat`).

  Accepts `"chat:<id>"` as the canonical format and gently accepts bare positive integers
  or numeric strings.
  """
  @spec parse_subchat(term()) :: {:ok, pos_integer()} | :error
  def parse_subchat(value) when is_integer(value) and value > 0, do: {:ok, value}

  def parse_subchat(value) when is_binary(value) do
    case String.trim(value) do
      "chat:" <> rest -> parse_positive_integer(rest)
      bare -> parse_positive_integer(bare)
    end
  end

  def parse_subchat(_value), do: :error

  defp parse_positive_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed > 0 -> {:ok, parsed}
      _other -> :error
    end
  end

  defp parse_uuid(value) when is_binary(value) do
    trimmed = String.trim(value)

    if byte_size(trimmed) == 36 do
      Ecto.UUID.cast(trimmed)
    else
      :error
    end
  end

  defp wrap_tagged({:ok, id}, tag), do: {:ok, {tag, id}}
  defp wrap_tagged(:error, _tag), do: :error
end
