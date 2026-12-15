import AppKit
import Foundation
import Observation
import SwiftData
import UserNotifications

@Observable @MainActor
final class SessionViewModel {
    enum State: Equatable {
        case loading
        case needsPair
        case ready
        case error(String)
    }

    var state: State = .loading
    var persistenceError: String?
    var qrCode: String?
    var client: WAClient? {
        didSet {
            if oldValue !== client { directory = ContactDirectory(client: client) }
        }
    }
    private(set) var directory = ContactDirectory()
    /// Pending join-request counts per group, surfaced in the chat list
    /// badge and admin panel header. Recreated when the WAClient is built
    /// in `boot()` so the store can fan out queue refreshes via the bridge.
    private(set) var joinRequestStore: JoinRequestStore = JoinRequestStore()
    /// Absent until the linked phone has selected its own store.
    private(set) var container: ModelContainer?
    var modelContext: ModelContext? {
        get { container?.mainContext }
        set { container = newValue?.container }
    }
    private(set) var account: AccountStorage?
    private(set) var avatars: AvatarCache?
    private var storageRoot = AppPaths.support
    private var ending = false
    @ObservationIgnored var onLogout: (() -> Void)?

    func preference(_ key: String) -> String {
        guard let account, account.storeURL != AppPaths.messageStoreURL else { return key }
        return key + "." + account.id
    }

    private(set) var recovery: RecoveryCoordinator?
    var fullSync: RecoveryCoordinator.FullSyncState { recovery?.fullSync ?? .init() }
    var historyBackfillCompleted: Bool { recovery?.historyBackfillCompleted ?? false }

    /// Throttle for `didBecomeActive` refresh fan-out (30s).
    private var lastForegroundRefresh: Date?
    @ObservationIgnored
    nonisolated(unsafe) private var didBecomeActiveObserver: NSObjectProtocol?
    var chatList: ChatListViewModel?
    weak var currentConversation: ConversationViewModel?
    var syncing: Bool = false
    var syncedConversations: Int = 0
    var totalUnread: Int { chatList?.totalUnread ?? 0 }
    var deletedChatJID: String?
    /// F97: Search shortcut payload. SearchMessagesIntent writes the
    /// query string here; ContentView observes and applies to the
    /// existing ChatSearchViewModel. Consumer resets to nil after
    /// applying so re-firing the same query re-triggers the change.
    var pendingShortcutQuery: String? = nil
    /// F98: which ChatInfoView section to scroll to on next mount.
    /// ChatListView writes this when the user taps a sidebar
    /// affordance (e.g. pending-request chip); ChatInfoView observes
    /// + scrolls + clears so re-tapping re-triggers.
    enum PendingChatInfoSection: Equatable { case pendingRequests }
    var pendingChatInfoSection: PendingChatInfoSection? = nil
    /// JIDs (bare) the user has blocked. Seeded from the server via
    /// `loadBlocklist()` on connect; updated by BlocklistChanged events.
    private(set) var blockedJIDs: Set<String> = []

    enum Connection { case connecting, online, offline }
    /// Runtime socket health, independent of the pairing `state`.
    /// Drives the sync banner alongside `state`.
    private(set) var connection: Connection = .connecting
    /// How long after a disconnect we wait before declaring `.offline`
    /// (whatsmeow is auto-retrying during this window). Var so tests
    /// can shrink it.
    var offlineDelay: Duration = .seconds(8)
    private var offlineWatchdog: Task<Void, Never>?
    private var connectivity: ConnectivityMonitor?
    /// When non-nil, the chat list / detail pane should focus this JID.
    /// Consumed and cleared by `ContentView` via `.onChange`.
    /// `requestSelectChat` writes here for the **openRoot** path (search
    /// jumps, newly-created chat, account self-chat, etc.) — the trail
    /// resets when ContentView assigns it through.
    var pendingChatSelection: String?
    var pendingWhatsAppLink: WhatsAppLink?
    var urlShareText: String?
    var urlOpenError: String?
    private var pendingURLDraft: (jid: String, text: String)?

    @discardableResult
    func handleWhatsAppURL(_ url: URL) -> Bool {
        guard let link = WhatsAppLink.parse(url) else {
            if url.scheme?.lowercased() == "whatsapp" {
                urlOpenError = "This WhatsApp link is invalid or isn’t supported."
                return true
            }
            return false
        }
        urlOpenError = nil
        pendingWhatsAppLink = link
        processPendingWhatsAppLink()
        return true
    }

    func processPendingWhatsAppLink() {
        guard state == .ready, chatList != nil, let link = pendingWhatsAppLink else { return }
        pendingWhatsAppLink = nil
        urlShareText = nil
        switch link {
        case .app: break
        case .chat(let phone, let text):
            let jid = JIDNormalize.canonical(phone + "@s.whatsapp.net", client: client)
            chatList?.upsertStubChat(jid: jid, displayName: "+" + phone)
            openURLDraft(chatJID: jid, text: text)
        case .share(let text):
            urlShareText = text
        case .invite(let code):
            pendingShortcutQuery = "https://chat.whatsapp.com/" + code
        }
    }

