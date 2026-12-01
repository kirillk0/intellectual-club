defmodule IntellectualClub.Repo.Migrations.RemoveLegacyAgentBackgroundFunctions do
  @moduledoc """
  Removes obsolete agent management background status/wait/cancel function overrides
  now replaced by the auto-injected `background_tasks` tool namespace.
  """

  use Ecto.Migration

  def up do
    execute("""
    DELETE FROM tool_functions tf
    USING tool_instances ti
    WHERE tf.tool_instance_id = ti.id
      AND ti.type = 'native-agent-management'
      AND tf.name IN ('check_background_task_status', 'wait_backround_tasks', 'cancel_background_task')
    """)
  end

  def down do
    :ok
  end
end
