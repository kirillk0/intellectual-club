# Live-linked forks

New `fork` and `fork_background` chats inherit context by reference. Existing copied
forks are not migrated and keep their previous behavior.

Both tools require `brief` and `prompt`, matching the spawn tool arguments.
`brief` is stored in the existing chat `note` used as its title. `prompt` replaces
the former `task` argument and is stored in the existing private `fork_task`
attribute. The storage schema and historical chats do not need migration.

## Storage and boundary

A linked child has private `fork_source_step_id` and `fork_task` attributes. Its
existing parent chat/message/tool-call references identify the selected invocation.
All message `parent_id` links remain local to their chat. Preparing a fork creates
one local root assistant message and its own first provider step, not copies of
historical messages, steps, items, usage or files.

The first provider request is built from the persisted source request/response.
It is saved normally as the child's actual request. This still serializes a request
payload and pins its request images; it does not duplicate the source trace.
Payload construction runs outside the short parent publication fence. Publishing
the child still checks generation/task authority, preserving cancellation safety.

`ForkHistory` projects the source branch up to the selected step, not the source's
current active leaf. The boundary includes the full completed provider response,
including all parallel tool calls. The selected call gets a synthetic fork-init
result; every other boundary call gets a skipped result. Real boundary tool
results, tool artifacts, later steering and later steps/messages are excluded.
The task is then appended as synthetic steering. These records are context only:
never persist or execute them. The boundary is virtually complete regardless of
the source message's subsequent completion/cancellation status.

## Unavailable agent functions

Subchat policy can reject functions inside subchats: `fork`, `fork_background`,
`spawn`, `spawn_background`, `followup_subchat`, `followup_subchat_background`, and
`steer_subchat` once the executing tool instance's `nested_subchats_limit` is
exhausted, and `handoff` unless `allow_handoff_in_subchats` is enabled. The handoff
policy belongs to the tool instance that created the subagent lineage: every fork and
spawn chat records it in the private `parent_tool_instance_id` attribute, and deleting
that instance clears the link. Compaction keeps the same chat and lineage. While the
chat owner can read that instance, its setting decides; otherwise the instance executing
`handoff` does.
A linked fork keeps the parent's tool list unchanged so the inherited request
prefix stays cacheable. Instead, its boundary steering names the model-visible functions
(`<alias>__<function>`) that are present in that list and rejected for the child.
The names are computed once at fork creation and stored in the private
`fork_unavailable_functions` attribute, so every reconstruction of the steering is
identical. Forks without such functions keep the original steering text.

Chats that do not inherit a request prefix (spawn subchats) omit rejected
functions from both the tool payload and the system prompt tool context. Execution-time policy checks remain authoritative in every case.

## Bot subagents

The Bot Subagent tool (`native-bot-subagent`) exposes `spawn`, `spawn_background`,
`followup_subchat`, `followup_subchat_background`, and `steer_subchat` with the same
arguments and lifecycle as Agent Management, but the spawned chat is run by the bot
selected in the tool instance configuration (`bot_id`), not by the calling chat's bot.
The child uses that bot's knowledge blocks and tool bindings; chat-level bindings of
the calling chat are not copied. The optional `llm_configuration_id` on the tool
instance overrides the LLM configuration for spawn functions. With the field empty, the
subagent uses the bot's default when readable, the calling turn's pinned configuration
when the bot accepts it, or the usual chat default. The instance also carries
`nested_subchats_limit` and `allow_handoff_in_subchats`, which apply exactly as
for Agent Management: the limit gates spawning from inside subchats, and the
handoff flag governs the spawned lineage. Drivers declare this through the
optional `spawn_target/1` callback; drivers without it inherit the calling chat.
`spawn` is enabled by default; `spawn_background`, `followup_subchat`,
`followup_subchat_background`, and `steer_subchat` are disabled by default. Whenever
any background function is enabled on any bound tool, the built-in `background_tasks`
quasi-alias (`background_tasks__wait` and `background_tasks__cancel`) is injected
automatically without requiring Agent Management.

## Subagent files

Completed fork, spawn, and follow-up results expose a file manifest and `file_references`.
Receiving a result synchronously, through `background_tasks__wait`, or via a
race-to-finish `steer_subchat` call does not publish the child's artifacts as attachments
in the calling message.

