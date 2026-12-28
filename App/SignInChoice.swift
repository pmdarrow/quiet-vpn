import AppKit

// Explains why QuietVPN needs its own way to sign in to Google, and lets you choose one.
final class SignInChoice: NSObject, NSWindowDelegate {
    enum Outcome { case passkey, ready, notNow }

    var onChoose: ((Outcome) -> Void)?

    private enum Method { case passkey, onePassword }
    private let window: NSWindow
    private let passkey = NSButton(radioButtonWithTitle: "Passkey (recommended)", target: nil, action: nil)
    private let onePassword = NSButton(radioButtonWithTitle: "1Password", target: nil, action: nil)
    private let passkeyCard = OptionCard()
    private let onePasswordCard = OptionCard()
    private let picker = NSPopUpButton()
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let proceed = NSButton(title: "Continue", target: nil, action: nil)
    private let close: NSButton
    private let remove = NSButton(title: "", target: nil, action: nil)
    private let current: Method?
    private let installed = OnePassword.tool() != nil
    private var reader = OnePassword()
    private var choices = [OnePassword.Choice]()
    private var outcome = Outcome.notNow

    // `offered` when Google wants proof right now, rather than from the menu.
    init(offered: Bool) {
        current = Passkey.saved() != nil ? .passkey : OnePasswordItem.saved() != nil ? .onePassword : nil
        close = NSButton(title: offered ? "Sign In Manually" : "Cancel", target: nil, action: nil)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 400), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "QuietVPN"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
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
        let why = NSTextField(wrappingLabelWithString:
            "Google checks it's you about once a week. Set this up once to skip typing your password and 2FA code.")
        why.isSelectable = false
        why.alignment = .center
        let options = layOutOptions()
        passkey.state = current == .onePassword ? .off : .on
        onePassword.state = current == .onePassword ? .on : .off
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for (button, action) in [(proceed, #selector(goOn)), (close, #selector(cancel)), (remove, #selector(stopUsing))] {
            button.bezelStyle = .push
            button.target = self
            button.action = action
        }
        proceed.keyEquivalent = "\r"
        close.keyEquivalent = "\u{1b}"
        remove.title = current == .passkey ? "Remove Passkey…" : "Stop Using 1Password"
        remove.isHidden = current == nil
        picker.isHidden = true
        status.isHidden = true

        // Hidden rows collapse, so the window is only as tall as it needs to be.
        let rows = NSStackView(views: [pair, title, why, options, picker, status])
        rows.orientation = .vertical
        rows.alignment = .centerX
        rows.spacing = 10
        rows.setCustomSpacing(14, after: pair)
        rows.setCustomSpacing(6, after: title)
        rows.setCustomSpacing(18, after: why)
        let buttons = NSStackView(views: [remove, NSView(), spinner, close, proceed])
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
        for (card, radio, text) in [(passkeyCard, passkey, "Approve with Touch ID or your Mac password."),
                                    (onePasswordCard, onePassword, onePasswordText)] {
            radio.target = self
            radio.action = #selector(choose)
            radio.setAccessibilityHelp(text)
            let name = NSMutableAttributedString(string: radio.title, attributes: [.font: NSFont.systemFont(ofSize: 13)])
            name.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .semibold),
                              range: (radio.title as NSString).range(of: radio.title.components(separatedBy: " (")[0]))
            radio.attributedTitle = name
            card.radio = radio
            let note = CardNote(wrappingLabelWithString: text)
            note.textColor = .secondaryLabelColor
            note.isSelectable = false
            for view in [card, radio, note] {
                view.translatesAutoresizingMaskIntoConstraints = false
                options.addSubview(view)
            }
            NSLayoutConstraint.activate([
                card.topAnchor.constraint(equalTo: above, constant: card === passkeyCard ? 0 : 8),
                card.leadingAnchor.constraint(equalTo: options.leadingAnchor),
                card.trailingAnchor.constraint(equalTo: options.trailingAnchor),
                radio.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
                radio.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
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
        let chosen: Method = onePassword.state == .on ? .onePassword : .passkey
        status.stringValue = text ?? (chosen == current ? "QuietVPN uses this now." : "")
        status.isHidden = status.stringValue.isEmpty
        picker.isHidden = chosen != .onePassword || choices.count < 2
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        passkey.isEnabled = !busy
        onePassword.isEnabled = !busy && installed
        picker.isEnabled = !busy
        remove.isEnabled = !busy
        // Choosing 1Password again lets you pick another item.
        proceed.isEnabled = !busy && !(chosen == .passkey && current == .passkey)
        passkeyCard.isChosen = chosen == .passkey
        onePasswordCard.isChosen = chosen == .onePassword
        if let content = window.contentView {
            content.layoutSubtreeIfNeeded()
            window.setContentSize(content.fittingSize)
        }
    }

    @objc private func choose() { refresh() }

    @objc private func goOn() {
        guard onePassword.state == .on else { finish(.passkey); return }
        let picked = picker.isHidden ? nil : choices[picker.indexOfSelectedItem]
        refresh(busy: true, "Approve the request from 1Password…")
        Task { @MainActor in
            do {
                if let picked { try await use(picked); return }
                choices = try await reader.choices(preferring: SignInWindow.remembered)
                let known = choices.filter { $0.user == SignInWindow.remembered }
                if let only = choices.count == 1 ? choices.first : known.count == 1 ? known.first : nil {
                    try await use(only)
                    return
                }
                picker.removeAllItems()
                // Add titles one by one, since two items may share a name.
                for choice in choices {
                    picker.menu?.addItem(withTitle: "\(choice.title) — \(choice.user)" + (choice.vault.isEmpty ? "" : " (\(choice.vault))"),
                                         action: nil, keyEquivalent: "")
                }
                if let first = choices.firstIndex(where: { $0.user == SignInWindow.remembered }) { picker.selectItem(at: first) }
                refresh(busy: false, "Choose the login you use for the VPN.")
            } catch { failed(error) }
        }
    }

    // Read it once now, so a missing password or code shows up here rather than in the middle of a sign-in.
    @MainActor private func use(_ choice: OnePassword.Choice) async throws {
        let credentials = try await reader.read(choice.item)
        guard credentials.code != nil else { throw OnePassword.Problem.noCode }
        guard window.isVisible else { return }
        choice.item.save()
        Passkey.delete()
        SignInWindow.remember(credentials.account)
        log.notice("QuietVPN will answer Google with 1Password")
        finish(.ready)
    }

    private func failed(_ error: Error) {
        guard window.isVisible else { return }
        let text = (error as? OnePassword.Problem ?? .failed).description
        log.notice("1Password setup: \(text)")
        refresh(busy: false, text)
    }

    @objc private func stopUsing() {
        if current == .passkey {
            let question = NSAlert()
            question.icon = Icon.application
            question.messageText = "Remove QuietVPN's passkey?"
            question.informativeText = "This deletes it from this Mac. Remove it from your Google Account's passkey settings too."
            question.addButton(withTitle: "Remove")
            question.addButton(withTitle: "Cancel")
            guard question.present() == .alertFirstButtonReturn else { return }
        }
        Passkey.delete()
        OnePasswordItem.delete()
        log.notice("Removed QuietVPN's way of answering Google")
        window.close()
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
