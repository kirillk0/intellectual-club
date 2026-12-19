defmodule IntellectualClub.Llm.Providers.Responses.ModelDiscovery do
  @moduledoc """
  Model discovery for Responses API providers.
  """

  alias IntellectualClub.Llm.Auth
  alias IntellectualClub.Llm.Providers.Common.ModelDiscovery, as: CommonModelDiscovery
  alias IntellectualClub.Llm.Providers.Responses.CodexHeaders
  alias IntellectualClub.Llm.Providers.Responses.Endpoint

  @type model_option :: CommonModelDiscovery.model_option()

  @spec list_models(map()) :: {:ok, [model_option()]} | {:error, String.t()}
  def list_models(provider) when is_map(provider) do
    chatgpt? = Map.get(provider, :auth_method) == "chatgpt_oauth"
    params = if chatgpt?, do: %{}, else: %{"client_version" => "1.0.0"}

    with {:ok, endpoint} <- resolve_endpoint(provider),
         {:ok, token} <- bearer_token(provider),
         {:ok, url} <-
           CommonModelDiscovery.models_url(
             Map.put(provider, :base_url, endpoint.http_base_url),
             params
           ),
         {:ok, body} <-
           CommonModelDiscovery.request_json(
             provider,
             url,
             CodexHeaders.put_account_id(
               [
                 {"authorization", "Bearer " <> token},
                 {"accept", "application/json"}
               ],
               url,
               token
             )
           ) do
      if chatgpt?, do: parse_plan_models(body), else: parse_models(body)
    end
  end

  defp parse_plan_models(%{"models" => models}) when is_list(models) do
    parse_models(%{"models" => Enum.filter(models, &match?(%{"visibility" => "list"}, &1))})
  end

  defp parse_plan_models(body), do: parse_models(body)

  defp resolve_endpoint(provider) do
    case Endpoint.resolve(Map.get(provider, :base_url)) do
      {:ok, endpoint} -> {:ok, endpoint}
      {:error, :invalid_base_url} -> {:error, "Provider base URL is invalid."}
    end
  end

  @doc false
  @spec parse_models(map()) :: {:ok, [model_option()]} | {:error, String.t()}
  def parse_models(%{"data" => []}), do: {:ok, []}

  def parse_models(%{"data" => data}) when is_list(data) do
    data
    |> Enum.map(&openai_model_option/1)
    |> CommonModelDiscovery.normalize_model_options()
  end

  def parse_models(%{"models" => []}), do: {:ok, []}

  def parse_models(%{"models" => models}) when is_list(models) do
    models
    |> Enum.map(&codex_model_option/1)
    |> CommonModelDiscovery.normalize_model_options()
  end

  def parse_models(_body), do: {:error, "Unsupported model list response."}

  defp bearer_token(provider) do
    Auth.get_bearer_token(%{
      provider_id: Map.get(provider, :id),
      auth_method: Map.get(provider, :auth_method),
      api_key: Map.get(provider, :api_key),
      actor_id: Map.get(provider, :owner_id)
    })
  end

  defp openai_model_option(%{"id" => id} = model) when is_binary(id) do
    %{
      id: String.trim(id),
      label: CommonModelDiscovery.label_or_id(Map.get(model, "name"), id),
      context_length:
        CommonModelDiscovery.parse_positive_integer(Map.get(model, "context_length")),
      supports_audio_input: CommonModelDiscovery.supports_audio_input?(model),
      supports_image_input:
        CommonModelDiscovery.input_modalities_include_image?(
          get_in(model, ["architecture", "input_modalities"])
        )
    }
  end

  defp openai_model_option(_model), do: nil

  defp codex_model_option(%{"slug" => slug} = model) when is_binary(slug) do
    %{
      id: String.trim(slug),
      label: CommonModelDiscovery.label_or_id(Map.get(model, "display_name"), slug),
      context_length:
        CommonModelDiscovery.parse_positive_integer(Map.get(model, "context_window")) ||
          CommonModelDiscovery.parse_positive_integer(Map.get(model, "max_context_window")),
      supports_audio_input: CommonModelDiscovery.supports_audio_input?(model),
      supports_image_input:
        CommonModelDiscovery.input_modalities_include_image?(Map.get(model, "input_modalities"))
    }
  end

  defp codex_model_option(_model), do: nil
end
