# Outlet Architecture and Protocol

This document describes the outlet subsystem at the architecture and protocol level.
It intentionally does not specify any particular runner implementation, UI, language, or
packaging format.

## Purpose

An outlet is a tool transport that lets the server execute tool calls outside the
server process, usually on a user-controlled machine or in a separate runtime
environment.

The server owns chats, tool definitions, permissions, and call orchestration. The
runner owns local execution of a provider-specific tool surface and communicates with
the server over authenticated HTTP polling.

At a high level:

1. A user creates or pairs an outlet tool instance on the server.
2. The server gives the runner a secret token for that tool instance.
3. The runner repeatedly polls the server for pending calls.
4. The server assigns calls to the active runner session.
5. The runner executes calls locally and posts completions back to the server.

## Core Entities

### Outlet Tool Instance

An outlet tool instance is the server-side resource that represents one remote tool
surface. It stores the outlet configuration and a secret token used by runners to
authenticate.

The token identifies the tool instance. All runtime presence, pending calls, running
calls, and poll waiters are tracked per outlet tool instance.

### Runner

A runner is the remote process that polls for work and executes calls. Protocol-wise,
a runner has two identities:

- `runner_id`: stable identity of the logical runner.
- `runner_session_id`: identity of one concrete process lifetime.

These ids deliberately have different lifetimes and must not be collapsed into one
field.

### Runner ID

`runner_id` identifies the logical runner installation or profile. It should remain
stable across process restarts for the same configured connection.

Examples of what `runner_id` represents:

- the same local outlet profile after app restart;
- the same daemon configured with the same token;
- the same user-approved runner installation.

`runner_id` is used to distinguish a restart of the same logical runner from a second,
different runner trying to use the same outlet token.

If an implementation cannot persist `runner_id`, every process start looks like a
different logical runner. That makes restart handling worse and can cause avoidable
`Runner already active` conflicts.

### Runner Session ID

`runner_session_id` identifies one concrete runner process lifetime. It must be new
for each process start.

The session id exists so the server can tell old in-flight work from work claimed by a
new process after restart. It is used for:

- binding claimed tasks to the session that received them;
- validating completions from the session that executed the call;
- recalculating capacity for a session with already running calls;
- running automatic discovery once per fresh session;
- failing or ignoring stale work when a session is replaced.

`runner_session_id` must not be made stable across restarts. If it is reused, the
server cannot reliably distinguish an old process from a new one, and stale
completions may be mixed with current work.

## Authentication

The runner authenticates each outlet API request with the outlet token. The token is
the authority to use a specific outlet tool instance.

The token is not a runner identity. Multiple processes can know the same token, so the
server still needs `runner_id` and `runner_session_id` to manage presence and
single-runner semantics.

## Metadata Protocol

The runner may fetch server-owned outlet metadata with `GET /api/outlet/metadata/`.
This endpoint is authenticated with the same outlet token as the runtime protocol.

The metadata endpoint is intentionally separate from the poll loop. It is meant for
setup, startup refresh, profile display, and future low-frequency metadata needs. A
runner should not depend on metadata being returned from `/api/outlet/poll/`.

The response includes the outlet tool instance identity and display name:

```json
{
  "status": "ok",
  "metadata": {
    "tool_instance": {
      "id": 123,
      "type": "outlet",
      "name": "Shell Outlet"
    }
  }
}
```

The response must not expose secrets, owner data, or live runner metadata.

## Poll Protocol

The runner polls the server for work with a payload containing:

- `runner_id`;
- `runner_session_id`;
- available `capacity`;
- requested long-poll wait time;
- runner metadata.

Runners may additionally send both `poll_sequence` and `active_call_ids` to detect
calls lost during transport. `poll_sequence` is a positive integer, strictly
increasing for every poll attempt within a runner session, including attempts whose
responses cannot be read. It resets when `runner_session_id` changes.
`active_call_ids` is the complete list of accepted transport call ids: calls waiting
to start, executing, or still delivering their completion. It includes background
control call ids, not the separate ids of background jobs.

