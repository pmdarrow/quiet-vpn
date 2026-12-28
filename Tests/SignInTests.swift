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

// Google's "Verify it's you" page: press its only button for the remembered account, and nothing else.
func testConfirmAccount() {
    let email = "<div>user@example.com</div>", next = "<button onclick='count()'>Next</button>"
    // Copied from Google's loading overlay: it has a size but can't be seen.
    let overlay = "<div aria-hidden=true style='visibility:hidden'><button style='width:72px;height:56px' onclick='count()'></button></div>"
    let box = "<input type=text id=identifierId autocomplete='username webauthn'><div id=identifierNext>" + next + "</div>"
    let path = "https://accounts.google.com/v3/signin/confirmidentifier?x=1"
    // label, address, page, remembered account, first answer, clicks
    let cases: [(String, String, String, String, String, Int)] = [
        ("continue with the remembered account", path, email + next, "user@example.com", "continued", 1),
        ("ignore Google's invisible overlay", path, overlay + email + next, "user@example.com", "continued", 1),
        ("ignore a transparent button", path, email + next + "<div style='opacity:0'><button>x</button></div>",
         "user@example.com", "continued", 1),
        ("leave another account alone", path, email + next, "other@example.com", "unclear: account not shown, buttons 1", 0),
        ("leave a longer address alone", path, "<div>not-user@example.com</div>" + next, "user@example.com", "unclear: account not shown, buttons 1", 0),
        ("leave the page alone without a remembered account", path, email + next, "", "unclear: account not shown, buttons 1", 0),
        ("ask for a password", path, email + "<input type=password>" + next, "user@example.com", "needs", 0),
        ("ask for a code", path, email + "<input type=tel>" + next, "user@example.com", "needs", 0),
        ("don't choose between buttons", path, email + next + next, "user@example.com", "unclear: account shown, buttons 2", 0),
        ("ignore a disabled button", path, email + "<button disabled>Next</button>", "user@example.com", "unclear: account shown, buttons 0", 0),
        ("show a password step before it is drawn", "https://accounts.google.com/v3/signin/challenge/pwd?x=1", "",
         "user@example.com", "needs", 0),
        ("never press Next on a phone prompt", "https://accounts.google.com/v3/signin/challenge/dp", email + next,
         "user@example.com", "needs", 0),
        ("passkey: leave its page to the passkey", "https://accounts.google.com/v3/signin/challenge/pk?x=1", "",
         "user@example.com", "waiting", 0),
        ("show the passkey page without one", "https://accounts.google.com/v3/signin/challenge/pk", "", "user@example.com", "needs", 0),
        ("passkey: show its page when it wasn't used", "https://accounts.google.com/v3/signin/challenge/pk/error", "",
         "user@example.com", "needs", 0),
        ("passkey: turn down a password step", "https://accounts.google.com/v3/signin/challenge/pwd",
         "<input type=password name=Passwd><button onclick='count();count()'>Next</button><button onclick='count()'>Try another way</button>",
         "user@example.com", "another way", 1),
        ("passkey: wait while the email step is still there", "https://accounts.google.com/v3/signin/challenge/pwd",
         "<input id=identifierId><button onclick='count()'>Try another way</button>", "user@example.com", "waiting", 0),
        ("passkey: choose the passkey", "https://accounts.google.com/v3/signin/challenge/selection",
         "<div data-challengetype=1 onclick='count();count()'>Password</div><div data-challengetype=53 onclick='count()'>Use your passkey</div>",
         "user@example.com", "another way", 1),
        ("passkey: start its page", "https://accounts.google.com/v3/signin/challenge/pk/presend",
         "<button onclick='count()'>Continue</button><button onclick='count();count()'>Try another way</button>",
         "user@example.com", "another way", 1),
        ("passkey: enter the remembered account", "https://accounts.google.com/v3/signin/identifier", box, "user@example.com", "typed", 1),
        ("passkey: ask when no account is remembered", "https://accounts.google.com/v3/signin/identifier", box, "", "needs", 0),
        ("passkey: keep what you typed", "https://accounts.google.com/v3/signin/identifier",
         box.replacingOccurrences(of: "<input ", with: "<input value=me "), "user@example.com", "needs", 0),
        ("ask for the account without a passkey", "https://accounts.google.com/v3/signin/identifier", box, "user@example.com", "needs", 0),
        ("1password: answer the password", "https://accounts.google.com/v3/signin/challenge/pwd",
         email + "<div style='display:none'><input type=password name=Passwd></div>", "user@example.com", "password", 0),
        ("1password: don't read a password for a different account", "https://accounts.google.com/v3/signin/challenge/pwd",
         email + "<input type=password name=Passwd>", "other@example.com", "needs", 0),
        ("1password: wait for the password box", "https://accounts.google.com/v3/signin/challenge/pwd", "", "user@example.com", "waiting", 0),
        ("1password: answer the code", "https://accounts.google.com/v3/signin/challenge/totp", email + "<input name=totpPin>", "user@example.com", "code", 0),
        ("1password: decline an unidentified code request", "https://accounts.google.com/v3/signin/challenge/totp",
         "<input name=totpPin>", "user@example.com", "needs", 0),
        ("1password: choose the code", "https://accounts.google.com/v3/signin/challenge/selection",
         "<div data-challengetype=39 onclick='count()'>Tap Yes</div><div data-challengetype=6 onclick='count();count()'>Get a code</div>",
         "user@example.com", "another way", 2),
        ("1password: turn down a phone prompt", "https://accounts.google.com/v3/signin/challenge/dp",
         "<button>Resend</button><button onclick='count()'> Try another way </button>", "user@example.com", "another way", 1),
        ("1password: enter the remembered account", "https://accounts.google.com/v3/signin/identifier", box, "user@example.com", "typed", 1),
        ("leave other Google pages alone", "https://accounts.google.com/v3/signin/other", email + next,
         "user@example.com", "waiting", 0),
        ("leave other sites alone", "https://auth.openvpn.com/confirmidentifier", email + next, "user@example.com", "waiting", 0),
    ]
    let views = cases.map { item in
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: config)
        view.loadSimulatedRequest(URLRequest(url: URL(string: item.1)!), responseHTML:
            "<body><script>function count() { document.title += 'x' }</script>" + item.2)
        return view
    }
    func wait(_ done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: 10)
        while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }
    wait { views.allSatisfy { !$0.isLoading && $0.url != nil } }
    func method(_ label: String) -> String { ["passkey", "1password"].first { label.hasPrefix($0 + ":") } ?? "" }
    // Ask twice in a row, as the half-second checks do. The second must not click again.
    for round in 1...2 {
        var answers = [Int: String](), titles = [Int: String]()
        for (index, view) in views.enumerated() {
            view.callAsyncJavaScript(SignInWindow.inspect, arguments: ["account": cases[index].3, "method": method(cases[index].0)],
                                     in: nil, in: .defaultClient) { result in
                answers[index] = (try? result.get()) as? String ?? "failed"
                view.evaluateJavaScript("document.title") { title, _ in titles[index] = title as? String ?? "failed" }
            }
        }
        wait { titles.count == cases.count }
        for (index, item) in cases.enumerated() {
            let expected = round == 2 && ["continued", "typed", "another way"].contains(item.4) ? "waiting" : item.4
            check(answers[index] == expected, item.0)
            check(titles[index] == String(repeating: "x", count: item.5), "clicks: " + item.0)
        }
    }
}

