import XCTest
import SQLite3
@testable import yawac

final class MessageIndexTests: XCTestCase {

    private var tmpDB: URL!

    override func setUp() {
        super.setUp()
        tmpDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("yawac-fts-\(UUID().uuidString).sqlite")
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: tmpDB)
        super.tearDown()
    }

    private func makeIndex() -> MessageIndex {
        let idx = MessageIndex(storeURL: tmpDB)
        idx.ensureSchema()
        return idx
    }

    private func field(_ id: String, _ text: String,
                       chat: String = "c@s.whatsapp.net",
                       ts: Int64 = 0, kind: String = "text",
                       caption: String = "",
                       quoted: String = "", sender: String = "")
        -> MessageIndex.MessageFields
    {
        MessageIndex.MessageFields(
            messageID: id, chatJID: chat, timestamp: ts,
            kind: kind,
            text: text, caption: caption, quoted: quoted, sender: sender,
            fromMe: false, senderJID: "")
    }

    func testSchemaIsIdempotent() {
        let idx = makeIndex()
        idx.ensureSchema()
        idx.ensureSchema()
        XCTAssertEqual(idx.countAll(), 0)
    }

    func testUpsertInsertsRow() {
        let idx = makeIndex()
        idx.upsert(field("m1", "Hello Finland"))
        XCTAssertEqual(idx.countAll(), 1)
    }

    func testUpsertReplacesByID() {
        let idx = makeIndex()
        idx.upsert(field("m1", "first"))
        idx.upsert(field("m1", "second"))
        XCTAssertEqual(idx.countAll(), 1)
        let g = idx.searchGlobal(query: "first", limit: 10)
        XCTAssertEqual(g.count, 0)
        let g2 = idx.searchGlobal(query: "second", limit: 10)
        XCTAssertEqual(g2.count, 1)
    }

    func testBulkReplacementAndRemovalPreserveUnrelatedSearchRows() throws {
        let index = makeIndex()
        try index.apply(upserts: (0..<10000).map { field("m\($0)", "original") })
        let replacements = (0..<256).map { field("m\($0)", "updated") }
        let removed = (256..<1256).map { "m\($0)" }
        let elapsed = try ContinuousClock().measure {
            try index.apply(upserts: replacements, removing: removed)
        }
        XCTAssertEqual(index.countAll(), 9000)
        XCTAssertEqual(index.searchGlobal(query: "updated", limit: 300).count, 256)
        XCTAssertEqual(index.searchGlobal(query: "original", limit: 10000).count, 8744)
        print("search benchmark: replace 256 and remove 1000 of 10000 rows \(elapsed)")
    }

    func testDeleteByID() {
        let idx = makeIndex()
        idx.upsert(field("m1", "Finland"))
        idx.delete(messageID: "m1")
        XCTAssertEqual(idx.countAll(), 0)
    }

    func testPrefixMatch() {
        let idx = makeIndex()
        idx.upsert(field("m1", "Finland"))
        XCTAssertEqual(idx.searchGlobal(query: "fin", limit: 10).count, 1)
        XCTAssertEqual(idx.searchGlobal(query: "nland", limit: 10).count, 0)
    }

    func testSearchInChatFilters() {
        let idx = makeIndex()
        idx.upsert(field("m1", "shared term", chat: "A@s.whatsapp.net"))
        idx.upsert(field("m2", "shared term", chat: "B@s.whatsapp.net"))
        let hits = idx.searchInChat(jid: "A@s.whatsapp.net",
                                    query: "shared", limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.chatJID, "A@s.whatsapp.net")
    }

    func testInChatOrderedByTimestampAscending() {
        let idx = makeIndex()
        idx.upsert(field("a", "x", ts: 30))
        idx.upsert(field("b", "x", ts: 10))
        idx.upsert(field("c", "x", ts: 20))
        let hits = idx.searchInChat(jid: "c@s.whatsapp.net",
                                    query: "x", limit: 10)
        XCTAssertEqual(hits.map(\.messageID), ["b", "c", "a"])
    }

    func testEmptyQueryReturnsEmpty() {
        let idx = makeIndex()
        idx.upsert(field("m1", "Finland"))
        XCTAssertTrue(idx.searchGlobal(query: "", limit: 10).isEmpty)
        XCTAssertTrue(idx.searchGlobal(query: "   ", limit: 10).isEmpty)
    }

    func testSpecialCharsAreStripped() {
        let idx = makeIndex()
        idx.upsert(field("m1", "foo bar"))
        XCTAssertNoThrow(idx.searchGlobal(query: "foo(bar)\"*:", limit: 10))
    }

    func testSnippetMarksHits() {
        let idx = makeIndex()
        idx.upsert(field("m1", "the quick brown fox jumps over"))
        let hits = idx.searchGlobal(query: "brown", limit: 10)
        XCTAssertEqual(hits.count, 1)
        XCTAssertTrue(hits[0].snippet.contains("⟦brown⟧"),
                      "expected ⟦…⟧ markers, got \(hits[0].snippet)")
    }

    func testMultiFieldIndexed() {
        let idx = makeIndex()
        idx.upsert(MessageIndex.MessageFields(
            messageID: "m1", chatJID: "c@s.whatsapp.net", timestamp: 0,
            kind: "image",
            text: "", caption: "vacation pic",
            quoted: "earlier reply", sender: "Alice", fromMe: false,
            senderJID: ""))
        XCTAssertEqual(idx.searchGlobal(query: "vacation", limit: 10).count, 1)
        XCTAssertEqual(idx.searchGlobal(query: "earlier", limit: 10).count, 1)
        XCTAssertEqual(idx.searchGlobal(query: "alice", limit: 10).count, 1)
    }

    private func seedZPersistedMessage(_ url: URL,
                                       _ rows: [(String, String, Int64, String, String, String, String, String)]) {
        // rows: (ZID, ZCHATJID, ZTIMESTAMP, ZKIND, ZTEXT, ZMEDIACAPTION,
        //        ZQUOTEDTEXTSNIPPET, ZSENDERPUSHNAME)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, """
            CREATE TABLE ZPERSISTEDMESSAGE (
                Z_PK INTEGER PRIMARY KEY,
                ZID TEXT,
                ZCHATJID TEXT,
                ZTIMESTAMP REAL,
                ZKIND TEXT,
                ZTEXT TEXT,
                ZMEDIACAPTION TEXT,
                ZQUOTEDTEXTSNIPPET TEXT,
                ZSENDERPUSHNAME TEXT,
                ZFROMME INTEGER DEFAULT 0,
                ZSENDERJID TEXT,
                ZLOCALLYDELETED INTEGER DEFAULT 0,
                ZREVOKEDAT REAL
            );
        """, nil, nil, nil)
        for (id, jid, ts, kind, txt, cap, quo, sender) in rows {
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, """
                INSERT INTO ZPERSISTEDMESSAGE
                (ZID, ZCHATJID, ZTIMESTAMP, ZKIND, ZTEXT, ZMEDIACAPTION,
                 ZQUOTEDTEXTSNIPPET, ZSENDERPUSHNAME)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?);
                """, -1, &stmt, nil)
            let TRANSIENT = unsafeBitCast(OpaquePointer(bitPattern: -1)!,
                                          to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, id, -1, TRANSIENT)
            sqlite3_bind_text(stmt, 2, jid, -1, TRANSIENT)
            sqlite3_bind_double(stmt, 3, Double(ts))
            sqlite3_bind_text(stmt, 4, kind, -1, TRANSIENT)
            sqlite3_bind_text(stmt, 5, txt, -1, TRANSIENT)
            sqlite3_bind_text(stmt, 6, cap, -1, TRANSIENT)
            sqlite3_bind_text(stmt, 7, quo, -1, TRANSIENT)
            sqlite3_bind_text(stmt, 8, sender, -1, TRANSIENT)
            sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    func testBootstrapBackfillsFromZPersistedMessage() async {
        seedZPersistedMessage(tmpDB, [
            ("m1", "A@s.whatsapp.net", 100, "text",  "Hello Finland", "", "", "Alice"),
            ("m2", "A@s.whatsapp.net", 110, "image", "", "Lake photo",  "", "Alice"),
            ("m3", "B@s.whatsapp.net", 120, "text",  "Goodbye", "", "earlier reply", "Bob"),
        ])
        let idx = MessageIndex(storeURL: tmpDB)
        await idx.bootstrapIfNeeded()
        XCTAssertEqual(idx.countAll(), 3)
        XCTAssertEqual(idx.searchGlobal(query: "finland", limit: 10).count, 1)
        XCTAssertEqual(idx.searchGlobal(query: "lake", limit: 10).count, 1)
        XCTAssertEqual(idx.searchGlobal(query: "earlier", limit: 10).count, 1)
        if case .done = idx.progress {} else { XCTFail("expected .done, got \(idx.progress)") }
    }

    func testBootstrapIsNoOpWhenAlreadyIndexed() async {
        seedZPersistedMessage(tmpDB, [
            ("m1", "A@s.whatsapp.net", 100, "text", "Hello", "", "", "Alice"),
        ])
        let idx = MessageIndex(storeURL: tmpDB)
        await idx.bootstrapIfNeeded()
        XCTAssertEqual(idx.countAll(), 1)
        await idx.bootstrapIfNeeded()
        XCTAssertEqual(idx.countAll(), 1, "second run must not duplicate")
    }
    func testReconciliationStreamsLargeSourceAndRemainsIdempotent() throws {
        seedZPersistedMessage(tmpDB, [])
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(tmpDB.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x < 20000)
            INSERT INTO ZPERSISTEDMESSAGE (ZID, ZCHATJID, ZTIMESTAMP, ZKIND, ZTEXT)
            SELECT 'm' || x, 'chat' || (x % 100), x, 'text', 'searchable text ' || x FROM n;
            """, nil, nil, nil), SQLITE_OK)
        let index = MessageIndex(storeURL: tmpDB)
        let start = Date()
        try index.reconcile()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(index.countAll(), 20000)
        try index.reconcile()
        XCTAssertEqual(index.countAll(), 20000)
        print("index benchmark: 20000 rows across 100 chats, streamed repair \(elapsed) seconds")
    }

}
