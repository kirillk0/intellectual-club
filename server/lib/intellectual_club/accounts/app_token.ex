defmodule IntellectualClub.Accounts.AppToken do
  @moduledoc """
  A revocable API key acting as its owner. Only issuance returns the plaintext.
  """

  use IntellectualClub.Resource,
    domain: IntellectualClub.Accounts,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table("app_tokens")
    repo(IntellectualClub.Repo)

    references do
      reference(:owner, on_delete: :delete)
    end

    custom_indexes do
      index([:owner_id], where: "revoked_at IS NULL")
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute :name, :string do
      allow_nil?(false)
      constraints(trim?: true, allow_empty?: false, max_length: 80)
    end

    attribute :api_key_hash, :binary do
      allow_nil?(false)
      sensitive?(true)
    end

    create_timestamp(:created_at)
    attribute(:revoked_at, :utc_datetime_usec)
  end

  relationships do
    belongs_to :owner, IntellectualClub.Accounts.User,
      allow_nil?: false,
      attribute_type: :integer
  end

  actions do
    defaults([:read])

    create :issue do
      accept([:name])
      change(relate_actor(:owner))

      change(
        {AshAuthentication.Strategy.ApiKey.GenerateApiKey, prefix: "icapp", hash: :api_key_hash}
      )
    end

    update :revoke do
      accept([])
      change(set_attribute(:revoked_at, &DateTime.utc_now/0))
    end
  end

  policies do
    bypass [action(:read), AshAuthentication.Checks.AshAuthenticationInteraction] do
      authorize_if always()
    end

    policy always() do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if actor_present()
    end

    policy action([:read, :revoke]) do
      authorize_if expr(owner_id == ^actor(:id) and is_nil(revoked_at))
    end
  end
end
