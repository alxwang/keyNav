import AppKit

/// The translucent floating bar shown while dictating, near the bottom of the screen with the
/// mouse. It never takes focus, so the text field you're dictating into stays focused.
@MainActor
final class DictationPanel {
    private var panel: NSPanel?
    private let dot = NSView()
    private let textLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    private let width: CGFloat = 640
    private let pad: CGFloat = 16

    var isVisible: Bool { panel?.isVisible == true }

    func showListening() {
        hideWork?.cancel()
        let panel = self.panel ?? makePanel()
        setText("Listening…", placeholder: true)
        hintLabel.stringValue = "Release Space to insert      Esc  cancel"
        dot.isHidden = false
        position(panel)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// The transcript so far; `placeholder` shows it dimmed (status text rather than speech).
    func setText(_ text: String, placeholder: Bool = false) {
        textLabel.stringValue = text
        textLabel.textColor = placeholder ? .secondaryLabelColor : .labelColor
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
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 80),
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

        for v in [dot, textLabel, hintLabel] { bg.addSubview(v) }
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        let textX = pad + 26
        let textWidth = width - textX - pad
        // Long dictations show their end, which is what you're saying now.
        let full = textLabel.stringValue
        let limit = 600
        if full.count > limit { textLabel.stringValue = "…" + full.suffix(limit) }
        let textHeight = min(ceil(textLabel.sizeThatFits(NSSize(width: textWidth, height: 1000)).height), 200)
        let hintHeight: CGFloat = hintLabel.stringValue.isEmpty ? 0 : 16
        let height = pad + textHeight + (hintHeight > 0 ? 6 + hintHeight : 0) + pad

        textLabel.frame = NSRect(x: textX, y: height - pad - textHeight, width: textWidth, height: textHeight)
        hintLabel.frame = NSRect(x: pad, y: pad - 2, width: width - pad * 2, height: hintHeight)
        let dotSize: CGFloat = 12
        dot.frame = NSRect(x: pad + 4, y: height - pad - 11 - dotSize / 2, width: dotSize, height: dotSize)

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = NSRect(x: area.midX - width / 2, y: area.minY + 90, width: width, height: height)
        panel.setFrame(frame, display: true)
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
