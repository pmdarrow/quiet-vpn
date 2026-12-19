import Foundation

func testSettings() {
    let suite = "quietvpn-settings-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    Settings.register(store)
    check(Settings.runAtStartup(store) && Settings.autoConnect(store), "all options on by default")
    for key in [Settings.runAtStartupKey, Settings.autoConnectKey] { Settings.set(key, false, store) }
    Settings.register(store)
    check(!Settings.runAtStartup(store) && !Settings.autoConnect(store), "remember options turned off")

    check(Login.email(" Test.User@Example.com ") == "test.user@example.com", "remember a typed Google account")
    for partial in ["", "t", "test.user", "test.user@", "test.user@example", "test.user@example.", "@example.com",
                    "a@b@example.com", "test user@example.com", "test.user@.com"] {
        check(Login.email(partial) == nil, "ignore partial or invalid account " + partial)
    }
}
