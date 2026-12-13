defmodule IntellectualClub.Generation.RequestImages.ProviderRejection do
  @moduledoc """
  Recognizes provider rejections of image and audio inputs. A rejection can be
  about the contents of one file, a request limit or an unsupported modality.
  Only the first is evidence about file bytes. A path, when available, still
  has to be matched against the actual inputs sent by this transport attempt.
  """

  @max_depth 6
  @max_fields 32
  @max_text_bytes 2_000
  @max_summary_length 300

  @codes ~w(type code status error_type provider_code)
  @messages ~w(message detail description msg raw raw_text error)
  @fields @codes ++
            @messages ++ ~w(param field metadata details fieldViolations field_violations errors)

  # Check these before looking for words that could also occur in unrelated errors.
  @unrelated_patterns [
    ~r/\b(?:context (?:length|window|limit)|maximum context|too many (?:input )?tokens|prompt is too long)\b/i,
    ~r/\b(?:moderation|content (?:policy|filter)|safety|policy violation|misalignment)\b/i,
    ~r/\b(?:authentication|unauthenticated|authorization|unauthorized|permission denied|forbidden|api key|quota|rate limit|billing)\b/i,
    ~r/\b(?:image|audio) (?:output|generation)\b/i,
    ~r/\b(?:server error|internal error|service unavailable|timed? out|timeout|network error|connection error)\b/i
  ]

  # Normalize underscores in error codes as well as in field names. Keep input
  # modality errors distinct from unsupported *formats* of a particular file.
  @patterns [
    {:unsupported, ~r/\bunsupported input (audio|image)\b(?! (?:format|codec|data))/i},
    {:limit, ~r/\b(images?|audio)\b.{0,80}\bmemory limit exceeded\b/i},
    {:unsupported,
     ~r/\b(?:does not|doesn't|do not|don't|cannot|can't) (?:support|accept|handle) (?:input )?(images?|audio|vision|multimodal)\b(?! (?:input )?(?:format|codec|output))/i},
    {:unsupported, ~r/\bno endpoints? (?:found )?that supports? (image|audio) input\b/i},
    {:unsupported, ~r/\bno endpoints? (?:found )?that supports? input (images?|audio)\b/i},
    {:unsupported,
     ~r/\b(images?|audio|vision|multimodal) (?:inputs? )?(?:modality )?(?:is |are )?not (?:supported|enabled|allowed|available)\b/i},
    {:unsupported, ~r/\bunsupported (image|audio) input\b(?! (?:format|codec|data))/i},
    {:unsupported,
     ~r/\b(?:unsupported input modality|input modality not supported):?\s*['"]?(image|audio)\b/i},
    {:limit,
     ~r/\b(images?|audio|media) (?:files? |inputs? |data |payload |recordings? )?(?:dimensions |size |length |duration |count )?(?:exceeds?|exceeded|(?:is |are )?too (?:large|big|long))\b/i},
    {:limit,
     ~r/\b(?:too many|maximum (?:number of|(?:of )?\d+)|at most \d+|only \d+) (?:input )?(images?|audio|media)\b/i},
    {:limit, ~r/\b(images?|audio|media) (?:size |duration |input )?limit exceeded\b/i},
    {:content,
     ~r/\b(?:could not|couldn't|unable to|failed to|cannot|can't) (?:parse|process|decode|read|load|open) (?:the |this |an |your |one or more )?(?:input |provided |uploaded |attached |base64 )?(images?|audio|media)\b/i},
    {:content,
     ~r/\b(?:unsupported|invalid|corrupt(?:ed)?|truncated) (?:base64 |input )?(image|audio)\b(?! (?:output|generation|voice|parameter|model|config))/i},
    {:content,
     ~r/\b(image|audio) (?:input )?(?:format|type|data|file|content|codec|encoding|stream) (?:is )?(?:not supported|unsupported|invalid|not valid|corrupt(?:ed)?)\b/i},
    {:content, ~r/\b(image|audio) (?:parse|decoding|decode|processing) (?:error|failed)\b/i},
    {:content, ~r/\bnot (?:represent )?a valid (image|audio)\b/i},
    {:content, ~r/\bbut the (image|audio) appears to be\b/i},
    {:content, ~r/\b(image|audio) is (?:not valid|invalid|corrupt(?:ed)?)\b/i},
    {:content,
     ~r/\b(?:media|mime) type ['"]?(image|audio)\/[a-z0-9.+-]+['"]? (?:is )?not supported\b/i},
    {:content, ~r/\b(?:invalid|unsupported) (?:media|mime) type:?\s*['"]?(image|audio)\//i},
    {:content, ~r/\b(?:media|mime) type:\s*input should be ['"]?(image|audio)\//i},
    {:content, ~r/\b(?:invalid|corrupt|unsupported) (media) (?:data|file|content|format)\b/i},
    {:content, ~r/\bdoes not match the provided (media) type\b/i}
  ]

  # Do not accept "input" or just a message index as a pointer to a single
  # block. Both messages.0.content.1 and input[0].result[1] occur on the wire.
  @block_path ~r/(?<![\w.])(?:messages|input)(?:\.\d{1,9}|\[\d{1,9}\])\.(?:content|result)(?:\.\d{1,9}|\[\d{1,9}\])(?:\.[a-z_][a-z_0-9]{0,39}|\.\d{1,9}|\[\d{1,9}\]){0,12}(?![\w\[]|\.\w)/

  @type rejection :: %{
          modality: :audio | :image | :media,
          reason: :content | :limit | :unsupported,
          path: [String.t() | non_neg_integer()] | nil
        }
  @type sent_image :: %{required(:sha256) => String.t(), required(:accepted?) => boolean()}

  @doc "Identifies a media-specific invalid request, including provider errors in streams."
  @spec classify(term()) :: rejection() | nil
  def classify(meta) when is_map(meta) do
    fields = error_fields(meta)

    with true <- invalid_request?(meta, fields),
         false <- unrelated?(fields),
         {reason, modality} <- problem(fields),
         true <- Map.get(meta, :status_code) != 413 or reason == :limit,
         true <- Map.get(meta, :status_code) != 404 or reason == :unsupported do
      %{modality: modality, reason: reason, path: block_path(meta, fields)}
    else
      _ -> nil
    end
  end

  def classify(_meta), do: nil

  @doc "Whether a request image was rejected, excluding model-wide lack of image support."
  @spec image_rejection?(map()) :: boolean()
  def image_rejection?(meta) do
    match?(%{modality: :image, reason: reason} when reason != :unsupported, classify(meta))
  end

  @doc """
  The SHA-256 hashes to mark as rejected among the images an attempt sent:
  `{hashes, fallback?}`.

  Images the configuration has accepted before are trusted, so the hashes are
  those of the not yet accepted images. When every sent image was accepted
  before, the evidence contradicts the error; all of them are blamed then, so
  that the retry can still succeed, and `fallback?` is `true`. No sent images
  give `{[], false}`.
  """
  @spec suspects([sent_image()]) :: {[String.t()], boolean()}
  def suspects(sent) when is_list(sent) do
    case Enum.reject(sent, & &1.accepted?) do
      [] -> {hashes(sent), sent != []}
      unaccepted -> {hashes(unaccepted), false}
    end
  end

  defp hashes(images), do: images |> Enum.map(& &1.sha256) |> Enum.uniq() |> Enum.sort()

  @doc "A short diagnostic for the rejection fact: the provider and its error message."
  @spec details(term(), map()) :: String.t()
  def details(provider_type, meta) when is_map(meta) do
    texts = for {key, text} <- error_fields(meta), key in @messages, do: text
    text = Enum.find(texts, &match_problem/1) || List.first(texts) || "provider error"

    summary =
      text
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.slice(0, @max_summary_length)

    "#{provider_type}: #{summary}"
  end

  defp invalid_request?(%{error_kind: kind}, _fields) when kind not in [nil, "http", "provider"],
    do: false

  defp invalid_request?(%{status_code: code}, _fields) when code in [400, 404, 413, 422], do: true

  defp invalid_request?(%{error_kind: "provider"} = meta, fields) do
    is_nil(Map.get(meta, :status_code)) and
      Enum.any?(fields, fn
        {key, value} when key in @codes ->
          String.downcase(value) in [
            "invalid_request",
            "invalid_request_error",
            "invalid_argument"
          ] or
            not is_nil(match_problem(value))

        {"raw", value} ->
          String.contains?(value, "invalid_request")

        _other ->
          false
      end)
  end

  defp invalid_request?(_meta, _fields), do: false

  defp unrelated?(fields) do
    Enum.any?(fields, fn {_key, value} ->
      text = String.replace(value, "_", " ")
      Enum.any?(@unrelated_patterns, &Regex.match?(&1, text))
    end)
  end

  defp problem(fields) do
    matches =
      for {key, text} <- fields,
          key in @messages or key in @codes,
          match = match_problem(text),
          do: match

    # A count/size limit or a model capability error must not poison the
    # per-file rejection cache even if a second message mentions bad content.
    with {reason, modality} <- Enum.min_by(matches, &priority/1, fn -> nil end) do
      if Enum.any?(matches, fn {_, other} -> other != modality end),
        do: {reason, :media},
        else: {reason, modality}
    end
  end

  defp priority({:unsupported, _}), do: 0
  defp priority({:limit, _}), do: 1
  defp priority({:content, _}), do: 2

  defp match_problem(value) do
    text = String.replace(value, "_", " ")

    Enum.find_value(@patterns, fn {reason, pattern} ->
      case Regex.run(pattern, text, capture: :all_but_first) do
        [kind] -> {reason, modality(String.downcase(kind))}
        nil -> nil
      end
    end)
  end

  defp modality("audio"), do: :audio
  defp modality(kind) when kind in ["media", "multimodal"], do: :media
  defp modality(_image_or_vision), do: :image

  # An upstream provider can see different message indices after OpenRouter
  # translates the request. Adapters can also copy metadata.raw to error_text.
  defp block_path(meta, fields) do
    unless Map.get(meta, :provider) in [
             :openrouter,
             "openrouter",
             :openrouter_chat_completion,
             "openrouter_chat_completion"
           ] or
             List.keymember?(fields, "raw", 0) do
      paths =
        for {_key, text} <- fields, [path] <- Regex.scan(@block_path, text), do: parse_path(path)

      case Enum.uniq(paths) do
        [path] -> path
        _other -> nil
      end
    end
  end

  defp parse_path(path) do
    for part <- String.split(path, [".", "[", "]"], trim: true) do
      case Integer.parse(part) do
        {index, ""} -> index
        _other -> part
      end
    end
  end

  # Walk only error envelope fields. Never scan a model's response contents,
  # echoed request, tool arguments, or an arbitrarily large inline data URL.
  defp error_fields(meta) do
    [
      {"message", Map.get(meta, :error_text)}
      | Enum.take(nested_fields(Map.get(meta, :raw_response), @max_depth), @max_fields)
    ]
    |> Enum.flat_map(fn
      {key, text} when is_binary(text) ->
        text =
          text
          |> binary_part(0, min(byte_size(text), @max_text_bytes))
          |> String.replace_invalid()
          |> String.replace(~r/data:[^\s,]+;base64,[a-z0-9+\/=]+/i, "[media]")

        if String.trim(text) == "", do: [], else: [{key, text}]

      _other ->
        []
    end)
    |> Enum.uniq()
  end

  defp nested_fields(_value, 0), do: []
  defp nested_fields(value, _depth) when is_binary(value), do: [{"raw", value}]

  defp nested_fields(map, depth) when is_map(map) do
    Stream.flat_map(@fields, fn key ->
      case Map.get(map, key) do
        nil -> []
        value when is_binary(value) -> [{key, value}]
        value -> nested_fields(value, depth - 1)
      end
    end)
  end

  defp nested_fields(list, depth) when is_list(list) do
    list |> Stream.take(@max_fields) |> Stream.flat_map(&nested_fields(&1, depth - 1))
  end

  defp nested_fields(_other, _depth), do: []
end
