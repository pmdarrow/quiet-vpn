import Foundation

enum TunnelIssue: Int, Error {
    case login = 1, rejected, profile, network, dns, failed, helper, setup, busy, posture, deviceInfo, clientVersion
    case postureRejected

    static func rejection(_ detail: String) -> TunnelIssue? {
        switch detail {
        case "clientVersionRejected": return .clientVersion
        case "postureRejected": return .postureRejected
        case "clientRejected": return .rejected
        default: return nil
        }
    }

    var description: String {
        switch self {
        case .login: return "Sign in required"
        case .rejected: return "Gateway rejected this VPN client"
        case .clientVersion: return "Gateway rejected the VPN client version"
        case .postureRejected: return "Gateway cited device posture when denying access"
        case .posture: return "QuietVPN could not answer a device posture request"
        case .deviceInfo: return "Could not read this Mac’s device information"
        case .profile: return "Use a self-contained certificate profile"
        case .network: return "Waiting to reconnect"
        case .dns: return "Cannot safely apply split DNS"
        case .helper: return "Install or update the QuietVPN helper"
        case .setup: return "Tunnel setup failed. Check for conflicting routes"
        case .busy: return "Another QuietVPN session is active"
        case .failed: return "Connection refused or configuration unsupported"
        }
    }
}

// Only a verified VPN server can supply this URL. Never cache it on disk or log it.
enum Login {
    // A complete address only, so partial typing such as "name@" is never remembered.
    static func email(_ value: String) -> String? {
        let email = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard email.utf8.count <= 254, parts.count == 2, !parts[0].isEmpty,
              email.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) }) else { return nil }
        let domain = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        guard domain.count >= 2, !domain.contains(where: \.isEmpty) else { return nil }
        return email
    }

    static func url(from message: String) -> URL? {
        let raw: String
        if message.hasPrefix("WEB_AUTH:") {
            let parts = message.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            raw = String(parts[2])
        } else if message.hasPrefix("OPEN_URL:") {
            raw = String(message.dropFirst(9))
        } else { return nil }
        guard let url = URL(string: raw, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
}

struct Reconnect {
    private(set) var failures = 0
    mutating func reset() { failures = 0 }
    mutating func nextDelay() -> TimeInterval {
        defer { failures = min(failures + 1, 5) }
        return min(60, 2 * Double(1 << failures))
    }
}

enum SplitDNS {
    static func parse(_ value: String) throws -> [String] {
        var result = Set<String>()
        for token in value.split(whereSeparator: { $0.isWhitespace || $0 == "," }) {
            var name = token.lowercased()
            if name.hasPrefix(".") { name.removeFirst() }
            if name.hasSuffix(".") { name.removeLast() }
            let labels = name.split(separator: ".", omittingEmptySubsequences: false)
            guard name.count <= 253, name == "internal" || labels.count >= 2,
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }), labels.last?.contains(where: { $0.isLetter }) == true
            else { throw TunnelIssue.dns }
            result.insert(name)
        }
        // An empty list is allowed: every lookup then goes through the VPN.
        guard result.count <= 128 else { throw TunnelIssue.dns }
        return result.sorted()
    }
}
