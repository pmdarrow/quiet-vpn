import AppKit

// Explains why QuietVPN needs its own way to sign in to Google, and lets you choose one.
final class SignInChoice: NSObject, NSWindowDelegate {
    enum Outcome { case passkey, ready, notNow }

    var onChoose: ((Outcome) -> Void)?

    private let window: NSWindow
    private let passkey = NSButton(radioButtonWithTitle: "Passkey", target: nil, action: nil)
    private let onePassword = NSButton(radioButtonWithTitle: "1Password", target: nil, action: nil)
    private let passkeyCard = OptionCard()
    private let onePasswordCard = OptionCard()
    private let picker = NSPopUpButton()
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let proceed = NSButton(title: "Continue", target: nil, action: nil)
    private let close: NSButton
    private let why = NSTextField(wrappingLabelWithString: "")
    private var badges = [GoogleMethod: Badge](), removals = [GoogleMethod: NSButton]()
    private var current: GoogleMethod? { .current() }
    private let confirm: (NSAlert) -> NSApplication.ModalResponse
    private let open: (URL) -> Void
    private let installed: Bool
    private let reader: LoginReader
    // The Google account QuietVPN expects, from an earlier sign-in or the VPN profile.
    private let account: String?
    // Logins to pick from, when more than one could be yours.
    private var logins = [OnePassword.Choice]()
    private var outcome = Outcome.notNow