The parent writer persists reference UUIDs in the tool receipt's opaque metadata,
separately from driver `raw` output and media contents. File tools use these
receipts to authorize reading or downloading the original owned artifacts. This
access survives worker restarts and output truncation. Unrelated chats and other
owners do not gain access; linked forks inherit only receipts in their projected
prefix. The original artifact remains the file's storage reference, so removing
it can make the received reference unavailable. An explicit Artifact Reader
`read_image` call saves model media under a separate logical file ID that shares
the original payload. Deleting that tool result does not delete the source image.

`ExecutionResult.artifacts` is reserved for publishing attachments. A parent can
explicitly download a received file and upload it to publish it. Merely checking
status or reading a file never publishes it. Completed background results written
with the older artifact format are treated as file references when checked.
Previously published attachments are not removed.

## Live semantics and follow-ups

The inherited prefix is live, not a frozen snapshot. A later canonical follow-up
can observe edits to earlier source messages. Changing the parent's active branch
or continuing it cannot move the recorded cutoff. An already running provider
request is not rewritten by a later source edit.

Follow-ups append to the child's own local history; generation resolves inherited
context followed by the chosen local branch. The creating invocation continues to
reference its original root generation even after user follow-ups. Local edit,
retry, delete-message and branching operations are disabled in linked-fork UI/API;
new follow-ups, steering, cancellation and inspection remain available.

Background subchats (`fork_background`, `spawn_background`, and
`followup_subchat_background`) create or append to the target chat immediately and
return its typed `"chat:<id>"` handle; synchronous calls also include `"chat:<id>"` in
their result header so any subchat can receive later follow-ups. Each background
subchat generation stores `lifecycle_parent_message_id` pointing to the calling parent
assistant message: finishing or canceling the parent cancels its unfinished background
subchat turns, while tool handoff compacts the same message so active background turns
stay attached. Follow-up calls also record `source_tool_call_item_id` for crash-recovery
idempotency and are scoped to child subchats owned by the calling chat and tool instance.

Whenever a chat has any enabled background function (subchat or outlet/SSH command),
`BindingResolver` automatically injects the reserved `background_tasks` quasi-alias
with two tools:

- `background_tasks__wait`: pass a non-empty `ids` array of typed IDs (`"chat:<id>"`
  and/or `"task:<uuid>"`), optional `wait_mode` (`"all"` default, or `"any"`), and
  optional `timeout_seconds` (non-negative number; omit to wait without limit, `0` to
  inspect immediately without waiting). It waits until the condition holds or the
  timeout expires, then immediately returns each item's status, step/elapsed activity
  summary, and unread output via an ephemeral in-memory virtual read cursor (no
  model-visible cursor tokens). Re-reading an already fully read completed subchat
  (e.g. after parent `handoff`) returns only its final step answer. Completed subchat
  `file_references` are propagated onto the wait receipt directly.
- `background_tasks__cancel`: pass a typed `id` (`"chat:<id>"` or `"task:<uuid>"`) to
  cancel the active run and return its final status and any remaining unread output.

`steer_subchat` (per tool instance, hidden if that instance has no enabled background
functions) queues steering onto an active child subchat generation and wakes its
worker. If the subchat already finished before steering was delivered, no new turn is
started and its unread final answer is returned immediately.

Stopping generation interrupts `background_tasks__wait`; timing out does not cancel
the tasks. Recovery counts time already elapsed since the persisted tool call toward
the timeout.

Nested forks recursively compose these prefixes. Reading checks every source
with the same actor, rejects cycles and limits inheritance to 32 sources. Sharing
a child does not implicitly share a private source. Missing or unreadable context
is reported as unavailable rather than silently continuing with a partial prefix.
Inherited file access is similarly restricted to media present in this projection;
it does not grant access to future results, sibling branches or all parent files.

## Source deletion and accounting

Deleting an anchor step (including source retry), its message or its chat removes
its linked descendants through Ash destroy actions. Deleting a whole chat also
removes every subchat owned by the same user, including spawns, legacy fork
copies and their nested subchats. Deleting only a source message or step keeps
unanchored subchats attached to their parent chat. Ordinary chat copies survive
deletion of the parent. A legacy subchat owned by another user moves to that
owner's archive when its parent is deleted. The migration also restores
previously orphaned subchats to their owners' archives with their history and
nested subchats intact. Stop any generation whose message would be deleted first;
active messages in surviving branches do not block deletion. Pending runtime work
is stopped best effort after the outer transaction commits, never on rollback.
Deleting the source chat, message, step (including retry) or tool call deletes
its background tasks and their output events in the same transaction. Deleting a
referenced lifecycle message or target chat also removes its envelope. A deleted
handle no longer serves results. Accounting ledger snapshots, unlike task
payloads, survive with the affected live foreign keys cleared.
New child statistics count only the child's own actual provider steps.

