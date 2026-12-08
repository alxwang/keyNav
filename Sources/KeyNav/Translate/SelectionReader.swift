import AppKit
import ApplicationServices

/// Reads the selected text in the frontmost app.
/// First through Accessibility (AXSelectedText, no side effects); if the app doesn't expose it
/// (common in Chrome and Electron apps), by sending ⌘C and restoring the clipboard afterwards.
@MainActor
enum SelectionReader {
    struct Selection {
        let text: String
        /// Selection bounds in global top-left (Quartz) coordinates, when the app reports them.
        let bounds: CGRect?
    }

    /// `copyFirstBundleIDs`: apps whose Accessibility selection can't be trusted (Chromium browsers
    /// report stale selections); these are read with ⌘C first. Electron apps are detected automatically.
    static func read(copyFirstBundleIDs: [String], completion: @escaping @MainActor (Selection?) -> Void) {
        let app = NSWorkspace.shared.frontmostApplication
        let copyFirst = app.map { a in
            copyFirstBundleIDs.contains(a.bundleIdentifier ?? "") || isElectron(a)
        } ?? false
        if copyFirst {
            // Keep the Accessibility bounds for placement, but take the text from the clipboard.
            let ax = viaAccessibility()
            viaCopy { copied in
                if let copied {
                    completion(Selection(text: copied.text, bounds: ax?.text == copied.text ? ax?.bounds : nil))
                } else {
                    completion(nil)
                }
            }
            return
        }
        if let s = viaAccessibility() {
            completion(s)
            return
        }
        viaCopy(completion: completion)
    }

    private static func isElectron(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        return FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
    }

    private static func focusedElement() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else { return nil }
        return AX.app(app.processIdentifier, timeout: 0.3).element("AXFocusedUIElement")
    }

    private static func viaAccessibility() -> Selection? {
        guard let el = focusedElement(),
              let text = el.string("AXSelectedText"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Selection(text: text, bounds: bounds(of: el))
    }

    private static func bounds(of el: AXUIElement) -> CGRect? {
        guard let range = el.value("AXSelectedTextRange") else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, "AXBoundsForRange" as CFString, range, &out) == .success,
              let v = out, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &r), r.width > 0 || r.height > 0 else { return nil }
        return r
    }

    // MARK: ⌘C fallback

    private static func viaCopy(completion: @escaping @MainActor (Selection?) -> Void) {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let before = pb.changeCount
        postCopy()
        let deadline = Date().addingTimeInterval(0.5)
        func poll() {
            if pb.changeCount != before {
                let text = pb.string(forType: .string)
                restore(saved, to: pb)
                let t = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                completion(t.isEmpty ? nil : Selection(text: text!, bounds: nil))
            } else if Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
            } else {
                completion(nil)   // nothing selected, or the app ignores ⌘C
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { poll() }
    }

    private static func postCopy() {
        let cKey = KeyLayout.currentMap().first(where: { $0.value == "c" })?.key ?? 8
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: cKey, keyDown: down) else { continue }
            e.flags = .maskCommand
            e.setIntegerValueField(.eventSourceUserData, value: KeyRouter.syntheticTag)
            e.post(tap: .cgSessionEventTap)
        }
    }

    static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let v = item.data(forType: t) { d[t] = v } }
            return d
        }
    }

    static func restore(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        let objs: [NSPasteboardItem] = items.map { d in
            let item = NSPasteboardItem()
            for (t, v) in d { item.setData(v, forType: t) }
            return item
        }
        pb.writeObjects(objs)
    }
}