    func openURLDraft(chatJID: String, text: String?) {
        let jid = JIDNormalize.canonical(chatJID, client: client)
        pendingURLDraft = text.flatMap { $0.isEmpty ? nil : (jid, $0) }
        openRootChat(jid)
        if let conversation = currentConversation, conversation.chatJID == jid {
            applyPendingURLDraft(to: conversation)
        }
    }

    func applyPendingURLDraft(to conversation: ConversationViewModel) {
        guard let pending = pendingURLDraft, pending.jid == conversation.chatJID else { return }
        pendingURLDraft = nil
        conversation.cancelCompose()
        conversation.draft = conversation.draft.isEmpty
            ? pending.text : conversation.draft + "\n" + pending.text
    }


    /// Drill-in counterpart of `pendingChatSelection`. Set by the
    /// "Reply privately" affordance (group → DM with sender) so the
    /// destination is layered ON TOP OF the originating chat instead of
    /// replacing the trail. Consumed and cleared by ContentView via
    /// `.onChange`.
    var pendingDrillSelection: String?

    /// Chat navigation stack — backs the BackBar (v0.9.14). The current
    /// chat is `nav.current`; the "Back to {origin}" label reads
    /// `nav.origin`. Sidebar / search-hit selection writes here via
    /// `openRootChat`; in-chat taps (member, participant, reply-privately,
    /// community sub-group, mention popover, quoted author) push via
    /// `drillIntoChat`. ChatNavigation is itself `@Observable` so view
    /// updates propagate naturally; we therefore don't need to mark
    /// `ObservationIgnored` here.
    let nav = ChatNavigation()

    /// Set together with `pendingChatSelection` to request a scroll-to
    /// inside the freshly-opened chat. ConversationView consumes + clears.
    var pendingJumpMessageID: String?

    /// Chat that owns `pendingJumpMessageID`. Only the matching
    /// ConversationView is allowed to consume the message-id, so a
    /// stale CVM (still mounted while the chat swap is in flight)
    /// doesn't drain the jump before the destination chat takes over.
    var pendingJumpChatJID: String?

    /// Reply target carried across a chat switch. Set by the
    /// "Reply privately" affordance in `ConversationView` immediately
    /// after `requestSelectChat(sender)`, then consumed + cleared by the
    /// destination `ConversationViewModel` when its `.task` boots.
    /// Ephemeral UX state — not persisted, not observed for view updates.
    @ObservationIgnored
    var pendingReplyTarget: UIMessage?

    /// One-shot guard so we only force-rebootstrap the FTS Sender
    /// column once per session — after `.connected` has handed the
    /// MessageIndex its canonicalizer + own JID. Bootstrap that ran at
    /// app-init couldn't have used either.
    @ObservationIgnored
    private var didRebootstrapMessageIndex: Bool = false

    @ObservationIgnored private var sidebarRefresh: Task<Void, Never>?
    private enum RefreshReason { case connected, historySync }
    @ObservationIgnored private var nextRefresh: RefreshReason?
    @ObservationIgnored private var blocklistTask: Task<Void, Never>?

    /// Per-peer presence. `online == true` → currently connected.
    /// `lastSeen` is seconds-since-epoch when peer went offline; 0 means
    /// peer hasn't shared lastSeen privacy (the most common case).
    struct Presence: Equatable {
        var online: Bool
        var lastSeen: Int64
    }
    var presenceByJID: [String: Presence] = [:]

    func ingestPresence(jid: String, online: Bool, lastSeen: Int64) {
        let key = JIDNormalize.canonical(jid, client: client)
        presenceByJID[key] = Presence(online: online, lastSeen: lastSeen)
    }

    /// Treat peer activity (incoming message, typing) as proof they are
    /// currently online. Whatsmeow only emits `events.Presence` on
    /// transitions and never delivers the *initial* online state to
    /// companion devices, so without this nudge the header would stay
    /// blank until the peer happens to go offline once.
    func markOnline(jid: String) {
        let key = JIDNormalize.canonical(jid, client: client)
        presenceByJID[key] = Presence(online: true, lastSeen: 0)
    }

    func presence(for jid: String) -> Presence? {
        let key = JIDNormalize.canonical(jid, client: client)
        return presenceByJID[key]
    }

    func requestSelectChat(_ jid: String) {
        pendingChatSelection = JIDNormalize.canonical(jid, client: client)
    }

    /// Build a `ChatRef` for the navigation stack. Resolves the JID to
    /// its canonical form (LID → PN where possible) and looks up the
    /// display name through `displayName(for:)` so the BackBar never
    /// shows a raw JID (spec §6).
    func chatRef(forJID jid: String) -> ChatRef {
        let canonical = JIDNormalize.canonical(jid, client: client)
        let name = displayName(for: canonical)
        return ChatRef(id: canonical, displayName: name)
    }