func testSignIn() {
    let profile = Data("client\r\n# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@My-Team.openvpn.com [Region (City)]\r\n".utf8)
    for (name, account) in [("User@Example.com@my-team.openvpn.com [Region]", "user@example.com"), ("someone@my-team.openvpn.com", nil),
                            ("my-team.openvpn.com", nil), ("a@b@example.com@my-team.openvpn.com", nil)] as [(String, String?)] {
        check(Login.account(in: Data("# OVPN_FRIENDLY_PROFILE_NAME=\(name)\n".utf8)) == account, "account in the profile name \(name)")
    }
    check(Login.account(in: Data("client\n".utf8)) == nil, "no account without a profile name")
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
    // Google's own redirects after a new sign-in are allowed in passing, but never trusted.
    for (raw, ok) in [("https://accounts.youtube.com/accounts/SetSID?x=1", true), ("https://accounts.google.ca/accounts/SetSID", true),
                      ("https://accounts.google.co.uk/accounts/SetSID", true), ("https://accounts.youtube.com/", false),
                      ("https://ACCOUNTS.GOOGLE.COM.AU:443/accounts/SetSID?x=1", true),
                      ("https://accounts.google.zz/accounts/SetSID", false),
                      ("https://accounts.google.zip/accounts/SetSID", false),
                      ("https://accounts.google.xyz.uk/accounts/SetSID", false),
                      ("https://accounts.google.ca./accounts/SetSID", false),
                      ("https://accounts.google.ca/accounts/%53etSID", false),
                      ("https://accounts.google.ca/accounts/SetSID/", false),
                      ("https://accounts.google.ca/v3/signin/identifier", false), ("http://accounts.google.ca/accounts/SetSID", false),
                      ("https://accounts.google.ca:8443/accounts/SetSID", false), ("https://me@accounts.google.ca/accounts/SetSID", false),
                      ("https://accounts.google.ca.evil.test/accounts/SetSID", false), ("https://accounts.google.evil/accounts/SetSID", false),
                      ("https://www.youtube.com/accounts/SetSID", false)] {
        let url = URL(string: raw)
        check(Login.isGoogleRelay(url) == ok, "Google redirect \(raw)")
        check(PasskeySetup.allowed(url) == ok, "same redirect policy in passkey setup \(raw)")
        check(!PasskeySetup.allowed(url, allowRelay: false), "no passkey setup relay pop-ups \(raw)")
        check(login.trustedHost(url) == nil, "never trust \(raw)")
        check(SignInWindow.navigation(url, mainFrame: true, login: login) == (ok ? .allow : .blockSignIn), "follow only Google's redirect \(raw)")
        check(SignInWindow.navigation(url, mainFrame: nil, login: login) == .blockSignIn, "no pop-up for \(raw)")
        check(SignInWindow.navigation(url, mainFrame: false, login: login) == .blockFrame, "no frame for \(raw)")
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
        const location = { origin: '\(origin)', pathname: '/' };
        let clicks = 0, listeners = 0;
        const choice = { offsetWidth: 10, dataset: {}, getAttribute: () => 'user@example.com',
                         click: () => clicks++ };
        const document = { querySelector: () => null, querySelectorAll: () => [choice], addEventListener: () => listeners++ };
        \(SignInWindow.recordAccount)
        (function(account, method) { \(SignInWindow.inspect) })('user@example.com', 'passkey');
        """)
        let google = origin == "https://accounts.google.com"
        check(js.exception == nil, "account scripts execute")
        check(js.evaluateScript("clicks")?.toInt32() == (google ? 1 : 0), "account selection on \(origin)")
        check(js.evaluateScript("listeners > 0")?.toBool() == google, "account recording on \(origin)")
    }
}
