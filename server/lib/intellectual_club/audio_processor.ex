defmodule IntellectualClub.AudioProcessor do
  @moduledoc """
  Lightweight content detection for model audio inputs. Checks container boundaries
  and audio headers, not decodability. Never treats a video track as audio, even
  when a file is named .m4a or its first track contains audio.
  """

  @spec validate(binary()) :: {:ok, %{mime_type: String.t()}} | {:error, :invalid_audio}
  def validate(payload) do
    case detect(payload) do
      nil -> {:error, :invalid_audio}
      mime -> {:ok, %{mime_type: mime}}
    end
  end

  defp detect(<<"RIFF", size::little-32, "WAVE", chunks::binary>>) do
    if size in [byte_size(chunks) + 4, 0xFFFFFFFF] and waveform?(chunks, :wav, false),
      do: "audio/wav"
  end

  defp detect(<<"FORM", size::32, type::binary-size(4), chunks::binary>>)
       when type in ["AIFF", "AIFC"] do
    if size == byte_size(chunks) + 4 and waveform?(chunks, :aiff, false), do: "audio/aiff"
  end

  defp detect(<<"fLaC", last::1, 0::7, 34::24, _::80, rate::20, _::172, rest::binary>>)
       when rate > 0 do
    if flac_frames?(last, rest), do: "audio/flac"
  end

  defp detect(<<"OggS", _::binary>> = payload) do
    if ogg_pages?(payload, nil, :first), do: "audio/ogg"
  end

  defp detect(<<_::32, "ftyp", _::binary>> = payload) do
    if mp4?(payload, false, false), do: "audio/mp4"
  end

  defp detect(<<0x1A45DFA3::32, _::binary>> = payload) do
    if webm?(payload), do: "audio/webm"
  end

  defp detect(
         <<"ID3", version, _revision, _flags, 0::1, a::7, 0::1, b::7, 0::1, c::7, 0::1, d::7,
           rest::binary>>
       )
       when version in 2..4 do
    size = ((a * 128 + b) * 128 + c) * 128 + d

    case rest do
      <<_::binary-size(^size), frames::binary>> -> audio_frame(frames)
      _ -> nil
    end
  end

  defp detect(payload), do: audio_frame(payload)

  # MPEG Layer III. Check that a full frame fits, not just an ID3 tag or a sync word.
  @mpeg1 {0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320}
  @mpeg2 {0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160}
  defp audio_frame(
         <<0x7FF::11, version::2, 1::2, _::1, bitrate::4, sample::2, padding::1, _::9, _::binary>> =
           data
       )
       when version != 1 and bitrate in 1..14 and sample < 3 do
    rate = elem({44_100, 48_000, 32_000}, sample)
    kbps = elem(if(version == 3, do: @mpeg1, else: @mpeg2), bitrate)
    bytes = div(if(version == 0, do: 288_000, else: 144_000) * kbps, rate) + padding
    if bytes <= byte_size(data), do: "audio/mpeg"
  end

  # AAC in ADTS frames, including the optional CRC.
  defp audio_frame(
         <<0xFFF::12, _::1, 0::2, no_crc::1, _::2, sample::4, _::8, size::13, _::13, _::binary>> =
           data
       )
       when sample <= 12 do
    if size > 9 - 2 * no_crc and size <= byte_size(data), do: "audio/aac"
  end

  defp audio_frame(_), do: nil

  defp waveform?(<<"data", 0xFFFFFFFF::32, _byte, _::binary>>, :wav, true), do: true

  defp waveform?(<<key::binary-size(4), len::binary-size(4), rest::binary>>, kind, format?) do
    size = :binary.decode_unsigned(len, if(kind == :wav, do: :little, else: :big))
    pad = rem(size, 2)

    case {kind, key, rest} do
      {:wav, "data", _} ->
        format? and size > 0 and size <= byte_size(rest)

      {:aiff, "SSND", <<offset::32, _::32, _::binary>>} ->
        format? and size > 8 + offset and size <= byte_size(rest)

      {_, _, <<part::binary-size(^size), _::binary-size(^pad), tail::binary>>} ->
        waveform?(tail, kind, format? or valid_format?(kind, key, part))

      _ ->
        false
    end
  end

  defp waveform?(_, _, _), do: false

  defp valid_format?(
         :wav,
         "fmt ",
         <<tag::little-16, channels::little-16, rate::little-32, _::32, align::little-16, _::16,
           _::binary>>
       ),
       do: tag > 0 and channels > 0 and rate > 0 and align > 0

  defp valid_format?(:aiff, "COMM", <<channels::16, frames::32, bits::16, rate::80, _::binary>>),
    do: channels > 0 and frames > 0 and bits > 0 and rate > 0

  defp valid_format?(_, _, _), do: false

  defp flac_frames?(1, <<0x3FFE::14, _::2, _::32, _::binary>>), do: true

  defp flac_frames?(0, <<last::1, _::7, size::24, _::binary-size(size), rest::binary>>),
    do: flac_frames?(last, rest)

  defp flac_frames?(_, _), do: false

  # A single logical Ogg audio stream. Reject multiplexed audio/video containers.
  defp ogg_pages?(<<>>, _, :samples), do: true

  defp ogg_pages?(
         <<"OggS", 0, _::72, id::32, _::64, n, table::binary-size(n), rest::binary>>,
         serial,
         state
       )
       when is_nil(serial) or serial == id do
    size = for <<v <- table>>, reduce: 0, do: (sum -> sum + v)

    case rest do
      <<page::binary-size(^size), tail::binary>> ->
        next = ogg_packets(table, page, state)
        next != :invalid and ogg_pages?(tail, id, next)

      _ ->
        false
    end
  end

  defp ogg_pages?(_, _, _), do: false

  # A lacing value of 255 continues the same packet, possibly on another page.
  # Classify by its first segment, but only count it once the packet ends.
  defp ogg_packets(_, _, :samples), do: :samples
  defp ogg_packets(<<>>, _, state), do: state

  defp ogg_packets(<<size, table::binary>>, page, state) do
    <<segment::binary-size(^size), rest::binary>> = page

    case ogg_packet(state, segment) do
      :invalid -> :invalid
      next when size == 255 -> ogg_packets(table, rest, {:continued, next})
      next -> ogg_packets(table, rest, next)
    end
  end

  defp ogg_packet({:continued, next}, _), do: next
  defp ogg_packet(:first, <<"OpusHead", _::88, _::binary>>), do: :opus
  defp ogg_packet(:first, <<1, "vorbis", _::184, _::binary>>), do: :other
  defp ogg_packet(:first, <<127, "FLAC", _::binary>>), do: :other
  defp ogg_packet(:first, _), do: :invalid
  defp ogg_packet(:opus, <<"OpusTags", _::binary>>), do: :opus
  defp ogg_packet(:opus, <<"OpusHead", _::binary>>), do: :invalid
  defp ogg_packet(state, <<>>), do: state
  defp ogg_packet(_, _), do: :samples

  # MP4 boxes are traversed only at file/moov/trak/mdia boundaries. Check every
  # track's handler rather than inferring its type from brands or the filename.
  defp mp4?(<<>>, audio?, data?), do: audio? and data?

  defp mp4?(boxes, audio?, data?) do
    case box(boxes) do
      {"moov", body, tail} -> mp4_tracks?(body, false) and mp4?(tail, true, data?)
      {"mdat", <<_, _::binary>>, tail} -> mp4?(tail, audio?, true)
      {_, _, tail} -> mp4?(tail, audio?, data?)
      nil -> false
    end
  end

  defp mp4_tracks?(<<>>, seen?), do: seen?

  defp mp4_tracks?(boxes, seen?) do
    case box(boxes) do
      {"trak", track, tail} ->
        with mdia when is_binary(mdia) <- find_box(track, "mdia"),
             <<_::64, "soun", _::binary>> <- find_box(mdia, "hdlr") do
          mp4_tracks?(tail, true)
        else
          _ -> false
        end

      {_, _, tail} ->
        mp4_tracks?(tail, seen?)

      nil ->
        false
    end
  end

  defp find_box(boxes, type) do
    case box(boxes) do
      {^type, data, _} -> data
      {_, _, tail} -> find_box(tail, type)
      nil -> nil
    end
  end

  defp box(<<0::32, type::binary-size(4), body::binary>>), do: {type, body, <<>>}

  defp box(<<1::32, type::binary-size(4), size::64, body::binary-size(size - 16), rest::binary>>),
    do: {type, body, rest}

  defp box(<<size::32, type::binary-size(4), body::binary-size(size - 8), rest::binary>>),
    do: {type, body, rest}

  defp box(_), do: nil

  # WebM uses EBML variable-length IDs and sizes. A valid Tracks element is
  # required before the first cluster; packet payloads are never scanned for IDs.
  defp webm?(payload) do
    with {0x1A45DFA3, header, rest} <- element(payload),
         {"webm", _} <- find_element(header, 0x4282),
         {segment, _} <- find_element(rest, 0x18538067),
         {tracks, clusters} <- find_element(segment, 0x1654AE6B),
         {<<_, _::binary>>, _} <- find_element(clusters, 0x1F43B675) do
      audio_tracks?(tracks, false)
    else
      _ -> false
    end
  end

  defp audio_tracks?(<<>>, seen?), do: seen?

  defp audio_tracks?(data, seen?) do
    case element(data) do
      {0xAE, track, rest} ->
        case find_element(track, 0x83) do
          {<<2>>, _} -> audio_tracks?(rest, true)
          _ -> false
        end

      {_, _, rest} ->
        audio_tracks?(rest, seen?)

      nil ->
        false
    end
  end

  defp find_element(data, id) do
    case element(data) do
      {^id, body, tail} -> {body, tail}
      {_, _, tail} -> find_element(tail, id)
      nil -> nil
    end
  end

  defp element(data) do
    with {id, rest} <- vint(data, :id), {size, body} <- vint(rest, :size) do
      case body do
        <<part::binary-size(^size), tail::binary>> -> {id, part, tail}
        _ when size == :unknown and id in [0x18538067, 0x1F43B675] -> {id, body, <<>>}
        _ -> nil
      end
    end
  end

  for bytes <- 1..8 do
    bits = bytes * 7
    marker = Integer.pow(2, bits)

    defp vint(<<1::unquote(bytes), value::unquote(bits), tail::binary>>, kind) do
      cond do
        kind == :id -> {value + unquote(marker), tail}
        value == unquote(marker) - 1 -> {:unknown, tail}
        true -> {value, tail}
      end
    end
  end

  defp vint(_, _), do: nil
end
