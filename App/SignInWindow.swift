import AppKit
import WebKit

// CloudConnexa's sign-in page, run inside QuietVPN instead of the default browser. The web view keeps
// its own persistent session, so once you have signed in to Google here, later sign-ins usually finish
// by themselves while the window stays hidden. The window appears only when the page needs you.
final class SignInWindow: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NSWindowDelegate {
    // How long a hidden sign-in may sit on one page before QuietVPN shows it anyway. Each new page
    // restarts the wait, so a slow network doesn't bring up the window, up to a limit for the whole attempt.
    static let patience: TimeInterval = 12
    static let limit: TimeInterval = 60
    // CloudConnexa's last page reads its new login cookie only once, sometimes before WebKit has updated
    // it, and then waits forever. It normally connects within a second or two, so reload it once if it doesn't.
    static let stall: TimeInterval = 4

    // A blocked destination cancels the VPN attempt just like closing the window.
    var onReveal: (() -> Void)?
    var onCancel: ((TunnelIssue?) -> Void)?

    private let login: Login
    private var active = true
    private let webView: WKWebView
    private let window: NSWindow
    private var reveal: Timer?
    private var started = Date()
    private var watch: Timer?
    private var trail: NSKeyValueObservation?
    private let stall: TimeInterval
    private let open: (WKWebView, URL) -> Void
    private var stalled: Timer?
    private var reloaded = false
    // Why the script left Google's "Verify it's you" page alone, for the log.
    private var unclear: String?

    // The Google account you signed in with. Later sign-ins choose it from Google's account list.
    private static let accountKey = "signInAccount"
    private var account: String? {
        get { UserDefaults.standard.string(forKey: Self.accountKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.accountKey) }
    }

