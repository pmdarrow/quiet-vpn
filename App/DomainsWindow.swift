import AppKit

// A small editor for the internal domain list. Save checks the list and reports problems inline.
final class DomainsWindow: NSObject, NSWindowDelegate {
    var onSave: (([String]) -> Void)?
    private let window: NSWindow
    private let field = NSTextView()
    private let note = NSTextField(wrappingLabelWithString: "")
    private static let help = "Only these names and their subdomains use the VPN's DNS. Enter one suffix per line, or leave it empty to send all lookups through the VPN. Saving reconnects the VPN."

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Internal Domains"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentMinSize = NSSize(width: 360, height: 260)
        window.delegate = self

        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 480

        field.isRichText = false
        field.allowsUndo = true
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isContinuousSpellCheckingEnabled = false
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        field.textContainerInset = NSSize(width: 4, height: 6)
        // One domain per line, never wrapped.
        field.isVerticallyResizable = true
        field.isHorizontallyResizable = true
        field.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        field.textContainer?.widthTracksTextView = false
        field.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = field

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: self, action: #selector(save))
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        // Drawn as the main button. Return adds a line to the list, so ⌘S saves.
        save.bezelColor = .controlAccentColor
        let buttons = NSStackView(views: [NSView(), cancel, save])
        buttons.distribution = .fill

        let stack = NSStackView(views: [note, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView()
        window.contentView?.addSubview(stack)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
                buttons.widthAnchor.constraint(equalTo: scroll.widthAnchor),
                note.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            ])
        }
        field.frame = NSRect(origin: .zero, size: scroll.contentSize)
        field.minSize = NSSize(width: 0, height: scroll.contentSize.height)
    }

    // Opening again while the window is up just brings it forward, keeping unsaved edits.
    func show(_ domains: [String]) {
        if !window.isVisible {
            field.string = domains.joined(separator: "\n")
            showHelp()
            window.center()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        window.makeFirstResponder(field)
    }

    private func showHelp() {
        note.stringValue = Self.help
        note.textColor = .secondaryLabelColor
    }

    @objc private func save() {
        guard let names = try? SplitDNS.parse(field.string) else {
            note.stringValue = "Enter domain suffixes such as db.example.com, one per line. Wildcards, IP addresses and bare top-level domains like .dev aren't allowed."
            note.textColor = .systemRed
            return
        }
        window.orderOut(nil)
        onSave?(names)
    }

    @objc private func cancel(_ sender: Any?) { window.orderOut(nil) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        window.orderOut(nil)
        return false
    }
}
