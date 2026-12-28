import AppKit
import CryptoKit
import Foundation
import LocalAuthentication
import WebKit

private func wait(_ seconds: Double = 10, _ done: () -> Bool) {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
}

private func run<T>(_ work: @escaping () async throws -> T) -> Result<T, Error> {
    var result: Result<T, Error>?
    Task { @MainActor in
        do { result = .success(try await work()) } catch { result = .failure(error) }
    }
    wait { result != nil }
    return result ?? .failure(CancellationError())
}

// What a website checks before it lets you in.
private func verified(_ reply: [String: Any], challenge: Data, key: P256.Signing.PublicKey, host: String = "accounts.google.com") -> Bool {
    func part(_ name: String) -> Data { (reply[name] as? String).flatMap(Data.init(base64URL:)) ?? Data() }
    let client = part("client"), info = part("info")
    guard let fields = try? JSONSerialization.jsonObject(with: client) as? [String: Any],
          let signature = try? P256.Signing.ECDSASignature(derRepresentation: part("signature")) else { return false }
    return fields["type"] as? String == "webauthn.get" && fields["origin"] as? String == "https://\(host)"
        && fields["challenge"] as? String == challenge.base64URL && fields["crossOrigin"] as? Bool == false
        && info == Data(SHA256.hash(data: Data("google.com".utf8))) + Data([5, 0, 0, 0, 0])
        && key.isValidSignature(signature, for: info + Data(SHA256.hash(data: client)))
}

func testPasskey() {
    for bytes in [Data(), Data([0]), Data([0xFB, 0xFF]), Data([1, 2, 3]), Data(0...255)] {
        check(Data(base64URL: bytes.base64URL) == bytes, "base64url roundtrip")
    }
    // Real Secure Enclave keys, without the Touch ID requirement.
    var asked = [String]()
    let authenticator = PasskeyAuthenticator(access: .privateKeyUsage) { asked.append($0); return nil }
    let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    let setup = "myaccount.google.com", google = "accounts.google.com"
    let adding: [String: Any] = ["op": "create", "site": "google.com", "challenge": challenge.base64URL,
                                 "user": Data("someone".utf8).base64URL, "algorithms": [-257, -7], "ids": [String]()]
    func create(_ change: [String: Any] = [:], host: String = setup, existing: Passkey? = nil) -> Result<(Passkey, [String: Any]), Error> {
        run { try await authenticator.create(adding.merging(change) { $1 }, host: host, existing: existing) }
    }
    guard case .success(let (passkey, made)) = create() else { return check(false, "make a passkey") }
    check(asked == ["add a passkey to your Google account"], "ask before making a passkey")
    let key = try! P256.Signing.PublicKey(derRepresentation: Data(base64URL: made["publicKey"] as! String)!)
    let info = Data(base64URL: made["info"] as! String)!, attestation = Data(base64URL: made["attestation"] as! String)!
    check(info.prefix(32) == Data(SHA256.hash(data: Data("google.com".utf8))) && info[32] == 0x45, "site and flags for a new passkey")
    check(info.count == 164 && info[55..<87] == passkey.id && info[97..<129] == key.rawRepresentation.prefix(32)
            && info[132..<164] == key.rawRepresentation.suffix(32), "new passkey's ID and public key")
    check(attestation.count == 30 + info.count && attestation.suffix(info.count) == info, "attestation wraps the same data")

    let signing: [String: Any] = ["op": "get", "site": "google.com", "challenge": challenge.base64URL, "ids": [passkey.id.base64URL]]
    func sign(_ change: [String: Any] = [:], host: String = google) -> Result<[String: Any], Error> {
        run { try await authenticator.sign(signing.merging(change) { $1 }, host: host, with: passkey) }
    }
    asked = []
    if case .success(let reply) = sign() {
        check(verified(reply, challenge: challenge, key: key), "a sign-in Google would accept")
        check(!verified(reply, challenge: Data([1]), key: key), "a sign-in answers only its own challenge")
        check(reply["user"] as? String == Data("someone".utf8).base64URL, "name the account the passkey is for")
    } else { check(false, "sign in with the passkey") }
    if case .failure = sign(["ids": [String]()]) { check(false, "sign in when Google lists no passkeys") }
    check(asked.count == 2, "ask before every sign-in")
    if case .success(let reply) = sign(host: setup) {
        check(verified(reply, challenge: challenge, key: key, host: setup), "try the passkey on the settings page")
        check(!verified(reply, challenge: challenge, key: key), "trying the passkey can't sign in")
    } else { check(false, "try the passkey") }
    check(asked.last == "try your new passkey", "ask before trying the passkey")

    // Everything else is refused before you're asked.
    asked = []
    func refused<T>(_ result: Result<T, Error>, _ reason: PasskeyAuthenticator.Refusal, _ label: String) {
        guard case .failure(let error) = result else { return check(false, label) }
        check(error as? PasskeyAuthenticator.Refusal == reason, label)
    }
    for host in ["evil.test", "google.com", "accounts.google.com.evil.test", "sites.google.com", ""] {
        refused(sign(host: host), .invalid, "never sign for \(host)")
    }
    for host in ["evil.test", google, "sites.google.com"] { refused(create(host: host), .invalid, "never make a passkey on \(host)") }
    for change in [["site": "evil.test"], ["op": "create"], ["challenge": ""], ["challenge": "\"}"], ["ids": 1]] as [[String: Any]] {
        refused(sign(change), .invalid, "refuse a malformed sign-in \(change)")
    }
    for change in [["site": "evil.test"], ["op": "get"], ["algorithms": [-257]], ["user": ""]] as [[String: Any]] {
        refused(create(change), .invalid, "refuse a malformed new passkey \(change)")
    }
    refused(sign(["ids": [Data([1]).base64URL]]), .missing, "leave a request for another passkey alone")
    refused(create(["ids": [passkey.id.base64URL]], existing: passkey), .exists, "don't add the same Mac twice")
    check(asked.isEmpty, "no prompt for refused requests")

    let suite = "me.pmdarrow.QuietVPN.PasskeyTests", store = UserDefaults(suiteName: suite)!
    check(Passkey.saved(store) == nil, "no passkey at first")
    passkey.save(store)
    check(Passkey.saved(store) == passkey, "keep the passkey")
    Passkey.delete(store)
    check(Passkey.saved(store) == nil, "remove the passkey")
    store.removePersistentDomain(forName: suite)

    for (raw, ok) in [("https://myaccount.google.com/signinoptions/passkeys", true), ("https://accounts.google.com/x", true),
                      ("https://accounts.google.ca/accounts/SetSID", true), ("https://accounts.google.co.uk/", false),
                      ("https://accounts.youtube.com/accounts/SetSID", true), ("http://myaccount.google.com/", false),
                      ("https://accounts.google.evil.test/", false), ("https://accounts.google.com.evil.test/", false),
                      ("https://user@accounts.google.com/", false), ("https://accounts.google.com:8443/", false),
                      ("https://google.com/", false), ("about:blank", false)] {
        check(PasskeySetup.allowed(URL(string: raw)) == ok, "setup page \(raw)")
    }
    testPasskeyPages(passkey, key: key, challenge: challenge)
}

