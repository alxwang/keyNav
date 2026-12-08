import AppKit

/// A small floating card near the selection showing a translation. It never takes keyboard focus,
/// so the app underneath keeps its selection; Esc or a click elsewhere closes it.
@MainActor
final class TranslatePanel {
    private var panel: NSPanel?
    private let sourceLabel = NSTextField(wrappingLabelWithString: "")
    private let textView = NSTextView()
    private let scroll = NSScrollView()
    private let footer = NSTextField(labelWithString: "")
    private let copyButton = FirstMouseButton(title: "Copy", target: nil, action: nil)
    private var clickMonitor: Any?
    private var anchor: CGRect?
    private var plainResult = ""

    private let width: CGFloat = 520
    private let maxBodyHeight: CGFloat = 560
    private let pad: CGFloat = 14

    var isVisible: Bool { panel?.isVisible == true }

    /// `selection` is in global top-left coordinates; nil places the card by the mouse.
    func show(source: String, selection: CGRect?) {
        let panel = self.panel ?? makePanel()
        anchor = selection
        let oneLine = source.replacingOccurrences(of: "\n", with: " ")
        sourceLabel.stringValue = oneLine.count > 160 ? String(oneLine.prefix(160)) + "…" : oneLine
        setStatus("Translating…")
        layout(panel)
        panel.orderFrontRegardless()
        installClickMonitor()
    }

    func setStatus(_ text: String) {
        setBody(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.secondaryLabelColor,
        ]), plain: "", footer: "")
    }

    func setError(_ text: String, footer: String = "") {
        setBody(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.systemRed,
        ]), plain: "", footer: footer)
    }

    func setBody(_ body: NSAttributedString, plain: String, footer text: String) {
        textView.textStorage?.setAttributedString(body)
        plainResult = plain
        footer.stringValue = text
        copyButton.isHidden = plain.isEmpty
        if let panel, panel.isVisible { layout(panel) }
    }

    func hide() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        panel?.orderOut(nil)
    }

    // MARK: Building

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let bg = NSVisualEffectView()
        bg.material = .popover
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.masksToBounds = true
        panel.contentView = bg

        sourceLabel.font = .systemFont(ofSize: 12)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.maximumNumberOfLines = 3
        sourceLabel.lineBreakMode = .byTruncatingTail

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor
        copyButton.bezelStyle = .inline
        copyButton.controlSize = .small
        copyButton.target = self
        copyButton.action = #selector(copyResult)

        for v in [sourceLabel, scroll, footer, copyButton] as [NSView] { bg.addSubview(v) }
        self.panel = panel
        return panel
    }

    @objc private func copyResult() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(plainResult, forType: .string)
        footer.stringValue = "Copied"
    }

    private func layout(_ panel: NSPanel) {
        let inner = width - pad * 2
        let sourceHeight = ceil(sourceLabel.sizeThatFits(NSSize(width: inner, height: 200)).height)
        // Measure the text itself at the card's width (the text view may not have laid out yet).
        let text = textView.textStorage ?? NSTextStorage()
        let used = text.boundingRect(with: NSSize(width: inner, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let fullHeight = max(ceil(used) + 4, 20)
        let bodyHeight = min(fullHeight, maxBodyHeight)
        textView.textContainer?.containerSize = NSSize(width: inner, height: .greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: inner, height: fullHeight)
        let footerHeight: CGFloat = 18
        let height = pad + sourceHeight + 8 + bodyHeight + 8 + footerHeight + pad - 4

        var y = height - pad - sourceHeight
        sourceLabel.frame = NSRect(x: pad, y: y, width: inner, height: sourceHeight)
        y -= 8 + bodyHeight
        scroll.frame = NSRect(x: pad, y: y, width: inner, height: bodyHeight)
        footer.frame = NSRect(x: pad, y: pad - 6, width: inner - 60, height: footerHeight)
        copyButton.frame = NSRect(x: width - pad - 52, y: pad - 8, width: 52, height: 20)

        panel.setFrame(placement(size: NSSize(width: width, height: height)), display: true)
    }

    /// Below the selection if it fits, otherwise above it; clamped to the screen.
    private func placement(size: NSSize) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let target: NSRect
        if let a = anchor {
            target = NSRect(x: a.minX, y: primaryHeight - a.maxY, width: max(a.width, 1), height: max(a.height, 1))
        } else {
            let m = NSEvent.mouseLocation
            target = NSRect(x: m.x, y: m.y - 10, width: 1, height: 20)
        }
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(target) }) ?? NSScreen.main
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = NSPoint(x: target.minX, y: target.minY - 8 - size.height)
        if origin.y < area.minY { origin.y = target.maxY + 8 }
        origin.x = min(max(origin.x, area.minX + 8), area.maxX - size.width - 8)
        origin.y = min(max(origin.y, area.minY + 8), area.maxY - size.height - 8)
        return NSRect(origin: origin, size: size)
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        // Global monitors only see clicks in other apps, so clicks inside the card don't close it.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }
}

/// Lets a button work on the first click even though the panel never becomes key.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
