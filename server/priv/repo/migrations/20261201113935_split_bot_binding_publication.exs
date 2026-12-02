defmodule IntellectualClub.Repo.Migrations.SplitBotBindingPublication do
  use Ecto.Migration

  def up do
    for table <- [:bot_tool_bindings, :bot_knowledge_blocks] do
      alter table(table) do
        add :shared, :boolean, null: false, default: false
      end
    end

    # Preserve the old transitive access boundary. A per-user slot never ran
    # its underlying tool, including in the owner's own chats.
    execute "UPDATE bot_tool_bindings SET shared = (sharing_mode = 'shared' AND enabled), enabled = (sharing_mode = 'shared' AND enabled)"
    execute "UPDATE bot_knowledge_blocks SET shared = true WHERE enabled"

    alter table(:bot_tool_bindings) do
      remove :sharing_mode
    end

    create table(:bot_user_knowledge_blocks, primary_key: false) do
      add :id, :bigserial, primary_key: true
      add :enabled, :boolean, null: false, default: true
      add :sequence, :bigint, null: false, default: 0
      add :owner_id, references(:users, type: :bigint, on_delete: :delete_all), null: false
      add :bot_id, references(:bots, type: :bigint, on_delete: :delete_all), null: false

      add :knowledge_block_id,
          references(:knowledge_blocks, type: :bigint, on_delete: :delete_all), null: false

      timestamps(
        type: :utc_datetime_usec,
        inserted_at: :created_at,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create unique_index(:bot_user_knowledge_blocks, [:owner_id, :bot_id, :knowledge_block_id],
             name: :bot_user_knowledge_blocks_unique_owner_bot_block_index
           )

    create index(:bot_user_knowledge_blocks, [:bot_id])
    create index(:bot_user_knowledge_blocks, [:knowledge_block_id])
  end

  def down do
    raise Ecto.MigrationError,
          "Publication and enable flags cannot be represented independently in the old schema. Restore a backup to downgrade."
  end
end
