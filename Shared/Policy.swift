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

    static func httpsHost(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return nil }
        return url.host(percentEncoded: true)?.lowercased()
    }

    func trustedHost(_ url: URL?) -> String? {
        guard let host = Self.httpsHost(url),
              host == tenant || host == "auth.openvpn.com" || host == "sso-backend.openvpn.com" ||
                  host == Self.googleHost else { return nil }
        return host
    }

    // Exact regional account hosts from https://www.google.com/supported_domains (2026-12-27).
    // Keep this list local. Only accounts.google.com is trusted for account automation.
    private static let regionalHosts = Set("""
        ad ae al am as at az ba be bf bg bi bj bs bt by ca cat cd cf cg ch ci cl cm cn co.ao co.bw co.ck
        co.cr co.id co.il co.in co.jp co.ke co.kr co.ls co.ma co.mz co.nz co.th co.tz co.ug co.uk co.uz
        co.ve co.vi co.za co.zm co.zw com.af com.ag com.ar com.au com.bd com.bh com.bn com.bo com.br com.bz
        com.co com.cu com.cy com.do com.ec com.eg com.et com.fj com.gh com.gi com.gt com.hk com.jm com.kh
        com.kw com.lb com.ly com.mm com.mt com.mx com.my com.na com.ng com.ni com.np com.om com.pa com.pe
        com.pg com.ph com.pk com.pr com.py com.qa com.sa com.sb com.sg com.sl com.sv com.tj com.tr com.tw
        com.ua com.uy com.vc com.vn cv cz de dj dk dm dz ee es fi fm fr ga ge gg gl gm gr gy hn hr ht hu ie
        im iq is it je jo kg ki kz la li lk lt lu lv md me mg mk ml mn mu mv mw ne nl no nr nu pl pn ps pt
        ro rs ru rw sc se sh si sk sm sn so sr st td tg tl tm tn to tt vu ws
        """.split(whereSeparator: \.isWhitespace).map { "accounts.google.\($0)" })

    static func isGoogleRelay(_ url: URL?) -> Bool {
        guard let host = httpsHost(url), url?.path(percentEncoded: true) == "/accounts/SetSID" else { return false }
        return host == "accounts.youtube.com" || regionalHosts.contains(host)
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

    // Only fixed labels go to either log. Even the hostname can identify the organization.
    func logStage(_ url: URL?) -> String {
        if Self.isGoogleRelay(url) { return "Google relay" }
        guard let host = trustedHost(url) else { return "untrusted" }
        switch host {
        case Self.googleHost: return "Google"
        case "auth.openvpn.com": return "CloudConnexa authentication"
        case "sso-backend.openvpn.com": return "CloudConnexa SSO"
        default: return isConnectPage(url) ? "VPN callback" : "VPN portal"
        }
    }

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
