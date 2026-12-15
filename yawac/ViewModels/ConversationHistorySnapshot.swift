import AppKit
import Foundation

/// `NSImage` lacks an unconditional `Sendable` conformance (its
/// representations array is mutable). Snapshot preheat produces
/// pre-decoded NSImages off-MainActor and hands them to MainActor's
/// `applyHistorySnapshot` for a one-way commit; no further mutation
/// happens after the snapshot is built, so the unchecked conformance
/// is safe in this single-producer / single-consumer flow.
struct PreheatImage: @unchecked Sendable {
    let image: NSImage
    init(_ image: NSImage) { self.image = image }
}

/// Stable keyset-pagination cursor for persisted conversation history.
/// Message IDs break timestamp ties, which are common because WhatsApp
/// timestamps are generally second-granularity.
struct ConversationHistoryCursor: Sendable, Equatable {
    let timestamp: Date
    let messageID: String
}

/// Immutable result of a background history /
/// load-earlier build. Carries everything the view needs to render the
/// chat after a single MainActor commit step. See
/// `ConversationHistoryReader.buildHistorySnapshot` for the producer and
/// `applyHistorySnapshot` for the consumer.
struct ConversationHistorySnapshot: Sendable {
    let messages: [UIMessage]
    let olderCursor: ConversationHistoryCursor?
    let hasMoreStoredHistory: Bool
    let receiptStatus: [String: UIMessage.Status]
    let reactionsBySender: [String: [String: String]]  // msgID → senderJID → emoji
    let pollVotes: [String: [String: Set<String>]]      // msgID → optionHash → voterJIDs
    let localPaths: [String: String]
    /// Up to 20 images and 20 video thumbnails keyed by source path,
    /// plus 60 avatars keyed by account-specific avatar path.
    let preheatThumbs: [String: PreheatImage]
    let preheatVideoThumbs: [String: PreheatImage]
    let preheatAvatars: [String: PreheatImage]
    let initialAnchorID: String?
    let unreadInboundIDs: Set<String>
    /// Messages whose media is still missing and need a download kicked
    /// once the snapshot lands on MainActor.
    let downloadTargets: [DownloadTarget]
    /// Per-row downloadErrors to merge (currently used for missing-ref
    /// and expired-media surfacing).
    let downloadErrors: [String: String]
    /// Messages whose media is server-expired (auto-refetch candidates).
    let expiredOnLoad: [ExpiredEntry]
    /// F58: per-sender push-names extracted from loaded PersistedMessage
    /// rows. Ingested on MainActor in `applyHistorySnapshot` so the
    /// `displayName(for:)` lookup hits for `@lid`-form senders in
    /// historical group messages instead of falling through to the
    /// raw-JID prefix.
    let pushNames: [String: String]
    /// Diagnostic ms timings for `perfLog`.
    let timings: Timings

    struct DownloadTarget: Sendable {
        let id: String
        let kind: String
        let refJSON: String
        let fileName: String?
    }
    struct ExpiredEntry: Sendable {
        let id: String
        let timestamp: Date
    }
    struct Timings: Sendable {
        let fetchMs: Double
        let mapMs: Double
        let totalMs: Double
        let rowCount: Int
    }
}

/// Subset of `ConversationHistorySnapshot` used by the load-earlier
/// path. Reactions / poll votes are already hydrated on MainActor, so
/// the earlier snapshot only carries the freshly-paged message window.
struct ConversationEarlierSnapshot: Sendable {
    let messages: [UIMessage]
    let olderCursor: ConversationHistoryCursor?
    let hasMoreStoredHistory: Bool
}