Usage creation requires both the live usage user and its historical ID to match
the current actor. The configuration owner is separate and can read shared usage,
but cannot edit it. Provider accounting is written once per step: later lifecycle
transitions and repeated persistence leave costs, tokens, timestamps, statuses,
and historical snapshots unchanged. There is no general update or destroy action;
private maintenance actions only move or detach live chat references and require
the usage user's authorization.

Deletion and retry prepare one operation-wide plan. Explicit scopes distinguish
whole chats, message subtrees, single messages, keep-children reparenting, and
retry step ranges. Deleted records and surviving lock-only dependencies are separate;
a retry never walks or fences retained message descendants or unrelated fork chats.
Each of the three discovery passes uses frontier batches and visits each linked
node once. After the initial `FOR NO KEY UPDATE` chat locks and the message
locks, each chat scheduled for deletion is locked `FOR UPDATE`. This closes
the window for new subchats to attach before final discovery. Step locks,
usage updates and task locks follow. Growth requiring an earlier lock
fails closed rather than acquiring locks out of order.

Nested destroys receive a capability valid only in the same process, transaction
and lexical operation. When a whole chat is deleted, Ash authorizes and deletes
its dependent chats first (including forks anchored to its steps). PostgreSQL
then cascades from the chat through messages, steps, items, contents and step
request-file bindings. For each edge with an independent owner the FK matches
both the parent ID and `owner_id`. A legacy mismatch stops the migration rather
than being reassigned or made deletable. This is not a cascade between chats:
unrelated copies and other owners' subchats retain the behavior above. Deleting an individual message
or retrying steps still uses the scoped Ash trace actions for the selected range.

Whole-chat deletion captures the trace's logical file IDs before the cascade
and releases them in bulk inside the same transaction. Physical payloads can be
shared: the file collector rechecks references after commit. Reference cleanup
runs once, using conditional atomic updates so accounting snapshots and surviving
foreign keys remain intact.

Retry preparation runs inside the lease transaction, after manager liveness RPCs
but before row locks, and passes its operation to persistence. There is no outer
row-lock transaction around Lease manager calls and no second plan in persistence.
Keep-children deletion prepares before its first reparent and reuses the plan for
the final destroy. All writes remain atomic, including nested rollback.

Only operations with runtime, upload or payload cleanup capture their PostgreSQL xid8. The
supervised cleanup task waits for that exact outer transaction's committed/aborted
outcome before side effects; row absence is not a commit signal. This covers a root
created and deleted in one transaction and a delayed job after rollback followed by
a different deletion. Metadata queries are encapsulated in private authorized Ash
actions, with no schema change (PostgreSQL 14+). Waiting holds no row locks or open
transaction; finished-history deletion without files or active work needs no outcome queries.

See [BFF and UI contract](linked-fork-bff.md) for the separate read-only inherited
context payload, revision updates and export behavior.

## Regression checks

Focused coverage lives in `fork_history_test.exs` and `fork_history_revision_test.exs`
(inherited prefix, revisions, unavailable history), `linked_fork_cleanup_test.exs`
(anchors, source and keep-children deletion, cleanup plan and operation capability,
dependency cycles), `linked_fork_cleanup_transactions_test.exs` (outer transaction
commit/rollback, reparenting races and fence order), `linked_fork_files_test.exs`,
`subagent_lifecycle_test.exs` (fork start/resume), the retry cleanup cases in
`generation/supervisor_test.exs`, `orphaned_recovery_test.exs` and
`chat_linked_fork_test.exs`, plus frontend view/export tests. Query-count and scaling
checks (`fork_history_revision_performance_test.exs`,
`linked_fork_cleanup_performance_test.exs`) are tagged `:whitebox`. It covers source edits,
branch switches, continuation, nested/cyclic/unavailable anchors, canonical provider
formats, attachments, cancellation, cleanup commit/rollback and legacy behavior.