    /// Sidebar / search-hit / restore — reset the navigation trail to a
    /// fresh root chat. The BackBar disappears at depth 0.
    func openRootChat(_ jid: String) {
        nav.openRoot(chatRef(forJID: jid))
    }

    /// Drill into `jid` from the current chat (member tap, participant
    /// row, reply-privately, community sub-group, mention popover,
    /// quoted-message author). Pushes onto the stack; back-pop returns
    /// to the originating chat.
    func drillIntoChat(_ jid: String) {
        nav.push(chatRef(forJID: jid))
    }

    /// Open `chatJID` and scroll to message `messageID` after the
    /// chat's history is loaded.
    func requestJumpToMessage(chatJID: String, messageID: String) {
        let canonical = JIDNormalize.canonical(chatJID, client: client)
        pendingChatSelection = canonical
        pendingJumpChatJID = canonical
        pendingJumpMessageID = messageID
    }

    func displayName(for jid: String) -> String {
        directory.displayName(for: jid)
    }

    /// True when `jid` resolves to the paired account's own JID (i.e. the
    /// self-chat at `<ownJID>@s.whatsapp.net`). Uses `JIDNormalize.same` so
    /// device-suffixed / `@lid` variants of the own JID still match. Returns
    /// false before pairing (empty `ownJID`) or when no client is bound.
    func isSelfChat(_ jid: String) -> Bool {
        guard let client else { return false }
        let own = client.ownJID
        guard !own.isEmpty else { return false }
        return JIDNormalize.same(jid, own, client: client)
    }

