import Contacts
import Foundation

private let logger = VLog.logger("perception")

/// `contacts`: the address book's given names, so a name the user said about themselves is written as the phone's contact spells it
/// (spec section K). It writes no reading of its own.
@MainActor
final class ContactsSense: PerceptionSense {
    let word = "contacts"
    private(set) var access = SenseAccess()
    private let store = CNContactStore()
    private var given: [String: String] = [:]   // lowercased given name -> the contact's spelling

    func requestAccess() async {
        do {
            let ok = try await store.requestAccess(for: .contacts)
            access = ok ? .granted : .denied("contacts access was not given")
        } catch {
            access = .denied("contacts access failed: \(error.localizedDescription)")
            logger.error("[perception] contacts access failed: \(error.localizedDescription)")
        }
    }

    func start(write: @escaping @MainActor (String) -> Void) { refresh() }
    func stop() { given = [:] }

    func refresh() {
        guard access.state == .granted else { return }
        let store = self.store
        Task.detached(priority: .utility) {
            var names: [String: String] = [:]
            let req = CNContactFetchRequest(keysToFetch: [CNContactGivenNameKey as CNKeyDescriptor])
            try? store.enumerateContacts(with: req) { c, _ in
                let g = c.givenName.trimmingCharacters(in: .whitespaces)
                if !g.isEmpty { names[g.lowercased()] = g }
            }
            await MainActor.run { [names] in PerceptionSenses.current?.contactsSense?.given = names }
        }
    }

    /// The contact's spelling of a given name, or the name as said.
    func spelled(_ name: String) -> String { given[name.lowercased()] ?? name }
}
