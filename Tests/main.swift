import Foundation
import Security

var count = 0
func check(_ ok: Bool, _ label: String) {
    guard ok else { fatalError("Failed: " + label) }
    count += 1
}

func sample() -> NetworkRequest {
    NetworkRequest(addresses: ["10.42.0.2/24", "fd00::2/64"],
                   routes: ["10.42.0.0/24", "172.16.0.0/12", "100.72.0.0/13", "fd00:1::/49"],
                   resolvers: ["10.42.0.1", "fd00::1"], mtu: 1400, domains: ["corp.example.com", "db.example.com", "internal"])
}
func plan(_ request: NetworkRequest) throws -> NetworkPlan {
    try NetworkPlan(data: JSONEncoder().encode(request))
}

let parsed = try SplitDNS.parse(" .Internal.,DB.Example.com db.example.com\napi.lab.example ")
check(parsed == ["api.lab.example", "db.example.com", "internal"], "normalized exact suffixes")
check((try? SplitDNS.parse(" \n ")) == [], "empty list parses as empty")
for bad in [".", "*", ".dev", "prod", "*.internal", "a..org", "127.0.0.1", "https://example.com", "-bad.internal", "good.internal, ."] {
    check((try? SplitDNS.parse(bad)) == nil, "reject invalid suffix " + bad)
}
let settings = try plan(sample())
let dns = settings.dnsSettings
check(dns["SupplementalMatchDomains"] as? [String] == ["corp.example.com", "db.example.com", "internal"], "OS match list")
check(dns["SupplementalMatchDomainsNoSearch"] as? Int == 1 && dns["SearchDomains"] == nil, "no global search domains")
check(dns["ServerAddresses"] as? [String] == ["10.42.0.1", "fd00::1"], "use negotiated DNS")
check(settings.routes.map(\.cidr).contains("10.42.0.1/32"), "v4 resolver route")
check(settings.routes.map(\.cidr).contains("fd00::1/128"), "v6 resolver route")
check(settings.routes.count == 7, "deduplicate interface and pushed routes")
let commands = Tunnel.commands(settings, device: "utun99").map { $0.joined(separator: " ") }
for line in ["/sbin/ifconfig utun99 mtu 1400 up",
             "/sbin/ifconfig utun99 inet 10.42.0.2 10.42.0.2 netmask 255.255.255.255",
             "/sbin/ifconfig utun99 inet6 fd00::2/128 alias",
             "/sbin/route -n add -net 172.16.0.0 -netmask 255.240.0.0 -interface utun99",
             "/sbin/route -n add -net -inet6 fd00:1:: -prefixlen 49 -interface utun99",
             "/sbin/route -n add -host 10.42.0.1 -interface utun99",
             "/sbin/route -n add -host -inet6 fd00::1 -interface utun99"] {
    check(commands.contains(line), line)
}
func usesVPN(_ host: String) -> Bool {
    settings.domains.contains { host == $0 || host.hasSuffix("." + $0) }
}
for name in ["ci.ops.internal", "db.example.com", "sample.db.example.com", "wiki.corp.example.com"] {
    check(usesVPN(name), "internal lookup " + name)
}
for name in ["apple.com", "example.dev", "notinternal", "mydb.dev", "db.example.com.attacker.example", "example.com", "accounts.google.com"] {
    check(!usesVPN(name), "public lookup " + name)
}
func reject(_ message: String, _ change: (inout NetworkRequest) -> Void) {
    var r = sample()
    change(&r)
    check((try? plan(r)) == nil, message)
}
var dualStack = sample()
dualStack.addresses = ["100.72.5.130/28", "ab:0:0:1a2::2/64"]
dualStack.routes = ["100.72.0.0/13", "100.88.0.0/13", "ab:0:0:4000::/50", "ab:0:0:8000::/49"]
dualStack.resolvers = ["100.72.5.129"]
let dualPlan = try plan(dualStack)
check(dualPlan.routes.map(\.cidr).contains("ab:0:0:1a2::/64"), "negotiated IPv6 subnet")
check(dualPlan.routes.map(\.cidr).contains("100.72.5.129/32"), "shared IPv4 resolver route")
// The reserved 0000::/8 block is allowed, except the special ranges inside it.
for route in ["1:2::/32", "ab::/16", "ff:ffff::/48", "fd00::/8"] {
    check((try? plan({ var r = sample(); r.routes = [route]; return r }())) != nil, "allow reserved or ULA route " + route)
}
for route in ["::/8", "::/15", "ab::/15", "::/96", "::1/128", "::ffff:0:0/96", "::ffff:1.1.1.1/128",
              "::1.1.1.1/128", "64:ff9b::/96", "64:ff9b:1::/48", "64::/16", "100::/64", "2001::/32",
              "0.0.0.0/0", "::/0", "128.0.0.0/1", "10.0.0.0/7", "100.64.0.0/9",
              "100.128.0.1/32", "192.168.0.1/15", "fd00::/6", "2001:db8::/64", "127.0.0.1/32",
              "10.0.0.1/33", "fd00::/129", "10.0.0.1/-1", "10.0.0.1\0bad/24", "10.0.0.1/32 -interface en0"] {
    reject("invalid route " + route) { $0.routes = [route] }
}
reject("missing servers") { $0.resolvers = [] }
reject("public server") { $0.resolvers = ["1.1.1.1"] }
reject("resolver cannot be local interface address") { $0.resolvers = ["10.42.0.2"] }
reject("missing resolver family") { $0.addresses.removeLast() }
reject("duplicated address family") { $0.addresses = ["10.0.0.1/24", "10.0.0.2/24"] }
reject("injection") { $0.addresses = ["10.0.0.1;shutdown/24"] }
let everything = try plan({ var r = sample(); r.domains = []; return r }())
check(everything.domains == [], "allow an empty domain list")
check(everything.dnsSettings["SupplementalMatchDomains"] as? [String] == [""], "empty list sends all lookups to the VPN")
reject("empty suffix") { $0.domains = ["", "internal"] }
reject("unsafe suffix") { $0.domains = ["dev"] }
reject("MTU out of range") { $0.mtu = 10000 }
reject("MTU below IPv6 minimum") { $0.mtu = 1279 }
reject("too many routes") { $0.routes = Array(repeating: "10.0.0.0/8", count: 257) }
check((try? NetworkPlan(data: Data(count: 65537))) == nil, "reject oversized payload")
check(Service.requirement(hash: "bogus") == nil, "reject invalid code hash")
let url = "https://vpn.example.test/sign-in?nonce=123%20example"
for prefix in ["WEB_AUTH::", "WEB_AUTH:external:", "OPEN_URL:"] {
    check(Login.url(from: prefix + url)?.absoluteString == url, "auth URL roundtrip")
}
for bad in ["WEB_AUTH::file:///etc/hosts", "WEB_AUTH::http://example.org", "WEB_AUTH::javascript:alert(1)", "OPEN_URL:https://user@vpn.example", "WEB_AUTH:"] {
    check(Login.url(from: bad) == nil, "reject unsafe login")
}
var retry = Reconnect()
check((0..<8).map { _ in retry.nextDelay() } == [2, 4, 8, 16, 32, 60, 60, 60], "bounded backoff")
retry.reset()
check(retry.nextDelay() == 2, "reset after connect")
func ownHash() -> String {
    var code: SecCode?
    var info: CFDictionary?
    var local: SecStaticCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &local) == errSecSuccess, let local,
          SecCodeCopySigningInformation(local, [], &info) == errSecSuccess,
          let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
    else { fatalError("Missing test signing information") }
    return hash.map { String(format: "%02x", $0) }.joined()
}
let hash = ownHash()
let helper = MockHelper()
let client = helper.connect(hash: hash)
try client.prepare()
let second = helper.client()
do {
    try second.prepare()
    fatalError("Accepted another active session")
} catch { check(error as? TunnelIssue == .busy, "one session per helper") }
second.close()
let fd = try client.establish(sample())
check(helper.roundTrip(fd), "XPC transferred a live socket")
check(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0, "descriptor not inherited")
close(fd)
client.releaseTunnel()
check(helper.released.wait(timeout: .now() + 3) == .success, "explicit release tears down the tunnel")
let nextFD = try client.establish(sample())
check(helper.roundTrip(nextFD), "repeated tunnel setup")
close(nextFD)
client.close()
check(helper.released.wait(timeout: .now() + 3) == .success, "lost connection tears down active tunnel")
let replacement = helper.client()
try replacement.prepare()
replacement.close()
let wrongUser = MockHelper()
let denied = wrongUser.connect(hash: hash, user: geteuid() ^ 1)
check((try? denied.prepare()) == nil, "reject mismatched user ID")
denied.close()
let untrusted = MockHelper()
let invalid = untrusted.connect(hash: String(repeating: "0", count: 40))
check((try? invalid.prepare()) == nil, "reject mismatched app hash")
invalid.close()
try testDevicePosture()
try testConnectProfiles()
testSettings()
testUptime()
check(TunnelIssue.rejection("clientVersionRejected") == .clientVersion, "distinguish client version rejection")
check(TunnelIssue.rejection("postureRejected") == .postureRejected, "distinguish a posture denial from an unsupported check")
check(TunnelIssue.rejection("clientRejected") == .rejected, "preserve other client rejections")
check(TunnelIssue.rejection("") == nil, "ordinary authentication failure still allows sign-in")
check(!QVCore.accepts(Data("not a VPN profile".utf8)), "engine rejects malformed profile")
if CommandLine.arguments.count == 2 {
    // Only evaluate using Core. Never connect, store, print or modify the profile.
    let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    check(QVCore.accepts(data), "local profile passes Core evaluation")
}
print("Passed \(count) offline checks")

