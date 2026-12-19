defmodule IntellectualClub.Llm.LlmProvider do
  @moduledoc """
  Provider configuration for LLM API calls.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Llm,
    extensions: [AshJsonApi.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias IntellectualClub.Duplication
  alias IntellectualClub.Llm.Changes.ValidateProviderAuth
  alias IntellectualClub.Llm.LlmConfiguration
  alias IntellectualClub.Llm.Validations.ValidCustomHeaders

  require Ash.Query

  @editable_fields ~w(name type auth_method base_url api_key auth_data custom_headers)a

  postgres do
    table("llm_providers")
    repo(IntellectualClub.Repo)
  end

  attributes do
    integer_primary_key(:id)

    attribute :name, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :type, :string do
      allow_nil?(false)
      public?(true)
      default("openrouter_chat_completion")
    end

    attribute :auth_method, :string do
      allow_nil?(false)
      public?(true)
      default("api_key")
    end

    attribute :base_url, :string do
      allow_nil?(true)
      public?(true)
    end

    attribute :custom_headers, :map do
      allow_nil?(false)
      default(%{})
      constraints(preserve_nil_values?: true)
      sensitive?(true)
    end

    attribute :api_key, :string do
      allow_nil?(true)
    end

    attribute :auth_data, :map do
      allow_nil?(true)
      sensitive?(true)
    end

    create_timestamp(:created_at)
    update_timestamp(:updated_at)
  end

  relationships do
    belongs_to :owner, IntellectualClub.Accounts.User,
      allow_nil?: false,
      attribute_type: :integer

    has_many :configurations, IntellectualClub.Llm.LlmConfiguration do
      destination_attribute(:provider_id)
    end
  end

  calculations do
    calculate :credentials_present, {:array, :string}, fn records, _context ->
      Enum.map(records, fn record ->
        credentials = []

        credentials =
          if credential_present?(Map.get(record, :api_key)) do
            ["api_key" | credentials]
          else
            credentials
          end

        credentials =
          if credential_present?(get_in(record.auth_data, ["refresh_token"])) do
            ["auth_data" | credentials]
          else
            credentials
          end

        Enum.reverse(credentials)
      end)
    end do
      public? true
      load [:api_key, :auth_data]
    end

    # The optional reconnect code contains registration identifiers, never credentials.
    calculate :chatgpt_registration, :map, fn records, context ->
      Enum.map(records, fn record ->
        if record.auth_method == "chatgpt_oauth" and not is_nil(context.actor) and
             record.owner_id == context.actor.id and is_map(record.auth_data) do
          Map.take(record.auth_data, ["client_id", "ext_agent_host_id"])
        end
      end)
    end do
      public?(true)
      filterable?(false)
      sortable?(false)
      load [:auth_data, :auth_method, :owner_id]
    end

    # The private attribute is available to generation for shared configurations.
    # Only expose its contents to the owner in JSON:API, even on explicit field selection.
    calculate :editable_custom_headers,
              :map,
              expr(if(owner_id == ^actor(:id), do: custom_headers, else: %{})) do
      public?(true)
      sensitive?(true)
      filterable?(false)
      sortable?(false)
    end

    calculate :can_edit, :boolean, expr(owner_id == ^actor(:id)) do
      public?(true)
    end

    calculate :shared_incoming,
              :boolean,
              expr(
                owner_id != ^actor(:id) and
                  exists(configurations.shares.user_group.memberships, user_id == ^actor(:id))
              ) do
      public?(true)
    end

    calculate :shared_outgoing, :boolean, expr(exists(configurations.shares, not is_nil(id))) do
      public?(true)
    end
  end

  json_api do
    type "llm-providers"
    field_names(editable_custom_headers: :custom_headers)
  end

  actions do
    defaults([:read])

    destroy :destroy do
      primary?(true)
      require_atomic?(false)

      change fn changeset, context ->
        Ash.Changeset.before_action(changeset, fn changeset ->
          query =
            LlmConfiguration
            |> Ash.Query.filter(provider_id == ^changeset.data.id)
            |> Ash.Query.select([:model_name, :note])
            |> Ash.Query.sort(:id)

          case Ash.read(query, actor: context.actor, authorize?: context.authorize?) do
            {:ok, []} ->
              changeset

            {:ok, configurations} ->
              labels = Enum.map_join(configurations, "; ", &configuration_label/1)

              Ash.Changeset.add_error(changeset,
                message: "Cannot delete provider. It is used by configurations: #{labels}"
              )

            {:error, error} ->
              Ash.Changeset.add_error(changeset, error)
          end
        end)
      end
    end

    read :api_read do
      prepare fn query, _context ->
        Ash.Query.load(query, [:credentials_present])
      end
    end

    create :create do
      accept(@editable_fields)
      validate(ValidCustomHeaders)
      change(relate_actor(:owner))
      change({ValidateProviderAuth, []})
    end

    create :duplicate do
      argument :id, :integer do
        allow_nil?(false)
      end

      change(relate_actor(:owner))

      change fn changeset, _context ->
        actor = changeset.context[:private][:actor]
        source_id = Ash.Changeset.get_argument(changeset, :id)

        source =
          __MODULE__
          |> Ash.get!(source_id, actor: actor)

        preserve_credentials? = Duplication.owned_by_actor?(source.owner_id, actor)

        # Two independently rotating providers cannot share the same refresh token.
        missing_credentials? = !preserve_credentials? or source.auth_method != "api_key"

        changeset
        |> Ash.Changeset.put_context(:duplicate_without_credentials, missing_credentials?)
        |> Ash.Changeset.change_attributes(%{
          name: Duplication.next_copy_label(source.name),
          type: source.type,
          auth_method: source.auth_method,
          base_url: source.base_url,
          custom_headers: if(preserve_credentials?, do: source.custom_headers, else: %{}),
          api_key: if(!missing_credentials?, do: source.api_key, else: nil)
        })
      end

      change({ValidateProviderAuth, []})
    end

    update :update do
      accept(@editable_fields)
      validate(ValidCustomHeaders)
      require_atomic?(false)
      change(&IntellectualClub.Files.ImageProviderVerdicts.clear_on_route_change/2)
      change({ValidateProviderAuth, []})
    end

    # A late response must not overwrite a newly imported or cleared session.
    update :rotate_auth_data do
      public?(false)
      accept([:auth_data])
      require_atomic?(false)

      change fn changeset, _context ->
        provider = changeset.data

        Ash.Changeset.filter(
          changeset,
          expr(auth_method == ^provider.auth_method and auth_data == ^provider.auth_data)
        )
      end
    end

    # Leaves the provider in the same "credentials missing" state as a
    # duplicate of a provider owned by someone else, so it is not validated.
    update :clear_auth_data do
      public?(false)
      accept([])
      change(set_attribute(:auth_data, nil))
      require_atomic?(false)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if relates_to_actor_via(:owner)

      authorize_if expr(
                     exists(configurations.shares.user_group.memberships, user_id == ^actor(:id))
                   )
    end

    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type([:update, :destroy]) do
      authorize_if relates_to_actor_via(:owner)
    end
  end

  defp credential_present?(value) when is_binary(value), do: String.trim(value) != ""
  defp credential_present?(_value), do: false

  defp configuration_label(configuration) do
    note = String.trim(configuration.note || "")
    label = "##{configuration.id} — #{configuration.model_name}"
    if note == "", do: label, else: "#{label} (#{note})"
  end
end
