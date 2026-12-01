defmodule IntellectualClub.Repo.Migrations.RenameReservedBackgroundTasksAliases do
  @moduledoc """
  Renames any pre-existing tool instances using the now-reserved
  `background_tasks` alias so they do not collide with the built-in
  `background_tasks__wait` / `background_tasks__cancel` quasi-alias.
  """

  use Ecto.Migration

  def up do
    execute("""
    DO $$
    DECLARE
      rec RECORD;
      candidate TEXT;
      suffix INTEGER;
    BEGIN
      FOR rec IN
        SELECT id, owner_id
        FROM tool_instances
        WHERE LOWER(alias) = 'background_tasks'
        ORDER BY owner_id, id
      LOOP
        candidate := 'background_tasks_tool';
        suffix := 2;

        WHILE EXISTS (
          SELECT 1
          FROM tool_instances
          WHERE owner_id = rec.owner_id
            AND id <> rec.id
            AND LOWER(alias) = LOWER(candidate)
        ) LOOP
          candidate := 'background_tasks_tool_' || suffix::TEXT;
          suffix := suffix + 1;
        END LOOP;

        UPDATE tool_instances
        SET alias = candidate
        WHERE id = rec.id;
      END LOOP;
    END $$;
    """)
  end

  def down do
    :ok
  end
end
