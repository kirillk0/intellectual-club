defmodule IntellectualClub.Generation.Context.ConfigurationRequiredError do
  @moduledoc "Generation was requested without an available LLM configuration."
  defexception message: "Select a configuration for this chat before starting generation."
end
