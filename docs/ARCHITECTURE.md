# State, persistence, and image loading

`SessionViewModel` opens SwiftData, search and media only after the bridge identifies the linked phone. `AccountStorage` derives a stable directory from the bare phone JID. On upgrade, the original store stays in place. It is reused only when the already linked device matches the cached account and no outgoing phone JID conflicts. Unverified stores remain untouched and cannot be claimed by scanning a QR code.

Local and remote logout drain admitted writes, retire the device database and replace the session. History and media remain on this Mac for the same account. Each new device link gets a fresh bridge database because phone mappings survive device deletion.

## Ownership

| Owner | Responsibilities |
| --- | --- |
| `SessionViewModel` | Client lifetime, the sole raw event consumer, ordered admission and batching, outgoing message commits and delivery of committed changes |
| `RecoveryCoordinator` | Per-session phone request scheduling, deduplication, full sync progress, and missing-quote sweeps |
| `MessageSender` | Destination-specific sends, off-main bridge calls, and passing acknowledged messages to the session |
| `MessageWriter` | Message/reaction/vote writes, receipts and media state, deletion and identifier repair, checked source commits, source-derived search updates and sidebar previews |
| `ContactDirectory` | Shared contact and group names, saved contacts, phone and linked-ID resolution for pickers |
| `ChatListViewModel` | Sidebar rows, unread and notification rules, chat metadata and reconciliation on connect and history sync |
| `ConversationViewModel` | Composition, visible messages, receipts and reactions, merging history with committed changes |
| `ConversationHistory` | Initial load, live changes during loading, paging, quote jumps, poll refresh and cancellation |
| `ConversationHistoryReader` | Chat-scoped SwiftData reads, snapshot building, thumbnail decoding and history anchors |
| `ConversationMedia` | Visible paths and errors, downloads, retries and expired-media recovery for the open chat |
| `MessageIndex` | SQLite FTS queries, batched index transactions, and serialized reconciliation |
| `ThumbnailCache` | Bounded decoded caches and shared per-resource loading tasks |

The session starts one consumer before connecting. For a new pairing, that consumer prepares storage and the sidebar before admitting account events. Go serializes callbacks per client. When the 256-event Swift queue fills, the producer waits until the consumer takes a batch. Only wakeups coalesce. The event pump decodes off the main actor and awaits admission of each batch. Its performance log includes peak queue depth and producer waits.

The session flushes durable writes after 50 ms (500 ms during full history sync), at 256 operations, or before a following control event. Chat deletion forces a flush before the next message is checked for replay. Only a successful source commit updates deletion markers, sidebar previews, receipt status, reactions and votes. Shutdown releases waiting producers, discards unadmitted events, and drains admitted writes.

## Persistence rules

`PersistedMessage.merge` is the shared incoming/outgoing field mapper. Missing replay fields preserve stored metadata. Replays cannot undo edits, revocation, local deletion, consumed view-once state, or receipt progress. Unknown-target mutations are held in memory with limits of 256 targets and 32 mutations per target. This is bounded out-of-order handling, not a durable event journal.

The session resolves the canonical destination and its disappearing-message timer for each send, including forwards, notification replies, quick send, and Shortcuts. Chat rows store the timer and its last update time so older history cannot overwrite a more recent setting. An unknown timer defaults to off.

All send surfaces persist the server's real message ID through the session. A successful network send followed by a source-save failure reports that distinction; the conversation keeps the real ID, and quick-send clears the sent draft. No automatic resend occurs. Session shutdown closes admission, cancels recovery scheduling, and drains admitted writes. Sends completing after admission closes cannot publish or write into the replacement session.

The source save precedes the FTS transaction. Search failure is reported separately and does not turn a successful source commit into a failed send. Repair streams the source rows in a single checked transaction, replacing stale index rows and removing orphans. It does not resume by row count. Startup and account/name changes are serialized; identical account/name configuration does not rebuild twice. Repair uses streaming rather than paged materialization so memory stays bounded while readers retain the old index until commit.

View-once consumption saves the terminal lock before deleting the local media file. History snapshots merge changes committed during their load and discard completions after cancellation or replacement. A stale snapshot cannot restore consumed media paths.

## SQL compatibility and maintenance

The old parallel SQL receipt, poll-vote, chat-delete, and LID-merge writers are removed. Temporary on-disk tests exercise updates, replacement, deletion, unique-key rebinding, and dependent-row reparenting with fresh contexts and reopened containers. They do not reproduce the historical claims that those operations require a SQL fallback under the current single-writer model.

The remaining SQL is confined to legacy ownership checks, explicit-store summary queries, FTS, index installation, and maintenance. History reads perform no source repairs. The writer runs the idempotent historical chat scrub/carrier cleanup before a conversation snapshot; completion markers are set only after saving. Existing completion keys are retained, with a store-specific preparation marker.

B-tree index installation remains because existing stores need those indexes without changing the SwiftData model graph. Startup maintenance retains the existing seven-day CoreData history window, `ANALYZE`, and monthly `VACUUM` policy. The two history-table deletes now run in a checked SQLite transaction rather than a shell process. Tests verify rollback if the second delete fails. Maintenance and initial search setup run before live event admission. No storage-engine migration is implied.

## History and thumbnails

The recovery coordinator serializes app-initiated phone calls and shares identical in-flight requests. It releases the bridge while waiting for responses. Poll and expired-media refreshes share an automatic request budget per anchor. Manual paging and media recovery remain available. Shutdown stops admission and waits for the active bridge call. A cancelled missing-quote sweep leaves the daily budget available until the scan runs.

One retained history run owns its worker and silence watchdog. The display derives activity from that run. Timeout or shutdown cancels the worker; an already-running synchronous bridge call may finish, but cancellation prevents another request from being scheduled. The run preserves the 30-round limit, 100 ms throttle, 200/500-message request sizes, 60-second response wait, and inactive-chat pruning. Each round reuses its anchor snapshot for requests and progress comparison, flushing admitted messages before sampling. An inactive round reports what was observed, without claiming the phone has exhausted its history. The delayed orphan-quote sweep is cancelled with the session. Automatic recent recovery remains scoped to opened chats and newly joined groups.

Thumbnail memory lookups are pure. `ResourceThumbnail` and `AvatarView` retain the result of a resource-specific `.task(id:)`; changing a resource or cancelling its view prevents stale presentation. Shared loads survive individual waiter cancellation. There are no category-wide revision counters or bump timers. Pixel bounds, cache budgets, preheating, video disk caching, avatar concurrency limits, and avatar/map negative caching remain. Avatar invalidation updates disk and decoded state once for the canonical JID; older fetches cannot reinstall stale files.

## Validation limits

The refactor is tested with synthetic fixtures, without connecting to a phone or modifying a live account. XCTest can run directly when LaunchServices cannot launch the test host. The implementation plan records commands, test counts, and measurements. Automated checks do not establish media-heavy scrolling quality on a live window, recovery depth against a phone, or runtime compatibility on an actual macOS 14 machine. Those checks remain manual.

Historical feature plans under `docs/superpowers` describe earlier implementations. This document describes current ownership and supersedes their persistence and cache-invalidation narratives.
