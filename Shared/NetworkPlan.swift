import Darwin
import Foundation

@objc(QuietVPNNetworking)
protocol QuietVPNNetworking {
    func prepare(withReply reply: @escaping (Int) -> Void)
    func establish(_ request: Data, withReply reply: @escaping (FileHandle?, Int) -> Void)
    func releaseTunnel(withReply reply: @escaping () -> Void)
}

enum Service {
    static let name = "me.pmdarrow.QuietVPN.helper"
    static let app = "me.pmdarrow.QuietVPN"
    static func requirement(hash: String) -> String? {
        guard hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return "identifier \"\(app)\" and cdhash H\"\(hash)\""
    }
}

// These are the only values sent to the root service. Treat even an authenticated caller
// as untrusted and validate its complete request before opening an interface.
struct NetworkRequest: Codable {
    var addresses: [String]
    var routes: [String]
    var resolvers: [String]
    var mtu: Int
    var domains: [String]
}

struct Subnet: Hashable {
    let address: String
    let prefix: Int
    let ipv6: Bool
    var bits: Int { ipv6 ? 128 : 32 }
    var cidr: String { "\(address)/\(prefix)" }

    init(_ value: String, network: Bool = false) throws {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let length = Int(parts[1]), !parts[0].utf8.contains(0) else {
            throw TunnelIssue.failed
        }
        let isV6 = parts[0].contains(":")
        let family = isV6 ? AF_INET6 : AF_INET
        let size = isV6 ? 16 : 4
        var bytes = [UInt8](repeating: 0, count: size)
        guard (0...size * 8).contains(length), inet_pton(family, String(parts[0]), &bytes) == 1 else {
            throw TunnelIssue.failed
        }
        // Require the whole prefix to be inside an allowed range.
        let valid: Bool
        if isV6 {
            // Unique local addresses (fc00::/7), plus the IETF-reserved 0000::/8 block, which is never
            // used on the public internet. CloudConnexa addresses networks there, in ranges written
            // fd:0:0:… (00fd:…) that look like unique local addresses but aren't. Within 0000::/8,
            // 0000::/16 holds ::, ::1 and the IPv4-mapped and IPv4-compatible ranges, and 0064::/16
            // holds the NAT64 prefixes that reach IPv4 hosts, so both stay excluded. A route must be
            // at least /16 so it can't cover them.
            let ula = bytes[0] & 0xfe == 0xfc && length >= 7
            let reserved = bytes[0] == 0 && bytes[1] != 0 && bytes[1] != 0x64 && length >= 16
            valid = ula || reserved
        } else {
            switch (bytes[0], bytes[1]) {
            case (10, _): valid = length >= 8
            case (100, 64...127): valid = length >= 10
            case (172, 16...31): valid = length >= 12
            case (192, 168): valid = length >= 16
            default: valid = false
            }
        }
        guard valid else { throw TunnelIssue.failed }
        if network {
            for i in bytes.indices {
                let used = min(8, max(0, length - i * 8))
                bytes[i] &= UInt8.max << (8 - used)
            }
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, &bytes, &buffer, socklen_t(buffer.count)) != nil else {
            throw TunnelIssue.failed
        }
        address = String(cString: buffer)
        prefix = length
        ipv6 = isV6
    }
}

struct NetworkPlan {
    let addresses: [Subnet]
    let routes: [Subnet]
    let resolvers: [String]
    let domains: [String]
    let mtu: Int

    init(data: Data) throws {
        guard data.count <= 64 * 1024 else { throw TunnelIssue.failed }
        let request = try JSONDecoder().decode(NetworkRequest.self, from: data)
        guard (1...2).contains(request.addresses.count), request.routes.count <= 256,
              (1...6).contains(request.resolvers.count), request.domains.count <= 128
        else { throw TunnelIssue.dns }
        let local = try request.addresses.map { try Subnet($0) }
        let families = Set(local.map(\.ipv6))
        guard families.count == local.count, (576...9000).contains(request.mtu),
              !families.contains(true) || request.mtu >= 1280 else { throw TunnelIssue.failed }
        let matches = try SplitDNS.parse(request.domains.joined(separator: "\n"))
        guard matches == request.domains else { throw TunnelIssue.dns }
        var networks = try request.routes.map { try Subnet($0, network: true) }
        // ifconfig configures point-to-point host addresses. Route the negotiated subnets explicitly.
        for host in local where host.prefix < host.bits {
            networks.append(try Subnet(host.cidr, network: true))
        }
        var dns = [String]()
        for server in request.resolvers {
            let length = server.contains(":") ? 128 : 32
            guard let host = try? Subnet("\(server)/\(length)"), families.contains(host.ipv6),
                  !local.contains(where: { $0.address == host.address }) else { throw TunnelIssue.dns }
            networks.append(host)
            if !dns.contains(host.address) { dns.append(host.address) }
        }
        guard networks.allSatisfy({ families.contains($0.ipv6) }) else { throw TunnelIssue.failed }
        var seen = Set<Subnet>()
        routes = networks.filter { seen.insert($0).inserted }
        addresses = local
        resolvers = dns
        domains = matches
        mtu = request.mtu
    }

    // With internal domains, only those names use the VPN's DNS. With none, the empty match
    // domain makes it the default resolver, so every lookup goes through the VPN.
    var dnsSettings: [String: Any] {
        ["ServerAddresses": resolvers, "SupplementalMatchDomains": domains.isEmpty ? [""] : domains,
         "SupplementalMatchDomainsNoSearch": 1]
    }
}