    // `offered` when Google wants proof right now, rather than from the menu.
    init(offered: Bool, account: String?, reader: LoginReader? = nil,
         confirm: @escaping (NSAlert) -> NSApplication.ModalResponse = { $0.present() },
         open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.confirm = confirm
        self.open = open
        self.account = account
        self.reader = reader ?? OnePassword()
        installed = reader != nil || OnePassword.tool() != nil
        close = NSButton(title: offered ? "Sign In Manually" : "Cancel", target: nil, action: nil)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 400), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "QuietVPN"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        // Approval prompts come from other apps, which would leave a normal window behind theirs.
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        layOut()
        refresh()
    }

    var isVisible: Bool { window.isVisible }

    func show() {
        if !window.isVisible {
            log.notice("Google sign-in options opened")
            window.center()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func layOut() {
        let pair = AccountLink(size: 56)
        let title = NSTextField(labelWithString: "Choose how to sign in to Google")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        why.isSelectable = false
        why.alignment = .center
        let options = layOutOptions()
        selectCurrent()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for (button, action) in [(proceed, #selector(goOn)), (close, #selector(cancel))] {
            button.bezelStyle = .push
            button.target = self
            button.action = action
        }
        proceed.keyEquivalent = "\r"
        close.keyEquivalent = "\u{1b}"
        picker.isHidden = true
        status.isHidden = true

        // Hidden rows collapse, so the window is only as tall as it needs to be.
        let rows = NSStackView(views: [pair, title, why, options, status, picker])
        rows.orientation = .vertical
        rows.alignment = .centerX
        rows.spacing = 10
        rows.setCustomSpacing(14, after: pair)
        rows.setCustomSpacing(6, after: title)
        rows.setCustomSpacing(18, after: why)
        rows.setCustomSpacing(14, after: options)
        rows.setCustomSpacing(6, after: status)
        let buttons = NSStackView(views: [NSView(), spinner, close, proceed])
        let content = NSView()
        for view in [rows, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalToConstant: 460),
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            rows.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            why.widthAnchor.constraint(equalToConstant: 350),
            options.widthAnchor.constraint(equalTo: rows.widthAnchor),
            picker.widthAnchor.constraint(equalTo: rows.widthAnchor),
            status.widthAnchor.constraint(equalTo: rows.widthAnchor),
            buttons.topAnchor.constraint(equalTo: rows.bottomAnchor, constant: 20),
            buttons.leadingAnchor.constraint(equalTo: rows.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: rows.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        window.contentView = content
    }

    // The cards sit behind the text. With both radio buttons in one view, macOS treats them as a group.
    private func layOutOptions() -> NSView {
        let options = NSView()
        let onePasswordText = installed ? "Fills in your password and 2FA code when you approve. QuietVPN never saves them."
            : "Needs 1Password and its command-line tool: brew install 1password-cli"
        var above = options.topAnchor
        for (method, card, radio, text) in [
            (GoogleMethod.passkey, passkeyCard, passkey, "Approve with Touch ID or your Mac password."),
            (.onePassword, onePasswordCard, onePassword, onePasswordText),
        ] {
            radio.target = self
            radio.action = #selector(choose)
            radio.setAccessibilityHelp(text)
            radio.font = .systemFont(ofSize: 13, weight: .semibold)
            card.radio = radio
            let note = CardNote(wrappingLabelWithString: text)
            note.textColor = .secondaryLabelColor
            note.isSelectable = false
            let badge = Badge()
            let remove = NSButton(title: "Remove…", target: self, action: #selector(removeMethod))
            remove.isBordered = false
            remove.contentTintColor = .controlAccentColor
            remove.setAccessibilityLabel("Remove \(method.name)")
            badges[method] = badge
            removals[method] = remove
            for view in [card, radio, note, badge, remove] {
                view.translatesAutoresizingMaskIntoConstraints = false
                options.addSubview(view)
            }
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: above, constant: card === passkeyCard ? 0 : 8),
                card.leadingAnchor.constraint(equalTo: options.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: options.trailingAnchor),
                radio.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
                radio.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
                badge.leadingAnchor.constraint(equalTo: radio.trailingAnchor, constant: 8),
                badge.centerYAnchor.constraint(equalTo: radio.centerYAnchor),
                remove.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                remove.centerYAnchor.constraint(equalTo: radio.centerYAnchor),
                note.topAnchor.constraint(equalTo: radio.bottomAnchor, constant: 3),
                note.leadingAnchor.constraint(equalTo: radio.leadingAnchor, constant: 20),
                note.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
                card.bottomAnchor.constraint(equalTo: note.bottomAnchor, constant: 11),
            ])
            above = card.bottomAnchor
        }
        above.constraint(equalTo: options.bottomAnchor).isActive = true
        return options
    }

    private func refresh(busy: Bool = false, _ text: String? = nil) {
        why.stringValue = "Google checks it's you about once a week. " + (current == nil
            ? "Set this up once to skip typing your password and 2FA code." : "QuietVPN answers with the one you choose here.")
        for method in GoogleMethod.allCases {
            let ready = method.isReady()
            badges[method]?.isHidden = !ready
            badges[method]?.inUse = method == current
            removals[method]?.isHidden = !ready
            removals[method]?.isEnabled = !busy
        }
        status.stringValue = text ?? ""
        status.isHidden = status.stringValue.isEmpty
        picker.isHidden = logins.isEmpty
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        passkey.isEnabled = !busy
        onePassword.isEnabled = !busy && installed
        picker.isEnabled = !busy
        // There's nothing to do for the one in use.
        proceed.isEnabled = !busy && chosen != current
        passkeyCard.isChosen = chosen == .passkey
        onePasswordCard.isChosen = chosen == .onePassword
        if let content = window.contentView {
            content.layoutSubtreeIfNeeded()
            window.setContentSize(content.fittingSize)
        }
    }

    private var chosen: GoogleMethod { onePassword.state == .on ? .onePassword : .passkey }

    private func selectCurrent() {
        passkey.state = current == .onePassword ? .off : .on
        onePassword.state = current == .onePassword ? .on : .off
    }

    @objc private func choose() {
        logins = []
        refresh()
    }

    @objc private func goOn() {
        if chosen.isReady() { chosen.use(); finish(.ready); return }
        guard chosen == .onePassword else { finish(.passkey); return }
        let picked = logins.isEmpty ? nil : logins[picker.indexOfSelectedItem]
        refresh(busy: true, "Waiting for 1Password…")
        Task { @MainActor in
            do {
                if let picked { try await use(picked) } else { try await search() }
            } catch { failed((error as? OnePassword.Problem ?? .failed).description) }
        }
    }

    // Look through your 1Password accounts for the expected login. 1Password asks you to approve each account,
    // so start with the likeliest and stop once it's found. Logins for other addresses are never offered.
    @MainActor private func search() async throws {
        let all = try await reader.accounts()
        let accounts = all.filter { $0.email.lowercased() == account } + all.filter { $0.email.lowercased() != account }
        func name(_ one: OnePassword.Account) -> String {
            let shared = all.filter { $0.address == one.address }.count > 1
            return one.address.isEmpty || shared && !one.email.isEmpty ? one.email : one.address
        }
        var found = [OnePassword.Choice](), problem: String?, last: String?
        for (index, one) in accounts.enumerated() {
            if accounts.count > 1 {
                refresh(busy: true, last.map { "\($0) Checking \(name(one)), which needs its own approval…" }
                    ?? "Checking \(name(one))…")
            }
            do {
                found += try await usable(in: one)
                last = "Not in \(name(one))."
            } catch {
                let text = (error as? OnePassword.Problem ?? .failed).description
                last = "Couldn't use \(name(one))."
                if problem == nil { problem = accounts.count > 1 ? "\(name(one)): \(text)" : text }
                log.notice("1Password setup, account \(index + 1) of \(accounts.count): \(text)")
            }
            guard window.isVisible else { return }
            if account != nil, !found.isEmpty { break }
        }
        if found.count == 1 {
            // With an expected account, usable(in:) already validated this exact choice.
            if account == nil { try await reader.validate(found[0]) }
            save(found[0])
            return
        }
        guard found.isEmpty else { ask(found); return }
        failed(problem ?? account.map {
            "1Password has no Google login for \($0). Check that the item's username is that address and its website is google.com."
        } ?? "1Password has no login for google.com.")
    }

    // Skip logins without a password or 2FA code, since a complete one may be in another account.
    @MainActor private func usable(in one: OnePassword.Account) async throws -> [OnePassword.Choice] {
        let logins = try await reader.choices(in: one)
        guard let account else { return logins }
        var complete = [OnePassword.Choice](), problem: Error?
        for login in logins where login.user == account {
            do {
                try await reader.validate(login)
                complete.append(login)
            } catch { problem = problem ?? error }
        }
        if complete.isEmpty, let problem { throw problem }
        return complete
    }

    private func ask(_ found: [OnePassword.Choice]) {
        logins = found
        picker.removeAllItems()
        // Add names one by one, since two may be the same.
        for login in found {
            let name = "\(login.user) — \(login.title)" + (login.vault.isEmpty ? "" : " (\(login.vault))")
            picker.menu?.addItem(withTitle: name, action: nil, keyEquivalent: "")
        }
        picker.selectItem(at: 0)
        let question = "Which login do you use for the VPN?"
        picker.setAccessibilityLabel(question)
        refresh(busy: false, question)
        show()
    }

    // Check the user's selection again in case the item changed while the picker was open.
    @MainActor private func use(_ choice: OnePassword.Choice) async throws {
        try await reader.validate(choice)
        save(choice)
    }

    @MainActor private func save(_ choice: OnePassword.Choice) {
        guard window.isVisible else { return }
        choice.item.save()
        GoogleMethod.onePassword.use()
        SignInWindow.remember(choice.user)
        finish(.ready)
    }

    private func failed(_ text: String) {
        guard window.isVisible else { return }
        log.notice("1Password setup didn't finish")
        refresh(busy: false, text)
        show()
    }

    // Say what goes away, where, and what QuietVPN does next.
    @objc private func removeMethod(_ sender: NSButton) {
        guard let method = removals.first(where: { $0.value === sender })?.key else { return }
        let question = NSAlert(), other: GoogleMethod = method == .passkey ? .onePassword : .passkey
        question.icon = Icon.application
        if method == .passkey {
            question.messageText = "Remove QuietVPN's passkey?"
            question.informativeText = "QuietVPN deletes it from this Mac. Google keeps listing it until you remove it there too."
            question.addButton(withTitle: "Remove and Open Google Settings")
        } else {
            question.messageText = "Remove 1Password from QuietVPN?"
            question.informativeText = "QuietVPN forgets which login to use. Nothing changes in 1Password."
        }
        if method == current {
            question.informativeText += other.isReady() ? " It will use \(other == .passkey ? "your passkey" : "1Password") instead."
                : " You can choose again the next time Google asks."
        }
        question.addButton(withTitle: "Remove")
        question.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let answer = confirm(question).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        guard question.buttons.indices.contains(answer), question.buttons[answer].title != "Cancel" else { return }
        method.remove()
        logins = []
        selectCurrent()
        refresh()
        guard question.buttons[answer].title != "Remove" else { return }
        // Your browser may be signed in to several Google accounts.
        open(account.map { PasskeySetup.page.appending(queryItems: [URLQueryItem(name: "authuser", value: $0)]) } ?? PasskeySetup.page)
    }

    @objc private func cancel() { window.close() }

    private func finish(_ outcome: Outcome) {
        self.outcome = outcome
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        reader.cancel()
        onChoose?(outcome)
    }
}

// The outline around one option. Clicking anywhere in it picks the option.
private final class OptionCard: NSBox {
    weak var radio: NSButton?
    var isChosen = false {
        didSet {
            borderColor = isChosen ? .controlAccentColor : .separatorColor
            borderWidth = isChosen ? 2 : 1
        }
    }

    init() {
        super.init(frame: .zero)
        boxType = .custom
        titlePosition = .noTitle
        cornerRadius = 10
        fillColor = .clear
    }

    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) { radio?.performClick(nil) }
}

