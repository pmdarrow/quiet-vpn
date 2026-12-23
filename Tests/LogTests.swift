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

    for (raw, site) in [("https://accounts.youtube.com/accounts/SetSID?token=secret", "https://accounts.youtube.com"),
                        ("http://user:secret@evil.test:8443/a", "http://evil.test:8443"),
                        ("about:blank", "about:"), ("data:text/html,secret", "data:")] {
        check(Login.site(URL(string: raw)) == site, "name only the site of \(raw)")
    }
    check(Login.site(nil) == "none", "name a missing site")
    check(Login.site(message: "OPEN_URL:https://evil.test/secret") == "https://evil.test", "name the starting site")
}
