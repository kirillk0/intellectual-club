defmodule IntellectualClub.Llm.Auth do
  @moduledoc """
  Resolves API keys or provider-owned OAuth sessions into bearer tokens.
  """
  alias IntellectualClub.Llm.Auth.OpenAIOAuth

  @type options :: %{
          optional(:provider_id) => integer() | nil,
          optional(:actor_id) => integer() | nil,
          optional(:auth_method) => String.t() | nil,
          optional(:api_key) => String.t() | nil
        }

  @spec get_bearer_token(options()) :: {:ok, String.t()} | {:error, String.t()}
  def get_bearer_token(opts) when is_map(opts) do
    case get_bearer_token_with_meta(opts) do
      {:ok, token} -> {:ok, token}
      {:error, message, _meta} -> {:error, message}
    end
  end

  @spec get_bearer_token_with_meta(options()) ::
          {:ok, String.t()} | {:error, String.t(), OpenAIOAuth.error_meta()}
  def get_bearer_token_with_meta(opts) when is_map(opts) do
    case String.trim(Map.get(opts, :auth_method) || "") do
      method when method in ["openai_oauth_refresh_token", "chatgpt_oauth"] ->
        OpenAIOAuth.for_provider(method, Map.get(opts, :provider_id), Map.get(opts, :actor_id))

      _ ->
        key = Map.get(opts, :api_key)

        if is_binary(key) and String.trim(key) != "" do
          {:ok, String.trim(key)}
        else
          {:error, "Provider API key is not set", %{retryable: false, error_kind: "auth"}}
        end
    end
  end
end