// Lets clicks through to the card behind it.
private final class CardNote: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// Whether an option is in use, or set up and ready to switch to.
private final class Badge: NSBox {
    private let label = NSTextField(labelWithString: "")
    var inUse = false {
        didSet {
            label.stringValue = inUse ? "In use" : "Ready"
            label.textColor = inUse ? .alternateSelectedControlTextColor : .secondaryLabelColor
            fillColor = inUse ? .controlAccentColor : .quaternarySystemFill
        }
    }

    init() {
        super.init(frame: .zero)
        boxType = .custom
        titlePosition = .noTitle
        borderWidth = 0
        cornerRadius = 8
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 16),
            widthAnchor.constraint(equalTo: label.widthAnchor, constant: 14),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// QuietVPN's icon joined to Google's by a dotted line.
final class AccountLink: NSStackView {
    init(size: CGFloat) {
        super.init(frame: .zero)
        let icon = NSImageView(image: Icon.application)
        let google = NSImageView(image: Icon.google)
        google.imageScaling = .scaleProportionallyUpOrDown
        let dots = Dots()
        for view in [icon, dots, google] { addArrangedSubview(view) }
        spacing = size > 40 ? 10 : 7
        setHuggingPriority(.required, for: .horizontal)
        setAccessibilityElement(false)
        for view in [icon, google] { view.setAccessibilityElement(false) }
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: size),
            icon.heightAnchor.constraint(equalToConstant: size),
            google.widthAnchor.constraint(equalToConstant: (size * 0.78).rounded()),
            google.heightAnchor.constraint(equalTo: google.widthAnchor),
            dots.widthAnchor.constraint(equalToConstant: size > 40 ? 40 : 22),
            dots.heightAnchor.constraint(equalToConstant: 4),
        ])
    }

    required init?(coder: NSCoder) { nil }

    private final class Dots: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.tertiaryLabelColor.setFill()
            for x in stride(from: 0, to: bounds.width, by: 9) {
                NSBezierPath(ovalIn: NSRect(x: x, y: 0, width: 4, height: 4)).fill()
            }
        }
    }
}

extension NSAlert {
    // Bring the dialog forward and show it at once, without the zoom-in animation.
    @discardableResult
    func present() -> NSApplication.ModalResponse {
        window.animationBehavior = .none
        NSApp.activate()
        return runModal()
    }
}
