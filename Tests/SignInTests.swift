import Foundation
import JavaScriptCore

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
