# Provider-owned request media: images and audio

`ChatMessageContent` continues to use `:media` with a file ID. A file can be
published as an artifact or remain accessible to file tools without being an
input to a model. `supports_audio_input` is independent of image support and
is off by default for existing configurations. Discovery populates this option
only from declared input modalities, never model-name heuristics. A user can
opt in manually when the adapter supports audio. A model change must not
silently carry the old audio selection to an unknown model.

`read_audio` is available on the native artifact reader and SSH, and on Shell
and Task Container outlets that advertise it. Built-in readers are filtered
from both tool declarations and prompt context. Execution checks the actual
capabilities again, including for pinned tool lists. An audio reader that
cannot validate a recording returns a tool error, not a successful media item.

## Audio inputs

* Chat Completions uses `input_audio.data` (base64) and `input_audio.format`.
* Responses and Responses WSS use `input_audio.audio_url` (data URL).
* Google Interactions uses `audio.data` (base64) and `mime_type`, including in
  `function_result.result`. The two other protocols follow text tool results
  with a synthetic user message, as for images.
* Anthropic Messages and Demo do not accept native audio. Non-native files
  keep a text descriptor; no audio samples are sent.

`AudioProcessor` checks audio headers and container structure on cold reads,
including track types for MP4 and WebM. It supports PCM WAV, MP3, AAC (ADTS),
FLAC, Ogg audio, AIFF, M4A and WebM audio, subject to the API's wire formats.
There is no server-side decoder, transcoding, FFmpeg dependency or special
size/duration limit for audio. Existing file upload limits apply. Small
non-artifact audio uploads can be rejected early. Final request preparation
checks every native file. Original bytes are pinned with `identity:v1`; audio
uses an identity rendition and never goes through image limits or ImageCheck.

## Media mapper

The original `RequestImages` module and transport option names are retained
for compatibility. Provider packages implement `map_request_images(request, acc, mapper)` from
`Common.ProviderType`. The common image service receives this function, never a
provider name used to infer a payload shape. Provider labels are diagnostic only.

The provider calls the arity-two mapper for each supported compact media block:

```elixir
%{
  marker: inner_file_marker,
  modality: :image, # or :audio
  path: ["input", 0, "content", 1], # optional wire block path
  encoding: "data_url", # or "base64"
  mime_type: native_mime,
  format_key: :data_url, # or :base64, or a module-owned stable format key
  format: fn base64, mime -> "data:#{mime};base64," <> base64 end
}
```

`marker` is the map inside `$intellectual_club_file`. Responses and Chat
Completions expose the marker's `mime_type`; Anthropic exposes
`source.media_type`, and Google exposes the block's `mime_type`. Native MIME is
not silently replaced with the marker value. The formatter receives **already
base64-encoded** bytes. Equal format keys must mean equal wire formatting, even
across providers sharing one cache.

The mapper returns `{change, next_acc}`. Providers implement every change:

- `:keep`: retain the original block.
- `{:marker, inner_marker, corrected_mime}`: update the native marker location and
  MIME fields, retaining unrelated native metadata.
- `{:wire, wire_binary, mime}`: replace the marker with the formatted wire value.
- `{:omit, text}`: replace the image with native text. Anthropic preserves
  map-valued `cache_control` on this replacement.

## Traversal boundaries

Each package owns its root and container rules. Responses/WSS use `input`,
Anthropic and Chat Completions use `messages`, and Google uses `input`, including
list-valued `function_result.result`. Tool result content lists are supported.
Only native media blocks whose payload field contains a map-valued file marker are
mapped. Legacy inline strings/URLs are unchanged. Metadata, tool schemas,
arguments, map-valued tool results, and unrelated JSON are opaque.

`Common.ImageTraversal` only follows the roots and child keys supplied by the
package. It has no provider dispatch or image-shape patterns. ResponsesWss
explicitly delegates to Responses. OpenRouter and NVIDIA explicitly delegate to
`Common.ChatCompletions.ImageMapper`, the shared Chat Completions wire format.
Demo and MissingProvider are no-ops. The test-only `ImageMapperDummy`
(`server/test/support/llm_tools/image_mapper_dummy.ex`) demonstrates a new
packet/picture shape and custom formatter without modifying shared code.

