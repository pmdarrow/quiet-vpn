import Foundation

enum TunnelIssue: Int, Error {
    case login = 1, rejected, profile, network, dns, failed, helper, setup, busy, posture, deviceInfo, clientVersion
    case postureRejected, untrustedLogin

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
        case .untrustedLogin: return "Sign-in blocked: unexpected destination"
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

// Bind every navigation in a sign-in attempt to the profile that started it.
struct Login {
    static let googleHost = "accounts.google.com"
    let url: URL
    private let tenant: String?

    // CloudConnexa exports "user@example.com@tenant.openvpn.com [region]".
    // Trust only the single tenant label from the local profile, never a wildcard
    // or a tenant chosen by a redirect or by the gateway's sign-in URL.
    private static func tenantHost(in profile: Data) -> String? {
        guard let host = profileName(in: profile)?.last?.lowercased() else { return nil }
        let suffix = ".openvpn.com"
        guard host.hasSuffix(suffix) else { return nil }
        let label = host.dropLast(suffix.count)
        guard (1...63).contains(label.count), label.first != "-", label.last != "-",
              label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        return host
    }

    // The user the profile was made for, which is usually the Google account too. Only a suggestion.
    static func account(in profile: Data) -> String? {
        profileName(in: profile).flatMap { email($0.dropLast().joined(separator: "@")) }
    }

    private static func profileName(in profile: Data) -> [Substring]? {
        let prefix = "# OVPN_FRIENDLY_PROFILE_NAME="
        let lines = profile.split { $0 == 10 || $0 == 13 }
        guard let line = lines.first(where: { $0.starts(with: prefix.utf8) }),
              let name = String(bytes: line.dropFirst(prefix.utf8.count), encoding: .utf8),
              let first = name.split(whereSeparator: \.isWhitespace).first else { return nil }
        return first.split(separator: "@", omittingEmptySubsequences: false)
    }

    func trustedHost(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: true)?.lowercased(),
              host == tenant || host == "auth.openvpn.com" || host == "sso-backend.openvpn.com" ||
                  host == Self.googleHost else { return nil }
        return host
    }

    // After a new sign-in, Google also signs you in to YouTube and its site for your country, one redirect
    // each. Allow just those steps. They never count as a trusted page.
    static func isGoogleRelay(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, url.path == "/accounts/SetSID",
              let host = url.host(percentEncoded: true)?.lowercased() else { return false }
        return host == "accounts.youtube.com" || host.wholeMatch(of: #/accounts\.google\.[a-z]{2,3}(\.[a-z]{2})?/#) != nil
    }

    // The organization's own page that tells the gateway you have signed in.
    func isConnectPage(_ url: URL?) -> Bool {
        trustedHost(url) != nil && trustedHost(url) == tenant && url?.path == "/connect"
    }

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

    private static func link(in message: String) -> URL? {
        let raw: String
        if message.hasPrefix("WEB_AUTH:") {
            let parts = message.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            raw = String(parts[2])
        } else if message.hasPrefix("OPEN_URL:") {
            raw = String(message.dropFirst(9))
        } else { return nil }
        return URL(string: raw, encodingInvalidCharacters: false)
    }

    // Scheme, host and any port, for the log. Never the path, parameters or credentials.
    static func site(_ url: URL?) -> String {
        guard let url else { return "none" }
        let scheme = url.scheme?.lowercased() ?? "?"
        guard let host = url.host(percentEncoded: true), !host.isEmpty else { return scheme + ":" }
        return "\(scheme)://\(host.lowercased())" + (url.port.map { ":\($0)" } ?? "")
    }

    static func site(message: String) -> String { site(link(in: message)) }

    init?(message: String, profile: Data) {
        guard let url = Self.link(in: message) else { return nil }
        self.url = url
        tenant = Self.tenantHost(in: profile)
        guard trustedHost(url) != nil else { return nil }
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
