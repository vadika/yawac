import XCTest
@testable import yawac

/// F123: displayName must find a contact name keyed under the @lid
/// form when asked for the PN form (reverse of the canonical lookup).
@MainActor
final class SessionViewModelDisplayNameTests: XCTestCase {

    final class StubLIDClient: WAClient {
        override nonisolated var ownJID: String { "42:3@s.whatsapp.net" }

        override nonisolated func resolveLIDToPN(_ jid: String) -> String {
            jid == "228732912554197@lid" ? "358400929611@s.whatsapp.net" : jid
        }

        override nonisolated func resolvePNToLID(_ jid: String) -> String {
            jid == "358400929611@s.whatsapp.net" ? "228732912554197@lid" : jid
        }

        static func make() throws -> StubLIDClient {
            let dir = NSTemporaryDirectory()
                .appending("yawac-displayname-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(
                atPath: dir, withIntermediateDirectories: true)
            return try StubLIDClient(dbPath: dir + "/state.db")
        }
    }

    func testPNLookupFindsLIDKeyedName() throws {
        let session = SessionViewModel()
        session.client = try StubLIDClient.make()
        session.directory.setName("Marjaana", for: "228732912554197@lid")
        XCTAssertEqual(session.displayName(for: "358400929611@s.whatsapp.net"),
                       "Marjaana")
    }

    func testPickerPrefersPhoneNameAndExcludesSelfAndExistingParticipants() throws {
        let directory = ContactDirectory(client: try StubLIDClient.make())
        directory.setName("Me", for: "42@s.whatsapp.net")
        directory.setName("Nickname", for: "228732912554197@lid")
        directory.setName("Address book name", for: "358400929611:3@s.whatsapp.net")
        directory.setName("Already joined", for: "15@s.whatsapp.net")
        let contacts = directory.pickerContacts(excluding: ["15@s.whatsapp.net"])
        XCTAssertEqual(contacts.map(\.jid), ["358400929611@s.whatsapp.net"])
        XCTAssertEqual(contacts.first?.name, "Address book name")
    }
}
