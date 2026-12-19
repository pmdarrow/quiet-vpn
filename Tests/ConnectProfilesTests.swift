import Foundation

func testConnectProfiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("quietvpn-connect-\(UUID().uuidString)")
    let folder = root.appendingPathComponent("profiles")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    check(ConnectProfiles.list(in: root.appendingPathComponent("missing")).isEmpty, "no OpenVPN Connect folder")

    for id in ["1700000000000", "200", "300", "400", ".hidden", "bad name"] {
        try Data("client\n".utf8).write(to: folder.appendingPathComponent(id + ".ovpn"))
    }
    try Data().write(to: folder.appendingPathComponent("notes.txt"))
    // Without config.json, profiles are still listed by ID.
    check(ConnectProfiles.list(in: root).map(\.id) == ["200", "300", "400", "1700000000000"], "list profile files without names")

    // Connect stores each persisted slice as a JSON string inside JSON.
    let status: [String: Any] = ["profiles": [
        "1700000000000": ["profileDisplayName": "Office", "name": "ignored"],
        "200": ["profileDisplayName": "", "name": "Lab"],
        "300": ["name": "Office"],
        "999": ["profileDisplayName": "Deleted profile"]
    ]]
    let statusText = String(decoding: try JSONSerialization.data(withJSONObject: status), as: UTF8.self)
    let rootText = String(decoding: try JSONSerialization.data(withJSONObject: ["status": statusText]), as: UTF8.self)
    try JSONSerialization.data(withJSONObject: ["persist:root": rootText]).write(to: root.appendingPathComponent("config.json"))

    let listed = ConnectProfiles.list(in: root)
    check(listed.map(\.id) == ["400", "200", "1700000000000", "300"], "sort by name, then ID")
    check(listed.map(\.name) == ["400", "Lab", "Office", "Office"], "use display names with fallbacks")
    check(listed.allSatisfy { $0.file == folder.appendingPathComponent($0.id + ".ovpn") }, "read Connect's own profile copy")
    check(ConnectProfiles.find("999", in: root) == nil, "skip profiles whose file is gone")
    check(ConnectProfiles.find("1700000000000", in: root)?.name == "Office", "find chosen profile")
    for id in ["", ".", "..", "../x", "a/b", "bad name", "é", String(repeating: "1", count: 129)] {
        check(!ConnectProfiles.valid(id), "reject unsafe profile ID " + id)
    }

    try Data("{".utf8).write(to: root.appendingPathComponent("config.json"))
    check(ConnectProfiles.list(in: root).count == 4, "ignore an unreadable config.json")

    // The choice and domain list live in preferences, not the Keychain.
    let suite = "quietvpn-tests-\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    defer { store.removePersistentDomain(forName: suite) }
    check(Profile.read(store) == nil && Profile.savedDomains(store) == nil, "nothing chosen yet")
    Profile(connectID: "200", domains: ["internal"]).save(store)
    check(Profile.read(store)?.connectID == "200" && Profile.read(store)?.domains == ["internal"], "remember the chosen profile")
    store.set("../escape", forKey: "connectProfileID")
    check(Profile.read(store) == nil, "ignore an unsafe saved ID")
    func clear() { ["connectProfileID", "internalDomains"].forEach(store.removeObject(forKey:)) }
    clear()

    // Keychain entries from earlier versions move to preferences once.
    func old(_ fields: [String: Any]) throws -> Profile {
        try PropertyListDecoder().decode(Profile.self, from: PropertyListSerialization.data(
            fromPropertyList: fields, format: .binary, options: 0))
    }
    Profile.migrate(try old(["data": Data([1]), "domains": ["Internal", "db.example.com"], "devicePosture": true]), into: store)
    check(Profile.read(store) == nil && Profile.savedDomains(store) == ["db.example.com", "internal"],
          "keep domains from an inline-profile entry, then choose again")
    clear()
    Profile.migrate(try old(["connectID": "1700000000000", "domains": ["internal", "bad..name"]]), into: store)
    check(Profile.read(store)?.connectID == "1700000000000" && Profile.savedDomains(store) == nil,
          "keep the choice and drop an invalid domain list")
}
