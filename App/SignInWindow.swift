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

    // Called when the window appears, and when you close it to cancel the sign-in.
    var onReveal: (() -> Void)?
    var onHide: (() -> Void)?

    private let webView: WKWebView
    private let window: NSWindow
    private var reveal: Timer?
    private var started = Date()
    private var watch: Timer?
    private var trail: NSKeyValueObservation?

    // The Google account you signed in with. Later sign-ins choose it from Google's account list.
    private static let accountKey = "signInAccount"
    private var account: String? {
        get { UserDefaults.standard.string(forKey: Self.accountKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.accountKey) }
    }

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // WKWebView is Safari's engine but leaves Safari's version out of its user agent.
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        // Note the account you choose or type on Google's pages.
        let recorder = WKUserScript(source: Self.recordAccount, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(recorder)
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: config)
        window = NSWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Sign in to VPN"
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
        webView.configuration.userContentController.add(WeakHandler(self), name: "account")
        // Log each page the sign-in passes through, including in-page route changes.
        trail = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            guard let url = webView.url, url.scheme != "about" else { return }
            log.notice("Sign-in page: \(Self.place(url), privacy: .public)")
            self?.wait()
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
    func load(_ url: URL, visible: Bool) {
        stopTimers()
        log.notice("Sign-in started\(visible || self.isVisible ? "" : " (hidden)", privacy: .public)")
        // Which CloudConnexa sign-in cookies exist, by name only, to tell an expired login from a partial one.
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let names = cookies.filter { $0.domain.hasSuffix("openvpn.com") && $0.name.hasSuffix("_token") }
                .map { "\($0.domain) \($0.name)" }.sorted()
            log.notice("CloudConnexa cookies: \(names.isEmpty ? "none" : names.joined(separator: ", "), privacy: .public)")
        }
        webView.load(URLRequest(url: url))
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
            self?.show("it is taking too long")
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
        stopTimers()
        window.orderOut(nil)
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func show(_ reason: String = "a sign-in was already showing") {
        stopTimers()
        guard !window.isVisible else { return }
        log.notice("Showing the sign-in window because \(reason, privacy: .public)")
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // Order it in even if the activation request was declined.
        window.orderFrontRegardless()
        onReveal?()
    }

    // Pick the remembered account from Google's list, or the only account listed. Report "needs"
    // when the page asks for an email, password, verification code or a different account.
    private static let inspect = """
    (account => {
      const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
      const choices = [...document.querySelectorAll('[data-identifier]')].filter(visible);
      if (choices.length) {
        const pick = choices.find(e => (e.getAttribute('data-identifier') || '').toLowerCase() === account)
          || (!account && choices.length === 1 ? choices[0] : null);
        if (!pick) return 'needs';
        if (!pick.dataset.quietvpnPicked) { pick.dataset.quietvpnPicked = '1'; pick.click(); }
        return 'picked';
      }
      // Google's email box is a text field marked autocomplete="username webauthn", so match words.
      const fields = 'input[type=password], input[type=email], input[type=tel], input[name=identifier], ' +
        'input[autocomplete~=username], input[autocomplete~=current-password], ' +
        'input[autocomplete~="one-time-code"], [data-challengetype]';
      return [...document.querySelectorAll(fields)].some(visible) ? 'needs' : 'waiting';
    })
    """

    private static let recordAccount = """
    (() => {
      if (location.hostname !== 'accounts.google.com') return;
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
        guard !window.isVisible else { return stopTimers() }
        let account = (self.account ?? "").lowercased()
        let literal = String(decoding: (try? JSONSerialization.data(withJSONObject: [account])) ?? Data("[\"\"]".utf8), as: UTF8.self)
        webView.evaluateJavaScript("\(Self.inspect)(\(literal)[0])") { [weak self] result, _ in
            if result as? String == "needs" { self?.show("the page asks for input") }
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if let url = webView.url { log.notice("Sign-in redirect: \(Self.place(url), privacy: .public)") }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        log.error("Sign-in page failed: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        log.error("Sign-in page failed to load: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if watch != nil { check() }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.host == "accounts.google.com",
              let value = message.body as? String else { return }
        guard let email = Login.email(value) else { return }
        account = email
    }

    // Keep pop-ups such as account pickers in the same view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            log.notice("Sign-in pop-up kept in the window: \(Self.place(url), privacy: .public)")
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // Closing the window cancels the sign-in. The app disconnects through onHide.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        onHide?()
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
