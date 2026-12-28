import AppKit
import WebKit

// Google's passkey settings in a window, for adding QuietVPN's passkey once. You sign in here by hand.
// It uses a throwaway session, so it doesn't change the one QuietVPN signs in to the VPN with.
final class PasskeySetup: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler,
                          WKScriptMessageHandlerWithReply, NSWindowDelegate {
    static let page = URL(string: "https://\(Passkey.setupHost)/signinoptions/passkeys")!

    // Whether a passkey was made.
    var onClose: ((Bool) -> Void)?
    private let presence = Presence()
    private let webView: WKWebView
    private let window: NSWindow
    private let expected: String?
    private var account: String?
    private var busy = false
    private var made = false
    private let hint = NSTextField(labelWithString: "")
    private let back = NSButton(title: "Back", target: nil, action: nil)
    private let done = NSButton(title: "Done", target: nil, action: nil)
    private var typing: Timer?

    // `expected` is the account to fill in for you, from an earlier sign-in or the VPN profile.
    init(expected: String?, store: WKWebsiteDataStore = .nonPersistent()) {
        self.expected = expected
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.applicationNameForUserAgent = SignInWindow.browser
        config.userContentController.addUserScript(PasskeyAuthenticator.script(host: Passkey.setupHost))
        config.userContentController.addUserScript(PasskeyAuthenticator.unsupported)
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 560, height: 740), configuration: config)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 800), styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "QuietVPN"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.delegate = self
        layOut()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        config.userContentController.addScriptMessageHandler(WeakReplyHandler(self), contentWorld: .page, name: "passkey")
        webView.configuration.userContentController.add(WeakHandler(self), contentWorld: .defaultClient, name: "account")
    }

    // Google's page doesn't say who wants the sign-in, so QuietVPN introduces itself above it. The buttons are
    // up here too, since below the page they look like part of it.
    private func layOut() {
        let pair = AccountLink(size: 32)
        let title = NSTextField(labelWithString: "Set up a passkey for QuietVPN")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        hint.stringValue = "Sign in to Google, then press Create a passkey."
        hint.textColor = .secondaryLabelColor
        let text = NSStackView(views: [title, hint])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for button in [back, done] {
            button.bezelStyle = .push
            button.target = window
            button.action = #selector(NSWindow.performClose(_:))
        }
        back.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: nil)
        back.imagePosition = .imageLeading
        // There's nothing to finish until Google has the passkey.
        done.isHidden = true
        let header = NSStackView(views: [back, pair, text, NSView(), done])
        header.spacing = 14
        header.setCustomSpacing(18, after: back)
        for button in [back, done] { button.setContentCompressionResistancePriority(.required, for: .horizontal) }
        let line = NSBox()
        let content = NSView()
        line.boxType = .separator
        for view in [header, line, webView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        for view in [line, webView] {
            view.leadingAnchor.constraint(equalTo: content.leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: content.trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            line.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            webView.topAnchor.constraint(equalTo: line.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        window.contentMinSize = NSSize(width: 540, height: 400)
    }

    private func finish() {
        hint.stringValue = "Press Done once Google says it was created."
        back.isHidden = true
        done.isHidden = false
        done.keyEquivalent = "\r"
    }

    func show() {
        if !window.isVisible {
            log.notice("Passkey setup opened")
            webView.load(URLRequest(url: Self.page))
            window.center()
            // Google moves between steps without loading new pages, so check for its email box a few times.
            var checks = 0
            typing = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
                checks += 1
                if checks > 40 { timer.invalidate() }
                self?.enterAccount()
            }
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    // Save you typing the account QuietVPN already knows.
    private func enterAccount() {
        guard let account = expected, webView.url?.host == Login.googleHost else { return }
        webView.callAsyncJavaScript("""
          if (location.origin !== 'https://\(Login.googleHost)') return null;
          const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
          \(SignInWindow.enterAccount)
          return null;
        """, arguments: ["account": account], in: nil, in: .defaultClient) { [weak self] result in
            // Once is enough: if you come back to choose another account, leave it to you.
            if case .success(let value) = result, value is String { self?.typing?.invalidate() }
        }
    }

    // Signing in also passes through Google's own country and YouTube sites.
    static func allowed(_ url: URL?, allowRelay: Bool = true) -> Bool {
        guard let host = Login.httpsHost(url) else { return false }
        return host == Passkey.setupHost || host == Login.googleHost || (allowRelay && Login.isGoogleRelay(url))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Embedded frames can't reach the passkey, so leave them to the page.
        let main = action.targetFrame?.isMainFrame
        let ok = main == false || Self.allowed(action.request.url, allowRelay: main == true)
        if !ok { log.notice("Blocked unexpected passkey setup destination") }
        decisionHandler(ok ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let ok = !response.isForMainFrame || Self.allowed(response.response.url)
        if !ok { log.notice("Blocked unexpected passkey setup response") }
        decisionHandler(ok ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        window.title = "QuietVPN — \(webView.url?.host ?? "")"
        if webView.url?.host == Login.googleHost {
            webView.evaluateJavaScript(SignInWindow.recordAccount, in: nil, in: .defaultClient)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if Self.allowed(action.request.url, allowRelay: false) { webView.load(action.request) }
        return nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.secureHost == Login.googleHost, let value = message.body as? String else { return }
        account = Login.email(value) ?? account
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard !busy, let host = message.secureHost else { replyHandler(nil, "refused"); return }
        busy = true
        let body = message.body
        // Google offers to try the passkey once it's made.
        let trying = (body as? [String: Any])?["op"] as? String == "get"
        Task { @MainActor in
            defer { busy = false }
            do {
                let authenticator = PasskeyAuthenticator(confirm: presence.confirm)
                if trying {
                    guard host == Passkey.setupHost, let passkey = Passkey.saved() else { throw PasskeyAuthenticator.Refusal.missing }
                    replyHandler(try await authenticator.sign(body, host: host, with: passkey), nil)
                    log.notice("Tried the passkey on Google's settings page")
                    return
                }
                let (passkey, reply) = try await authenticator.create(body, host: host, existing: .saved())
                passkey.save()
                GoogleMethod.passkey.use()
                if let account { SignInWindow.remember(account) }
                log.notice("Made a passkey for Google")
                made = true
                finish()
                replyHandler(reply, nil)
            } catch {
                log.notice("Didn't \(trying ? "try the" : "make a") passkey: \(PasskeyAuthenticator.reason(error))")
                replyHandler(nil, error as? PasskeyAuthenticator.Refusal == .exists ? "exists" : "refused")
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        presence.cancel()
        typing?.invalidate()
        webView.stopLoading()
        onClose?(made)
    }
}