Poll requests must be sequential. Register every accepted call before constructing
the next poll snapshot, and keep its id until completion delivery succeeds or is
abandoned. The server reconciles the snapshot against previously assigned calls
before assigning any tasks to the current poll. A missing call fails with an error
that its execution outcome is unknown; it is not automatically executed again.
An empty list means that no calls are tracked. An absent or malformed list, or a
missing/invalid sequence, disables reconciliation for that request and preserves
compatibility with older runners. Older servers may ignore both additional fields.

Within the current session, duplicate or lower poll sequences receive an idle
response without updating presence, reconciling calls, replacing a waiting poll,
or assigning tasks. This prevents a delayed request from invalidating newer work.
Session replacement and the configured disconnect timeout still apply independently.
No execution deadline is imposed on a call that remains in the active list.

The Rust runner keeps retrying failed polls until stopped. Consecutive HTTP 4xx
responses, including 401 (invalid token) and 409 (another runner is active), double
the delay from 2 seconds up to 60 seconds. HTTP 408, 425 and 429, server errors
and transport failures use a fixed 2-second delay and reset the backoff. A
successful poll also resets the backoff and polling continues immediately.

On each successful poll, the server updates runner presence for the outlet tool
instance and may return tasks. Each returned task contains:

- `call_id`;
- `operation` (`execute` by default);
- function name;
- arguments.

### Per-call routing context

Chat-originated tasks additionally include a server-issued `context` next to (not
inside) `arguments`:

```json
{
  "context": {
    "chat_id": 456,
    "root_chat_id": 123,
    "user_id": 7
  }
}
```

`chat_id` identifies the executing chat. `root_chat_id` is the root of its accessible
parent lineage, shared by nested spawn/fork subagents.
It is captured once in the generation context (also for retries and prepared raw
requests), not chosen by the model. `user_id` identifies the executing actor from
that context, **not** the owner of a shared outlet tool instance. Runners can use the
root to route a chat family to one workspace; file/secret authorization still uses
the full immutable context on the server, not these routing ids.

The root is a generation-time lineage snapshot, not a permanent workspace identity:
moving/detaching a chat or deleting or losing access to an ancestor can change the root
of future generations. The existing lineage traversal is bounded to 100 ancestors.
Background envelopes persist the captured root and reuse it for start retries,
status and cancellation, including after a backend restart.

Discovery and other calls without an execution context omit `context`. Individual
ids may be `null` for legacy contexts/envelopes created before routing metadata was
supported. A workspace-dependent provider must reject missing routing ids rather
than guessing a workspace or accepting ids from model arguments. Older runners may
ignore this optional additive field. No secrets, attachment grants, generation fence
tokens, or other internal execution-context fields are included in the poll payload.

If no task is immediately available and the runner has capacity, the server may hold
the request as a long poll. A later server-side tool call can then be delivered by
replying to that pending poll.

There is at most one pending poll waiter per outlet tool instance. A newer poll
replaces the previous waiter and the previous waiter receives an idle response.

## Complete Protocol

After executing a task, the runner posts a completion with:

- `runner_id`;
- `runner_session_id`;
- `call_id`;
- completion status;
- result payload and/or error text; synchronous tool calls may also return media and artifacts;
- runner metadata.

The server uses `call_id` to find the running call and uses the runner/session ids to
keep the runtime state coherent. A completion for a missing call is treated as stale
or already resolved and is not applied to another call.

## Server Runtime State

The outlet runtime is in-memory runtime state for active transport. Durable data such
as tool instances and pairing records lives in the normal server data model, but
pending and running outlet calls are runtime state.

For each outlet tool instance, the runtime tracks:

- current runner presence;
- pending calls waiting to be assigned;
- running calls already claimed by a runner session;
- call waiters waiting for results;
- at most one poll waiter;
- the last session that received automatic discovery.

Because calls are runtime state, server restart loses pending/running transport state.
The durable chat/tool state remains the source of truth for higher-level recovery.

## Presence and Single-Runner Policy

The server treats a runner as online while its last successful poll or completion is
within the configured runner online timeout.

The protocol is single-active-runner per outlet tool instance:

- the same `runner_id` and same `runner_session_id` is the current session and may
  continue polling;
- the same `runner_id` with a new `runner_session_id` represents a restart of the same
  logical runner;
- a different `runner_id` while the current runner is online represents another
  logical runner trying to use the same token and should be rejected with
  `Runner already active`;
- when the current runner is offline, a new runner/session may replace it.

When a session is replaced, running calls from the previous session must not be allowed
to complete into the new session. The server should fail or drop those calls and let
the higher-level orchestration decide whether to retry.

## `Runner already active`

`Runner already active` means "another logical runner is already using this outlet
tool instance". It should protect an outlet token from being used by two independent
runners at the same time.

It should not mean "the same logical runner restarted and now has a fresh
`runner_session_id`". That case is a session replacement problem, not a competing
runner problem.

The distinction is only possible when `runner_id` is stable:

- same `runner_id`, new `runner_session_id`: restart or process replacement;
- different `runner_id`: competing logical runner.

If `runner_id` is random on every start, the server must treat each restart as a
possible competing runner and may return `Runner already active` until the previous
session ages out.

## Restart Semantics

A clean restart should create a new `runner_session_id` and reuse the same
`runner_id`.

This gives the server enough information to handle the restart safely:

- stable `runner_id` says "this is the same configured runner";
- new `runner_session_id` says "work claimed by the old process should not be trusted
  as current session work";
- stale completions from the old session can be ignored or rejected by call/session
  ownership rules.

If the runner instead generates a new `runner_id` on each start, the server cannot
tell whether this is a restart or a second runner using the same token. During the
online timeout window it should conservatively return `Runner already active`.

If the runner reuses `runner_session_id` across starts, the server cannot distinguish
old and new process lifetimes. That breaks the reason `runner_session_id` exists.

## Capacity and Task Ownership

The runner reports available capacity on each poll. The server assigns up to that many
pending calls and marks them running for the polling `runner_id` and
`runner_session_id`.

Capacity is evaluated against calls already running for the same session so repeated
polls from a busy runner do not over-assign work.

Task ownership belongs to the session that claimed the task. A later session must not
implicitly inherit running calls from an older session.

## Automatic Discovery

The server may schedule an internal discovery call so it can reconcile the function
surface exposed by the runner.

Discovery is session-scoped. A fresh `runner_session_id` can trigger discovery because
a new process may have a different executable, environment, permissions, or tool
surface. Repeating discovery for every heartbeat of the same session is unnecessary.

## Pairing

Pairing is the setup flow that creates or updates an outlet tool instance and gives
the runner its token. Pairing is separate from the poll/complete runtime protocol.

The runtime protocol starts after the runner has a token. From that point on, the token
selects the outlet tool instance, while `runner_id` and `runner_session_id` describe
the runner process using that token.

## Protocol Invariants

- `runner_id` is stable for the same logical runner.
- `runner_session_id` is fresh for each process lifetime.
- A token authorizes access to one outlet tool instance; it is not enough to identify a
  specific runner process.
- Running calls are owned by the session that claimed them.
- Stale completions must not be applied to unrelated calls or newer sessions.
- A different logical runner using the same token while another runner is online must
  be rejected.
- Long polling is an optimization for delivery latency; correctness must not depend on
  a poll request staying open.

## Background Task Protocol

An outlet tool may opt a function into the runner-owned background pool by returning
`supports_background: true` in its discovery `ToolSpec`. The server exposes a separate
`<function>_background` model tool for that capability; ordinary discovered functions
and MCP tools are not inferred to support background execution from their names. New
background wrappers are disabled by default, and rediscovery preserves an explicit
user enablement override.

Background control requests use the normal poll/complete transport with one of these
operations:

- `background_start` includes a server-issued `background_task_id`, function, and arguments;
- `background_status` includes the task id and an optional opaque cursor;
- `background_cancel` includes the task id.

The runner core owns execution state, progress, cancellation, and the terminal result.
Starting the same task id with the same function and arguments is idempotent. Reusing
the id with a different payload is an error. Status responses use the common states
`queued`, `running`, `completed`, `failed`, and `canceled`, and return only progress
after the supplied cursor plus a `next_cursor`.

