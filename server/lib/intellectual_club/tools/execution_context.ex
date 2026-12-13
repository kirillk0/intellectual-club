defmodule IntellectualClub.Tools.ExecutionContext do
  @moduledoc """
  Immutable per-call execution context passed to tool drivers.
  """

  defstruct [
    :owner_id,
    :chat_id,
    :root_chat_id,
    :message_id,
    :assistant_message_id,
    :step_id,
    :generation_fence_token,
    :provider_type,
    :supports_image_input,
    :supports_audio_input,
    :available_file_external_ids,
    :available_secret_binding_external_ids,
    :tool_call_item_id,
    :tool_call_created_at
  ]
end
