defmodule IntellectualClub.Llm.Auth.OpenAIOAuth do
  @moduledoc """
  Serialized provider-owned OAuth grants. Codex has a fixed client and an ETS
  access-token cache; ChatGPT hands off a complete, persistent session.
  """

  alias IntellectualClub.Llm.Auth.{ChatGPTOAuth, OpenAIOAuthCache}
  alias IntellectualClub.Llm.LlmProvider

  @codex "openai_oauth_refresh_token"
  @chatgpt "chatgpt_oauth"
  @terminal_errors ~w(invalid_grant invalid_refresh_token token_expired refresh_token_expired refresh_token_invalidated refresh_token_reused)

  @default_lock_timeout_ms 15_000
  @retryable_http_status_codes MapSet.new([429, 502, 503, 504, 507, 520])

  @type error_meta :: %{
          optional(:retryable) => boolean(),
          optional(:error_kind) => String.t(),
          optional(:status_code) => integer() | nil
        }

  @spec for_provider(String.t(), integer() | nil, integer() | nil) ::
          {:ok, String.t()} | {:error, String.t(), error_meta()}
  def for_provider(method, id, actor_id) when is_integer(id) and is_integer(actor_id) do
    resolve = fn ->
      case Ash.get(LlmProvider, id, actor: %{id: actor_id}) do
        {:ok, %{auth_method: ^method} = provider} -> resolve(provider)
        _ -> auth_error("OAuth provider is no longer available")
      end
    end

    case resolve.() do
      {:refresh, _} ->
        # Do not serialize healthy sessions. Re-read after acquiring the lock:
        # another caller may have rotated or the owner may have replaced the grant.
        deadline = System.monotonic_time(:millisecond) + lock_timeout_ms()

        with_refresh_lock(
          id,
          fn ->
            case resolve.() do
              {:refresh, provider} -> refresh(provider, System.system_time(:second))
              result -> result
            end
          end,
          deadline
        )

      result ->
        result
    end
  end

  def for_provider(_, _, _), do: auth_error("OAuth provider is not set")

  defp with_refresh_lock(id, resolve, deadline) do
    case :global.trans({{:openai_oauth, id}, self()}, resolve, [node()], 0) do
      :aborted ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining > 0 do
          Process.sleep(min(50, remaining))
          with_refresh_lock(id, resolve, deadline)
        else
          {:error, "Timed out waiting for OAuth token refresh",
           %{retryable: true, error_kind: "timeout"}}
        end

      result ->
        result
    end
  end

  defp resolve(%{auth_method: @codex, auth_data: %{"refresh_token" => token}} = provider)
       when is_binary(token) do
    now = System.system_time(:second)
    # Bind the cache to the last successfully persisted token, not just the provider ID.
    fingerprint = :crypto.hash(:sha256, token)
    key = {:openai_oauth, provider.id}
    threshold = now + refresh_early_seconds()

    case OpenAIOAuthCache.lookup(key) do
      [{^key, access, expiry, ^fingerprint}] when expiry > threshold -> {:ok, access}
      _ -> {:refresh, provider}
    end
  end

  defp resolve(%{auth_method: @chatgpt} = provider) do
    now = System.system_time(:second)

    case ChatGPTOAuth.access_token(provider.auth_data, now) do
      {:ok, token} ->
        {:ok, token}

      :refresh ->
        {:refresh, provider}

      :reauthorize ->
        sign_in_required()

      :not_ready ->
        {:error, "ChatGPT token cannot be refreshed yet", %{retryable: true, error_kind: "auth"}}
    end
  end

  defp resolve(_), do: auth_error("Provider OAuth refresh token is not set")

  defp token_request(%{auth_method: @codex, auth_data: data}) do
    {token_url(),
     [
       grant_type: "refresh_token",
       refresh_token: String.trim(data["refresh_token"]),
       client_id: client_id()
     ]}
  end

  defp token_request(%{auth_method: @chatgpt, auth_data: data}),
    do: {ChatGPTOAuth.token_url(), ChatGPTOAuth.refresh_form(data)}

  defp refresh(provider, now) do
    {url, form} = token_request(provider)

    opts =
      [
        url: url,
        method: :post,
        form: form,
        retry: false,
        redirect: false,
        finch: IntellectualClub.HttpClient.finch_options(connect_timeout_ms()),
        receive_timeout: request_timeout_ms()
      ]
      |> Keyword.merge(req_options())

    case request(opts) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        case normalize_json(body) do
          {:ok, data} -> rotate(provider, data, now)
          :error -> unexpected_response()
        end

      {:ok, %{status: status, body: body}} ->
        refresh_error(provider, status, body)

      {:error, meta} ->
        {:error, "OAuth token refresh failed: network request failed", meta}
    end
  end

  defp request(opts) do
    {:ok, Req.request!(opts)}
  rescue
    exception -> {:error, exception_error_meta(exception)}
  catch
    :exit, reason -> {:error, exit_error_meta(reason)}
  end

  defp rotate(%{auth_method: @codex} = provider, response, now) do
    access = normalize_optional_token(response["access_token"])

    refresh =
      normalize_optional_token(response["refresh_token"]) || provider.auth_data["refresh_token"]

    if access do
      with :ok <- persist(provider, %{"refresh_token" => refresh}) do
        expires = now + normalize_expires_in(response["expires_in"])

        OpenAIOAuthCache.insert(
          {{:openai_oauth, provider.id}, access, expires, :crypto.hash(:sha256, refresh)}
        )

        {:ok, access}
      end
    else
      unexpected_response()
    end
  end

  defp rotate(%{auth_method: @chatgpt} = provider, response, now) do
    case ChatGPTOAuth.rotate(provider.auth_data, response, now) do
      {:ok, data} ->
        with :ok <- persist(provider, data), do: {:ok, data["access_token"]}

      :reauthorize ->
        disconnect(provider)

      :invalid ->
        unexpected_response()
    end
  end

  # Refresh is a private maintenance write under the provider owner's policy,
  # including when an authorized user of a shared configuration triggered it.
  defp persist(provider, data) do
    actor = %{id: provider.owner_id}

    result =
      provider
      |> Ash.Changeset.for_update(:rotate_auth_data, %{auth_data: data}, actor: actor)
      |> Ash.update(actor: actor)

    case result do
      {:ok, _} ->
        :ok

      {:error, _} ->
        auth_error(
          "OAuth credentials changed or could not be saved. Check the provider connection."
        )
    end
  end

  defp refresh_error(provider, status, body) do
    code = error_code(body)

    cond do
      provider.auth_method == @chatgpt and status in [400, 401, 403] and code in @terminal_errors ->
        disconnect(provider)

      code == "refresh_token_reused" ->
        auth_error("OAuth refresh token was already used. Sign in again.")

      true ->
        message =
          if code in (@terminal_errors ++ ["invalid_client", "invalid_scope"]),
            do: ": " <> code,
            else: ""

        {:error, "OAuth token refresh failed (status #{status})" <> message,
         http_error_meta(status)}
    end
  end

  defp error_code(body) do
    case normalize_json(body) do
      {:ok, %{"error" => %{"code" => code}}} -> code
      {:ok, %{"error" => code}} when is_binary(code) -> code
      {:ok, %{"error_description" => code}} -> code
      _ -> nil
    end
  end

  defp disconnect(provider) do
    with :ok <- persist(provider, ChatGPTOAuth.registration(provider.auth_data)),
         do: sign_in_required()
  end

  defp sign_in_required, do: auth_error("Sign in with ChatGPT again using IC Authenticator.")
  defp unexpected_response, do: auth_error("OAuth token refresh returned an unexpected response")
  defp auth_error(message), do: {:error, message, %{retryable: false, error_kind: "auth"}}

  defp http_error_meta(status) when is_integer(status) do
    %{
      status_code: status,
      error_kind: "http",
      retryable: MapSet.member?(@retryable_http_status_codes, status)
    }
  end

  defp exception_error_meta(%Req.TransportError{reason: reason}) do
    %{retryable: true, error_kind: transport_error_kind(reason)}
  end

  defp exception_error_meta(%Req.HTTPError{protocol: :http2, reason: reason})
       when reason in [:unprocessed, :pool_not_available] do
    %{retryable: true, error_kind: "transport"}
  end

  defp exception_error_meta(_exception), do: %{retryable: false, error_kind: "auth"}

  defp exit_error_meta(reason) do
    if retryable_exit_reason?(reason) do
      %{retryable: true, error_kind: exit_error_kind(reason)}
    else
      %{retryable: false, error_kind: "auth"}
    end
  end

  defp retryable_exit_reason?(reason) do
    reason
    |> inspect()
    |> String.downcase()
    |> then(fn text ->
      String.contains?(text, "timeout") or
        String.contains?(text, "transport") or
        String.contains?(text, "econnrefused") or
        String.contains?(text, "closed")
    end)
  end

  defp exit_error_kind(reason) do
    text = reason |> inspect() |> String.downcase()

    if String.contains?(text, "timeout") do
      "timeout"
    else
      "transport"
    end
  end

  defp transport_error_kind(reason) when reason in [:timeout, :request_timeout], do: "timeout"
  defp transport_error_kind(_reason), do: "transport"

  defp normalize_json(body) when is_map(body) do
    {:ok, body}
  end

  defp normalize_json(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> :error
    end
  end

  defp normalize_json(_body), do: :error

  defp normalize_expires_in(value) when is_integer(value) and value > 0, do: value

  defp normalize_expires_in(value) when is_binary(value) do
    value
    |> String.trim()
    |> Integer.parse()
    |> case do
      {int, _rest} when int > 0 -> int
      _ -> default_expires_in_seconds()
    end
  end

  defp normalize_expires_in(_value), do: default_expires_in_seconds()

  defp default_expires_in_seconds do
    3600
  end

  defp normalize_optional_token(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      token -> token
    end
  end

  defp normalize_optional_token(_value), do: nil

  defp refresh_early_seconds do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:refresh_early_seconds, 300)
  end

  defp connect_timeout_ms do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:connect_timeout_ms, 10_000)
  end

  defp request_timeout_ms do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:request_timeout_ms, 30_000)
  end

  defp client_id do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:client_id, "app_EMoamEEZ73f0CkXaXp7hrann")
  end

  defp token_url do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:token_url, "https://auth.openai.com/oauth/token")
  end

  defp req_options do
    Application.get_env(:intellectual_club, :openai_oauth_req_options, [])
  end

  defp lock_timeout_ms do
    Application.get_env(:intellectual_club, :openai_oauth, [])
    |> Keyword.get(:lock_timeout_ms, @default_lock_timeout_ms)
  end
end
