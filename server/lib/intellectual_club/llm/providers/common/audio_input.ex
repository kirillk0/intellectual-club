defmodule IntellectualClub.Llm.Providers.Common.AudioInput do
  @moduledoc """
  Audio formats expressible by the supported API protocols. These are not
  model-specific limits. Unrestricted adapters still need an explicit input
  capability and a recording recognized by AudioProcessor.
  """

  def supported?(provider, mime) when provider in ["responses", "responses_wss"],
    do: mime in ~w(audio/wav audio/mpeg audio/mp4 audio/webm audio/ogg)

  def supported?("nvidia_build_chat_completion", mime), do: mime in ~w(audio/wav audio/mpeg)

  def supported?("openrouter_chat_completion", mime),
    do: mime in ~w(audio/wav audio/mpeg audio/aiff audio/aac audio/ogg audio/flac audio/mp4)

  def supported?(_provider, _mime), do: true

  def chat_format("audio/mpeg"), do: "mp3"
  def chat_format("audio/mp4"), do: "m4a"
  def chat_format("audio/" <> format), do: format
end
