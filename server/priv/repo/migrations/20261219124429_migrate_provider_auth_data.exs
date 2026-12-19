defmodule IntellectualClub.Repo.Migrations.MigrateProviderAuthData do
  @moduledoc "Moves Codex grants into the provider's private authorization document."
  use Ecto.Migration

  def up do
    alter table(:llm_providers) do
      add :auth_data, :map
    end

    execute """
    UPDATE llm_providers SET auth_data = jsonb_build_object('refresh_token', oauth_refresh_token)
    WHERE oauth_refresh_token IS NOT NULL AND btrim(oauth_refresh_token) <> ''
    """

    alter table(:llm_providers) do
      remove :oauth_refresh_token
    end
  end

  def down do
    alter table(:llm_providers) do
      add :oauth_refresh_token, :text
    end

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM llm_providers WHERE auth_method = 'chatgpt_oauth'
                 OR auth_data - 'refresh_token' <> '{}'::jsonb) THEN
        RAISE EXCEPTION 'Remove non-Codex OAuth credentials before rolling back';
      END IF;
    END $$
    """

    execute "UPDATE llm_providers SET oauth_refresh_token = auth_data->>'refresh_token'"

    alter table(:llm_providers) do
      remove :auth_data
    end
  end
end