    /// Fetch the paired account's own About/status from the server.
    /// Mirrors `ChatInfoView.loadUserInfo` — the same `getUserInfo`
    /// path, just keyed by `ownJID`. Returns nil when no client is
    /// bound, the account isn't paired (empty `ownJID`), or the IQ
    /// fails. Runs the bridge call on a detached task so the
    /// multi-second round-trip doesn't block the main actor.
    func fetchSelfInfo() async -> BridgeUserInfo? {
        guard let client else { return nil }
        let own = client.ownJID
        guard !own.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            try? client.getUserInfo(jid: own)
        }.value
    }

    func isBlocked(_ jid: String) -> Bool {
        let bare = JIDNormalize.bare(jid)
        if blockedJIDs.contains(bare) { return true }
        // blockedJIDs is normalized to phone JIDs (see ListBlocked), so a chat
        // still keyed by @lid must be matched against its PN counterpart —
        // otherwise the banner (which may use the @lid form) disagrees with the
        // sidebar/Settings (PN form).
        if bare.hasSuffix("@lid"), let client {
            let pn = client.resolveLIDToPN(bare)
            if pn != bare { return blockedJIDs.contains(JIDNormalize.bare(pn)) }
        }
        return false
    }

    /// Refetch the full blocklist from the server (off-main, since the
    /// gomobile IQ blocks) and replace the local set.
    func loadBlocklist() {
        guard let client else { return }
        blocklistTask?.cancel()
        blocklistTask = Task { [weak self] in
            do {
                let jids = try await Task.detached { try client.listBlocked() }.value
                guard !Task.isCancelled, self?.client === client else { return }
                self?.blockedJIDs = Set(jids.map { JIDNormalize.bare($0) })
            } catch {
                NSLog("[yawac/blocklist] loadBlocklist failed: %@",
                      String(describing: error))
            }
        }
    }

    // Collapse a history burst into one pass. Events during a bridge read
    // need a trailing pass because the snapshot can predate those events.
    private func scheduleSidebarRefresh(_ reason: RefreshReason) {
        guard let list = chatList, let writer = messageWriter else { return }
        if nextRefresh != .connected { nextRefresh = reason }
        guard sidebarRefresh == nil else { return }
        sidebarRefresh = Task { [weak self] in
            guard let self else { return }
            defer { sidebarRefresh = nil }
            while let reason = nextRefresh, !Task.isCancelled {
                if reason == .historySync {
                    let delay: Duration = fullSync.inFlight ? .seconds(5) : .milliseconds(250)
                    do { try await Task.sleep(for: delay) } catch { return }
                }
                let connected = nextRefresh == .connected
                nextRefresh = nil
                loadBlocklist()
                do { try await list.refresh(writer: writer) }
                catch { persistenceError = error.localizedDescription }
                if connected, !Task.isCancelled { await refreshAllAdminApprovalGroups() }
            }
        }
    }

    /// Block/unblock a user. The bridge sends the change as a fire-and-forget
    /// IQ; we update the local set optimistically and let the inbound
    /// BlocklistChanged event (and connect/settings refreshes) reconcile with
    /// the server. We deliberately do NOT eagerly re-fetch here — the server
    /// applies the change asynchronously, so a quick GET would race it and
    /// make the banner flicker off→on.
    func setBlocked(_ jid: String, blocked: Bool) {
        guard let client else { return }
        let bare = JIDNormalize.bare(jid)
        Task { @MainActor [weak self] in
            do {
                try await Task.detached { try client.setBlocked(jid: bare, blocked: blocked) }.value
                if blocked { self?.blockedJIDs.insert(bare) }
                else { self?.blockedJIDs.remove(bare) }
            } catch {
                NSLog("[yawac/blocklist] setBlocked failed jid=%@ err=%@",
                      bare, String(describing: error))
            }
        }
    }

    /// Apply an inbound BlocklistChanged event. A "modify" action (or an
    /// empty change list) means "re-sync everything".
    func applyBlocklistChange(action: String, changes: [(jid: String, action: String)]) {
        if action == "modify" || changes.isEmpty {
            loadBlocklist()
            return
        }
        for ch in changes {
            let bare = JIDNormalize.bare(ch.jid)
            switch ch.action {
            case "block":   blockedJIDs.insert(bare)
            case "unblock": blockedJIDs.remove(bare)
            default:        break
            }
        }
    }

    private var eventTask: Task<Void, Never>?
    private var syncWatchdog: Task<Void, Never>?

    /// Socket came up (initial connect OR a whatsmeow auto/forced
    /// reconnect — Connected fires every time).
    func markConnected() {
        offlineWatchdog?.cancel()
        offlineWatchdog = nil
        connection = .online
    }

    /// Socket dropped. whatsmeow is already retrying with backoff, so we
    /// show `.connecting` and only escalate to `.offline` if it hasn't
    /// recovered within `offlineDelay`.
    func markDisconnected() {
        connection = .connecting
        offlineWatchdog?.cancel()
        offlineWatchdog = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.offlineDelay)
            guard !Task.isCancelled else { return }
            if self.connection != .online { self.connection = .offline }
        }
    }

    private func armSyncWatchdog() {
        syncWatchdog?.cancel()
        syncWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.syncing = false
        }
    }

    init(container: ModelContainer? = nil) {
        self.container = container
        // App foreground → opportunistic refresh of admin approval queues,
        // throttled to one fan-out per 30s so a rapid window-cycle doesn't
        // hammer the bridge.
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                let now = Date()
                if let last = self.lastForegroundRefresh,
                   now.timeIntervalSince(last) < 30 { return }
                self.lastForegroundRefresh = now
                await self.refreshAllAdminApprovalGroups()
            }
        }
    }

    deinit {
        if let token = didBecomeActiveObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    @ObservationIgnored private var booting = false
    @ObservationIgnored private var pushNameTask: Task<Void, Never>?
    private(set) var messageWriter: MessageWriter?
    @ObservationIgnored private var admittingEvents = false

    func boot() async {
        guard !booting, client == nil, !ending else { return }
        booting = true
        defer { booting = false }
        do {
            let url = try AppPaths.databaseURL()
            var device = try WAClient(dbPath: url.path)
            if !device.isLoggedIn, url.lastPathComponent == "yawac.sqlite" {
                device.close()
                device = try WAClient(dbPath: AppPaths.newDeviceDatabase(root: AppPaths.support).path)
            }
            let c = device
            try await start(client: c, root: AppPaths.support)
            guard !ending else { return }
            try await Task.detached(priority: .userInitiated) { try c.connect() }.value
            guard client === c, admittingEvents, !ending else { return }
            if state == .loading { state = account == nil ? .needsPair : .ready }
            let monitor = ConnectivityMonitor(
                isReady: { [weak self] in self?.state == .ready },
                isConnected: { [weak self] in self?.client?.connected ?? false },
                reconnect: { [weak self] _ in
                    guard let c = self?.client else { return }
                    // forceReconnect blocks on gomobile (DNS dial) — run
                    // off-main and await so the retry loop serializes.
                    await Task.detached { c.forceReconnect() }.value
                })
            monitor.start()
            self.connectivity = monitor
        } catch {
            guard !ending else { return }
            await stopSessionWork()
            state = .error(error.localizedDescription)
        }
    }

    func start(client: WAClient, root: URL) async throws {
        storageRoot = root
        let jid = client.ownJID
        try AccountStorage.bindLegacyStore(at: root, linkedJID: jid,
                                           cachedJID: UserDefaults.standard.string(forKey: "messageIndexOwnBareJID"))
        self.client = client
        if !jid.isEmpty { try await activate(client: client, jid: jid) }
        guard !ending else { return }
        admittingEvents = true
        consumeEvents()
    }

    private func activate(client: WAClient, jid: String) async throws {
        let storage = try AccountStorage(jid: jid, root: storageRoot)
        if let account {
            guard account.id == storage.id else {
                throw WAClient.WAError.bridgeFailure("Account changed during an active session.")
            }
            return
        }
        let container = try storage.open()
        account = storage
        joinRequestStore = JoinRequestStore { try client.getGroupJoinRequests(chatJID: $0) }
        await install(client: client, container: container, beforeSave: {})
        guard !ending else { return }
        hydratePushNamesFromStore()
    }

    /// Restores the directory from persisted push names
    /// captured on prior sessions so cold-start renders names instead of
    /// raw user ids — even for chats the user never opens this session.
    private func hydratePushNamesFromStore() {
        guard let storeURL = modelContext?.container.configurations.first?.url, let source = client else { return }
        pushNameTask?.cancel()
        pushNameTask = Task { [weak self] in
            let fresh = await Task.detached(priority: .utility) {
                Dictionary(SQLiteDedupe.sendersWithPushNames(at: storeURL).map {
                    (JIDNormalize.bare($0.jid), $0.name)
                }, uniquingKeysWith: { _, latest in latest })
            }.value
            guard let self, !Task.isCancelled, client === source, admittingEvents else { return }
            directory.restorePushNames(fresh)
        }
    }

    /// Start the single consumer before connecting the bridge.
    func prepare(client: WAClient, container: ModelContainer,
                 beforeSave: @escaping @Sendable () throws -> Void = {}) async {
        await stopSessionWork()
        self.client = client
        await install(client: client, container: container, beforeSave: beforeSave)
        admittingEvents = true
        consumeEvents()
    }

    private func install(client: WAClient, container: ModelContainer,
                         beforeSave: @escaping @Sendable () throws -> Void) async {
        self.container = container
        recovery = RecoveryCoordinator(client: client, container: container, preference: preference) { [weak self] in
            await self?.flushPendingWrites()
        }
        didRebootstrapMessageIndex = false
        let writer = MessageWriter(container: container, beforeSave: beforeSave,
                                   canonicalize: { JIDNormalize.canonical($0, client: client) })
        messageWriter = writer
        avatars = AvatarCache(mediaBase: writer.media.baseDir)
        if !AppPaths.isRunningTests { await writer.maintainStore() }
        do { try await writer.prepareChats() } catch { persistenceError = error.localizedDescription }
        await writer.configureIndex(ownJID: client.ownJID, ownPushName: client.ownPushName)
        let list = ChatListViewModel(
            client: client, context: container.mainContext, bootstrap: false,
            directory: directory, joinRequests: joinRequestStore,
            notificationAccount: { [weak self] in
                guard let self, self.client === client, state == .ready else { return nil }
                return account?.id
            },
            onDelete: { [weak self] jid in
                guard self?.client === client else { return }
                self?.purgeChat(jid)
            })
        chatList = list
        await list.runBootstrap()
    }

    private func consumeEvents() {
        guard let client else { return }
        eventTask?.cancel()
        let deliver: @Sendable ([WAClient.Event]) async -> Void = { @MainActor [weak self, weak client] batch in
            guard let self, let client else { return }
            for event in batch {
                guard !Task.isCancelled, self.client === client else { return }
                await self.receive(event)
            }
        }
        eventTask = Task.detached(priority: .userInitiated) { [bus = client.bus] in
            await WAClient.consume(bus, deliver: deliver)
        }
    }

    var canLogOut: Bool {
        guard !ending, let client else { return false }
        if case .error = state { return client.isLoggedIn }
        return state == .ready
    }

    func logout() async {
        guard !ending, let client else { return }
        beginLogout()
        await finishLogout(client: client, remote: false)
    }

    private func beginLogout() {
        ending = true
        admittingEvents = false
        state = .loading
        qrCode = nil
        pendingWhatsAppLink = nil
        pendingURLDraft = nil
        urlShareText = nil
        urlOpenError = nil
        syncWatchdog?.cancel()
        offlineWatchdog?.cancel()
        connectivity?.stop()
        connectivity = nil
        if !AppPaths.isRunningTests {
            MenuBarController.shared.dismissQuickSend()
            UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        }
    }

    private func finishLogout(client: WAClient, remote: Bool) async {
        await stopSessionWork()
        chatList = nil
        messageWriter = nil
        container = nil
        avatars = nil
        account = nil
        joinRequestStore = JoinRequestStore()
        do {
            try await Task.detached(priority: .userInitiated) {
                if !remote { try client.logout() }
                client.close()
            }.value
        } catch {
            ending = false
            state = .error("Could not log out. Retry from the Account menu. " + error.localizedDescription)
            return
        }
        self.client = nil
        do {
            try AppPaths.newDeviceDatabase(root: storageRoot)
        } catch {
            state = .error("Could not prepare a new device. " + error.localizedDescription)
            return
        }
        state = .needsPair
        let restart = onLogout
        onLogout = nil
        restart?()
    }

    private func applyControl(_ event: WAClient.Event) {
        func canonical(_ jid: String) -> String { JIDNormalize.canonical(jid, client: client) }
        func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: Double(seconds)) }

        switch event {
        case .qr(let code):
            qrCode = code
            state = .needsPair
        case .pairingFailed(let message):
            qrCode = nil
            state = .error(message)
        case .pairSuccess:
            qrCode = nil
            state = .ready
        case .connected:
            qrCode = nil
            state = .ready
            markConnected()
            scheduleSidebarRefresh(.connected)
            syncing = true
            armSyncWatchdog()
            if !didRebootstrapMessageIndex, let client, let writer = messageWriter {
                didRebootstrapMessageIndex = true
                Task { await writer.configureIndex(ownJID: client.ownJID, ownPushName: client.ownPushName) }
            }
            // Publish our own presence as available so whatsmeow honors
            // SubscribePresence(jid) calls — peers don't share presence
            // with companions that look offline. Best-effort: errors
            // here mean we'll just not see online dots.
            if let client {
                Task.detached(priority: .utility) {
                    try? client.sendPresence(available: true)
                }
            }
            recovery?.connected()
        case .joinApprovalModeChanged(let chatJID, let on, _, _):
            let jid = canonical(chatJID)
            chatList?.applyIncomingJoinApprovalMode(chatJID: jid, on: on)
            if on {
                Task { [joinRequestStore] in await joinRequestStore.refresh(chatJID: jid) }
            } else {
                joinRequestStore.clear(chatJID: jid)
            }
        case .historySync(let syncType, let n, let progress, _, let chunkMessages):
            // F92 hardening (v0.10.24): trace ON_DEMAND chunks so we
            // can see whether the phone responded to the catch-up
            // request. ON_DEMAND chunks are the type-6 FULL_HISTORY_
            // SYNC_ON_DEMAND response (also fired by user-tap Full
            // sync). Both paths share this code, both want visibility.
            if syncType == "ON_DEMAND" {
                NSLog("[yawac/catchup] received ON_DEMAND chunk progress=%d chunkMessages=%d conversations=%d",
                      progress, chunkMessages, n)
            }
            scheduleSidebarRefresh(.historySync)
            syncedConversations += n
            armSyncWatchdog()
            recovery?.receivedChunk(type: syncType, progress: progress, messages: chunkMessages)
        case .disconnected:
            recovery?.disconnected()
            markDisconnected()
        case .chatPresence(let chat, _, let typing):
            if let conversation = currentConversation,
               JIDNormalize.same(chat, conversation.chatJID, client: client) {
                conversation.setPeerTyping(typing)
            }
            if typing, !chat.hasSuffix("@g.us") { markOnline(jid: chat) }
        case .presence(let jid, let online, let lastSeen):
            ingestPresence(jid: jid, online: online, lastSeen: lastSeen)
        case .chatPinned(let jid, let pinned, let ts):
            chatList?.applyIncomingChatPin(chatJID: canonical(jid), pinned: pinned, at: date(ts))
        case .chatMuted(let jid, let ms, let ts):
            chatList?.applyIncomingMute(chatJID: canonical(jid), mutedUntil: ChatListViewModel.muteDate(ms), at: date(ts))
        case .chatArchived(let jid, let archived, _):
            chatList?.applyIncomingArchive(chatJID: canonical(jid), archived: archived)
        case .contactUpdated(let jid, let fullName, _):
            chatList?.applyIncomingContact(jid: canonical(jid), fullName: fullName)
        case .pushNames(let names):
            for (jid, name) in names { directory.ingestPushName(jid: jid, name: name) }
        case .blocklistChanged(let action, let changes):
            applyBlocklistChange(action: action, changes: changes)
        case .historyConversation(let jid, let name, let ts):
            chatList?.applyHistoryConversation(chatJID: canonical(jid), name: name, at: date(ts))
        case .fullHistorySyncResponse(let requestID, let responseCode):
            NSLog("[yawac/catchup] decoded primary response request=%@ code=%@", requestID, responseCode)
        case .groupInfoChanged(let jid, let name, let description, let ts):
            chatList?.applyIncomingGroupInfo(chatJID: canonical(jid), name: name.isEmpty ? nil : name,
                                             description: description.isEmpty ? nil : description, at: date(ts))
        case .groupParticipantsChanged(let jid, let action, _, let jids, let ts):
            chatList?.applyGroupParticipantsChange(chatJID: canonical(jid), action: action, jids: jids, at: date(ts))
        case .groupAnnounceChanged(let jid, let on, _, _):
            chatList?.applyGroupAnnounce(chatJID: canonical(jid), on: on)
        case .groupLockedChanged(let jid, let on, _, _):
            chatList?.applyGroupLocked(chatJID: canonical(jid), on: on)
        case .groupMemberAddModeChanged(let jid, let allMembersCanAdd, _, _):
            chatList?.applyGroupMemberAddMode(chatJID: canonical(jid), allMembersCanAdd: allMembersCanAdd)
        case .ephemeralTimerChanged(let jid, let seconds, _, let timestamp):
            chatList?.applyEphemeralTimer(chatJID: canonical(jid), seconds: seconds, timestamp: timestamp)
        case .groupJoined(let group, _, let ts):
            chatList?.mergeJoinedGroup(group, at: date(ts))
            Task { [recovery] in await recovery?.requestRecentHistoryIfNeeded(for: group.jid) }
        default:
            break
        }
    }


    static let writeBatchLimit = 256
    @ObservationIgnored private var pendingWrites: [MessageWriter.Operation] = []
    @ObservationIgnored private var scheduledFlush: Task<Void, Never>?
    @ObservationIgnored private var activeFlush: Task<Void, Never>?
    @ObservationIgnored private var deletionPending = false

    func receive(_ event: WAClient.Event) async {
        // A pending local deletion must commit before testing replay eligibility.
        if deletionPending { await flushPendingWrites() }
        guard admittingEvents, !Task.isCancelled, let client else { return }
        if case .loggedOut = event {
            beginLogout()
            // The consumer cannot await its own termination.
            Task { await self.finishLogout(client: client, remote: true) }
            return
        }
        switch event {
        case .qr, .pairingFailed:
            guard account == nil else { return }
            await flushPendingWrites()
            if admittingEvents, account == nil { applyControl(event) }
            return
        default: break
        }
        let needsIdentity: Bool
        switch event {
        case .connected, .pairSuccess: needsIdentity = true
        default: needsIdentity = false
        }
        if messageWriter == nil || (needsIdentity && account != nil) {
            let jid = client.ownJID
            guard !jid.isEmpty || needsIdentity else { return }
            do {
                try await activate(client: client, jid: jid)
            } catch {
                admittingEvents = false
                client.bus.finish()
                state = .error(error.localizedDescription)
                return
            }
            guard admittingEvents, !Task.isCancelled else { return }
        }
        switch event {
        case .message(let message):
            guard chatList?.accepts(message) == true else { return }
            enqueue(.message(message))
        case .chatDeleted(let jid, let timestamp):
            purgeChat(JIDNormalize.canonical(jid, client: client),
                      at: timestamp > 0 ? Double(timestamp) : Date().timeIntervalSince1970)
        case .reaction(let reaction):
            enqueue(.reaction(reaction))
        case .receipt(let receipt):
            enqueue(.receipt(receipt))
        case .pollVote(let chat, let message, let voter, let hashes, let timestamp):
            enqueue(.vote(chat: chat, message: message, voter: voter, hashes: hashes,
                          at: Date(timeIntervalSince1970: Double(timestamp))))
        case .mediaRetry(let id, let ok, let path, _):
            enqueue(.mutation(.mediaRetry(id: id, directPath: ok && path?.isEmpty == false ? path : nil)))
        default:
            if let mutation = Self.mutation(for: event) {
                enqueue(.mutation(mutation))
            } else {
                // Metadata and connection changes cannot overtake preceding writes.
                await flushPendingWrites()
                guard admittingEvents, !Task.isCancelled else { return }
                applyControl(event)
            }
        }
        if pendingWrites.count >= Self.writeBatchLimit || deletionPending {
            await flushPendingWrites()
        }
    }

    private static func mutation(for event: WAClient.Event) -> MessageWriter.MessageMutation? {
        switch event {
        case .messageEdited(let chat, let id, let text, let ts):
            return .edit(id: id, chatJID: chat, newText: text, at: Date(timeIntervalSince1970: Double(ts)))
        case .messageRevoked(let chat, let id, let by, let ts):
            return .revoke(id: id, chatJID: chat, by: by, at: Date(timeIntervalSince1970: Double(ts)))
        case .messageLocallyDeleted(let chat, let id, _):
            return .localDelete(id: id, chatJID: chat)
        case .messageStarred(let chat, let id, _, _, let starred, let ts):
            return .star(id: id, chatJID: chat, starred: starred, at: Date(timeIntervalSince1970: Double(ts)))
        case .messagePinned(let chat, let id, _, let pinned, let ts):
            return .messagePin(id: id, chatJID: chat, pinned: pinned, at: Date(timeIntervalSince1970: Double(ts)))
        default: return nil
        }
    }

    func purgeChat(_ jid: String, at timestamp: TimeInterval = Date().timeIntervalSince1970) {
        guard admittingEvents else { return }
        deletionPending = true
        enqueue(.purgeChat(jid, at: timestamp))
    }

    private func enqueue(_ operation: MessageWriter.Operation) {
        pendingWrites.append(operation)
        guard scheduledFlush == nil, activeFlush == nil else { return }
        let delay: Duration = fullSync.inFlight ? .milliseconds(500) : .milliseconds(50)
        scheduledFlush = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.scheduledFlush = nil
            await self?.flushPendingWrites()
        }
    }

    func flushPendingWrites() async {
        scheduledFlush?.cancel()
        scheduledFlush = nil
        if let activeFlush { await activeFlush.value; return }
        guard !pendingWrites.isEmpty else { return }
        let drain = Task { await self.flushWrites() }
        activeFlush = drain
        await drain.value
    }

    private func flushWrites() async {
        defer { activeFlush = nil; deletionPending = false }
        while !pendingWrites.isEmpty, let writer = messageWriter {
            let batch = pendingWrites
            pendingWrites = []
            do {
                let commit = try await writer.write(batch)
                guard messageWriter === writer else { return }
                publish(commit)
            } catch {
                persistenceError = error.localizedDescription
            }
        }
    }

    private func publish(_ commit: MessageWriter.Commit) {
        recovery?.committed(commit.received)
        for (jid, timestamp) in commit.deletedChats {
            chatList?.hideDeletedChat(jid, at: timestamp)
            deletedChatJID = jid
        }
        if !commit.received.isEmpty || !commit.previews.isEmpty {
            chatList?.applyCommittedMessages(commit.received, previews: commit.previews)
        }
        currentConversation?.applyCommitted(commit)
        for outcome in commit.received where !outcome.deleted {
            let message = outcome.message
            directory.ingestPushName(jid: message.senderJID, name: message.senderPushName)
            if !message.fromMe, !outcome.canonicalChatJID.hasSuffix("@g.us") {
                markOnline(jid: outcome.canonicalChatJID)
            }
        }
        for reaction in commit.reactions {
            chatList?.notifyReaction(reaction)
            if reaction.senderJID != "me", !reaction.chatJID.hasSuffix("@g.us") {
                markOnline(jid: reaction.chatJID)
            }
        }
    }

    func commit(_ operation: MessageWriter.Operation, from source: WAClient) async throws -> MessageWriter.Commit {
        guard admittingEvents, client === source, let writer = messageWriter else {
            throw WAClient.WAError.bridgeFailure("The session has ended")
        }
        await flushPendingWrites()
        guard admittingEvents, client === source, messageWriter === writer else { throw WAClient.WAError.bridgeFailure("The session has ended") }
        let result = try await writer.write([operation])
        if client === source, messageWriter === writer { publish(result) }
        return result
    }

    /// Used by all local send surfaces after the server returns a real ID.
    func recordOutgoing(_ message: BridgeMessage, from source: WAClient) async throws {
        guard admittingEvents, client === source else { throw WAClient.WAError.bridgeFailure("The sending session has ended") }
        guard let writer = messageWriter else { throw WAClient.WAError.bridgeFailure("Message store is not ready") }
        await flushPendingWrites()
        guard admittingEvents, client === source else { throw WAClient.WAError.bridgeFailure("The sending session has ended") }
        do {
            let commit = try await writer.write([.message(message)])
            guard messageWriter === writer else { return }
            publish(commit)
        } catch {
            if client === source { persistenceError = "Sent message \(message.id), but could not save it locally: \(error.localizedDescription)" }
            throw error
        }
    }

    func sender(to chatJID: String, from source: WAClient) throws -> MessageSender {
        guard admittingEvents, client === source, let chatList, let messageWriter else {
            throw WAClient.WAError.bridgeFailure("The sending session has ended")
        }
        let jid = JIDNormalize.canonical(chatJID, client: source)
        return MessageSender(session: self, client: source, jid: jid, seconds: chatList.expiration(for: jid),
                             directory: messageWriter.media.baseDir)
    }

    func sendText(chatJID: String, body: String) async throws -> BridgeSendResult {
        guard let client else { throw WAClient.WAError.bridgeFailure("Not paired") }
        let sent = try await sender(to: chatJID, from: client).text(body)
        if let error = sent.saveError { throw error }
        return sent.result
    }

    /// Called before replacing the client or disposing its store owner.
    func stopSessionWork() async {
        admittingEvents = false
        currentConversation?.stopConversationWork()
        currentConversation = nil
        sidebarRefresh?.cancel()
        nextRefresh = nil
        blocklistTask?.cancel()
        pushNameTask?.cancel()
        eventTask?.cancel()
        client?.bus.finish()
        let endingRecovery = recovery
        recovery = nil
        await endingRecovery?.stop()
        await eventTask?.value
        eventTask = nil
        await sidebarRefresh?.value
        await flushPendingWrites()
        chatList?.flushDirtyChats()
    }

    private func refreshAllAdminApprovalGroups() async {
        guard let chats = chatList?.chats else { return }
        let candidates: [String] = chats.compactMap { chat in
            guard chat.isGroup, chat.joinApprovalMode, chat.amAdmin
            else { return nil }
            return chat.jid
        }
        guard !candidates.isEmpty else { return }
        await joinRequestStore.refreshAllAdmin(chatJIDs: candidates)
    }
}

/// Delivery has succeeded: keep the real ID and never offer an automatic resend.
struct SentMessageSaveError: LocalizedError {
    let messageID: String
    let reason: String
    var errorDescription: String? { "Sent message \(messageID), but could not save it locally: \(reason)" }
}
