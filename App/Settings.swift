import Foundation

// User choices kept in the app's preferences. Each option is on until turned off.
enum Settings {
    static let runAtStartupKey = "runAtStartup"
    static let autoConnectKey = "connectAutomatically"

    static func register(_ store: UserDefaults = .standard) {
        store.register(defaults: [runAtStartupKey: true, autoConnectKey: true])
    }

    // Start QuietVPN when you log in. The app re-applies this at every launch, so the login item
    // follows the app if it moves, for example into /Applications.
    static func runAtStartup(_ store: UserDefaults = .standard) -> Bool { store.bool(forKey: runAtStartupKey) }

    // Connect when the app starts, including after logging in to the Mac.
    static func autoConnect(_ store: UserDefaults = .standard) -> Bool { store.bool(forKey: autoConnectKey) }

    static func set(_ key: String, _ value: Bool, _ store: UserDefaults = .standard) { store.set(value, forKey: key) }
}