## Hydration and transport

`Common.RequestHydration.hydrate(request, step_id, mapper, opts \\ [])` passes
`mapper`, `cache`, `on_cache`, `on_sent`, `llm_configuration_id` and diagnostic
`provider` to the neutral image service. Stream options are named `image_cache`,
`image_cache_update`, `image_sent_update` and `image_llm_configuration_id`; every
provider/transport wrapper forwards them. Generic Chat Completions also requires
`image_mapper` from its package; provider-specific direct API entry points have
their own mapper defaults.

After a successful hydration, before the request is transmitted, `on_sent`
receives the media the wire request sends natively (possibly none):
`%{sha256:, file_id:, source_file_external_id:, accepted?:, modality:, path:}` per occurrence, where
`accepted?` says whether the current configuration accepted that content
before. Images replaced by text are not in the list. Responses WSS and its HTTP
fallback each report what they hydrated.

Responses WSS computes its continuation delta **before** hydration. HTTP fallback
uses the original logical request and the cache returned by the failed WSS attempt,
including entries retained from before the continuation delta. The normal Worker
cache callback is preserved; fallback does not wait for the Worker to handle it.
Wire hydration never changes the logical request returned in transport events.

Responses WSS sends each `response.create` as one text message. `RequestSender`
encodes the hydrated JSON as iodata and consumes up to 256 KiB of input per
iteration. Small requests naturally fit in one frame. Larger requests use
masked continuation frames on the same connection. When the peer negotiates
`permessage-deflate`, the sender uses Mint's compressor across fragments and
flushes only at the end of the message. Fragment boundaries never remove
media or change the JSON the provider receives. A failed write stops the
message and invalidates the connection.

## Final preparation

Builders and steering construct logical requests and independent snapshots; they
no longer call `prepare_request`. `Common.PreparedRequest.prepare/3` normalizes
JSON keys and atom values (except `nil`, `true`, and `false`) once and calls a
provider callback accepting string-keyed data. It rejects key collisions before
image traversal; full value validation and canonical encoding belong to the
step resource boundary. Direct
callback callers must normalize their input or use the wrapper. The generation
persistence boundary owns the single final preparation and must refresh the
request snapshot afterwards (notably NVIDIA cache-control removal).

Defensive normalization remains in follow-up/steering inputs, standalone
`request_snapshot/1`, tool/history projection, standard-parameter processing, and
WSS envelope/continuation comparison. Those separate public input paths were not
globally changed by the final-preparation deduplication.


## Image validation, verdicts and limits

The server never decodes, resizes or re-encodes request images; there is no
libvips dependency. Large images are downscaled before they reach the server
(browser upload compression, outlet `read_image`). Anything the server does not
send natively becomes provider-native text through `{:omit, text}`.

**Structural check.** `ImageProcessor.validate/1` calls the vendored,
dependency-free `ImageCheck` package (`server/vendor/image_check`, see its
README). It accepts JPEG (SOF0/1/2), PNG, GIF and WebP and checks container and
codec headers without decoding pixels: JPEG segments, Huffman code spaces and
scan headers (entropy data is skipped, so truncated or junk-filled scans and a
missing EOI pass, as they do at the providers); PNG critical chunk CRCs, chunk
order, IEND and a bounded, streamed inflate that must produce exactly the
expected rows with valid filter bytes (Adler-32 is ignored); GIF block structure
to the trailer, graphic control blocks long enough for Pillow, and an image size
that, as in Pillow, is the union of the logical screen and all frame rectangles;
WebP following libwebp's `WebPGetFeatures` and demuxer (which Pillow applies to
every file): RIFF bounds, a 10-byte VP8X without reserved flags, exactly one
ALPH/VP8/VP8L frame per still image or ANMF, ALPH only before VP8 and with a
valid header and length where libwebp decodes it, ANIM before the first ANMF,
frames inside the canvas, and VP8/VP8L headers including the bounds of the first
partition. BMP, TIFF, AVIF,
HEIC, JPEG XL and ICO are rejected. The rules were derived from sending 43
damaged images to OpenAI, Google and Anthropic: they may be stricter than the
providers, never more lenient. Check version 2 added rules derived from Pillow
11.3 and libwebp 1.5 rather than from provider responses: GIF frame rectangles
and graphic control blocks, and the WebP demuxer rules above. MIME types always
come from the content; the declared MIME of a file is corrected on its request
pin.

