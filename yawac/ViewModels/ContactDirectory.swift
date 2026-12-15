import Foundation
import Observation

@Observable @MainActor
final class ContactDirectory {
    private let client: WAClient?
    private(set) var names: [String: String] = [:]
    private var saved: Set<String> = []

    init(client: WAClient? = nil) {
        self.client = client
    }

    func isSavedContact(_ jid: String) -> Bool {
        saved.contains(JIDNormalize.bare(jid))
    }

    func setName(_ name: String, for jid: String, isSaved: Bool = false) {
        let key = JIDNormalize.bare(jid)
        if isSaved { saved.insert(key) }
        // A phone sync can echo an empty name just after a local edit.
        if !name.isEmpty { names[key] = name }
    }

    func ingestPushName(jid: String, name: String?) {
        guard let name, !name.isEmpty else { return }
        for key in JIDNormalize.allForms(jid, client: client) where names[key] == nil {
            names[key] = name
        }
    }

    func restorePushNames(_ stored: [String: String]) {
        names.merge(stored) { current, _ in current }
    }

    func pickerContacts(excluding excluded: Set<String> = []) -> [BridgeContact] {
        guard let client else { return [] }
        let own = JIDNormalize.canonical(client.ownJID, client: client)
        var contacts: [String: BridgeContact] = [:]
        for (jid, name) in names {
            let key = JIDNormalize.canonical(jid, client: client)
            guard key != own, !excluded.contains(key) else { continue }
            // Prefer the phone entry regardless of dictionary iteration order.
            guard key == jid || contacts[key] == nil else { continue }
            contacts[key] = BridgeContact(jid: key, name: name, pushName: nil, fullName: nil, businessName: nil)
        }
        return Array(contacts.values)
    }

    func displayName(for jid: String) -> String {
        if jid == "status@broadcast" { return "Status updates" }
        if jid.hasSuffix("@broadcast") { return "Broadcast" }
        let bare = JIDNormalize.bare(jid)
        if let n = names[bare] { return n }
        let canonical = JIDNormalize.canonical(jid, client: client)
        if canonical != bare, let n = names[canonical] { return n }
        if bare.hasSuffix("@s.whatsapp.net"), let client {
            let lid = JIDNormalize.bare(client.resolvePNToLID(bare))
            if lid != bare, let n = names[lid] { return n }
        }
        if let at = canonical.firstIndex(of: "@") {
            let prefix = String(canonical[..<at])
            if canonical.hasSuffix("@s.whatsapp.net"),
               prefix.allSatisfy(\.isNumber) {
                return "+" + prefix
            }
            return prefix
        }
        return canonical
    }
}
