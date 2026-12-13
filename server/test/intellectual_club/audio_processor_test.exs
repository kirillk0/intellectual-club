defmodule IntellectualClub.AudioProcessorTest do
  use ExUnit.Case, async: true

  alias IntellectualClub.AudioProcessor

  test "waveform audio requires a format and nonempty, in-bounds sample data" do
    wave =
      <<"RIFF", 38::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        8000::little-32, 16000::little-32, 2::little-16, 16::little-16, "data", 2::little-32,
        0::16>>

    aiff =
      <<"FORM", 48::32, "AIFFCOMM", 18::32, 1::16, 1::32, 16::16, 0x400BFA00::32, 0::48, "SSND",
        10::32, 0::64, 0::16>>

    for {audio, mime} <- [{wave, "audio/wav"}, {aiff, "audio/aiff"}] do
      assert {:ok, %{mime_type: ^mime}} = AudioProcessor.validate(audio)

      assert {:error, :invalid_audio} =
               AudioProcessor.validate(binary_part(audio, 0, byte_size(audio) - 1))
    end
  end

  test "a tag alone, detached frame sync words or a partial frame are not audio" do
    mp3 = <<0xFF, 0xFB, 0x90, 0, 0::size(413 * 8)>>
    adts = <<0xFF, 0xF1, 0x50, 0x80, 1, 0x1F, 0xFC, 0>>
    tag = <<"ID3", 4, 0, 0, 0, 0, 0, 2, 0, 0>>

    for {frame, mime} <- [{mp3, "audio/mpeg"}, {adts, "audio/aac"}] do
      assert {:ok, %{mime_type: ^mime}} = AudioProcessor.validate(frame)
      assert {:ok, %{mime_type: ^mime}} = AudioProcessor.validate(tag <> frame)
      assert {:error, _} = AudioProcessor.validate(binary_part(frame, 0, byte_size(frame) - 1))
    end

    for payload <- [
          nil,
          "",
          "ID3",
          tag,
          "OggS",
          "fLaC",
          "RIFF....WAVE",
          <<0xFF, 0xFB, 0xFF, 0xFF>>,
          <<0x89, "PNG">>
        ] do
      assert {:error, :invalid_audio} = AudioProcessor.validate(payload)
    end
  end

  test "FLAC needs STREAMINFO and a frame" do
    info = <<"fLaC", 1::1, 0::7, 34::24, 0::80, 44_100::20, 0::172>>

    assert {:ok, %{mime_type: "audio/flac"}} =
             AudioProcessor.validate(<<info::binary, 0xFF, 0xF8, 0::32>>)

    assert {:error, _} = AudioProcessor.validate(info)
  end

  test "Ogg Opus needs a complete nonempty audio packet, not just OpusHead and OpusTags" do
    head = ogg_page(1, <<"OpusHead", 1, 1, 0::72>>)
    tags = ogg_page(1, <<"OpusTags", 0::little-32, 0::little-32>>)
    silence = ogg_page(1, <<0xF8, 0xFF, 0xFE>>)

    assert {:error, :invalid_audio} = AudioProcessor.validate(head <> tags)
    assert {:error, :invalid_audio} = AudioProcessor.validate(head <> tags <> ogg_page(1, ""))

    unfinished = ogg_page(1, :binary.copy(<<0xF8>>, 255))
    assert {:error, :invalid_audio} = AudioProcessor.validate(head <> tags <> unfinished)
    assert {:ok, %{mime_type: "audio/ogg"}} = AudioProcessor.validate(head <> tags <> silence)
  end

  test "a continued OpusTags packet is still metadata on the next Ogg page" do
    head = ogg_page(1, <<"OpusHead", 1, 1, 0::72>>)
    vendor = :binary.copy("v", 243)
    tags = ogg_page(1, <<"OpusTags", byte_size(vendor)::little-32, vendor::binary>>)
    comment_count = ogg_page(1, <<0::little-32>>, 1)
    headers = head <> tags <> comment_count

    assert {:error, :invalid_audio} = AudioProcessor.validate(headers)

    assert {:ok, %{mime_type: "audio/ogg"}} =
             AudioProcessor.validate(headers <> ogg_page(1, <<0xF8, 0xFF, 0xFE>>))
  end

  test "Ogg accepts only a single logical stream, even after the first audio packet" do
    head = ogg_page(1, <<"OpusHead", 1, 1, 0::72>>)
    frame = ogg_page(1, "frame")
    other = ogg_page(2, "frame")

    assert {:ok, %{mime_type: "audio/ogg"}} = AudioProcessor.validate(head <> frame)
    assert {:error, :invalid_audio} = AudioProcessor.validate(head <> other)
    assert {:error, :invalid_audio} = AudioProcessor.validate(head <> frame <> other)
  end

  test "MP4 audio requires media data and all track handlers to be audio" do
    audio = track("soun")
    header = box("ftyp", "M4A ") <> box("mdat", "samples")

    assert {:ok, %{mime_type: "audio/mp4"}} =
             AudioProcessor.validate(header <> box("moov", audio))

    for tracks <- ["", track("vide"), audio <> track("vide"), <<0::32, "trak">>] do
      assert {:error, _} = AudioProcessor.validate(header <> box("moov", tracks))
    end
  end

  test "WebM audio requires a declared audio-only track list before the cluster" do
    header =
      <<0x1A45DFA3::32, 0x87, 0x42, 0x82, 0x84, "webm", 0x18538067::32, 0xFF, 0x1654AE6B::32>>

    cluster = <<0x1F43B675::32, 0xFF, 1>>
    audio = <<0xAE, 0x83, 0x83, 0x81, 2>>
    video = <<0xAE, 0x83, 0x83, 0x81, 1>>

    assert {:ok, %{mime_type: "audio/webm"}} =
             AudioProcessor.validate(header <> <<0x85>> <> audio <> cluster)

    assert {:error, _} = AudioProcessor.validate(header <> <<0x8A>> <> audio <> video <> cluster)
  end

  defp ogg_page(id, payload, flags \\ 0),
    do: <<"OggS", 0, flags, 0::64, id::little-32, 0::64, 1, byte_size(payload), payload::binary>>

  defp box(name, data), do: <<byte_size(data) + 8::32, name::binary, data::binary>>
  defp track(kind), do: box("trak", box("mdia", box("hdlr", <<0::64, kind::binary>>)))
end