// Pages use the browser's own API, inside the real hidden sign-in window.
private func testPasskeyPages(_ passkey: Passkey, key: P256.Signing.PublicKey, challenge: Data) {
    let profile = Data("# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@my-team.openvpn.com".utf8)
    let bytes = "Uint8Array.from([\(challenge.map(String.init).joined(separator: ","))])"
    let id = "Uint8Array.from([\(passkey.id.map(String.init).joined(separator: ","))])"
    let page = """
    <script>
    const text = b => btoa(String.fromCharCode(...new Uint8Array(b))).replace(/[+]/g, '-').replace(/[/]/g, '_').replace(/=+$/, '');
    navigator.credentials.get({ publicKey: { challenge: \(bytes), rpId: 'google.com', allowCredentials: [{ id: \(id), type: 'public-key' }] } })
      .then(c => { const r = c.response; document.title = JSON.stringify({ client: text(r.clientDataJSON), info: text(r.authenticatorData),
          signature: text(r.signature), id: c.id, json: c.toJSON().response.signature === text(r.signature),
          type: c instanceof PublicKeyCredential && r instanceof AuthenticatorAssertionResponse }) }, e => document.title = e.name);
    </script>
    """
    final class Case {
        var window: SignInWindow!, view: WKWebView!, calls = [String?]()
        init(_ start: String, _ profile: Data, _ page: String, _ passkey: Passkey?, _ confirm: @escaping (String) async throws -> LAContext?) {
            let login = Login(message: "OPEN_URL:" + start, profile: profile)!
            window = SignInWindow(login: login, store: .nonPersistent(), passkey: passkey,
                                  authenticator: PasskeyAuthenticator(access: .privateKeyUsage, confirm: confirm), item: nil) { [unowned self] view, url in
                self.view = view
                view.loadSimulatedRequest(URLRequest(url: url), responseHTML: page)
            }
            window.onApproval = { [unowned self] in calls.append($0) }
            window.load(visible: false)
        }
        var title: String { view.title ?? "" }
    }
    let path = "https://accounts.google.com/v3/signin/challenge/pk"
    let good = Case(path, profile, page, passkey) { _ in nil }
    let declined = Case(path, profile, page, passkey) { _ in throw LAError(.userCancel) }
    // Google sometimes wants the password first. Ask for the passkey instead. Like Google, the address changes
    // before the page does.
    let detour = Case("https://accounts.google.com/v3/signin/challenge/pwd", profile, """
        <body><div id=box><input type=password name=Passwd><button onclick="go('selection', list)">Try another way</button></div><script>
        const list = '<div data-challengetype=1>Enter your password</div><div data-challengetype=53 onclick="go(`pk`, ``); use()">Use your passkey</div>';
        const go = (path, html) => { history.pushState(null, '', '/v3/signin/challenge/' + path); setTimeout(() => document.getElementById('box').innerHTML = html, 800) };
        const use = () => navigator.credentials.get({ publicKey: { challenge: \(bytes), rpId: 'google.com', allowCredentials: [{ id: \(id), type: 'public-key' }] } })
          .then(() => document.title = 'signed', e => document.title = e.name);
        </script>
        """, passkey) { _ in nil }
    // Another trusted page must not reach the passkey, even by calling QuietVPN directly.
    let direct = "<script>const h = window.webkit?.messageHandlers?.passkey; h.postMessage({ op: 'get', site: 'google.com', challenge: 'AAAA', ids: [] })"
        + ".then(() => document.title = 'signed', () => document.title = 'refused')</script>"
    let other = Case("https://auth.openvpn.com/x", profile, direct, passkey) { _ in nil }
    let without = Case("https://auth.openvpn.com/x", profile,
                       "<script>document.title = window.webkit?.messageHandlers?.passkey ? 'present' : 'absent'</script>", nil) { _ in nil }
    wait { [good, declined, detour, other, without].allSatisfy { !$0.title.isEmpty } && declined.window.isVisible }
    let reply = (try? JSONSerialization.jsonObject(with: Data(good.title.utf8))) as? [String: Any] ?? [:]
    check(verified(reply, challenge: challenge, key: key), "a page gets a valid sign-in")
    check(reply["type"] as? Bool == true && reply["json"] as? Bool == true, "the reply looks like the browser's own")
    check(!good.window.isVisible && good.calls == ["Touch ID", nil], "using the passkey keeps the sign-in hidden")
    check(detour.title == "signed" && !detour.window.isVisible, "ask for the passkey when Google wants the password")
    check(declined.title == "NotAllowedError" && declined.window.isVisible, "declining shows the sign-in page")
    check(other.title == "refused" && other.calls.isEmpty, "other pages can't use the passkey")
    testPasskeySetupButtons()
    check(Login(message: "OPEN_URL:" + PasskeySetup.page.absoluteString, profile: profile) == nil, "the VPN sign-in never opens the settings page")
    check(without.title == "absent", "no passkey support until one is set up")
    for item in [good, declined, detour, other, without] { item.window.finish() }

    // With no way to answer, offer a choice instead of showing the page.
    let none = Case(path, profile, "<script>document.title = window.PublicKeyCredential ? 'present' : 'absent'</script>", nil) { _ in nil }
    var offers = 0
    none.window.onProofNeeded = { offers += 1 }
    wait { offers > 0 && !none.title.isEmpty }
    check(offers == 1 && !none.window.isVisible, "offer a choice instead of showing the page")
    check(none.title == "absent", "don't let Google ask for a passkey QuietVPN doesn't have")

    // Adding one, on Google's settings page.
    final class Handler: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            let body = message.body, host = message.secureHost ?? ""
            Task { @MainActor in
                do { replyHandler(try await PasskeyAuthenticator(access: .privateKeyUsage) { _ in nil }.create(body, host: host, existing: nil).1, nil) }
                catch { replyHandler(nil, "refused") }
            }
        }
    }
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.userContentController.addUserScript(PasskeyAuthenticator.script(host: Passkey.setupHost))
    config.userContentController.addScriptMessageHandler(Handler(), contentWorld: .page, name: "passkey")
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: config)
    view.loadSimulatedRequest(URLRequest(url: PasskeySetup.page), responseHTML: """
    <script>navigator.credentials.create({ publicKey: { challenge: \(bytes), rp: { id: 'google.com', name: 'Google' },
      user: { id: Uint8Array.from([1, 2]), name: 'a', displayName: 'a' }, pubKeyCredParams: [{ type: 'public-key', alg: -7 }] } })
      .then(async c => document.title = [c.type, c.response.getPublicKeyAlgorithm(), c.response.getAuthenticatorData().byteLength,
        await PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable(), await PublicKeyCredential.isConditionalMediationAvailable()].join(' '),
        e => document.title = e.name)</script>
    """)
    wait { !(view.title ?? "").isEmpty }
    check(view.title == "public-key -7 164 true true", "a page can add the passkey")
}

// Both buttons sit above Google's page, and Done waits for the passkey.
private func testPasskeySetupButtons() {
    let before = Set(NSApplication.shared.windows), setup = PasskeySetup(expected: nil)
    let content = NSApplication.shared.windows.first { !before.contains($0) }!.contentView!
    content.layoutSubtreeIfNeeded()
    func all(_ view: NSView) -> [NSView] { view is WKWebView ? [view] : [view] + view.subviews.flatMap(all) }
    let views = all(content), page = views.first { $0 is WKWebView }!
    func top(_ view: NSView) -> CGFloat { view.convert(view.bounds, to: content).minY }
    let back = views.first { ($0 as? NSButton)?.title == "Back" }!, done = views.first { ($0 as? NSButton)?.title == "Done" }!
    check(!back.isHidden && done.isHidden && top(back) >= page.frame.maxY && page.frame.minY == 0, "setup buttons above the page")
    withExtendedLifetime(setup) {}
}
