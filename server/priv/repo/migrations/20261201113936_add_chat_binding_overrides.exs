defmodule IntellectualClub.Repo.Migrations.AddChatBindingOverrides do
  use Ecto.Migration

  def up do
    create table(:chat_binding_overrides) do
      add :enabled, :boolean, null: false
      add :chat_id, references(:chats, on_delete: :delete_all), null: false
      add :bot_block_id, references(:bot_knowledge_blocks, on_delete: :delete_all)
      add :personal_block_id, references(:bot_user_knowledge_blocks, on_delete: :delete_all)
      add :bot_tool_id, references(:bot_tool_bindings, on_delete: :delete_all)
      add :personal_tool_id, references(:bot_user_tool_bindings, on_delete: :delete_all)
    end

    create constraint(:chat_binding_overrides, :chat_binding_overrides_one_target,
             check:
               "num_nonnulls(bot_block_id, personal_block_id, bot_tool_id, personal_tool_id) = 1"
           )

    create index(:chat_binding_overrides, [:chat_id])

    for kind <- [:bot_block, :personal_block, :bot_tool, :personal_tool] do
      create unique_index(:chat_binding_overrides, [String.to_atom("#{kind}_id"), :chat_id],
               name: "chat_binding_overrides_#{kind}_chat_index"
             )
    end

    execute """
    CREATE FUNCTION clear_chat_binding_overrides_on_bot_change() RETURNS trigger AS $$
    BEGIN
      DELETE FROM chat_binding_overrides WHERE chat_id = NEW.id;
      RETURN NULL;
    END;
    $$ LANGUAGE plpgsql;
    """

    execute """
    CREATE TRIGGER chat_binding_overrides_bot_change AFTER UPDATE OF bot_id ON chats
    FOR EACH ROW WHEN (OLD.bot_id IS DISTINCT FROM NEW.bot_id)
    EXECUTE FUNCTION clear_chat_binding_overrides_on_bot_change()
    """
  end

  def down do
    execute "DROP TRIGGER chat_binding_overrides_bot_change ON chats"
    execute "DROP FUNCTION clear_chat_binding_overrides_on_bot_change()"
    drop table(:chat_binding_overrides)
  end
end
