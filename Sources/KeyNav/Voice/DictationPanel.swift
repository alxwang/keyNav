import AppKit

/// The translucent floating bar shown while dictating, near the bottom of the screen with the
/// mouse. It never takes focus, so the text field you're dictating into stays focused.
@MainActor
final class DictationPanel {
    private var panel: NSPanel?
    private let dot = NSView()
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    /// Which cleanup level ⇥ selected: a colored tag, and the bar's border in the same color.
    private let badge = NSTextField(labelWithString: "")
    private var background: NSVisualEffectView?
    /// A solid layer over the blur: the review look.
    private let solid = NSView()
    private var hideWork: DispatchWorkItem?

    private let baseWidth: CGFloat = 640
    private let basePad: CGFloat = 16
    /// Drawing scale for the screen the bar is on (see UIScale).
    private var scale: CGFloat = 0

    var isVisible: Bool { panel?.isVisible == true }

    func showListening() {
        hideWork?.cancel()
        let panel = self.panel ?? makePanel()
        setText("Listening…", placeholder: true)
        dot.isHidden = false
        setMode(.quick)
        position(panel)
        panel.orderFrontRegardless()
    }

    /// The transcript so far; `placeholder` shows it dimmed (status text rather than speech).
    func setText(_ text: String, placeholder: Bool = false) {
        textLabel.stringValue = text
        textLabel.textColor = placeholder ? .secondaryLabelColor : .labelColor
        if let panel, panel.isVisible { position(panel) }
    }

    /// Quick: 80% see-through, inserts on release. Review: solid, opens the review window.
    /// `finishing`: Space was released and the text is being transcribed.
    func setMode(_ mode: DictationMode, finishing: Bool = false) {
        badge.isHidden = false
        badge.stringValue = "  " + mode.title + "  "
        let solidLook = mode != .quick
        panel?.alphaValue = solidLook ? 1 : 0.8
        solid.isHidden = !solidLook
        badge.textColor = solidLook ? .white : .secondaryLabelColor
        badge.layer?.backgroundColor = (solidLook ? NSColor.systemBlue : NSColor.white.withAlphaComponent(0.14)).cgColor
        background?.layer?.borderColor = (solidLook ? NSColor.systemBlue : NSColor.clear).cgColor
        background?.layer?.borderWidth = solidLook ? 2 : 0
        if finishing {
            dot.isHidden = true
            hintLabel.stringValue = "Esc  cancel"
        } else {
            hintLabel.stringValue = mode.hint
        }
        if let panel, panel.isVisible { position(panel) }
    }

    func setLevel(_ level: Float) {
        let s = 1 + CGFloat(min(max(level, 0), 1)) * 0.9
        dot.layer?.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
        dot.layer?.backgroundColor = (level > 0.05 ? NSColor.systemRed : NSColor.systemRed.withAlphaComponent(0.55)).cgColor
    }

