defmodule IntellectualClub.Llm.Auth.ChatGPTOAuth do
  @moduledoc """
  Direct ChatGPT plan credentials imported from IC Authenticator. The native
  client verifies the OIDC identity. The server only uses the bearer grant,
  and never accepts issuer or refresh endpoint overrides from the document.
  """

  @plan_scope "chatgpt.tokens.use.direct"
  @host_id ~r/\Aurn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i
  @registration_fields ~w(version client_id ext_agent_host_id subject)
  @token_url "https://auth.openai.com/api/accounts/oauth/token"
  @resource "https://api.openai.com/v1"

  def token_url, do: @token_url

  def refresh_form(data) do
    [
      grant_type: "refresh_token",
      client_id: data["client_id"],
      refresh_token: data["refresh_token"],
      resource: @resource
    ]
  end

  def validate(%{"version" => 1} = data) do
    cond do
      not Enum.all?(~w(client_id subject access_token refresh_token id_token), &token?(data[&1])) or
        not Regex.match?(~r/\A[a-zA-Z0-9_-]{1,200}\z/, data["client_id"]) or
        data["client_id"] == "dynamic_agent_client" or
        not is_binary(data["ext_agent_host_id"]) or
        not Regex.match?(@host_id, data["ext_agent_host_id"]) or
        not timestamp?(data["expires_at"]) or
          not (data["earliest_refresh_at"] in [nil, 0] or timestamp?(data["earliest_refresh_at"])) ->
        invalid_credentials()

      not plan_granted?(data["scopes"]) ->
        {:error, auth_data: "ChatGPT plan usage was not granted. Sign in again to enable it."}

      true ->
        :ok
    end
  end

  def validate(_), do: invalid_credentials()

  defp invalid_credentials,
    do:
      {:error,
       auth_data: "Paste the complete Sign in with ChatGPT credentials from IC Authenticator."}

  defp plan_granted?(scopes),
    do: is_list(scopes) and Enum.all?(scopes, &is_binary/1) and @plan_scope in scopes

  defp timestamp?(value), do: is_integer(value) and value > 0

  defp token?(value),
    do: is_binary(value) and value != "" and not String.contains?(value, ["\n", "\r", " ", "\t"])

  def registration(data), do: Map.take(data, @registration_fields)

  # Never refresh before the server's lower bound, even with an empty ETS cache.
  def access_token(data, now) do
    expires = data["expires_at"]
    ready? = now >= (data["earliest_refresh_at"] || 0)

    cond do
      validate(data) != :ok -> :reauthorize
      ready? and expires <= now + 60 -> :refresh
      now >= expires -> :not_ready
      true -> {:ok, data["access_token"]}
    end
  end

  def rotate(data, response, now) do
    with %{"access_token" => access, "refresh_token" => refresh, "expires_in" => lifetime} <-
           response,
         true <- token?(access) and token?(refresh) and timestamp?(lifetime) do
      scopes =
        case Map.fetch(response, "scope") do
          :error -> data["scopes"]
          {:ok, value} when is_binary(value) -> String.split(value)
          _ -> []
        end

      if plan_granted?(scopes) do
        # Keep the identity from the verified interactive sign-in, not an unverified replacement ID token.
        {:ok,
         Map.merge(data, %{
           "access_token" => access,
           "refresh_token" => refresh,
           "expires_at" => now + lifetime,
           "earliest_refresh_at" => earliest(response["earliest_refresh_at"]),
           "scopes" => scopes
         })}
      else
        :reauthorize
      end
    else
      _ -> :invalid
    end
  end

  defp earliest(value) when is_integer(value) and value > 0, do: value

  defp earliest(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _} -> DateTime.to_unix(datetime)
      _ -> nil
    end
  end

  defp earliest(_), do: nil
end
