//! Stream an audio candidate to the server for model input, not as an artifact.

use std::path::Path;

use anyhow::{bail, Context, Result};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio_util::io::ReaderStream;

use crate::CallContext;

/// Inspect the prefix without consuming it, then upload from the very same open
/// handle. A recording may be large; never buffer the entire file in the runner.
pub async fn upload_inline_audio(
    context: &CallContext,
    filename: &str,
    path: &Path,
) -> Result<Value> {
    let file = tokio::fs::File::open(path)
        .await
        .with_context(|| format!("failed to open {}", path.display()))?;
    let metadata = file.metadata().await?;
    if !metadata.is_file() || metadata.len() == 0 {
        bail!("Expected a non-empty regular audio file.");
    }
    let mut reader = BufReader::new(file.take(metadata.len()));
    let mime = audio_mime(reader.fill_buf().await?).context(
        "Unrecognized audio file. Expected WAV, MP3, FLAC, Ogg, M4A, AAC, WebM or AIFF.",
    )?;
    let body = reqwest::Body::wrap_stream(ReaderStream::new(reader));
    context.upload_call_file_body(filename, mime, body).await
}

// This is a preflight only. The server checks the uploaded bytes, including
// audio-only tracks in shared containers whose headers may be at the end.
fn audio_mime(header: &[u8]) -> Option<&'static str> {
    match header {
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'A', b'V', b'E', ..] => Some("audio/wav"),
        [b'F', b'O', b'R', b'M', _, _, _, _, b'A', b'I', b'F', b'F' | b'C', ..] => {
            Some("audio/aiff")
        }
        [b'f', b'L', b'a', b'C', ..] => Some("audio/flac"),
        [b'O', b'g', b'g', b'S', ..] if !header.windows(6).any(|s| s == b"theora") => {
            Some("audio/ogg")
        }
        [b'I', b'D', b'3', ..] => Some("audio/mpeg"),
        [0xff, flags, _, _, ..] if flags & 0xe6 == 0xe2 && flags & 0x18 != 0x08 => {
            Some("audio/mpeg")
        }
        [0xff, flags, _, _, ..] if flags & 0xf6 == 0xf0 => Some("audio/aac"),
        [_, _, _, _, b'f', b't', b'y', b'p', ..] => mp4_audio_mime(header),
        [0x1a, 0x45, 0xdf, 0xa3, ..]
            if header.windows(4).any(|s| s == b"webm")
                && !header.windows(4).any(|s| s == b"V_VP" || s == b"V_AV") =>
        {
            Some("audio/webm")
        }
        _ => None,
    }
}

// Generic ISO BMFF brands (e.g. iso6) do not distinguish audio from video.
// Inspect only complete brands in the buffered part of ftyp, not bytes in mdat.
fn mp4_audio_mime(header: &[u8]) -> Option<&'static str> {
    let (start, size) = match u32::from_be_bytes(*header.first_chunk()?) {
        0 => (8, header.len() as u64),
        1 => (16, u64::from_be_bytes(*header.get(8..)?.first_chunk()?)),
        size => (8, u64::from(size)),
    };
    let ftyp = header.get(start..size.min(header.len() as u64) as usize)?;
    let mut fields = ftyp.chunks_exact(4);
    let major = fields.next()?;
    // The minor version between major_brand and compatible_brands is not a brand.
    if is_visual_brand(major) || fields.skip(1).any(is_visual_brand) {
        return None;
    }
    if header
        .windows(16)
        .any(|s| &s[..4] == b"hdlr" && &s[12..] == b"vide")
    {
        return None;
    }
    Some("audio/mp4")
}

fn is_visual_brand(brand: &[u8]) -> bool {
    matches!(brand, b"avif" | b"avis" | b"mif1" | b"msf1")
        || matches!(
            brand,
            b"heic" | b"heix" | b"hevc" | b"hevx" | b"heim" | b"heis"
        )
        || matches!(brand, b"M4V " | b"M4VH" | b"M4VP" | b"F4V " | b"cmfv")
        || matches!(brand, b"avc1" | b"hvc1" | b"hev1" | b"av01" | b"mp4v")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognizes_audio_signatures_independently_of_filename() {
        for (prefix, mime) in [
            (b"RIFF\x26\0\0\0WAVEfmt ".as_slice(), "audio/wav"),
            (b"ID3\x04\0\0\0\0\0\0", "audio/mpeg"),
            (b"\xff\xfb\x90\x64", "audio/mpeg"),
            (b"\xff\xf1\x50\x80", "audio/aac"),
            (b"fLaC\0\0", "audio/flac"),
            (b"OggS\0\x02", "audio/ogg"),
            (b"\0\0\0\x1cftypM4A ", "audio/mp4"),
            (b"\x1a\x45\xdf\xa3\x42\x82\x84webm", "audio/webm"),
            (b"FORM\0\0\0\x40AIFF", "audio/aiff"),
        ] {
            assert_eq!(audio_mime(prefix), Some(mime));
        }
    }

    #[test]
    fn mp4_preflight_accepts_audio_and_generic_brands_before_tracks_are_visible() {
        for prefix in [
            b"\0\0\0\x18ftypiso6\0\0\0\0isommp42".as_slice(),
            b"\0\0\0\x14ftypiso8\0\0\0\0M4A ",
            b"\0\0\0\x10ftypcmfa\0\0\0\0",
            b"\0\0\0\x10ftypM4R \0\0\0\0",
        ] {
            assert_eq!(audio_mime(prefix), Some("audio/mp4"), "{prefix:?}");
        }
    }

    #[test]
    fn mp4_preflight_rejects_image_and_video_brands_or_a_visible_video_track() {
        for prefix in [
            b"\0\0\0\x1cftypavif".as_slice(),
            b"\0\0\0\x1cftypavis",
            b"\0\0\0\x1cftypM4V ",
            b"\0\0\0\x14ftypisom\0\0\0\0avif",
            b"\0\0\0\x18ftypiso6\0\0\0\0isomavc1",
            b"\0\0\0\x10ftypiso6\0\0\0\0hdlr\0\0\0\0\0\0\0\0sounhdlr\0\0\0\0\0\0\0\0vide",
        ] {
            assert_eq!(audio_mime(prefix), None, "{prefix:?}");
        }
    }

    #[test]
    fn mp4_brands_exclude_the_minor_version_and_the_following_boxes() {
        let prefix = b"\0\0\0\x10ftypisomavif\0\0\0\x0cmdatavif";
        assert_eq!(audio_mime(prefix), Some("audio/mp4"));
    }

    #[test]
    fn rejects_non_audio_signatures_and_obvious_video_tracks() {
        for prefix in [
            b"".as_slice(),
            b"\xff\xff\xff\xff",
            b"RIFF\0\0\0\0WEBP",
            b"<html>no audio</html>",
            b"\0\0\0\x1cftyp",
            b"\0\0\0\x1cftypisomhdlr\0\0\0\0\0\0\0\0vide",
            b"OggS\0\x80theora",
            b"\x1a\x45\xdf\xa3\x42\x82\x84webmV_VP9",
        ] {
            assert_eq!(audio_mime(prefix), None);
        }
    }
}
