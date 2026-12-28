import AppKit
import WebKit

// CloudConnexa's sign-in page, run inside QuietVPN instead of the default browser. The web view keeps
// its own persistent session, so once you have signed in to Google here, later sign-ins usually finish
// by themselves while the window stays hidden. The window appears only when the page needs you.
final class SignInWindow: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler,
                          WKScriptMessageHandlerWithReply, NSWindowDelegate {
    // How long a hidden sign-in may sit on one page before QuietVPN shows it anyway. Each new page
    // restarts the wait, so a slow network doesn't bring up the window, up to a limit for the whole attempt.
    static let patience: TimeInterval = 12
    static let limit: TimeInterval = 60
    // CloudConnexa's last page reads its new login cookie only once, sometimes before WebKit has updated
    // it, and then waits forever. It normally connects within a second or two, so reload it once if it doesn't.
    static let stall: TimeInterval = 4
    // WKWebView is Safari's engine but leaves Safari's version out of its user agent.
    static let browser = "Version/26.0 Safari/605.1.15"

    // A blocked destination cancels the VPN attempt just like closing the window.
    var onReveal: (() -> Void)?
    var onCancel: ((TunnelIssue?) -> Void)?
    // What QuietVPN is waiting for you to approve, or nil once that's over.
    var onApproval: ((String?) -> Void)?
    // Google wants proof it's you and QuietVPN has no way to answer. Without this, the page is shown instead.
    var onProofNeeded: (() -> Void)?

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
    private let passkey: Passkey?
    private let authenticator: PasskeyAuthenticator
    private let presence = Presence()
    private var confirming = false
    private let item: OnePasswordItem?
    private let onePassword = OnePassword()
    private let readItem: ((OnePasswordItem) async throws -> GoogleCredentials)?
    private var credentials: GoogleCredentials?
    // Each step is answered once, so a rejected password is never sent again and again.
    private var answered = Set<String>()

    // The Google account you signed in with. Later sign-ins choose it from Google's account list.
    private static let accountKey = "signInAccount"
    private var account: String? {
        get { UserDefaults.standard.string(forKey: Self.accountKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.accountKey) }
    }
    static var remembered: String? { UserDefaults.standard.string(forKey: accountKey) }
    static func remember(_ account: String) { UserDefaults.standard.set(account, forKey: accountKey) }
    static func forget() { UserDefaults.standard.removeObject(forKey: accountKey) }

    // Tests replace the cookie store, the stall time, how Google is answered and how a page is opened.
    init(login: Login, store: WKWebsiteDataStore = .default(), stall: TimeInterval = SignInWindow.stall,
         passkey: Passkey? = GoogleMethod.current() == .passkey ? .saved() : nil, authenticator: PasskeyAuthenticator? = nil,
         item: OnePasswordItem? = .saved(), readItem: ((OnePasswordItem) async throws -> GoogleCredentials)? = nil,
         open: @escaping (WKWebView, URL) -> Void = { $0.load(URLRequest(url: $1)) }) {
        self.login = login
        self.stall = stall
        self.open = open
        self.passkey = passkey
        self.item = passkey == nil ? item : nil
        self.readItem = readItem
        self.authenticator = authenticator ?? PasskeyAuthenticator(confirm: presence.confirm)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.applicationNameForUserAgent = Self.browser
        config.userContentController.addUserScript(passkey == nil ? PasskeyAuthenticator.unsupported
                                                       : PasskeyAuthenticator.script(host: Login.googleHost))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 680), configuration: config)
        window = QuietWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        // macOS may refuse to bring a menu bar app forward while you use another app, so float the
        // window above other apps and open it on the current desktop, even over full-screen apps.
        window.level = .floating
        window.collectionBehavior = Self.spaces
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentView = webView
        window.delegate = self
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // A weak wrapper avoids a retain cycle through the content controller.
        webView.configuration.userContentController.add(WeakHandler(self), contentWorld: .defaultClient, name: "account")
        if passkey != nil {
            webView.configuration.userContentController.addScriptMessageHandler(WeakReplyHandler(self), contentWorld: .page, name: "passkey")
        }
        // Log each page the sign-in passes through, including in-page route changes.
        trail = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            guard let self, self.active, let url = webView.url else { return }
            guard login.trustedHost(url) != nil || Login.isGoogleRelay(url) else { self.block(url); return }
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

    var isVisible: Bool { window.isVisible && !transparent }

    // Google's page stops partway unless it's on screen. While QuietVPN answers for you, keep the window there
    // but fully transparent, letting clicks through and without taking the keyboard, until it needs you.
    private var transparent = false
    private static let spaces: NSWindow.CollectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

    private func setTransparent(_ on: Bool) {
        guard transparent != on else { return }
        transparent = on
        window.alphaValue = on ? 0 : 1
        window.ignoresMouseEvents = on
        // Follow you between desktops, or macOS counts the window as covered.
        window.collectionBehavior = on ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle] : Self.spaces
        if on { window.orderFrontRegardless() }
    }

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
        guard watch != nil, !confirming, !isVisible else { return }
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
        presence.cancel()
        onePassword.cancel()
        credentials = nil
        window.orderOut(nil)
        webView.stopLoading()
    }

    private func block(_ url: URL?) {
        guard active else { return }
        log.error("Blocked unexpected sign-in destination: \(Login.site(url))")
        finish()
        onCancel?(.untrustedLogin)
    }

    private func pageHost(_ url: URL?) -> String? {
        login.trustedHost(url) ?? (Login.isGoogleRelay(url) ? url?.host : nil)
    }

    private func displayHost(_ host: String) {
        window.title = "QuietVPN sign-in — \(host)"
        let width = NSWindow.minFrameWidth(withTitle: window.title, styleMask: window.styleMask)
        window.contentMinSize = NSSize(width: max(440, width), height: 320)
    }

    private func show(_ reason: String = "a sign-in was already showing") {
        stopTimers()
        guard active, !isVisible else { return }
        guard let host = pageHost(webView.url ?? login.url) else { block(webView.url); return }
        displayHost(host)
        log.notice("Showing the sign-in window because \(reason)")
        setTransparent(false)
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // Order it in even if the activation request was declined.
        window.orderFrontRegardless()
        onReveal?()
    }

    // Type the remembered account into Google's empty email box, once.
    static let enterAccount = """
    const email = document.querySelector('#identifierId'), next = document.querySelector('#identifierNext button');
    if (account && email && next && visible(email) && location.pathname.endsWith('/identifier')) {
      if (globalThis.quietvpnTyped) return 'waiting';
      if (email.value) return 'needs';
      globalThis.quietvpnTyped = true;
      email.value = account;
      email.dispatchEvent(new Event('input', { bubbles: true }));
      next.click();
      return 'typed';
    }
    """

    // Pick the remembered account from Google's list, or the only account listed. Report "needs"
    // when the page asks for an email, password, verification code or a different account.
    // Google sometimes shows the account with only a Next button ("Verify it's you"). Press it, and
    // "needs" follows if the next step wants a password or code. If anything looks different, leave
    // the page alone and the window appears after the usual wait. An early click can be lost while
    // the page is still starting, so allow a few.
    // With a passkey or 1Password, Google's next steps are answered too. A passkey is asked for on
    // a page of its own. If this session has lost the account, type the remembered one into the email box.
    static let inspect = """
      if (location.origin !== 'https://\(Login.googleHost)') return 'waiting';
      // Passwords, codes and phone prompts. Go by the address, since the page may not be drawn while it is hidden.
      if (location.pathname.includes('/challenge/')) {
        if (!method) return 'needs';
        // Google may suggest something else first, so ask it for the passkey, or the code 1Password has.
        const passkey = method === 'passkey', step = location.pathname.split('/challenge/')[1];
        if (passkey && step === 'pk') return 'waiting';
        if (passkey && step.startsWith('pk/') && step !== 'pk/presend') return 'needs';
        if (!passkey && step === 'pwd') return document.querySelector('input[name=Passwd]') ? 'password' : 'waiting';
        if (!passkey && step === 'totp') return document.querySelector('input[name=totpPin], #totpPin') ? 'code' : 'waiting';
        // The address changes before the page does. Until then these are the last step's buttons, so wait.
        const drawn = e => e.offsetWidth > 0;
        const last = step === 'pwd' ? '#identifierId' : 'input[name=Passwd], #identifierId';
        if ([...document.querySelectorAll(last)].some(drawn)) return 'waiting';
        const tried = globalThis.quietvpnTried ??= {};
        // The next page's choices can take a moment to arrive, and a click can be lost while they do.
        const now = tried[step] ??= { checks: 0, clicks: 0, last: 0 };
        if (++now.checks > 16) return 'needs';
        if (now.clicks >= 3 || Date.now() - now.last < 2000) return 'waiting';
        const choice = step === 'selection' ? [...document.querySelectorAll(`[data-challengetype="${passkey ? 53 : 6}"]`)].find(drawn)
          : [...document.querySelectorAll('button')].filter(e => drawn(e) && e.textContent.trim().toLowerCase()
            === (passkey && step === 'pk/presend' ? 'continue' : 'try another way')).pop();
        if (!choice) return 'waiting';
        now.clicks++;
        now.last = Date.now();
        choice.click();
        return 'another way';
      }
      const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
      if (method) {
        \(enterAccount)
      }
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
        guard active, watch != nil, !confirming, login.trustedHost(webView.url) == Login.googleHost else { return }
        if passkey != nil || item != nil { setTransparent(true) }
        // Check again inside the isolated script in case the document changed after this call.
        webView.callAsyncJavaScript(Self.inspect, arguments: ["account": account ?? "", "method": passkey != nil ? "passkey" : item != nil ? "1password" : ""],
                                    in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.active, self.watch != nil, !self.confirming,
                  self.login.trustedHost(self.webView.url) == Login.googleHost,
                  case .success(let value) = result else { return }
            switch value as? String {
            case "needs":
                if self.passkey == nil, self.item == nil, let offer = self.onProofNeeded {
                    log.notice("Google asked for proof; offering ways to answer it")
                    self.finish()
                    offer()
                } else { self.show("the page asks for input") }
            case "password", "code": self.answer(value as? String ?? "")
            case "another way": log.notice("Google suggested another way to sign in; asking to use the \(self.passkey != nil ? "passkey" : "2FA code")")
            case "typed": log.notice("Google asked for the account; using the remembered one")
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
        if login.trustedHost(url) != nil || (mainFrame == true && Login.isGoogleRelay(url)) { return .allow }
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
        guard active, let url = webView.url, login.trustedHost(url) != nil || Login.isGoogleRelay(url) else {
            block(webView.url)
            return
        }
        log.notice("Sign-in redirect: \(Self.place(url))")
    }

    // Keep the title tied to the document on screen while the next page loads.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard active, let host = pageHost(webView.url) else { block(webView.url); return }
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

    // Google asked for the passkey. Leave the page hidden while you answer, and show it if you don't.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard active, !confirming, let passkey, message.webView === webView, let host = message.secureHost,
              host == Login.googleHost, login.trustedHost(webView.url) == host else { replyHandler(nil, "refused"); return }
        log.notice("Google asked for the passkey")
        confirming = true
        reveal?.invalidate()
        onApproval?("Touch ID")
        let body = message.body
        Task { @MainActor in
            var failure: String?
            do {
                let reply = try await authenticator.sign(body, host: host, with: passkey)
                log.notice("Signed in to Google with the passkey")
                replyHandler(reply, nil)
            } catch {
                failure = PasskeyAuthenticator.reason(error)
                replyHandler(nil, "refused")
            }
            confirming = false
            guard active else { return }
            onApproval?(nil)
            if let failure {
                show("the passkey wasn't used: \(failure)")
            } else {
                // Your time at the prompt doesn't count toward the limit.
                started = Date()
                wait()
            }
        }
    }

    // Puts the password or code into Google's page and moves on. It checks the page again first, since
    // the page may have changed while you were approving, and never answers for a different account.
    static let fill = """
      if (location.origin !== 'https://\(Login.googleHost)' || !location.pathname.endsWith('/challenge/' + step)) return 'the page changed';
      if (![...document.querySelectorAll('div, span')].some(e => e.textContent.trim().toLowerCase() === account)) return 'the page shows another account';
      const field = document.querySelector(step === 'pwd' ? 'input[name=Passwd]' : 'input[name=totpPin], #totpPin');
      const next = document.querySelector(step === 'pwd' ? '#passwordNext button' : '#totpNext button');
      if (!field || !next || field.value) return 'the page looks different';
      field.value = secret;
      field.dispatchEvent(new Event('input', { bubbles: true }));
      next.click();
      return 'done';
    """

    // Google wants the password or 2FA code, and 1Password has both.
    private func answer(_ kind: String) {
        guard let item, !confirming, !answered.contains(kind) else { return }
        answered.insert(kind)
        confirming = true
        reveal?.invalidate()
        Task { @MainActor in
            var failure: String?
            do {
                if credentials == nil || (kind == "code" && credentials?.codeIsFresh != true) {
                    log.notice("Asking 1Password for the Google \(kind)")
                    onApproval?("1Password")
                    while Presence.screenLocked && active { try await Task.sleep(for: .milliseconds(500)) }
                    credentials = active ? try await (readItem ?? onePassword.read)(item) : nil
                }
                if active, let credentials {
                    guard credentials.account == account else { throw OnePassword.Problem.failed }
                    guard let secret = kind == "code" ? credentials.code : credentials.password else { throw OnePassword.Problem.noCode }
                    let result = try await webView.callAsyncJavaScript(Self.fill, arguments: [
                        "step": kind == "code" ? "totp" : "pwd", "account": credentials.account, "secret": secret,
                    ], in: nil, contentWorld: .defaultClient) as? String
                    if result == "done" { log.notice("Gave Google the \(kind) from 1Password") }
                    else { failure = result ?? "the page didn't answer" }
                }
            } catch { failure = (error as? OnePassword.Problem ?? .failed).description }
            confirming = false
            guard active else { return }
            onApproval?(nil)
            if let failure {
                show("the \(kind) from 1Password wasn't used: \(failure)")
            } else {
                started = Date()
                wait()
            }
        }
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

// Never takes the keyboard while it's transparent, so nothing you type can go to a window you can't see.
private final class QuietWindow: NSWindow {
    override var canBecomeKey: Bool { alphaValue > 0 }
    override var canBecomeMain: Bool { alphaValue > 0 }
}

// WKUserContentController keeps its handlers strongly.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