Background outlet results may return text and structured `raw` data, but not files.
Omit `result_media` and `result_artifacts` on the control completion and `media`
and `artifacts` inside `result_raw.result`, or send empty arrays. A non-empty
attachment field fails the task with `outlet_background_attachments_not_supported`.
Polling or canceling a task never publishes an attachment. To
publish a file produced by a background command, use a separate synchronous upload.

The server persists a minimal coordination envelope before dispatch. It remains the
source of truth for ownership, routing, and launch idempotency, while the live runner
is the source of truth for outlet progress and results. If the backend restarts, a
runner process with the same `runner_session_id` keeps its in-memory jobs and accepts
idempotent control calls after reconnecting. A new runner session does not inherit
jobs from the old process; unfinished envelopes fail with an unknown execution outcome.

Deleting the originating history removes the server envelope without waiting for
an offline runner. The server attempts to cancel work in the bound runner session
if reachable, but does not recover a deleted job or store its late result. This
does not guarantee that a disconnected command stopped or undo its side effects.

A provider's terminal result is retained after cancellation, including any workspace-reset
warnings. If the provider reports that termination could not be confirmed, the terminal
state is `failed` with an `unknown` execution outcome, not a successful `canceled` state.
Providers can signal this through `outlet-core`'s `ExecutionOutcomeUnknown` error.

Terminal runner results expire after a configurable retention period (24 hours by
default). Runner-process recovery and an on-disk task spool are outside this protocol
version.

## Call-scoped file transport

Synchronous outlet calls upload artifacts with `POST /api/outlet/calls/:call_id/files`, passing URL-encoded
`filename` and `mime_type` query parameters. The body is the raw file stream with
`Content-Type: application/octet-stream`, **not** the document MIME type: sending
`application/json` or a form type as the transport content type lets the general HTTP
body parser consume the document before the streaming file endpoint. The response's
`file` object can be returned as an artifact or as an image or audio media item.

Shell outlet `read_image` reads the local file once. Image validation, SHA-256 and
upload all use that same byte snapshot, never a later read of the path. A writer
may still change a file while it is being read; incomplete image snapshots are
rejected by the decoder. Callers must await file creation before invoking
`read_image`, or publish completed files with an atomic rename. JPEG, PNG, GIF and
WebP files within 2000 px per side and 7.5 MB pass byte for byte; larger or other
decodable images are downscaled and/or converted by the outlet itself (the server
never resizes), and the tool result notes the conversion and the unchanged original.

Shell and task container `read_audio(local_path)` are synchronous only. They return
one `media` item and no `artifacts` or public link. The runner checks a buffered
prefix for an audio signature and streams the original file without conversion.
The server validates the uploaded content; a matching signature alone does not
prove that the file is decodable or supported by the model. As with `read_image`,
finish writing the source file before calling the tool.

`GET /api/outlet/calls/:call_id/files/:file_id` downloads an authorized attachment.
Both operations use the outlet bearer token and the server's immutable call context;
routing ids are not a substitute for file authorization. Background providers may **download**
using the server-issued `background_task_id` as `:call_id`, as supplied by `CallContext`.
They may not upload files using either a task id or a background control call id.

## Managed secret fetches

A provider may explicitly request managed secret names in a tool argument such as `use_secrets`. The runner fetches each selected value only after receiving the call:

`GET /api/outlet/calls/:call_id/secrets/:name`

The request uses the normal outlet bearer token. The server authorizes the name against both the outlet tool instance and the immutable execution context of the call, then re-reads the parent-owned attachment so deleting it or its parent revokes the fetch immediately. A successful response is:

```json
{
  "name": "GITLAB_TOKEN",
  "value": "..."
}
```

The value must remain in runner memory and must not be written to the runner profile, call arguments, logs, or completion payload. A shell provider injects it directly into the environment of the one child process. When managed secrets are used, providers should suppress raw progress streaming and redact exact secret values from the final output before posting completion.
