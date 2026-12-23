import Foundation
import AppKit
import JavaScriptCore
import WebKit

// A page that never finishes, as CloudConnexa's sometimes doesn't, must be reloaded exactly once.
func testStalledSignIn() {
    let profile = Data("# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@my-team.openvpn.com".utf8)
    // Run the cases side by side, since each has to outlast the stall time.
    final class Case {
        let label: String, expected: Int
        var window: SignInWindow!, count = 0
        init(_ label: String, _ start: String, _ profile: Data, expected: Int, moveTo next: String? = nil) {
            self.label = label
            self.expected = expected
            let login = Login(message: "OPEN_URL:" + start, profile: profile)!
            window = SignInWindow(login: login, store: .nonPersistent(), stall: 0.3) { [unowned self] view, url in
                count += 1
                // Simulated pages keep the real address without using the network.
                let move = next.map { "<script>setTimeout(() => history.replaceState(null, '', '\($0)'), 50)</script>" } ?? ""
                view.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<p>Loading</p>" + move)
            }
            window.load(visible: false)
        }
    }
    let page = "https://my-team.openvpn.com/connect?s=1"
    let connected = Case("don't reload once connected", page, profile, expected: 1)
    let cases = [connected,
                 Case("reload a stalled connect page once", page, profile, expected: 2),
                 Case("don't reload after moving on", page, profile, expected: 1, moveTo: "/other"),
                 Case("never reload another site", "https://auth.openvpn.com/connect", profile, expected: 1)]
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    connected.window.finish()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
    for item in cases {
        check(item.count == item.expected, item.label)
        check(!item.window.isVisible, "a reload keeps the sign-in hidden")
        item.window.finish()
    }
}

func testSignIn() {
    let profile = Data("client\r\n# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@My-Team.openvpn.com [Region (City)]\r\n".utf8)
    let start = "https://my-team.openvpn.com/sign-in?nonce=123%20example"
    for prefix in ["WEB_AUTH::", "WEB_AUTH:external:", "OPEN_URL:"] {
        check(Login(message: prefix + start, profile: profile)?.url.absoluteString == start, "auth URL roundtrip")
    }
    let login = Login(message: "WEB_AUTH::" + start, profile: profile)!
    for host in ["my-team.openvpn.com", "auth.openvpn.com", "sso-backend.openvpn.com", "accounts.google.com"] {
        let page = URL(string: "https://\(host.uppercased()):443/next?continue=example")!
        check(login.trustedHost(page) == host, "trust exact HTTPS origin \(host)")
    }
    check(login.trustedHost(nil) == nil, "reject missing destination")
    for (raw, expected) in [("https://my-team.openvpn.com/connect?fromSso=true", true), ("https://my-team.openvpn.com/", false),
                            ("https://auth.openvpn.com/connect", false), ("https://other.openvpn.com/connect", false),
                            ("http://my-team.openvpn.com/connect", false)] {
        check(login.isConnectPage(URL(string: raw)) == expected, "recognize the connect page: \(raw)")
    }
    for target in [true, false, nil] as [Bool?] {
        check(SignInWindow.navigation(login.url, mainFrame: target, login: login) == .allow,
              "trusted sign-in navigation")
    }
    check(Login(message: "WEB_AUTH:", profile: profile) == nil, "reject incomplete login")
    for raw in ["file:///etc/hosts", "javascript:alert(1)", "about:blank", "data:text/html,login",
                "http://my-team.openvpn.com/", "http://accounts.google.com/", "https://accounts.google.com:8443",
                "https://user@auth.openvpn.com", "https://accounts.google.com@evil.test/",
                "https://accounts.google.com.evil.test/", "https://other.openvpn.com/",
                "https://openvpn.com/", "https://fakeauth.openvpn.com/", "https://sub.my-team.openvpn.com/",
                "https://my-team.openvpn.com.evil.test", "https://accounts.google.com.", "https://google.com/"] {
        check(Login(message: "OPEN_URL:" + raw, profile: profile) == nil, "reject starting URL \(raw)")
        check(login.trustedHost(URL(string: raw)) == nil, "reject navigation to \(raw)")
        let url = URL(string: raw)
        check(SignInWindow.navigation(url, mainFrame: true, login: login) == .blockSignIn, "cancel untrusted page")
        check(SignInWindow.navigation(url, mainFrame: nil, login: login) == .blockSignIn, "cancel untrusted pop-up")
        check(SignInWindow.navigation(url, mainFrame: false, login: login) == .blockFrame, "isolate blocked frame")
    }
    for name in ["", "my-team.openvpn.com.evil.test", "sub.my-team.openvpn.com", "bad_1.openvpn.com",
                 "my-team.openvpn.com:443", "*.openvpn.com", "attacker.test", "other.openvpn.com"] {
        let other = Data("# OVPN_FRIENDLY_PROFILE_NAME=\(name)".utf8)
        check(Login(message: "WEB_AUTH::" + start, profile: other) == nil, "never infer the tenant from the URL")
    }

    // Simulate a page change after the native origin check. Even a trusted VPN
    // page with the same account picker must never receive Google's automation.
    for origin in ["https://accounts.google.com", "https://auth.openvpn.com", "http://accounts.google.com",
                   "https://accounts.google.com:8443", "https://accounts.google.com.evil.test"] {
        let js = JSContext()!
        js.evaluateScript("""
        const location = { origin: '\(origin)' };
        let clicks = 0, listeners = 0;
        const choice = { offsetWidth: 10, dataset: {}, getAttribute: () => 'user@example.com',
                         click: () => clicks++ };
        const document = { querySelectorAll: () => [choice], addEventListener: () => listeners++ };
        \(SignInWindow.recordAccount)
        (function(account) { \(SignInWindow.inspect) })('user@example.com');
        """)
        let google = origin == "https://accounts.google.com"
        check(js.exception == nil, "account scripts execute")
        check(js.evaluateScript("clicks")?.toInt32() == (google ? 1 : 0), "account selection on \(origin)")
        check(js.evaluateScript("listeners > 0")?.toBool() == google, "account recording on \(origin)")
    }
}
