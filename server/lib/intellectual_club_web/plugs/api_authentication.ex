defmodule IntellectualClubWeb.Plugs.ApiAuthentication do
  @moduledoc """
  Choose exactly one API credential. An explicit Authorization header must never
  fall back to a cookie, even on endpoints that require a browser session.
  """
  @behaviour Plug

  require Logger

  import Plug.Conn
  import Phoenix.Controller, only: [json: 2, protect_from_forgery: 1]
  use Gettext, backend: IntellectualClubWeb.Gettext

  alias AshAuthentication.Errors.AuthenticationFailed
  alias AshAuthentication.Strategy.ApiKey
  alias IntellectualClub.Accounts.User
  alias IntellectualClubWeb.{Bff.Helpers, Locale, Plugs.LoadFromSession}

  @impl true
  def init(opts), do: Keyword.validate!(opts, session_only: false)

  @impl true
  def call(conn, opts) do
    case {get_req_header(conn, "authorization"), opts[:session_only]} do
      {[], _} ->
        conn
        |> fetch_session()
        |> protect_from_forgery()
        |> LoadFromSession.call(LoadFromSession.init([]))
        |> AshAuthentication.Plug.Helpers.set_actor(:user)

      {["Bearer " <> token], false} ->
        authenticate(delete_req_header(conn, "authorization"), token)

      _ ->
        unauthorized(conn)
    end
  end

  defp authenticate(conn, "icapp_" <> _ = token) do
    strategy = AshAuthentication.Info.strategy!(User, :app_token)

    case AshAuthentication.Strategy.action(strategy, :sign_in, %{api_key: token}) do
      {:ok, user} ->
        conn
        |> assign(:current_user, user)
        |> Ash.PlugHelpers.set_actor(user)

      # ApiKey.Actions reports no matching user for malformed, wrong or revoked
      # keys. Lookup errors carry the underlying exception instead.
      {:error, %AuthenticationFailed{caused_by: %{module: ApiKey.Actions}}} ->
        unauthorized(conn)

      {:error, %AuthenticationFailed{caused_by: reason}} ->
        unavailable(conn, reason)
    end
  rescue
    error in [
      Ash.Error.Unknown,
      Ash.Error.Framework,
      DBConnection.ConnectionError,
      Postgrex.Error
    ] ->
      unavailable(conn, error)
  end

  defp authenticate(conn, _token), do: unauthorized(conn)

  defp unavailable(conn, error) do
    # Authentication errors can contain the original query, including credentials.
    Logger.warning("App token lookup failed: #{inspect(error.__struct__)}")
    conn |> Locale.call([]) |> Helpers.render_unavailable() |> halt()
  end

  defp unauthorized(conn) do
    conn
    |> Locale.call([])
    |> put_status(:unauthorized)
    |> json(%{error: gettext("Unauthorized")})
    |> halt()
  end
end
