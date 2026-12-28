import Foundation

// How QuietVPN answers when Google wants proof it's you. Both can be set up, and one is in use.
enum GoogleMethod: String, CaseIterable {
    case passkey, onePassword

    private static let key = "googleMethod"

    var name: String { self == .passkey ? "Passkey" : "1Password" }

    // The one you chose, or whichever is left after removing it.
    static func current(_ store: UserDefaults = .standard) -> GoogleMethod? {
        let ready = allCases.filter { $0.isReady(store) }
        return ready.first { $0.rawValue == store.string(forKey: key) } ?? ready.first
    }

    func isReady(_ store: UserDefaults = .standard) -> Bool {
        self == .passkey ? Passkey.saved(store) != nil : OnePasswordItem.saved(store) != nil
    }

    func use(_ store: UserDefaults = .standard) {
        store.set(rawValue, forKey: Self.key)
        log.notice("QuietVPN will answer Google with \(self == .passkey ? "its passkey" : "1Password")")
    }

    func remove(_ store: UserDefaults = .standard) {
        self == .passkey ? Passkey.delete(store) : OnePasswordItem.delete(store)
        log.notice("Removed \(self == .passkey ? "QuietVPN's passkey" : "1Password") as a way to answer Google")
    }
}
