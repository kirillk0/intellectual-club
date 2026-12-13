defmodule IntellectualClub.Chat.UploadPolicy do
  @moduledoc """
  Chat attachment policy derived from the current bot and configuration.
  """

  alias IntellectualClub.AudioProcessor
  alias IntellectualClub.Bots.Bot
  alias IntellectualClub.Chat.Chat
  alias IntellectualClub.Chat.Media
  alias IntellectualClub.Llm.LlmConfiguration
  alias IntellectualClub.Tools.BindingResolver

  @default_max_file_size_bytes 500 * 1024 * 1024
  # Avoid materializing large uploads just for preflight. Request preparation validates
  # all native audio, including files above this threshold and historical attachments.
  @preflight_bytes 1024 * 1024

  @type t :: %{
          allow_any_files: boolean(),
          allow_images: boolean(),
          allow_audio: boolean(),
          max_file_size_bytes: pos_integer()
        }

  @spec default_max_file_size_bytes() :: pos_integer()
  def default_max_file_size_bytes, do: @default_max_file_size_bytes

  @spec load_for_chat(integer(), term()) :: t()
  def load_for_chat(chat_id, actor) when is_integer(chat_id) do
    chat =
      Ash.get!(Chat, chat_id,
        actor: actor,
        load: [
          :bot,
          llm_configuration: [:supports_image_input, :supports_audio_input, provider: [:type]]
        ],
        strict?: true
      )

    tool_resolution = BindingResolver.resolve_for_chat(chat, actor)

    from_chat(chat, artifact_tools_available: tool_resolution.artifact_tools_available)
  end

  @doc """
  Loads the policy a chat would have with `configuration_id` as its configuration.

  Used for actions that switch configuration together with the message (branch
  options). `nil` keeps the chat configuration. The configuration must be
  readable by the actor.
  """
  @spec load_for_chat_configuration(integer(), integer() | nil, term()) ::
          {:ok, t()} | {:error, :llm_configuration_not_accessible}
  def load_for_chat_configuration(chat_id, nil, actor) when is_integer(chat_id),
    do: {:ok, load_for_chat(chat_id, actor)}

  def load_for_chat_configuration(chat_id, configuration_id, actor)
      when is_integer(chat_id) and is_integer(configuration_id) do
    case Ash.get(LlmConfiguration, configuration_id,
           actor: actor,
           load: [provider: [:type]],
           strict?: true
         ) do
      {:ok, %LlmConfiguration{id: ^configuration_id} = configuration} ->
        chat = Ash.get!(Chat, chat_id, actor: actor, load: [:bot], strict?: true)
        chat = %{chat | llm_configuration_id: configuration.id, llm_configuration: configuration}
        tool_resolution = BindingResolver.resolve_for_chat(chat, actor)

        {:ok, from_chat(chat, artifact_tools_available: tool_resolution.artifact_tools_available)}

      _unavailable ->
        {:error, :llm_configuration_not_accessible}
    end
  end

  @spec from_chat(Chat.t(), keyword()) :: t()
  def from_chat(chat, opts \\ [])

  def from_chat(%Chat{} = chat, opts) when is_list(opts) do
    bot =
      case Map.get(chat, :bot) do
        %Bot{} = bot -> bot
        _other -> nil
      end

    configuration =
      case Map.get(chat, :llm_configuration) do
        %LlmConfiguration{} = configuration -> configuration
        _other -> nil
      end

    allow_any_files = bool_true?(Keyword.get(opts, :artifact_tools_available, false))

    allow_images =
      allow_any_files or bool_true?(configuration && configuration.supports_image_input)

    %{
      allow_any_files: allow_any_files,
      allow_images: allow_images,
      allow_audio: allow_any_files or LlmConfiguration.audio_input_enabled?(configuration),
      max_file_size_bytes: normalize_max_file_size(bot && bot.max_file_size_bytes)
    }
  end

  @spec validate_upload(Plug.Upload.t(), t()) :: :ok | {:error, String.t()}
  def validate_upload(%Plug.Upload{} = upload, policy) when is_map(policy) do
    with {:ok, stat} <- File.stat(upload.path),
         :ok <-
           validate_staged_file(
             upload.filename,
             upload.content_type,
             stat.size,
             policy,
             upload.path
           ) do
      :ok
    else
      {:error, :enoent} ->
        {:error, "Uploaded file is no longer available."}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, reason} ->
        {:error, "Failed to inspect uploaded file: #{inspect(reason)}"}
    end
  end

  def validate_upload(_other, _policy), do: {:error, "Invalid file upload."}

  @doc "Rechecks a new attachment against its destination before publishing the message."
  def validate_staged_file(filename, mime_type, size, policy, source) do
    with :ok <- validate_file_spec(filename, mime_type, size, policy) do
      if size <= @preflight_bytes and not policy.allow_any_files and audio_mime_type?(mime_type) do
        validate_audio(source, size)
      else
        :ok
      end
    end
  end

  defp validate_audio(source, size) do
    with {:ok, path} <- audio_path(source),
         {:ok, {:ok, bytes}} <- File.open(path, [:read, :raw, :binary], &:file.read(&1, size + 1)),
         true <- byte_size(bytes) == size,
         {:ok, _metadata} <- AudioProcessor.validate(bytes) do
      :ok
    else
      _ -> {:error, "The attached audio file is invalid or unsupported."}
    end
  end

  defp audio_path(path) when is_binary(path), do: {:ok, path}

  defp audio_path(file_id) when is_integer(file_id) do
    with {:ok, {_file, path}} <- IntellectualClub.Files.load_path(file_id), do: {:ok, path}
  end

  @spec validate_file_spec(String.t() | nil, String.t() | nil, integer(), t()) ::
          :ok | {:error, String.t()}
  def validate_file_spec(filename, mime_type, size, policy)
      when is_integer(size) and is_map(policy) do
    with :ok <- validate_presence(filename),
         :ok <- validate_non_empty(size),
         :ok <- validate_size(filename, size, policy),
         :ok <- validate_type(mime_type, policy) do
      :ok
    end
  end

  def validate_file_spec(_filename, _mime_type, _size, _policy),
    do: {:error, "Invalid file upload."}

  defp validate_presence(filename) do
    case filename |> to_string() |> String.trim() do
      "" -> {:error, "Filename is required."}
      _other -> :ok
    end
  end

  defp validate_non_empty(size) when size <= 0, do: {:error, "File is empty."}
  defp validate_non_empty(_size), do: :ok

  defp validate_size(filename, size, %{max_file_size_bytes: max_size})
       when is_integer(size) and is_integer(max_size) and size > max_size do
    {:error, "File #{inspect(filename)} exceeds the maximum size of #{format_size(max_size)}."}
  end

  defp validate_size(_filename, _size, _policy), do: :ok

  defp validate_type(_mime_type, %{allow_any_files: true}), do: :ok

  defp validate_type(mime_type, policy) do
    images? = Map.get(policy, :allow_images, false)
    audio? = Map.get(policy, :allow_audio, false)

    cond do
      images? and Media.image_mime_type?(mime_type) ->
        :ok

      audio? and audio_mime_type?(mime_type) ->
        :ok

      images? and audio? ->
        {:error, "Only image and audio files are allowed for the current bot and configuration."}

      images? ->
        {:error, "Only image files are allowed for the current bot and configuration."}

      audio? ->
        {:error, "Only audio files are allowed for the current bot and configuration."}

      true ->
        {:error, "File uploads are disabled for the current bot and configuration."}
    end
  end

  defp audio_mime_type?(mime_type) when is_binary(mime_type),
    do: String.starts_with?(String.downcase(String.trim(mime_type)), "audio/")

  defp audio_mime_type?(_mime_type), do: false

  defp normalize_max_file_size(value) when is_integer(value) and value > 0, do: value
  defp normalize_max_file_size(_other), do: @default_max_file_size_bytes

  defp bool_true?(value), do: value in [true, "true", 1, "1"]

  defp format_size(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  defp format_size(bytes) when is_integer(bytes) and bytes < 1024 * 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_size(bytes) when is_integer(bytes),
    do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"
end
