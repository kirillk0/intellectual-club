defmodule IntellectualClub.Llm.Providers.Common.AuthValidation do
  @moduledoc """
  Shared validation for provider metadata backed by existing credential fields.
  """

  @spec validate(map(), keyword()) :: :ok | {:error, keyword(String.t())}
  def validate(provider, opts) when is_map(provider) and is_list(opts) do
    metadata = Keyword.fetch!(opts, :metadata)
    duplicate_without_credentials? = Keyword.get(opts, :duplicate_without_credentials?, false)
    auth_method = normalize_id(Map.get(provider, :auth_method)) || metadata.default_auth_method
    auth_methods = Map.get(metadata, :auth_methods, [])

    case Enum.find(auth_methods, &(Map.get(&1, :value) == auth_method)) do
      nil ->
        {:error, auth_method: "unsupported auth method"}

      method ->
        validate_required_credential(provider, method, duplicate_without_credentials?)
    end
  end

  defp validate_required_credential(_provider, _method, true), do: :ok

  defp validate_required_credential(provider, method, false) do
    credential = Map.get(method, :credential)
    required? = Map.get(method, :required, true)

    cond do
      credential in [nil, ""] or required? == false ->
        :ok

      credential == "api_key" and blank?(Map.get(provider, :api_key)) ->
        {:error, api_key: "is required"}

      credential == "auth_data" ->
        validate_auth_data(method.value, Map.get(provider, :auth_data))

      credential == "api_key" ->
        :ok

      true ->
        {:error, auth_method: "uses unsupported credential field"}
    end
  end

  defp validate_auth_data("openai_oauth_refresh_token", %{"refresh_token" => token} = data)
       when map_size(data) == 1 and is_binary(token) do
    if blank?(token), do: {:error, auth_data: "is required"}, else: :ok
  end

  defp validate_auth_data("chatgpt_oauth", data),
    do: IntellectualClub.Llm.Auth.ChatGPTOAuth.validate(data)

  defp validate_auth_data(_, _), do: {:error, auth_data: "is required"}

  defp normalize_id(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      id -> id
    end
  end

  defp normalize_id(_value), do: nil

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: true
end
