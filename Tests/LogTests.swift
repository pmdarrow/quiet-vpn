import Foundation

func testLog() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("QuietVPN-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("QuietVPN.log")
    let old = folder.appendingPathComponent("QuietVPN.old.log")
    let read = { (url: URL) in (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    let file = LogFile(url, limit: 200)
    file.write("Status: Connected")
    file.write("one\ntwo")
    check(read(url).hasSuffix(" one two\n"), "log keeps each message on one line")
    check(read(url).split(separator: "\n").count == 2, "log appends")
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    check(mode == 0o600, "log is readable only by its owner")
    for n in 0..<50 { file.write("message \(n)") }
    check(read(url).utf8.count <= 200 && read(old).utf8.count <= 200, "log stays within its limit")
    check(read(url).contains("message 49"), "log keeps the newest message")
    check(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2, "log keeps one previous file")

    let profile = Data("# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@private-team.openvpn.com".utf8)
    let login = Login(message: "OPEN_URL:https://private-team.openvpn.com/", profile: profile)!
    for (raw, stage) in [
        ("https://private-team.openvpn.com/short-id?name_token=secret#fragment", "VPN portal"),
        ("https://private-team.openvpn.com/connect?user@example.com", "VPN callback"),
        ("https://auth.openvpn.com/private?tenant=private-team", "CloudConnexa authentication"),
        ("https://sso-backend.openvpn.com/short", "CloudConnexa SSO"),
        ("https://accounts.google.com/user%40example.com?private_name=secret", "Google"),
        ("https://accounts.youtube.com/accounts/SetSID?token=secret", "Google relay"),
        ("https://accounts.google.ca/accounts/SetSID?token=secret", "Google relay"),
        ("http://user:secret@evil.test:8443/a", "untrusted"),
        ("https://other.openvpn.com/secret", "untrusted"), ("data:text/html,secret", "untrusted")
    ] {
        check(login.logStage(URL(string: raw)) == stage, "fixed sign-in stage \(stage)")
    }
    check(login.logStage(nil) == "untrusted", "no missing destination metadata")
    let error = NSError(domain: "private-team", code: 32, userInfo: [NSLocalizedDescriptionKey: "user@example.com"])
    check(PasskeyAuthenticator.reason(error) == "system error (code 32)", "passkey log drops external error text")
}
