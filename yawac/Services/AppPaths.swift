import CryptoKit
import Foundation
import SQLite3
import SwiftData

enum AppPaths {
    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.arguments.first?.hasSuffix("/xctest") == true
    }

    private static let testRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("yawac-test-host-" + UUID().uuidString)

    static let support = isRunningTests ? testRoot :
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static let messageStoreURL = support.appendingPathComponent("default.store")

    // whatsmeow's phone/LID mapping table survives deletion of a device.
    // A new link must use a fresh database even if the phone is the same.
    static func databaseURL(root: URL = support) throws -> URL {
        let dir = root.appendingPathComponent("yawac")
        let marker = dir.appendingPathComponent("current-device")
        if FileManager.default.fileExists(atPath: marker.path) {
            guard let id = UUID(uuidString: try String(contentsOf: marker, encoding: .utf8)) else {
                throw WAClient.WAError.bridgeFailure("Invalid device database identifier.")
            }
            return dir.appendingPathComponent(id.uuidString + ".sqlite")
        }
        let legacy = dir.appendingPathComponent("yawac.sqlite")
        if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        return try newDeviceDatabase(root: root)
    }

    @discardableResult
    static func newDeviceDatabase(root: URL) throws -> URL {
        let dir = root.appendingPathComponent("yawac")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let id = UUID().uuidString
        try Data(id.utf8).write(to: dir.appendingPathComponent("current-device"), options: .atomic)
        return dir.appendingPathComponent(id + ".sqlite")
    }

    static func mediaCacheURL(for store: URL) -> URL {
        let root = isRunningTests ? testRoot :
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        if store == messageStoreURL { return root.appendingPathComponent("yawac-media") }
        return root.appendingPathComponent("yawac/accounts/\(digest(store.path))/media")
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// A linked phone owns one history across device links. Keep the original
/// store in place so its WAL, external blobs and absolute media paths survive.
struct AccountStorage {
    let id: String
    let storeURL: URL

    private static func accountID(_ jid: String) throws -> String {
        let bare = JIDNormalize.bare(jid)
        let phone = bare.prefix(while: { $0.isASCII && $0.isNumber })
        guard !phone.isEmpty, bare == phone + "@s.whatsapp.net" else {
            throw WAClient.WAError.bridgeFailure("Cannot identify the paired account.")
        }
        return AppPaths.digest(bare)
    }

    /// Run before connecting, including on an unpaired launch. A QR scan
    /// must never become evidence of ownership of an old, unlabelled store.
    static func bindLegacyStore(at root: URL, linkedJID: String, cachedJID: String?) throws {
        let legacy = root.appendingPathComponent("default.store")
        let marker = root.appendingPathComponent("yawac/legacy-owner")
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: marker.path) else { return }
        var owner = "unverified"
        if let id = try? accountID(linkedJID), let cachedJID,
           id == (try? accountID(cachedJID)), consistentSenders(in: legacy, owner: id) {
            owner = id
        }
        try fm.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(owner.utf8).write(to: marker, options: .withoutOverwriting)
    }

    // Older versions could merge multiple accounts into the same database.
    private static func consistentSenders(in url: URL, owner: String) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        let sql = "SELECT DISTINCT ZSENDERJID FROM ZPERSISTEDMESSAGE WHERE ZFROMME=1 AND ZSENDERJID LIKE '%@s.whatsapp.net'"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let jid = String(cString: sqlite3_column_text(statement, 0))
                guard (try? accountID(jid)) == owner else { return false }
            case SQLITE_DONE: return true
            default: return false
            }
        }
    }

    init(jid: String, root: URL = AppPaths.support) throws {
        id = try Self.accountID(jid)
        let marker = root.appendingPathComponent("yawac/legacy-owner")
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path), try Data(contentsOf: marker) == Data(id.utf8) {
            storeURL = root.appendingPathComponent("default.store")
        } else {
            storeURL = root.appendingPathComponent("yawac/accounts/\(id)/default.store")
        }
    }

    func open() throws -> ModelContainer {
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: AppPaths.mediaCacheURL(for: storeURL), withIntermediateDirectories: true)
        return try ModelContainer(for: PersistedMessage.self, PersistedChat.self, PersistedReaction.self,
                                  PersistedPollVote.self, PersistedFolder.self,
                                  configurations: ModelConfiguration(url: storeURL))
    }
}