    // Tests replace the cookie store, the stall time and how a page is opened.
    init(login: Login, store: WKWebsiteDataStore = .default(), stall: TimeInterval = SignInWindow.stall,
         open: @escaping (WKWebView, URL) -> Void = { $0.load(URLRequest(url: $1)) }) {
        self.login = login
        self.stall = stall
        self.open = open
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        // WKWebView is Safari's engine but leaves Safari's version out of its user agent.
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: config)
        window = NSWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        // macOS may refuse to bring a menu bar app forward while you use another app, so float the
        // window above other apps and open it on the current desktop, even over full-screen apps.
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = webView
        window.delegate = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // A weak wrapper avoids a retain cycle through the content controller.
        webView.configuration.userContentController.add(WeakHandler(self), contentWorld: .defaultClient, name: "account")
        // Log each page the sign-in passes through, including in-page route changes.
        trail = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            guard let self, self.active, let url = webView.url else { return }
            guard login.trustedHost(url) != nil else { self.block(url); return }
            log.notice("Sign-in page: \(Self.place(url))")
            self.stalled?.invalidate()
            self.unclear = nil
            self.wait()
        }
    }

    // Site, path and parameter names only. Never parameter values, and hide path parts that look like tokens.
    static func place(_ url: URL) -> String {
        let path = url.path.split(separator: "/").map { $0.count > 24 ? "…" : String($0) }.joined(separator: "/")
        let names = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
        return (url.host ?? "?") + "/" + path + (names.isEmpty ? "" : " ?" + names.joined(separator: "&"))
    }

    var isVisible: Bool { window.isVisible }

    // Start a sign-in. Hidden attempts show the window if the page asks for input or takes too long.
    func load(visible: Bool) {
        guard active else { return }
        log.notice("Sign-in started\(visible || self.isVisible ? "" : " (hidden)")")
        // Which CloudConnexa sign-in cookies exist, by name only, to tell an expired login from a partial one.
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let names = cookies.filter { $0.domain.hasSuffix("openvpn.com") && $0.name.hasSuffix("_token") }
                .map { "\($0.domain) \($0.name)" }.sorted()
            log.notice("CloudConnexa cookies: \(names.isEmpty ? "none" : names.joined(separator: ", "))")
        }
        open(webView, login.url)
        if visible || isVisible {
            show()
        } else {
            started = Date()
            // Google moves between steps without loading new pages, so keep checking the page.
            watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.check() }
            wait()
        }
    }

    // Restart the wait for a hidden sign-in that is still moving between pages.
    private func wait() {
        guard watch != nil, !window.isVisible else { return }
        let left = Self.limit - Date().timeIntervalSince(started)
        reveal?.invalidate()
        reveal = Timer.scheduledTimer(withTimeInterval: max(0, min(Self.patience, left)), repeats: false) { [weak self] _ in
            self?.show("it is taking too long" + (self?.unclear.map { " (\($0))" } ?? ""))
        }
    }

    // The connect page has loaded. If the VPN hasn't connected soon after, open the sign-in link again.
    private func watchForStall() {
        stalled?.invalidate()
        guard active, !reloaded, login.isConnectPage(webView.url) else { return }
        stalled = Timer.scheduledTimer(withTimeInterval: stall, repeats: false) { [weak self] _ in
            guard let self, self.active, !self.reloaded, self.login.isConnectPage(self.webView.url) else { return }
            self.reloaded = true
            log.notice("The sign-in finished but the VPN didn't connect; reloading the page once")
            self.open(self.webView, self.login.url)
            self.wait()
        }
    }

    private func stopTimers() {
        reveal?.invalidate()
        reveal = nil
        watch?.invalidate()
        watch = nil
    }

    // The tunnel connected or the attempt ended. Leave the Google session for next time.
    func finish() {
        guard active else { return }
        active = false
        trail = nil
        stalled?.invalidate()
        stopTimers()
        window.orderOut(nil)
        webView.stopLoading()
    }

    private func block(_ url: URL?) {
        guard active else { return }
        log.error("Blocked unexpected sign-in destination: \(Login.site(url))")
        finish()
        onCancel?(.untrustedLogin)
    }

    private func displayHost(_ host: String) {
        window.title = "Sign in to VPN — \(host)"
        let width = NSWindow.minFrameWidth(withTitle: window.title, styleMask: window.styleMask)
        window.contentMinSize = NSSize(width: max(440, width), height: 320)
    }

    private func show(_ reason: String = "a sign-in was already showing") {
        stopTimers()
        guard active, !window.isVisible else { return }
        guard let host = login.trustedHost(webView.url ?? login.url) else { block(webView.url); return }
        displayHost(host)
        log.notice("Showing the sign-in window because \(reason)")
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // Order it in even if the activation request was declined.
        window.orderFrontRegardless()
        onReveal?()
    }

    // Pick the remembered account from Google's list, or the only account listed. Report "needs"
    // when the page asks for an email, password, verification code or a different account.
    // Google sometimes shows the account with only a Next button ("Verify it's you"). Press it, and
    // "needs" follows if the next step wants a password or code. If anything looks different, leave
    // the page alone and the window appears after the usual wait. An early click can be lost while
    // the page is still starting, so allow a few.
    static let inspect = """
      if (location.origin !== 'https://\(Login.googleHost)') return 'waiting';
      const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
      // Google's email box is a text field marked autocomplete="username webauthn", so match words.
      const fields = 'input[type=password], input[type=email], input[type=tel], input[name=identifier], ' +
        'input[autocomplete~=username], input[autocomplete~=current-password], ' +
        'input[autocomplete~="one-time-code"], [data-challengetype]';
      const asks = [...document.querySelectorAll(fields)].some(visible);
      if (!asks && location.pathname.endsWith('/confirmidentifier')) {
        const shown = !!account && [...document.querySelectorAll('div, span')].some(e => visible(e) &&
          e.textContent.trim().toLowerCase() === account);
        // Google's loading overlay takes up space but is invisible, and it has a button of its own.
        const buttons = [...document.querySelectorAll('button, [role=button]')].filter(e => visible(e) && !e.disabled &&
          e.checkVisibility({ visibilityProperty: true, opacityProperty: true }) && !e.closest('[aria-hidden=true]'));
        if (!shown || buttons.length !== 1) return `unclear: account ${shown ? 'shown' : 'not shown'}, buttons ${buttons.length}`;
        const next = globalThis.quietvpnNext ??= { clicks: 0, last: 0 };
        if (next.clicks >= 3 || Date.now() - next.last < 2000) return 'waiting';
        next.clicks++;
        next.last = Date.now();
        buttons[0].click();
        return 'continued';
      }
      const choices = [...document.querySelectorAll('[data-identifier]')].filter(visible);
      if (choices.length) {
        const pick = choices.find(e => (e.getAttribute('data-identifier') || '').toLowerCase() === account)
          || (!account && choices.length === 1 ? choices[0] : null);
        if (!pick) return 'needs';
        if (!pick.dataset.quietvpnPicked) { pick.dataset.quietvpnPicked = '1'; pick.click(); }
        return 'picked';
      }
      return asks ? 'needs' : 'waiting';
    """

    static let recordAccount = """
    (() => {
      if (location.origin !== 'https://\(Login.googleHost)') return;
      const send = value => value && window.webkit.messageHandlers.account.postMessage(String(value));
      document.addEventListener('click', e => {
        const choice = e.target.closest && e.target.closest('[data-identifier]');
        if (choice) send(choice.getAttribute('data-identifier'));
      }, true);
      // Google's email box is a text field named identifier, marked autocomplete="username webauthn".
      // Record as you type as well as on change, since Enter can move on before a change event.
      const email = 'input[type=email], input[name=identifier], input[autocomplete~=username]';
      for (const type of ['input', 'change']) {
        document.addEventListener(type, e => {
          if (e.target.matches && e.target.matches(email)) send(e.target.value);
        }, true);
      }
    })();
    """

    private func check() {
        guard active, watch != nil, login.trustedHost(webView.url) == Login.googleHost else { return }
        // Check again inside the isolated script in case the document changed after this call.
        webView.callAsyncJavaScript(Self.inspect, arguments: ["account": account ?? ""],
                                    in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.active, self.watch != nil,
                  self.login.trustedHost(self.webView.url) == Login.googleHost,
                  case .success(let value) = result else { return }
            switch value as? String {
            case "needs": self.show("the page asks for input")
            case "continued": log.notice("Google asked to confirm the remembered account; continuing")
            case let answer?: self.unclear = answer.hasPrefix("unclear") ? answer : nil
            default: break
            }
        }
    }

    // WebKit also asks about embedded frames, including empty documents.
    // Reject their loads independently. A nil target is a pop-up.
    enum Navigation { case allow, blockFrame, blockSignIn }

    static func navigation(_ url: URL?, mainFrame: Bool?, login: Login) -> Navigation {
        if login.trustedHost(url) != nil { return .allow }
        return mainFrame == false ? .blockFrame : .blockSignIn
    }

    private func allow(_ url: URL?, mainFrame: Bool?) -> Bool {
        guard active else { return false }
        switch Self.navigation(url, mainFrame: mainFrame, login: login) {
        case .allow: return true
        case .blockFrame:
            log.notice("Blocked embedded sign-in frame: \(Login.site(url))")
        case .blockSignIn:
            block(url)
        }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(allow(action.request.url, mainFrame: action.targetFrame?.isMainFrame) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(allow(response.response.url, mainFrame: response.isForMainFrame) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard active, let url = webView.url, login.trustedHost(url) != nil else { block(webView.url); return }
        log.notice("Sign-in redirect: \(Self.place(url))")
    }

    // Keep the title tied to the document on screen while the next page loads.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard active, let host = login.trustedHost(webView.url) else { block(webView.url); return }
        displayHost(host)
        if host == Login.googleHost {
            webView.evaluateJavaScript(Self.recordAccount, in: nil, in: .defaultClient)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard active else { return }
        log.error("Sign-in page failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard active else { return }
        log.error("Sign-in page failed to load: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if watch != nil { check() }
        watchForStall()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard active, message.webView === webView, message.frameInfo.isMainFrame,
              origin.protocol == "https", origin.host == Login.googleHost, origin.port == 0 || origin.port == 443,
              login.trustedHost(webView.url) == Login.googleHost,
              let value = message.body as? String else { return }
        guard let email = Login.email(value) else { return }
        account = email
    }

    // Keep pop-ups such as account pickers in the same view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard active, let url = navigationAction.request.url, login.trustedHost(url) != nil else {
            block(navigationAction.request.url)
            return nil
        }
        log.notice("Sign-in pop-up kept in the window: \(Self.place(url))")
        webView.load(navigationAction.request)
        return nil
    }

    // Closing the window cancels the sign-in.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard active else { return false }
        finish()
        onCancel?(nil)
        return false
    }
}

// WKUserContentController keeps its handlers strongly.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
