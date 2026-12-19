import Foundation

// Profiles imported into OpenVPN Connect. Connect keeps each one at profiles/<id>.ovpn and
// its display name in config.json, a redux-persist store whose values are JSON strings.
struct ConnectProfile: Equatable {
    let id: String
    let name: String
    let file: URL
}

enum ConnectProfiles {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/OpenVPN Connect", isDirectory: true)

    static func list(in directory: URL = directory) -> [ConnectProfile] {
        let folder = directory.appendingPathComponent("profiles", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let names = displayNames(in: directory)
        return files.compactMap { file -> ConnectProfile? in
            guard file.hasSuffix(".ovpn") else { return nil }
            let id = String(file.dropLast(5))
            guard valid(id) else { return nil }
            let name = names[id].flatMap { $0.isEmpty ? nil : $0 } ?? id
            return ConnectProfile(id: id, name: name, file: folder.appendingPathComponent(file))
        }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func find(_ id: String, in directory: URL = directory) -> ConnectProfile? {
        list(in: directory).first { $0.id == id }
    }

    // Connect's IDs are millisecond timestamps. Accept only plain names so an ID never leaves the folder.
    static func valid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && !id.hasPrefix(".") &&
            id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) } &&
            id.unicodeScalars.allSatisfy(\.isASCII)
    }

    private static func displayNames(in directory: URL) -> [String: String] {
        func object(_ value: Any?) -> [String: Any]? {
            if let object = value as? [String: Any] { return object }
            guard let text = value as? String else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let config = object(try? JSONSerialization.jsonObject(with: data)),
              let root = object(config["persist:root"]), let status = object(root["status"]),
              let profiles = status["profiles"] as? [String: Any] else { return [:] }
        var names: [String: String] = [:]
        for (id, value) in profiles {
            guard let profile = value as? [String: Any] else { continue }
            let name = ["profileDisplayName", "name", "profileName"].lazy
                .compactMap { profile[$0] as? String }.first { !$0.isEmpty }
            names[id] = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return names
    }
}