**Verdicts.** The result is remembered per payload SHA-256 in the
`image_verdicts` table (`Files.ImageVerdict`, accessed through
`Files.ImageVerdicts`): `status` (`valid`/`invalid`), content MIME type,
dimensions, a short `reason`, and the `check_version` of the rules
(`ImageProcessor.check_version/0`, bumped whenever the rules change; older
verdicts are recomputed on the next cold load). Every cold payload load still
verifies the stored size and SHA-256 before a verdict is trusted or recorded.
Preparation and hydration load the verdicts of all step bindings with one query
and memoize further lookups; a hit in the Worker's wire cache skips the payload
load but not the verdict lookup.

**Provider facts.** `Files.ImageProviderVerdicts` records `accepted` and
`rejected` for a payload SHA-256 and LLM configuration (scope `payload`).
`suspected` uses the source file UUID as scope: the same occurrence is omitted
when history is projected again, but a new read of identical bytes has a new
UUID. All facts are loaded in one query and checked even on a warm wire cache.
A change of model, provider, endpoint or routing parameters invalidates stale
facts. Another configuration can still process the same canonical file.
`ImageProviderVerdicts.forget(sha256s, llm_configuration_id: id)` removes both
kinds of scope. Deleting a configuration deletes its provider facts.

**Limits.** New images (canonical files and pins reused from other steps) must
have a longest edge of at most 2000 px (Anthropic rejects larger images in
requests with more than 20 images) and at most 7,864,320 bytes, so that their
base64 fits Anthropic's 10 MiB image limit. Limits are checked on the headers
before validation and again on the validated size, which for GIF includes frames
that extend past the logical screen (the header reports the screen only). Exact
pins inherited from the source step keep their bytes:
the byte limit is not re-applied, so older conversations keep their images.
Inherited pins above 2000 px (exact bytes pinned by the former raw request
backfill) become the "exceeds the image input limits" text instead of failing.

**Text replacements.** Omitted images become, for example:

```
[Image omitted: "photo.png" (file_id=<uuid>, 3000x2000 px, 9.1 MB) exceeds the image input limits of 2000 px per side and 7.5 MB. The file remains available to file tools.]
```

with "could not be validated as an image" for invalid content and "was rejected
by the model provider" for content rejected by the current configuration. `file_id` is the source file's
external id. Files that are not available in the current scope keep the generic
"[Image omitted: attached file could not be validated as an image.]".

**Fail-closed cases.** Missing inherited pins, payload integrity mismatches,
source/MIME mismatches and unsupported variants fail preparation, hydration and
snapshot validation as before; canonical bytes never substitute for a pin. Only
an invalid verdict, a rejection by the current configuration or the edge limit
turns a pin into text, in `prepare` (so a retry step prepared from a failed one
already contains the text) and in `hydrate`. Snapshot validation has no
configuration and accepts rejected pins. Unusable reuse candidates fall back to
the canonical file.

**Pin variants.** New pins are always `identity:v1`. Downscaled
`thumbnail:max-edge=2000:preserve-format:v1` pins created by earlier releases are
still validated, hydrated, inherited, reused and copied. So are `legacy_exact:v1`
pins of the former raw request backfill (exact bytes, up to ~16 MB) and its
markers with the `{"kind": "legacy_exact", "format": "preserve"}` rendition;
above the limits they become text like any other image.

