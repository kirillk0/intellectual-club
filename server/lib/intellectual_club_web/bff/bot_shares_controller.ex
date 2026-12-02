defmodule IntellectualClubWeb.Bff.BotSharesController do
  @moduledoc """
  Owner-only sharing endpoints for bot group sharing.
  """

  use IntellectualClubWeb, :controller

  alias IntellectualClub.Sharing
  alias IntellectualClubWeb.Bff.Helpers

  def show(conn, %{"id" => id}) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, bot_id} <- parse_resource_id(id),
         {:ok, state} <- Sharing.get_bot_share_state(bot_id, actor) do
      json(conn, state)
    else
      {:error, %Plug.Conn{} = conn} ->
        conn

      {:error, error} ->
        render_error(conn, error)
    end
  end

  def update(conn, %{"id" => id} = params) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, bot_id} <- parse_resource_id(id),
         {:ok, group_ids} <- parse_group_ids(params, "group_ids"),
         {:ok, expected_groups} <- parse_group_ids(params, "expected_group_ids"),
         :ok <- require_current_contract(params),
         {:ok, state} <-
           Sharing.replace_bot_share_state(
             bot_id,
             group_ids,
             Map.get(params, "tool_sharing", %{}),
             Map.get(params, "block_sharing", %{}),
             actor,
             expected_groups
           ) do
      json(conn, state)
    else
      {:error, %Plug.Conn{} = conn} ->
        conn

      {:error, error} ->
        render_error(conn, error)
    end
  end

  defp parse_resource_id(id) do
    case Helpers.parse_optional_integer(id) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _other -> {:error, :not_found}
    end
  end

  defp parse_group_ids(params, key) do
    case Map.fetch(params, key) do
      :error ->
        {:ok, nil}

      {:ok, ids} when is_list(ids) ->
        if Enum.all?(ids, &valid_integer_like?/1),
          do: {:ok, Helpers.parse_integer_list(ids)},
          else: {:error, {:validation, "#{key} must contain positive group IDs."}}

      _other ->
        {:error, {:validation, "#{key} must be a list."}}
    end
  end

  defp require_current_contract(%{"tool_modes" => _old_modes}),
    do: {:error, {:validation, "Reload the bot before changing its sharing settings."}}

  defp require_current_contract(_params), do: :ok

  defp valid_integer_like?(value) when is_integer(value),
    do: value > 0 and value <= 9_223_372_036_854_775_807

  defp valid_integer_like?(value) when is_binary(value) and byte_size(value) <= 19 do
    match?(
      {number, ""} when number > 0 and number <= 9_223_372_036_854_775_807,
      Integer.parse(value)
    )
  end

  defp valid_integer_like?(_value), do: false

  defp render_error(conn, {:validation, message}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: message})
  end

  defp render_error(conn, :group_conflict) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error:
        "Sharing groups changed. Reopen sharing settings and review the groups before saving."
    })
  end

  defp render_error(conn, :forbidden) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "Forbidden"})
  end

  defp render_error(conn, :not_found) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "Not found"})
  end

  defp render_error(conn, %Ash.Error.Forbidden{}) do
    render_error(conn, :forbidden)
  end

  defp render_error(conn, %Ash.Error.Invalid{} = error) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: Exception.message(error)})
  end

  defp render_error(conn, error) do
    conn
    |> put_status(:internal_server_error)
    |> json(%{error: Exception.message(error)})
  end
end
