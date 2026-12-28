import Foundation
import WebKit

func testOnePassword() {
    // Shapes copied from the command-line tool, with made-up values.
    check(try! OnePassword.accounts(Data(#"[{"url":"my.1password.com","email":"a@b.c","user_uuid":"U","account_uuid":"A1"},{"account_uuid":"A2"}]"#.utf8)) == ["A1", "A2"], "1Password accounts")
    let list = """
    [{"id":"i1","title":"Work","vault":{"id":"v1","name":"Private"},"urls":[{"primary":true,"href":"https://accounts.google.com/x"}],"additional_information":"User@Example.com"},
     {"id":"i2","title":"No scheme","vault":{"id":"v1"},"urls":[{"href":"google.com"}],"additional_information":"b@example.com"},
     {"id":"i3","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://google.com.evil.test"}],"additional_information":"c@example.com"},
     {"id":"i4","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://notgoogle.com"}],"additional_information":"d@example.com"},
     {"id":"i5","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://google.com"}],"additional_information":"—"},
     {"id":"i6","title":"Other","vault":{"id":"v1"}}]
    """
    let found = try! OnePassword.choices(Data(list.utf8), account: "A1")
    check(found.map(\.item.id) == ["i1", "i2"] && found.map(\.user) == ["user@example.com", "b@example.com"], "offer only Google logins")
    check(found[0].item == OnePasswordItem(account: "A1", vault: "v1", id: "i1") && found[0].vault == "Private", "where the login is")

    func item(_ user: String, _ password: String, _ code: String?) -> Data {
        let code = code.map { #",{"id":"T","type":"OTP","label":"one-time password","value":"otpauth://x","totp":"\#($0)"}"# } ?? ""
        return Data(#"{"id":"i1","fields":[{"id":"username","type":"STRING","purpose":"USERNAME","value":"\#(user)"},{"id":"password","type":"CONCEALED","purpose":"PASSWORD","value":"\#(password)"},{"id":"n","type":"STRING","purpose":"NOTES"}\#(code)]}"#.utf8)
    }
    let read = try! OnePassword.credentials(item("User@Example.com", "p w", "123456"))
    check(read.account == "user@example.com" && read.password == "p w" && read.code == "123456" && read.codeIsFresh, "read a login")
    let plain = try! OnePassword.credentials(item("user@example.com", "p", nil))
    check(plain.code == nil && !plain.codeIsFresh, "a login without a code")
    for bad in [item("", "p", nil), item("user@example.com", "", nil), Data("{}".utf8), Data()] {
        check((try? OnePassword.credentials(bad)) == nil, "refuse an incomplete login")
    }
    for (text, kind) in [("[ERROR] authorization prompt dismissed, please try again", OnePassword.Problem.declined),
                         ("[ERROR] authorization timeout", .slow), ("[ERROR] account is not signed in", .disconnected),
                         ("[ERROR] connecting to desktop app: not running", .disconnected), ("[ERROR] \"x\" isn't an item", .failed)] {
        check(OnePassword.problem(text) == kind, "1Password error: \(text)")
    }
    let suite = "me.pmdarrow.QuietVPN.OnePasswordTests", store = UserDefaults(suiteName: suite)!
    found[0].item.save(store)
    check(OnePasswordItem.saved(store) == found[0].item, "keep the chosen item")
    OnePasswordItem.delete(store)
    check(OnePasswordItem.saved(store) == nil, "forget the chosen item")
    store.removePersistentDomain(forName: suite)
    testOnePasswordPages(found[0].item, read)
}

// The whole hidden sign-in, on pages built like Google's.
private func testOnePasswordPages(_ item: OnePasswordItem, _ login: GoogleCredentials) {
    let profile = Data("# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@my-team.openvpn.com".utf8)
    let previous = SignInWindow.remembered
    SignInWindow.remember("user@example.com")
    defer { if let previous { SignInWindow.remember(previous) } else { SignInWindow.forget() } }
    final class Case {
        var window: SignInWindow!, view: WKWebView!, reads = 0, calls = [String?]()
        var title: String { view.title ?? "" }
    }
    // Password, then a phone prompt, then the list of choices, then the code. Like Google, the address
    // changes before the page does, and pressing the old page's button goes the wrong way.
    func page(_ shown: String) -> String { """
        <body><div>\(shown)</div><div id=box></div><script>
        let seen = '';
        const go = (path, html) => { history.pushState(null, '', '/v3/signin/challenge/' + path);
          setTimeout(() => document.getElementById('box').innerHTML = html, 1200) };
        const wrong = () => { document.title = 'pressed the old button' };
        const password = () => { seen += document.querySelector('input').value + ',';
          go('dp', "<button onclick='other()'>Try another way</button>") };
        const other = () => go('selection', "<div data-challengetype=6 onclick='code()'>Get a code</div>");
        const code = () => go('totp', "<input type=tel name=totpPin id=totpPin><div id=totpNext><button onclick='finish()'>Next</button></div>");
        const finish = () => { document.title = seen + document.querySelector('input').value };
        document.getElementById('box').innerHTML = "<input type=password name=Passwd><div id=passwordNext><button onclick='password()'>Next</button></div><button onclick='wrong()'>Try another way</button>";
        </script>
        """ }
    func start(_ shown: String, _ result: @escaping () throws -> GoogleCredentials) -> Case {
        let made = Case()
        let start = Login(message: "OPEN_URL:https://accounts.google.com/v3/signin/challenge/pwd", profile: profile)!
        made.window = SignInWindow(login: start, store: .nonPersistent(), passkey: nil, item: item,
                                   readItem: { [unowned made] _ in made.reads += 1; return try result() }) { [unowned made] view, url in
            made.view = view
            view.loadSimulatedRequest(URLRequest(url: url), responseHTML: page(shown))
        }
        made.window.onApproval = { [unowned made] in made.calls.append($0) }
        made.window.load(visible: false)
        return made
    }
    let good = start("user@example.com") { login }
    let declined = start("user@example.com") { throw OnePassword.Problem.declined }
    let other = start("someone@example.com") { login }
    let mixed = start("user@example.com") { GoogleCredentials(account: "b@example.com", password: "p", code: "1") }
    let end = Date(timeIntervalSinceNow: 15)
    while Date() < end, good.title.isEmpty || ![declined, other, mixed].allSatisfy({ $0.window.isVisible }) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    check(good.title == "p w,123456", "answer with the password and code")
    let behind = good.view.window
    check(behind?.isVisible == true && behind?.alphaValue == 0 && behind?.ignoresMouseEvents == true && behind?.canBecomeKey == false,
          "keep Google's page running in a window you can't see")
    check(declined.view.window?.alphaValue == 1 && declined.view.window?.ignoresMouseEvents == false
            && declined.view.window?.canBecomeKey == true, "a window that needs you can be seen and used")
    check(!good.window.isVisible && good.reads == 1, "stay hidden and ask 1Password once")
    check(good.calls.first == "1Password" && good.calls.last == .some(nil), "say when 1Password is waiting")
    check(declined.window.isVisible && declined.reads == 1, "show the page when 1Password declines")
    check(other.window.isVisible, "never answer for another account on the page")
    check(mixed.window.isVisible, "never answer with another account's login")
    for item in [declined, other, mixed] { check(item.title.isEmpty, "nothing filled in") }
    for item in [good, declined, other, mixed] { item.window.finish() }
}