    /// A short message that closes itself.
    func toast(_ message: String, seconds: TimeInterval = 1.8) {
        hideWork?.cancel()
        let panel = self.panel ?? makePanel()
        dot.isHidden = true
        badge.isHidden = true
        solid.isHidden = true
        panel.alphaValue = 0.92
        background?.layer?.borderWidth = 0
        setText(message)
        hintLabel.stringValue = ""
        position(panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        panel?.orderOut(nil)
    }

    // MARK: Building

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: baseWidth, height: 80),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .vibrantDark)
        bg.alphaValue = 0.92
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 16
        bg.layer?.masksToBounds = true
        panel.contentView = bg
        background = bg
        solid.wantsLayer = true
        solid.layer?.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
        solid.autoresizingMask = [.width, .height]
        solid.frame = bg.bounds
        solid.isHidden = true
        bg.addSubview(solid)

        badge.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 9
        badge.layer?.masksToBounds = true
        badge.alignment = .center
        badge.isHidden = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 6
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        textLabel.font = .systemFont(ofSize: 17)
        textLabel.maximumNumberOfLines = 8
        textLabel.lineBreakMode = .byWordWrapping
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .right

        for v in [dot, textLabel, hintLabel, badge] { bg.addSubview(v) }
        self.panel = panel
        return panel
    }

    /// Sizes fonts and corners for `s`; frames are sized in `position`.
    private func apply(scale s: CGFloat) {
        guard s != scale else { return }
        scale = s
        badge.font = .systemFont(ofSize: 12 * s, weight: .semibold)
        badge.layer?.cornerRadius = 9 * s
        dot.layer?.cornerRadius = 6 * s
        textLabel.font = .systemFont(ofSize: 17 * s)
        hintLabel.font = .systemFont(ofSize: 11 * s)
        background?.layer?.cornerRadius = 16 * s
    }

    private func position(_ panel: NSPanel) {
        let screen = UIScale.mouseScreen
        let s = UIScale.scale(for: screen)
        let rescaled = s != scale
        apply(scale: s)
        let width = baseWidth * s, pad = basePad * s
        let textX = pad + 26 * s
        let textWidth = width - textX - pad
        // Long dictations show their end, which is what you're saying now.
        let full = textLabel.stringValue
        let limit = 600
        if full.count > limit { textLabel.stringValue = "…" + full.suffix(limit) }
        let textHeight = min(ceil(textLabel.sizeThatFits(NSSize(width: textWidth, height: 10000)).height), 200 * s)
        let showsBadge = !badge.isHidden
        let rowHeight: CGFloat = showsBadge ? 18 * s : (hintLabel.stringValue.isEmpty ? 0 : 16 * s)
        let height = pad + textHeight + (rowHeight > 0 ? 8 * s + rowHeight : 0) + pad

        textLabel.frame = NSRect(x: textX, y: height - pad - textHeight, width: textWidth, height: textHeight)
        hintLabel.frame = NSRect(x: pad, y: pad + (rowHeight - 16 * s) / 2 - s, width: width - pad * 2, height: 16 * s)
        if showsBadge {
            badge.sizeToFit()
            badge.frame = NSRect(x: textX - 4 * s, y: pad, width: badge.frame.width, height: 18 * s)
        }
        let dotSize = 12 * s
        dot.frame = NSRect(x: pad + 4 * s, y: height - pad - 11 * s - dotSize / 2, width: dotSize, height: dotSize)

        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: area.midX - width / 2, y: area.minY + 90, width: width, height: height)
        // Moving between screens of different sizes: take the window off screen while it's
        // resized, so the window server doesn't keep showing the old, bigger image and shadow.
        let wasVisible = panel.isVisible
        if rescaled && wasVisible { panel.orderOut(nil) }
        panel.setFrame(frame, display: true)
        panel.contentView?.needsDisplay = true
        panel.displayIfNeeded()
        panel.invalidateShadow()
        if rescaled && wasVisible { panel.orderFrontRegardless() }
    }
}

/// Puts dictated text into the focused text field of the frontmost app.
@MainActor
enum TextInserter {
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// True if the frontmost app has a focused control that accepts text.
    static func hasFocusedTextField(chromiumBundleIDs: [String]) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return false }
        let axApp = AX.app(app.processIdentifier, timeout: 0.3)
        if chromiumBundleIDs.contains(app.bundleIdentifier ?? "") || isElectron(app) {
            // Chromium-based apps build their accessibility tree only when asked.
            _ = axApp.set("AXManualAccessibility", true)
        }
        guard let el = axApp.element("AXFocusedUIElement") else { return false }
        if let role = el.role, textRoles.contains(role) { return true }
        if el.bool("AXEditable") == true { return true }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(el, "AXSelectedText" as CFString, &settable) == .success, settable.boolValue {
            return true
        }
        return false
    }

    /// Pastes `text` with ⌘V, then restores the previous clipboard.
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved = SelectionReader.snapshot(pb)
        pb.clearContents()
        pb.setString(text, forType: .string)
        let vKey = KeyLayout.currentMap().first(where: { $0.value == "v" })?.key ?? 9
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: down) else { continue }
            e.flags = .maskCommand
            e.setIntegerValueField(.eventSourceUserData, value: KeyRouter.syntheticTag)
            e.post(tap: .cgSessionEventTap)
        }
        // Give the app time to read the clipboard before putting the old contents back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            SelectionReader.restore(saved, to: pb)
        }
    }

    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private static func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        return FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }
}

/// How a dictation ends: Tab switches between quick and review while recording.
enum DictationMode {
    case quick, review
    /// The review window is open: what's said is added to it.
    case append

    var title: String {
        switch self {
        case .quick: "⚡ Quick"
        case .review: "▣ Review"
        case .append: "＋ Add to review"
        }
    }

    var hint: String {
        switch self {
        case .quick: "⇥ Tab  review first      Release Space  insert      Esc  cancel"
        case .review: "⇥ Tab  quick      Release Space  open review      Esc  cancel"
        case .append: "Release Space  add to the review text      Esc  cancel"
        }
    }
}
