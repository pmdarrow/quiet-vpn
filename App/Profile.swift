import Foundation
import Security

// QuietVPN remembers which OpenVPN Connect profile to use and the internal domain list.
// Neither is secret, so both live in the app's preferences. The certificate and key stay in
// OpenVPN Connect's file, which QuietVPN reads for every connection. The helper never receives them.
struct Profile: Codable {
    var connectID: String?
    var domains: [String]

    var connectProfile: ConnectProfile? { connectID.flatMap { ConnectProfiles.find($0) } }

    // The chosen profile's configuration, as OpenVPN Connect currently has it.
    func load() throws -> Data {
        guard let profile = connectProfile else { throw ProfileError.missing }
        let data = try Data(contentsOf: profile.file)
        guard QVCore.accepts(data) else { throw ProfileError.unsupported }
        return data
    }

    private static let idKey = "connectProfileID"
    private static let domainsKey = "internalDomains"
    private static let migratedKey = "keychainMigrated"

    // Returns nil until an OpenVPN Connect profile has been chosen.
    static func read(_ store: UserDefaults = .standard) -> Profile? {
        guard let id = store.string(forKey: idKey), ConnectProfiles.valid(id) else { return nil }
        return Profile(connectID: id, domains: savedDomains(store) ?? [])
    }

    // The domain list is kept when the profile choice changes.
    static func savedDomains(_ store: UserDefaults = .standard) -> [String]? {
        store.stringArray(forKey: domainsKey)
    }

    func save(_ store: UserDefaults = .standard) {
        store.set(connectID, forKey: Self.idKey)
        store.set(domains, forKey: Self.domainsKey)
    }

    // Earlier versions kept this in the login Keychain, whose access rules follow the app's
    // signature, so each ad hoc build asked again. Copy the old entry once, then delete it.
    // The menu app calls this at launch. It never reads the Keychain again afterwards.
    static func migrateFromKeychain(_ store: UserDefaults = .standard) {
        guard !store.bool(forKey: migratedKey) else { return }
        store.set(true, forKey: migratedKey)
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: Bundle.main.bundleIdentifier ?? "QuietVPN",
                                  kSecAttrAccount as String: "vpn-profile"]
        var query = key
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return }
        if let old = try? PropertyListDecoder().decode(Profile.self, from: data), store.object(forKey: domainsKey) == nil {
            migrate(old, into: store)
        }
        SecItemDelete(key as CFDictionary)
    }

    static func migrate(_ old: Profile, into store: UserDefaults) {
        if let id = old.connectID, ConnectProfiles.valid(id) { store.set(id, forKey: idKey) }
        if let domains = try? SplitDNS.parse(old.domains.joined(separator: "\n")) {
            store.set(domains, forKey: domainsKey)
        }
    }
}

enum ProfileError: LocalizedError {
    case missing, unsupported

    var errorDescription: String? {
        switch self {
        case .missing: return "The chosen OpenVPN Connect profile is no longer available"
        case .unsupported: return TunnelIssue.profile.description
        }
    }
}
