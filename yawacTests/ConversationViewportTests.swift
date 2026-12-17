import SwiftData
import SwiftUI
import Testing
@testable import yawac

@MainActor
struct ConversationViewportTests {
    private final class Client: WAClient {
        override nonisolated func subscribePresence(_ jid: String) throws {}
        override nonisolated func markRead(chatJID: String, senderJID: String, messageIDs: [String]) throws {}
    }

    @Test func switchingFromScrollableHistoryToTwoMessagesShowsTheReply() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = SessionViewModel()
        session.client = try Client(dbPath: directory.appendingPathComponent("device.sqlite").path)
        let container = try ModelContainer(for: PersistedMessage.self, PersistedChat.self,
                                           PersistedReaction.self, PersistedPollVote.self, PersistedFolder.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let long = "100@s.whatsapp.net", short = "200@s.whatsapp.net"
        for (jid, count) in [(long, 24), (short, 2)] {
            container.mainContext.insert(PersistedChat(jid: jid, name: "Peer", unread: 1))
            for i in 0..<count {
                container.mainContext.insert(PersistedMessage(
                    id: "\(jid)-\(i)", chatJID: jid, senderJID: jid, fromMe: i.isMultiple(of: 2),
                    timestamp: Date(timeIntervalSince1970: 1_800_000_000 + Double(i)), kind: "text", text: "Message"))
            }
        }
        try container.mainContext.save()
        let translation = TranslationViewModel(store: TranslationStore(), model: TranslationModelManager(),
                                               loadEngine: { _ in }, translateText: { text, _, _ in text })
        func view(_ jid: String) -> some View {
            ConversationView(chatJID: jid)
                .environment(session).environment(translation).modelContainer(container)
                .environment(\.scenePhase, .active)
        }

        // A window is required for the lazy stack to lay out its visible rows.
        let host = NSHostingView(rootView: view(long))
        let window = NSWindow(contentRect: NSRect(x: -30000, y: 0, width: 900, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func waitForLayout(at location: SourceLocation = #_sourceLocation, until ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            repeat {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            } while !ready() && ContinuousClock.now < deadline
            try #require(ready(), sourceLocation: location)
        }
        try await waitForLayout { session.currentConversation?.messages.count == 24 }
        host.rootView = view(short)
        try await waitForLayout { session.currentConversation?.messages.count == 2 }
        let vm = try #require(session.currentConversation)
        #expect(vm.messages.map(\.fromMe) == [true, false])
        try #require(vm.unreadInboundIDs == ["\(short)-1"])
        // Only a reply that actually enters the viewport clears after the read dwell.
        try await waitForLayout { vm.unreadInboundIDs.isEmpty }
    }
}
