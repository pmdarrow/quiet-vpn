import AppKit
import Network
import ServiceManagement

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var session: Session?
    private var stopping = false
    private var hasProfile = false
    private var enabled = true
    private var message = "No profile chosen"
    private var signInWindow: SignInWindow?
    private var stopIssue: TunnelIssue?
    private var retry: Timer?
    private var backoff = Reconnect()
    // Sign-in attempts since the last connection; expired sessions get a few fresh tries.
    private var logins = 0
    private var asleep = false
    private let monitor = NWPathMonitor()
    private var transport: String?
    // The monitor's first report is the network at launch, not a change.
    private var pathKnown = false
    private var connected = false
    private var connectedSince: Date?
    private var clock: Timer?
    private let domainsWindow = DomainsWindow()
    private var signInChoice: SignInChoice?
    private var passkeySetup: PasskeySetup?
    // Google wanted proof, so connect once you've chosen how to answer.
    private var connectAfterChoice = false
    // You chose Sign In Manually, so show Google's page this time. The next sign-in offers the choice again.
    private var choicePostponed = false
    private var animation: Timer?
    private var phase: CGFloat = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = Bundle.main.infoDictionary
        log.notice("QuietVPN \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) started")
        NSApp.applicationIconImage = Icon.application
        domainsWindow.onSave = { [weak self] in self?.saveDomains($0) }
        item.menu = menu
        menu.delegate = self
        monitor.pathUpdateHandler = { [weak self] path in self?.pathChanged(path) }
        monitor.start(queue: .main)
        let notifications = NSWorkspace.shared.notificationCenter
        notifications.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        notifications.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        Settings.register()
        applyRunAtStartup()
        hasProfile = Profile.read() != nil
        if !hasProfile { show("Choose a VPN profile") }
        else if Settings.autoConnect() { start() }
        else {
            enabled = false
            show("Disconnected")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Quitting closes these windows too, but that isn't a choice to sign in by hand.
        signInChoice?.onChoose = nil
        passkeySetup?.onClose = nil
        monitor.cancel()
        disconnect()
    }

    private func pathChanged(_ path: NWPath) {
        // Ignore utun and DNS-only changes, including our own new supplemental resolvers.
        let physical: [NWInterface.InterfaceType] = [.wifi, .wiredEthernet, .cellular]
        let next = path.status == .satisfied ? path.availableInterfaces.first {
            physical.contains($0.type) && path.usesInterfaceType($0.type)
        }?.name : nil
        let previous = transport
        transport = next
        guard pathKnown else {
            pathKnown = true
            log.notice("Network at launch: \(next ?? "none")")
            return
        }
        if next != previous { log.notice("Network: \(previous ?? "none") → \(next ?? "none")") }
        guard enabled, !asleep, !stopping, let next, next != previous else { return }
        if retry != nil { start() }
        // Also cut short Core's wait between attempts when a network appears mid-reconnect,
        // but leave a sign-in in progress alone.
        else if session != nil && signInWindow == nil {
            log.notice("Network changed; reconnecting now")
            session?.reconnect()
        }
    }

    @objc private func sleep() {
        log.notice("Mac is going to sleep")
        asleep = true
        session?.sleep()
    }

    @objc private func wake() {
        log.notice("Mac woke up")
        asleep = false
        if let session { session.wake() }
        else if enabled && hasProfile { start() }
    }

    // One shape for every state: filled only while connected, outlined otherwise.
    // Busy states animate the wave until the next status replaces them.
    private func show(_ text: String, connected: Bool = false, busy: Bool = false) {
        if text != message { log.notice("Status: \(text)") }
        message = text
        item.button?.toolTip = "QuietVPN — " + text
        item.button?.image = Icon.menuBar(connected: connected, description: text)
        animate(busy && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if connected { connectedSince = connectedSince ?? Date() } else { connectedSince = nil }
        if let row = menu.items.first { setStatus(row) }
    }

    // While connected, the status row counts up the connection time.
    private var statusLine: String {
        connectedSince.map { Uptime.text(since: $0) } ?? message
    }

    // Monospaced digits keep the row from shifting as the time ticks.
    private func setStatus(_ row: NSMenuItem) {
        row.attributedTitle = NSAttributedString(string: statusLine, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: NSColor.disabledControlTextColor,
        ])
    }

    // Tick the status row once a second, only while the menu is open.
    func menuWillOpen(_ menu: NSMenu) {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, self.connectedSince != nil, let row = menu.items.first else { return }
            self.setStatus(row)
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    func menuDidClose(_ menu: NSMenu) {
        clock?.invalidate()
        clock = nil
    }

    // The wave flows through one cycle every 1.2 seconds, redrawn 15 times a second.
    private func animate(_ on: Bool) {
        guard on else {
            animation?.invalidate()
            animation = nil
            phase = 0
            return
        }
        guard animation == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.phase = (self.phase - 2 * .pi / 18).truncatingRemainder(dividingBy: 2 * .pi)
            self.item.button?.image = Icon.menuBar(connected: false, phase: self.phase, description: self.message)
        }
        // Keep animating while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        animation = timer
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func row(_ title: String, _ action: Selector?, _ available: Bool = true, checked: Bool? = nil) {
            let r = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            r.target = self
            r.isEnabled = available
            if let checked { r.state = checked ? .on : .off }
        }
        menu.autoenablesItems = false
        row(statusLine, nil, false)
        if let status = menu.items.first { setStatus(status) }
        menu.addItem(.separator())
        if hasProfile {
            // Disconnect also cancels a connection attempt or a sign-in in progress.
            if !enabled { row("Connect", #selector(connect), !stopping) }
            else if retry != nil { row("Reconnect Now", #selector(connect)) }
            if enabled { row("Disconnect", #selector(disconnect), !stopping) }
            row("Internal Domains…", #selector(editDomains), !stopping)
        }
        let profiles = NSMenuItem(title: "Profile", action: nil, keyEquivalent: "")
        profiles.submenu = profileMenu()
        menu.addItem(profiles)
        row("Google Sign-In…", #selector(chooseSignIn))
        menu.addItem(.separator())
        row("Run at Startup", #selector(toggleRunAtStartup), checked: Settings.runAtStartup())
        row("Auto Connect", #selector(toggleAutoConnect), checked: Settings.autoConnect())
        menu.addItem(.separator())
        row("Quit QuietVPN", #selector(quit))
    }

    private func problem(_ text: String) {
        enabled = false
        clearRetry()
        show(text)
    }

    private func clearRetry() {
        retry?.invalidate()
        retry = nil
        finishSignIn()
    }

    private func finishSignIn() {
        signInWindow?.finish()
        signInWindow = nil
    }

    private func observe(_ current: Session, _ event: Session.Event) {
        guard session === current else { return }
        if case .finished(let issue) = event {
            log.notice("Session ended: \(String(describing: issue))")
            finishSignIn()
            connected = false
            session = nil
            let restarting = stopping
            stopping = false
            if let issue = stopIssue {
                stopIssue = nil
                problem(issue.description)
                return
            }
            guard enabled else { show("Disconnected"); return }
            if restarting { start() }
            // The helper can be slow to start right after login, so keep trying it too.
            else if issue == .network || issue == .helper { scheduleRetry(issue) }
            // The gateway ends sessions after a while; start over so the hidden sign-in runs again.
            else if issue == .login && logins < 3 { logins += 1; scheduleRetry(issue) }
            else {
                problem(issue.description)
            }
            return
        }
        guard !stopping else { return }
        switch event {
        case .connected:
            finishSignIn()
            connected = true
            choicePostponed = false
            backoff.reset()
            logins = 0
            show("Connected", connected: true)
        case .connecting:
            connected = false
            finishSignIn()
            show("Reconnecting…", busy: true)
        case .login(let login):
            connected = false
            // Each attempt gets a fresh view. Only the WebKit cookie store persists.
            let visible = signInWindow?.isVisible == true
            finishSignIn()
            let window = SignInWindow(login: login)
            signInWindow = window
            window.onReveal = { [weak self] in self?.show("Waiting for sign-in", busy: true) }
            window.onApproval = { [weak self, weak window] name in
                self?.show(name.map { "Waiting for \($0)" } ?? (window?.isVisible == true ? "Waiting for sign-in" : "Signing in…"), busy: true)
            }
            window.onCancel = { [weak self] issue in
                self?.stopIssue = issue
                self?.disconnect()
            }
            if !choicePostponed {
                window.onProofNeeded = { [weak self] in
                    // Stop this attempt. Choosing starts a new one.
                    self?.stopIssue = .login
                    self?.disconnect()
                    self?.openSignInChoice(offered: true)
                }
            }
            show(visible ? "Waiting for sign-in" : "Signing in…", busy: true)
            window.load(visible: visible)
        case .finished: break
        }
    }

    @objc private func chooseSignIn() {
        openSignInChoice(offered: false)
    }

    private func openSignInChoice(offered: Bool) {
        if offered { connectAfterChoice = true }
        // One window at a time, so connecting again returns to a setup you already started.
        if let passkeySetup { passkeySetup.show(); return }
        if let signInChoice { signInChoice.show(); return }
        let choice = SignInChoice(offered: connectAfterChoice, account: expectedAccount)
        signInChoice = choice
        choice.onChoose = { [weak self] outcome in
            guard let self else { return }
            self.signInChoice = nil
            switch outcome {
            case .passkey: self.openPasskeySetup()
            case .ready: self.finishChoice()
            case .notNow:
                guard self.connectAfterChoice else { return }
                self.finishChoice()
                self.choicePostponed = true
            }
        }
        choice.show()
    }

    private var expectedAccount: String? {
        SignInWindow.remembered ?? Profile.read().flatMap { try? $0.load() }.flatMap(Login.account)
    }

    private func openPasskeySetup() {
        let setup = PasskeySetup(expected: expectedAccount)
        passkeySetup = setup
        setup.onClose = { [weak self] made in
            guard let self else { return }
            self.passkeySetup = nil
            if made { self.finishChoice() } else { self.openSignInChoice(offered: false) }
        }
        setup.show()
    }

    // Use the new choice right away, or show Google's page after Sign In Manually.
    private func finishChoice() {
        connectAfterChoice = false
        if hasProfile, !connected { connect() }
    }

    @objc private func toggleRunAtStartup() {
        Settings.set(Settings.runAtStartupKey, !Settings.runAtStartup())
        applyRunAtStartup(interactive: true)
    }

    // Match the system's login item to the preference for this copy of the app.
    private func applyRunAtStartup(interactive: Bool = false) {
        let service = SMAppService.mainApp
        do {
            if Settings.runAtStartup() {
                switch service.status {
                case .enabled: break
                case .requiresApproval: if interactive { SMAppService.openSystemSettingsLoginItems() }
                default: try service.register()
                }
            } else if service.status != .notRegistered {
                try service.unregister()
            }
        } catch { if interactive { alert(error.localizedDescription) } }
    }

    @objc private func toggleAutoConnect() {
        Settings.set(Settings.autoConnectKey, !Settings.autoConnect())
    }

    @objc private func connect() {
        log.notice("Connect requested")
        // Google is already waiting for this choice, so another attempt would only stop at the same place.
        if connectAfterChoice, signInChoice != nil || passkeySetup != nil { openSignInChoice(offered: true); return }
        choicePostponed = false
        enabled = true
        backoff.reset()
        logins = 0
        start()
    }

    private func start() {
        guard enabled, hasProfile, session == nil, !asleep else { return }
        clearRetry()
        do {
            guard let profile = Profile.read() else { problem("Choose a VPN profile"); return }
            let config = try profile.load()
            let current = Session { [weak self] in self?.observe($0, $1) }
            session = current
            show("Connecting…", busy: true)
            current.start(profile, config: config)
        } catch { problem((error as? ProfileError)?.errorDescription ?? "Could not read the VPN profile") }
    }

    private func scheduleRetry(_ issue: TunnelIssue = .network) {
        guard enabled, retry == nil else { return }
        // A helper that still fails after a few tries likely doesn't match this build.
        let helperMissing = issue == .helper && backoff.failures >= 3
        let delay = backoff.nextDelay()
        switch issue {
        case .helper where helperMissing: show("\(issue.description) · retrying in \(Int(delay))s")
        case .helper: show("Waiting for the QuietVPN helper · retrying in \(Int(delay))s")
        case .login: show("Signing in again in \(Int(delay))s")
        default: show("Reconnecting in \(Int(delay))s")
        }
        retry = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.retry = nil
            self?.start()
        }
    }

    private func stop() {
        clearRetry()
        if let session {
            stopping = true
            show("Disconnecting…", busy: true)
            session.stop()
        } else if enabled { start() }
        else { show("Disconnected") }
    }

    @objc private func disconnect() {
        log.notice("Disconnect requested")
        enabled = false
        stop()
    }

    @objc private func quit() {
        log.notice("Quit requested")
        NSApp.terminate(nil)
    }

    // Profile ▸ lists OpenVPN Connect's saved profiles, with a checkmark on the one in use.
    private func profileMenu() -> NSMenu {
        let sub = NSMenu()
        let profiles = ConnectProfiles.list()
        guard !profiles.isEmpty else {
            let none = sub.addItem(withTitle: "No profiles in OpenVPN Connect", action: nil, keyEquivalent: "")
            none.isEnabled = false
            return sub
        }
        let current = Profile.read()?.connectID
        let repeated = Dictionary(grouping: profiles, by: \.name).filter { $0.value.count > 1 }
        for profile in profiles {
            let title = repeated[profile.name] == nil ? profile.name : "\(profile.name) (\(profile.id))"
            let row = sub.addItem(withTitle: title, action: #selector(selectProfile(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = profile.id
            row.state = profile.id == current ? .on : .off
            row.isEnabled = !stopping
        }
        return sub
    }

    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let chosen = ConnectProfiles.find(id) else {
            alert("That profile is no longer in OpenVPN Connect.")
            return
        }
        do {
            guard QVCore.accepts(try Data(contentsOf: chosen.file)) else { alert(TunnelIssue.profile.description); return }
            let saved = Profile.read()
            // Keep the current list, or start empty. Internal Domains… changes it.
            let changed = chosen.id != saved?.connectID
            Profile(connectID: chosen.id, domains: Profile.savedDomains() ?? []).save()
            hasProfile = true
            if changed, session != nil {
                // The running session still uses the previous profile. Restart it with the new one.
                enabled = true
                backoff.reset()
                stop()
            } else { connect() }
        } catch { alert(error.localizedDescription) }
    }

    @objc private func editDomains() {
        guard let profile = Profile.read() else { return }
        domainsWindow.show(profile.domains)
    }

    private func saveDomains(_ domains: [String]) {
        guard var profile = Profile.read(), domains != profile.domains else { return }
        profile.domains = domains
        profile.save()
        if enabled { stop() }
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.icon = Icon.application
        a.messageText = "QuietVPN"
        a.informativeText = text
        a.present()
    }
}

if CommandLine.arguments.dropFirst().first == "--trace-gateway" {
    exit(traceGateway(CommandLine.arguments.dropFirst(2)))
}
// scripts/uninstall.sh removes this copy's login item before deleting the app.
if CommandLine.arguments.dropFirst().first == "--unregister-login-item" {
    try? SMAppService.mainApp.unregister()
    exit(0)
}

// A menu bar app shows no menus, but its main menu still supplies the standard editing shortcuts.
// Without an Edit menu, ⌘V and friends do nothing in the sign-in window and other text fields.
func editingMenu() -> NSMenu {
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    let main = NSMenu()
    let item = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
    item.submenu = edit
    main.addItem(item)
    return main
}

let app = NSApplication.shared
let delegate = App()
app.setActivationPolicy(.accessory)
app.mainMenu = editingMenu()
app.delegate = delegate
// Treat a termination signal, such as the installer replacing the app, like choosing Quit so the
// tunnel and the helper's network settings are released cleanly.
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminate.setEventHandler { NSApp.terminate(nil) }
terminate.resume()
app.run()