// Optional integration runner. The only remote is the disposable loopback server.
if CommandLine.arguments.count == 4 && ["--loopback", "--loopback-connect"].contains(CommandLine.arguments[1]) {
    let reference = CommandLine.arguments[1] == "--loopback-connect"
    let folder = URL(fileURLWithPath: CommandLine.arguments[2])
    func read(_ file: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
    }
    let port = UInt16(CommandLine.arguments[3])!
    let fixture = """
    client
    dev tun
    proto udp4
    remote 127.0.0.1 \(port)
    remote-cert-tls server
    push-peer-info
    <ca>
    \(try read("ca.crt"))
    </ca>
    <cert>
    \(try read("client.crt"))
    </cert>
    <key>
    \(try read("client.key"))
    </key>
    """
    let core = QVCore()
    var connections = 0
    let endpoint = MockHelper()
    let link = endpoint.connect(hash: hash)
    try link.prepare()
    defer { link.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 14) { core.stop() }
    core.run(Data(fixture.utf8), shareDeviceInfo: false, connectIdentity: reference, posture: nil, event: { name, _, _ in
        print("Loopback", name)
        if name == "TUN_RELEASE" { link.releaseTunnel() }
        if name == "CONNECTED" {
            connections += 1
            if connections == 1 { core.reconnect() }
            else { core.stop() }
        }
    }, establish: { addresses, routes, dns, mtu in
        let request = NetworkRequest(addresses: addresses, routes: routes, resolvers: dns,
                                     mtu: mtu, domains: ["internal"])
        guard dns == ["10.77.0.1"], Set(addresses) == ["10.77.0.2/24", "ab:0:0:1a2::2/64"],
              routes.contains("10.77.0.0/24"), routes.contains("ab:0:0:8000::/49") else { return -1 }
        return (try? link.establish(request)) ?? -1
    })
    guard connections == 2 else { print("Loopback failed"); exit(1) }
    print("Loopback handshake, negotiated addresses, routes, scoped DNS, reconnect and shutdown passed")
}