**Provenance of pins.** The private `image_state` returned by preparation (the
Worker's `request_images`) contains `images`: for each staged reference key
`%{sha256: ..., origin: :inherited | :reused | :new}`. `:inherited` pins come
from the source step; `:reused` pins of other steps in scope and `:new`
canonical files were added by this step (the first step of a new generation has
no source step, so images of the chat history are `:reused`). This records
provenance only: what an attempt actually sent comes from hydration.

## Recovery from provider media rejections

Before acting on generic retry hints, `RequestImages.ProviderRejection.classify/1`
recognizes specific input media errors (400, 422, unsupported-route 404, explicit media-size 413, or
provider-stream errors). Generic bad requests, context exhaustion, policy,
authentication and transport failures are not classified as corrupt files.

`RequestImages.Recovery` considers only the matching modality actually sent in
the failing attempt. A WSS continuation reports its own delta and an HTTP
fallback supersedes that report. When the provider supplies an unambiguous
path to a matching wire block it is preferred. Remapped upstream paths in
OpenRouter errors are not trusted. Without a path, prefer previously unaccepted
files; if all were accepted, fall back to all candidates. Only one possible
payload or a precise content error justifies a `rejected` fact. Multiple
possible payloads give occurrence-scoped `suspected` facts. Request-wide
limits and unsupported modalities cause retry-only omissions, not negative
file facts. Successful attempts record missing acceptances without overwriting
confirmed rejections.

The failed immutable step records the provider error with `retry_reason` =
`media_rejected` and the source UUIDs and reasons in `media_omissions`.
The next step is prepared from the original request with native text in place
of the affected blocks. No tools are rerun. Previously delivered steering stays
in the canonical trace; its text remains in the retry request. Subsequent
follow-ups inherit that compact request. The UI can show a warning even after
a successful retry. Local read failures, by contrast, are tool errors.

Only one media retry is allowed **per logical provider step**, including
intervening transient retries and recovery. A new tool round, continuation or
steering delivery gets a fresh budget. New retry metadata records `media_retry_used` even on intervening transient
failures. Only legacy steps require scanning the current chain for historical
`image_rejected` errors. Cache write failures do not prevent a retry, since
its explicit omission set is part of request preparation.
If no matching native media was sent, or the corrected request is rejected
again, ordinary error handling applies.

## Worker cache and publication

The Worker retains the compact logical request, its image descriptors, and a
private content-addressed cache of **final formatted wire binaries**. Its key is
`{prepared_file.sha256, mime_type, format_key}`, not the source file UUID. Entries
contain checked dimensions, MIME and byte size, but no raw image payload, source
ownership, step binding or authorization capability. Large BEAM binaries can be
shared by reference with the sending task; there is no global cache and no cache
serialization into requests, storage, public snapshots or tracing metadata.

The retained previous logical request and descriptors avoid reconstructing its
patch chain during normal follow-up preparation. This does not bypass source
scope validation or step-local binding checks. Every prepared step receives its
own independently pinned logical files. An in-memory hit can reuse verified
image metadata and wire bytes without another file read, hash, validation or
base64 encoding. Only referenced cache keys are retained when the prepared step
is installed; cache updates from a send are accepted only for the current stream
reference and step, while its lease is valid. Retry and steering use the same
rules. Manual retry transfers its prepared image state into the replacement
Worker instead of immediately throwing the cache away.

Byte integrity is checked on cold loading or preparation, not on every use of a
verified in-memory entry. A disk file corrupted after an entry was cached does
not invalidate the already verified bytes in memory; after recovery or eviction,
the next cold load detects that corruption. A cache hit still requires a valid
binding and matching persisted file metadata, and never bypasses an invalid
verdict or a rejection by the current configuration. Missing inherited pins fail
closed.
Cold recovery reconstructs the compact request and repopulates the cache on use.

`RequestImages.hydrate_with_cache/3` returns `{:ok, wire_request, cache, sent_images}`
explicitly; `hydrate/3` wraps it with the optional `on_cache` and `on_sent`
callbacks. Providers never mutate the
logical request to install wire bytes. Image service telemetry contains only
hit/miss and loaded/encoded byte counters.

## Mapper selection and staging failures

The common image API requires an explicit mapper and returns
`:image_mapper_required` when it is missing. Generation resolves it from the
adapter (including explicit no-op adapters). When an inherited request has a
different format, callers can supply its `source_mapper` separately. The
read-only historical-copy validator uses registered provider mappers to inspect
stored references even when the original provider configuration no longer
exists; normal generation never guesses a provider from payload shape.

Image preparation stages independent logical files before immutable publication.
A short-lived private staging journal also records files when a provider mapper
or formatter raises or throws before returning its accumulator. Those files are
removed on failure. On success, `PreparedRequests` owns the staged handle until
bindings are attached and persistence succeeds, or cleanup follows rollback.
Expensive image processing is not wrapped in a new database transaction.
