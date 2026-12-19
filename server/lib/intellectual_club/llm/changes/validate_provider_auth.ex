defmodule IntellectualClub.Llm.Changes.ValidateProviderAuth do
  @moduledoc """
  Validates provider type, auth method, and credential requirements.
  """

  use Ash.Resource.Change

  alias Ash.Changeset
  alias IntellectualClub.Llm.Providers.Common.Registry

  @impl true
  def change(changeset, _opts, _context) do
    Changeset.before_action(changeset, fn changeset ->
      provider = provider_attributes(changeset)
      duplicate_without_credentials? = changeset.context[:duplicate_without_credentials] == true

      clearing? =
        provider.auth_method in ["openai_oauth_refresh_token", "chatgpt_oauth"] and
          changeset.action_type == :update and
          Changeset.changing_attribute?(changeset, :auth_data) and
          is_nil(provider.auth_data) and provider.auth_method == changeset.data.auth_method

      case Registry.fetch(Map.get(provider, :type)) do
        {:ok, provider_module} ->
          case provider_module.validate_provider(provider,
                 duplicate_without_credentials?: duplicate_without_credentials? or clearing?
               ) do
            :ok -> check_registration(changeset, provider)
            {:error, errors} -> add_errors(changeset, errors)
          end

        {:error, :unknown_provider_type} ->
          Changeset.add_error(changeset, field: :type, message: "is not available")
      end
    end)
  end

  defp provider_attributes(changeset) do
    %{
      type: Changeset.get_attribute(changeset, :type) || "openrouter_chat_completion",
      auth_method: Changeset.get_attribute(changeset, :auth_method) || "api_key",
      api_key: Changeset.get_attribute(changeset, :api_key),
      auth_data: Changeset.get_attribute(changeset, :auth_data)
    }
  end

  defp check_registration(changeset, %{auth_method: "chatgpt_oauth", auth_data: %{} = data}) do
    old = changeset.data.auth_data

    if is_map(old) and old["client_id"] == data["client_id"] and
         (old["subject"] != data["subject"] or
            old["ext_agent_host_id"] != data["ext_agent_host_id"]) do
      Changeset.add_error(changeset,
        field: :auth_data,
        message: "The ChatGPT account or host does not match the saved registration."
      )
    else
      changeset
    end
  end

  defp check_registration(changeset, _provider), do: changeset

  defp add_errors(changeset, errors) when is_list(errors) do
    Enum.reduce(errors, changeset, fn {field, message}, changeset ->
      Changeset.add_error(changeset, field: field, message: message)
    end)
  end
end
