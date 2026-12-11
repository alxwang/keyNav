import AppKit

/// The translucent floating bar shown while dictating, near the bottom of the screen with the
/// mouse. It never takes focus, so the text field you're dictating into stays focused.
@MainActor
final class DictationPanel {
    private var panel: NSPanel?
    private let dot = NSView()
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    /// Key hints, on their own backing so they stay readable over whatever is behind the bar.
    private let hint = Pill()
    /// Which cleanup level ⇥ selected: a colored tag, and the bar's border in the same color.
    private let badge = Pill()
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
        badge.label.stringValue = mode.title
        let solidLook = mode != .quick
        panel?.alphaValue = solidLook ? 1 : 0.8
        solid.isHidden = !solidLook
        badge.label.textColor = solidLook ? .white : NSColor(white: 0.9, alpha: 1)
        badge.layer?.backgroundColor = (solidLook ? NSColor.systemBlue : NSColor(white: 0.1, alpha: 0.6)).cgColor
        hint.layer?.backgroundColor = (solidLook ? NSColor.clear : NSColor(white: 0.1, alpha: 0.6)).cgColor
        hint.label.textColor = solidLook ? .tertiaryLabelColor : NSColor(white: 0.85, alpha: 1)
        background?.layer?.borderColor = (solidLook ? NSColor.systemBlue : NSColor.clear).cgColor
        background?.layer?.borderWidth = solidLook ? 2 : 0
        if finishing {
            dot.isHidden = true
            hint.label.stringValue = "Esc  cancel"
        } else {
            hint.label.stringValue = mode.hint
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
        hint.label.stringValue = ""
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

        badge.label.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.isHidden = true

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 6
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)

        textLabel.font = .systemFont(ofSize: 17)
        textLabel.maximumNumberOfLines = 8
        textLabel.lineBreakMode = .byWordWrapping
        hint.label.font = .systemFont(ofSize: 11)

        for v in [dot, textLabel, hint, badge] { bg.addSubview(v) }
        self.panel = panel
        return panel
    }

    /// Sizes fonts and corners for `s`; frames are sized in `position`.
    private func apply(scale s: CGFloat) {
        guard s != scale else { return }
        scale = s
        badge.label.font = .systemFont(ofSize: 12 * s, weight: .semibold)
        dot.layer?.cornerRadius = 6 * s
        textLabel.font = .systemFont(ofSize: 17 * s)
        hint.label.font = .systemFont(ofSize: 11 * s)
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
        let hasHint = !hint.label.stringValue.isEmpty
        hint.isHidden = !hasHint
        let rowHeight: CGFloat = showsBadge || hasHint ? 20 * s : 0
        let height = pad + textHeight + (rowHeight > 0 ? 8 * s + rowHeight : 0) + pad

        textLabel.frame = NSRect(x: textX, y: height - pad - textHeight, width: textWidth, height: textHeight)
        if hasHint {
            let w = hint.fit(height: 20 * s, hPad: 8 * s)
            hint.frame.origin = NSPoint(x: width - pad - w, y: pad)
        }
        if showsBadge {
            badge.fit(height: 20 * s, hPad: 8 * s)
            badge.frame.origin = NSPoint(x: textX - 4 * s, y: pad)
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

    /// What the focus check found. `unsure` means Accessibility could not tell (an error, a slow
    /// app, or an element of unknown kind); the caller then pastes and also leaves the text on
    /// the clipboard.
    enum Focus {
        case text(String)
        case notText(String)
        case unsure(String)
    }

    /// Roles that never take typed text. Only these, or KeyNav itself in front, count as "no field".
    private static let nonTextRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXList",
        "AXTable", "AXOutline", "AXImage", "AXMenu", "AXMenuBar", "AXMenuItem", "AXSlider",
        "AXTabGroup", "AXToolbar", "AXCell", "AXRow", "AXDisclosureTriangle", "AXLink",
    ]

    /// Checks the focused control of the frontmost app. Asks twice, because Chromium and
    /// Electron apps build their accessibility tree only after the first request.
    static func focus(chromiumBundleIDs: [String]) -> Focus {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .unsure("no frontmost app") }
        let name = app.bundleIdentifier ?? app.localizedName ?? "?"
        if app.processIdentifier == getpid() { return .notText("KeyNav is in front") }
        let axApp = AX.app(app.processIdentifier, timeout: 0.5)
        if chromiumBundleIDs.contains(app.bundleIdentifier ?? "") || isElectron(app) {
            // Chromium-based apps build their accessibility tree only when asked.
            _ = axApp.set("AXManualAccessibility", true)
        }
        var result = check(axApp, app: name)
        if case .text = result { return result }
        usleep(150_000)
        result = check(axApp, app: name)
        return result
    }

    private static func check(_ axApp: AXUIElement, app: String) -> Focus {
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, "AXFocusedUIElement" as CFString, &v)
        guard err == .success, let v, CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return .unsure("\(app): no focused element (AX error \(err.rawValue))")
        }
        let el = v as! AXUIElement
        let role = el.role ?? "?"
        let detail = "\(app): \(role)/\(el.subrole ?? "-")"
        if textRoles.contains(role) { return .text(detail) }
        if el.bool("AXEditable") == true { return .text(detail + " editable") }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(el, "AXSelectedText" as CFString, &settable) == .success, settable.boolValue {
            return .text(detail + " selected-text settable")
        }
        if nonTextRoles.contains(role) { return .notText(detail) }
        return .unsure(detail)
    }

    /// Pastes `text` into the focused field, or puts it on the clipboard if there is clearly no
    /// field. Logs what the check found. Returns a message to show, or nil.
    static func insert(_ text: String, chromiumBundleIDs: [String], from caller: String) -> String? {
        switch focus(chromiumBundleIDs: chromiumBundleIDs) {
        case .text(let detail):
            paste(text)
            log.notice("\(caller, privacy: .public) pasted \(text.count) chars into \(detail, privacy: .public)")
            return nil
        case .unsure(let detail):
            paste(text, keep: true)
            log.notice("\(caller, privacy: .public) pasted \(text.count) chars, unsure of field: \(detail, privacy: .public)")
            return nil
        case .notText(let detail):
            copy(text)
            log.notice("\(caller, privacy: .public) copied \(text.count) chars, no text field: \(detail, privacy: .public)")
            return "No text field is focused, so the text is on the clipboard."
        }
    }

    /// Pastes `text` with ⌘V, then restores the previous clipboard. With `keep`, the text stays
    /// on the clipboard, so the user can paste it by hand if the paste went nowhere.
    static func paste(_ text: String, keep: Bool = false) {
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
        if keep { return }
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

/// A label on a rounded backing, with the text centered vertically.
private final class Pill: NSView {
    let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Sizes the pill to its text at `height`; returns its width.
    @discardableResult
    func fit(height: CGFloat, hPad: CGFloat) -> CGFloat {
        label.sizeToFit()
        let size = label.frame.size
        let width = ceil(size.width + hPad * 2)
        frame.size = NSSize(width: width, height: height)
        label.frame.origin = NSPoint(x: hPad, y: floor((height - size.height) / 2))
        layer?.cornerRadius = height / 2
        return width
    }
}
