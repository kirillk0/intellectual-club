defmodule IntellectualClubWeb.Bff.AppTokensController do
  @moduledoc """
  Session-only management of the current user's app tokens.
  """
  use IntellectualClubWeb, :controller

  alias IntellectualClub.Accounts.AppToken
  alias IntellectualClubWeb.Bff.Helpers

  plug :no_store

  def index(conn, _params) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, tokens} <- AppToken |> Ash.Query.sort(created_at: :desc) |> Ash.read(actor: actor) do
      json(conn, %{app_tokens: Enum.map(tokens, &summary/1)})
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, _reason} -> Helpers.render_unavailable(conn)
    end
  end

  def create(conn, params) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         name when is_binary(name) <- params["name"],
         {:ok, token} <- Ash.create(AppToken, %{name: name}, action: :issue, actor: actor) do
      conn
      |> put_status(:created)
      |> json(%{app_token: summary(token), token: token.__metadata__.plaintext_api_key})
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, %Ash.Error.Invalid{}} -> invalid_name(conn)
      {:error, _reason} -> Helpers.render_unavailable(conn)
      _ -> invalid_name(conn)
    end
  end

  def delete(conn, %{"id" => id}) do
    with {:ok, actor} <- Helpers.require_actor(conn),
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, token} <- Ash.get(AppToken, id, actor: actor),
         {:ok, _token} <- Ash.update(token, %{}, action: :revoke, actor: actor) do
      send_resp(conn, :no_content, "")
    else
      {:error, %Plug.Conn{} = conn} -> conn
      :error -> not_found(conn)
      {:error, %Ash.Error.Invalid{}} -> not_found(conn)
      {:error, %Ash.Error.Forbidden{}} -> not_found(conn)
      {:error, _reason} -> Helpers.render_unavailable(conn)
    end
  end

  defp summary(token), do: Map.take(token, [:id, :name, :created_at])
  defp no_store(conn, _opts), do: put_resp_header(conn, "cache-control", "no-store")

  defp invalid_name(conn),
    do: conn |> put_status(:unprocessable_entity) |> json(%{detail: gettext("Validation failed")})

  defp not_found(conn), do: conn |> put_status(:not_found) |> json(%{error: gettext("Not found")})
end
