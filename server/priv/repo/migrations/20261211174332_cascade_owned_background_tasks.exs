defmodule IntellectualClub.Repo.Migrations.CascadeOwnedBackgroundTasks do
  @moduledoc """
  Delete a task and its events along with its owned source or child history.
  The previous ON DELETE SET NULL constraints left task payloads behind.
  Rolling back restores those constraints, not the deleted payloads.
  """
  use Ecto.Migration

  @history_refs [
    source_chat_id: :chats,
    source_message_id: :chat_messages,
    source_step_id: :chat_message_steps,
    source_tool_call_item_id: :chat_message_items,
    lifecycle_message_id: :chat_messages,
    target_chat_id: :chats
  ]

  def up do
    # Take the DDL lock before cleanup so an old FK cannot detach another row
    # between the sweep and the switch to cascading constraints.
    execute("LOCK TABLE public.background_tasks IN ACCESS EXCLUSIVE MODE")

    # All launches referenced a persisted tool call. Retrying a step could
    # clear just the step/item anchors while leaving its message and chat intact.
    # The original lifecycle migration backfilled the launch message before
    # handoffs could move that FK. For a recorded launch, a now-null lifecycle
    # is evidence of deletion even if the original tool call still exists.
    # A missing optional target is only evidence of deletion if a legacy
    # subagent recorded a child that no longer exists.
    execute("""
    DELETE FROM public.background_tasks t
    WHERE t.source_chat_id IS NULL OR t.source_message_id IS NULL
       OR t.source_step_id IS NULL OR t.source_tool_call_item_id IS NULL
       OR (t.lifecycle_message_id IS NULL
           AND t.execution_context ->> 'tool_call_item_id' = t.source_tool_call_item_id::text)
       OR (t.target_chat_id IS NULL AND t.adapter IN ('fork', 'spawn')
           AND t.runner_ref ->> (t.adapter || '_chat_id') ~ '^[1-9][0-9]*$'
           AND NOT EXISTS (
             SELECT 1 FROM public.chats c
             WHERE c.id::text = t.runner_ref ->> (t.adapter || '_chat_id')
           ))
    """)

    for {column, parent} <- @history_refs do
      replace_fk(column, parent, ", owner_id", "CASCADE")
    end
  end

  def down do
    for {column, parent} <- @history_refs do
      replace_fk(column, parent, "", "SET NULL")
    end
  end

  defp replace_fk(column, parent, owner_column, on_delete) do
    name = "background_tasks_#{column}_fkey"

    execute("""
    ALTER TABLE public.background_tasks DROP CONSTRAINT #{name},
      ADD CONSTRAINT #{name} FOREIGN KEY (#{column}#{owner_column})
      REFERENCES public.#{parent} (id#{owner_column}) ON DELETE #{on_delete}
    """)
  end
end
