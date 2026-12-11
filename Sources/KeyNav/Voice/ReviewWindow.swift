import AppKit

/// The review window: dictated text you can edit, clean up with the local model, translate, and
/// then send somewhere. Solid and focused (unlike the see-through quick bar); stays open until
/// you choose. Holding Space while it's open dictates more text into it.
///
/// The text has two bases, the original and its translation (⌘T flips between them), and each
/// base has its own versions: as spoken/translated (⌘0), light cleanup (⌘1) and rewrite (⌘2).
/// So cleaning up after translating works on the translation.
@MainActor
final class ReviewWindow: NSObject, NSTextViewDelegate, NSWindowDelegate {
    var onToast: ((String) -> Void)?

    private var window: ReviewPanel?
    private let textView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    /// Results of the wording check, under the text. Never changes the text.
    private let checkLabel = NSTextField(wrappingLabelWithString: "")
    private var check: GenerationState?
    private var checkWork: DispatchWorkItem?
    private var checkedText: String?
    private var levelButtons: [PolishLevel: NSButton] = [:]
    private var translateButton: NSButton?
    private var actionButtons: [NSButton] = []
    /// Every version made so far; edits update the version on screen.
    private var versions: [Base: [PolishLevel: String]] = [:]
    private var base: Base = .original
    private var level: PolishLevel = .none
    /// The last version looked at in each base, so ⌘T flips back to where you were.
    private var lastLevel: [Base: PolishLevel] = [:]
    /// Which version of the original was translated (editing it makes the translation stale).
    private var translatedFrom: PolishLevel?
    private var translationEngine = ""
    private var target: NSRunningApplication?
    private var settings = Settings()
    private var generation: GenerationState?
    private var busy = false { didSet { updateButtons() } }

    /// Drawing scale for the screen the window is on (see UIScale); 0 until built.
    private var scale: CGFloat = 0
    /// Redraws the wording-check result (after a rescale).
    private var renderCheck: (() -> Void)?

    var isVisible: Bool { window?.isVisible == true }

    func show(text: String, target: NSRunningApplication?, settings: Settings) {
        self.target = target
        self.settings = settings
        generation?.stop()
        busy = false
        let window = window(scale: UIScale.scale(for: UIScale.mouseScreen))
        reset(to: text)
        position(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        PlaceLookup.shared.refresh()
    }

    /// More dictation while the window is open: added at the end.
    func append(_ text: String) {
        guard isVisible, !busy else { return }
        let existing = textView.string
        let joiner = existing.isEmpty || existing.hasSuffix("\n") || existing.hasSuffix(" ") ? "" : " "
        // What's on screen becomes the new original; earlier versions no longer match it.
        reset(to: existing + joiner + text)
        window?.makeKeyAndOrderFront(nil)
    }

    private func reset(to text: String) {
        versions = [.original: [.none: text]]
        lastLevel = [:]
        translatedFrom = nil
        display(.original, .none)
    }

    /// Every way of closing (Esc, Copy, Notes, Insert, the close button) hands focus back to the app
    /// dictation started in; otherwise KeyNav stays active with no window and the next dictation finds
    /// no text field.
    func close() {
        stopCheck()
        generation?.stop()
        generation = nil
        busy = false
        let wasVisible = isVisible
        window?.orderOut(nil)
        if wasVisible { restoreFocus() }
    }

    private func restoreFocus() {
        if let target, !target.isTerminated {
            target.activate()
            return
        }
        // Started from one of KeyNav's own windows: go back to it if it's still open, else let macOS
        // bring forward the app that was in front before.
        if let other = NSApp.windows.first(where: { $0 !== window && $0.isVisible && $0.canBecomeKey && !($0 is NSPanel && $0.level == .statusBar) }) {
            other.makeKeyAndOrderFront(nil)
        } else {
            NSApp.deactivate()
        }
    }

    // MARK: Actions

    @objc private func showOriginal() { show(level: .none) }
    @objc private func lightCleanup() { show(level: .light) }
    @objc private func rewrite() { show(level: .rewrite) }

    @objc private func insert() {
        let text = textView.string
        guard !text.isEmpty else { return }
        close()
        let target = target
        target?.activate()
        // Give the app a moment to bring its window and text field back into focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if let message = TextInserter.insert(text, chromiumBundleIDs: self?.settings.chromiumBundleIDs ?? [], from: "review") {
                self?.onToast?(message)
            }
        }
    }

    @objc private func copyText() {
        let text = textView.string
        guard !text.isEmpty else { return }
        TextInserter.copy(text)
        close()
        onToast?("Copied to the clipboard.")
    }

    /// ⌘T flips between the original and its translation, translating the version on screen the
    /// first time. Insert, Copy, Notes and cleanup all work on the translation like on the original.
    @objc private func translate() {
        guard !busy else { return }
        stopCheck()
        if base == .translation {
            display(.original, lastLevel[.original] ?? translatedFrom ?? .none)
            return
        }
        if translatedFrom == level, versions[.translation] != nil {
            display(.translation, lastLevel[.translation] ?? .none)
            return
        }
        let source = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { return }
        let from = level
        let target = TextClassifier.target(for: source)
        let state = GenerationState()
        generation = state
        busy = true
        base = .translation
        level = .none
        setStatus("Translating to \(target.name)…")
        Task {
            do {
                let (text, engine) = try await runTranslation(source, target: target, state: state)
                guard !state.isStopped else { return }
                versions[.translation] = [.none: text]
                lastLevel[.translation] = nil
                translatedFrom = from
                translationEngine = engine
                display(.translation, .none)
                log.notice("review translated \(source.count) → \(text.count) chars via \(engine, privacy: .public)")
            } catch {
                guard !state.isStopped else { return }
                display(.original, from)
                setStatus("Translation failed: \(error.localizedDescription)", error: true)
            }
            busy = false
        }
    }

    /// Local model when it's chosen and downloaded (streams into the text view); otherwise the
    /// free web translator, falling back to the local model if that fails.
    private func runTranslation(_ text: String, target: (code: String, name: String),
                                state: GenerationState) async throws -> (String, String) {
        let localReady = LocalModel.isInstalled
        if !(settings.aiEngine == .local && localReady) {
            do {
                let r = try await FreeTranslator.translate(text, target: target.code)
                return (r.text, r.service)
            } catch where localReady {
                log.error("review: web translation failed, using local: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard localReady else {
            throw NSError(domain: "KeyNav", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Download the local translation model in Settings → Translate."])
        }
        try await LlamaEngine.shared.generate(
            prompt: LocalModel.prompt(for: text, targetCode: target.code),
            modelPath: LocalModel.path.path,
            onLoading: {
                Task { @MainActor in self.setStatus("Loading \(LocalModel.displayName)… (first use takes a few seconds)") }
            },
            onText: { partial in
                state.text = partial
                Task { @MainActor in
                    guard !state.isStopped else { return }
                    self.setText(partial)
                }
                return !state.isStopped
            })
        let out = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (out.isEmpty ? text : out, "\(LocalModel.displayName) (local)")
    }

    @objc private func saveToNotes() {
        let text = textView.string
        guard !text.isEmpty else { return }
        let title = NotesWriter.title(place: PlaceLookup.shared.placeName)
        setStatus("Saving to Notes…")
        do {
            try NotesWriter.save(title: title, body: text)
            close()
            onToast?("Saved to Notes: \(title)")
            log.notice("review saved a note (\(text.count) chars)")
        } catch {
            setStatus(error.localizedDescription, error: true)
        }
    }

    @objc private func cancel() { close() }

    // MARK: Versions

    private func display(_ base: Base, _ level: PolishLevel) {
        guard let text = versions[base]?[level] else { return }
        self.base = base
        self.level = level
        lastLevel[base] = level
        setText(text)
        setStatus(statusText)
        updateButtons()
        scheduleCheck(after: 0.3)
    }

    private var statusText: String {
        switch (base, level) {
        case (.original, .none): "Original"
        case (.original, _): level.title
        case (.translation, .none): "Translation · \(translationEngine)"
        case (.translation, _): "Translation · \(level.title)"
        }
    }

    private func show(level: PolishLevel) {
        guard !busy else { return }
        stopCheck()
        if versions[base]?[level] != nil {
            if level != self.level { display(base, level) }
            return
        }
        let spec = settings.polishModel.spec
        guard spec.isInstalled else {
            setStatus("Download a cleanup model first: Settings → Voice.", error: true)
            return
        }
        // Clean up this base as it stands now (including your edits to it).
        let base = base
        let previous = self.level
        guard let source = versions[base]?[.none] else { return }
        let state = GenerationState()
        generation = state
        busy = true
        self.level = level
        updateButtons()
        setStatus("\(base == .translation ? "Translation · " : "")\(level.title) …")
        let started = Date()
        Task {
            do {
                try await LlamaEngine.shared.generate(
                    prompt: Polisher.prompt(for: source), system: Polisher.system(for: level),
                    replyPrefix: Polisher.replyPrefix, sampling: Polisher.sampling,
                    modelPath: spec.path.path, maxTokens: max(256, source.count * 3),
                    onLoading: {
                        Task { @MainActor in self.setStatus("Loading \(spec.name)… (first use takes a few seconds)") }
                    },
                    onText: { partial in
                        state.text = partial
                        Task { @MainActor in
                            guard !state.isStopped else { return }
                            let shown = Polisher.clean(partial)
                            if !shown.isEmpty { self.setText(shown) }
                        }
                        return !state.isStopped
                    })
                guard !state.isStopped else { return }
                let text = Polisher.clean(state.text)
                versions[base, default: [:]][level] = text.isEmpty ? source : text
                display(base, level)
                log.notice("review \(level == .light ? "light cleanup" : "rewrite", privacy: .public) of \(base == .translation ? "translation" : "original", privacy: .public) \(source.count) → \(text.count) chars in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s")
            } catch {
                guard !state.isStopped else { return }
                display(base, previous)
                setStatus("Cleanup failed: \(error.localizedDescription)", error: true)
            }
            busy = false
        }
    }

    // MARK: Text

    func textDidChange(_ notification: Notification) {
        guard !busy else { return }
        let text = textView.string
        // Editing the unedited text makes that base's cleanups stale.
        if level == .none { versions[base] = [.none: text] } else { versions[base, default: [:]][level] = text }
        // Editing the original that was translated makes the translation stale.
        if base == .original, level == .none || level == translatedFrom {
            versions[.translation] = nil
            translatedFrom = nil
            lastLevel[.translation] = nil
        }
        scheduleCheck(after: 1.5)
    }

    // MARK: Wording check

    /// Checks the text on screen once you pause: unfair stereotypes, misleading claims, unfinished
    /// work described as done. It only points things out; what to change is up to you.
    private func scheduleCheck(after delay: TimeInterval) {
        checkWork?.cancel()
        guard settings.reviewCheck else { showCheck(nil); return }
        let work = DispatchWorkItem { [weak self] in self?.runCheck() }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopCheck() {
        checkWork?.cancel()
        check?.stop()
        check = nil
        if checkedText == nil { showCheck(nil) }
    }

    private func runCheck() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, isVisible, text.count >= 4, text != checkedText else { return }
        let spec = settings.polishModel.spec
        guard spec.isInstalled else {
            showCheck("Download the cleanup model (Settings → Voice) to have your wording checked.", color: .tertiaryLabelColor)
            return
        }
        check?.stop()
        let state = GenerationState()
        check = state
        checkedText = nil
        showCheck("Checking wording…", color: .tertiaryLabelColor)
        let started = Date()
        Task {
            do {
                try await LlamaEngine.shared.generate(
                    prompt: WordingCheck.prompt(for: text), system: WordingCheck.system,
                    replyPrefix: Polisher.replyPrefix, sampling: Polisher.sampling,
                    modelPath: spec.path.path, maxTokens: 400,
                    onLoading: {},
                    onText: { partial in
                        state.text = partial
                        return !state.isStopped
                    })
            } catch {
                guard !state.isStopped else { return }
                log.error("wording check failed: \(error.localizedDescription, privacy: .public)")
                showCheck(nil)
                return
            }
            // Ignore results for text that has changed since.
            guard !state.isStopped,
                  textView.string.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return }
            check = nil
            checkedText = text
            let issues = WordingCheck.parse(state.text)
            log.notice("wording check: \(issues.count) issue(s) in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s")
            if issues.isEmpty {
                showCheck("✓ Nothing to flag in the wording.", color: .tertiaryLabelColor)
            } else {
                showIssues(issues)
            }
        }
    }

    private func showIssues(_ issues: [WordingCheck.Issue]) {
        renderCheck = { [weak self] in self?.showIssues(issues) }
        let size = 12 * scale
        let out = NSMutableAttributedString()
        let head: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.systemOrange]
        let quote: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.labelColor]
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]
        out.append(NSAttributedString(string: "⚠ Worth a second look (the text is unchanged):", attributes: head))
        for i in issues {
            out.append(NSAttributedString(string: "\n“\(i.quote)”", attributes: quote))
            out.append(NSAttributedString(string: " — \(i.problem)", attributes: body))
            if !i.suggestion.isEmpty {
                out.append(NSAttributedString(string: " Maybe: “\(i.suggestion)”", attributes: body))
            }
        }
        checkLabel.attributedStringValue = out
        checkLabel.isHidden = false
    }

    private func showCheck(_ text: String?, color: NSColor = .secondaryLabelColor) {
        renderCheck = { [weak self] in self?.showCheck(text, color: color) }
        checkLabel.isHidden = text == nil
        checkLabel.attributedStringValue = NSAttributedString(string: text ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 12 * max(scale, 1)), .foregroundColor: color])
    }

    private func setText(_ text: String) {
        textView.string = text
        textView.scrollToEndOfDocument(nil)
    }

    private func setStatus(_ text: String, error: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func updateButtons() {
        for (l, button) in levelButtons {
            button.isEnabled = !busy
            button.state = l == level ? .on : .off
        }
        levelButtons[.none]?.title = base == .translation ? "Translation  ⌘0" : "Original  ⌘0"
        translateButton?.isEnabled = !busy
        translateButton?.state = base == .translation ? .on : .off
        actionButtons.forEach { $0.isEnabled = !busy }
        textView.isEditable = !busy
    }

    func windowWillClose(_ notification: Notification) {
        generation?.stop()
        stopCheck()
        // The close button: the window is closing on its own, so only hand focus back.
        DispatchQueue.main.async { [weak self] in self?.restoreFocus() }
    }

    // MARK: Size

    /// Dragged to another screen: redraw at that screen's size.
    func windowDidChangeScreen(_ notification: Notification) {
        guard let window, window.isVisible else { return }
        let s = UIScale.scale(for: window.screen)
        if abs(s - scale) > 0.01 { rescale(to: s) }
    }

    /// ⌘= / ⌘− : bigger or smaller on this kind of screen (remembered). ⌥⌘0: back to automatic.
    private func zoom(_ steps: Int) {
        let screen = window?.screen ?? UIScale.mouseScreen
        if steps == 0 { UIScale.reset(on: screen) } else { UIScale.adjust(steps, on: screen) }
        rescale(to: UIScale.scale(for: screen))
    }

    private func rescale(to s: CGFloat) {
        guard let old = window else { return }
        let center = NSPoint(x: old.frame.midX, y: old.frame.midY)
        let area = old.screen?.visibleFrame
        let new = window(scale: s)
        var frame = new.frame
        frame.origin = NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
        if let area {
            frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        }
        new.setFrame(frame, display: true)
        new.invalidateShadow()
        new.makeKeyAndOrderFront(nil)
        new.makeFirstResponder(textView)
        updateButtons()
        renderCheck?()
    }

    /// The window drawn at scale `s`, rebuilt if it was built at another scale.
    private func window(scale s: CGFloat) -> ReviewPanel {
        if let window, abs(s - scale) < 0.01 { return window }
        let selection = textView.selectedRange()
        if let old = window {
            old.delegate = nil
            old.orderOut(nil)
            old.contentView = nil
            old.close()
        }
        scale = s
        let window = makeWindow()
        textView.setSelectedRange(selection)
        return window
    }

    // MARK: Building

    private func makeWindow() -> ReviewPanel {
        let s = scale
        let window = ReviewPanel(contentRect: NSRect(x: 0, y: 0, width: 680 * s, height: 360 * s),
                                 styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // it's closed when rebuilt at another size
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovableByWindowBackground = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(white: 0.13, alpha: 1)   // solid: this is the "formal" step
        window.isOpaque = true
        window.minSize = NSSize(width: 560 * s, height: 280 * s)
        window.onZoom = { [weak self] steps in self?.zoom(steps) }
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self

        let title = NSTextField(labelWithString: "▣ Review")
        title.font = .systemFont(ofSize: 14 * s, weight: .semibold)
        title.textColor = .systemBlue
        statusLabel.font = .systemFont(ofSize: 12 * s)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [title, NSView(), statusLabel])
        header.distribution = .fill

        textView.delegate = self
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 16 * s)
        textView.textColor = .labelColor
        textView.backgroundColor = NSColor(white: 0.08, alpha: 1)
        textView.insertionPointColor = .systemBlue
        textView.textContainerInset = NSSize(width: 10 * s, height: 10 * s)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8 * s
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 150 * s).isActive = true

        // Row 1: versions of the text.
        let original = button("Original  ⌘0", #selector(showOriginal), key: "0", mods: .command, toggle: true)
        let light = button("✦ Light cleanup  ⌘1", #selector(lightCleanup), key: "1", mods: .command, toggle: true)
        let rewrite = button("✦✦ Rewrite  ⌘2", #selector(rewrite), key: "2", mods: .command, toggle: true)
        let translate = button("文A Translate  ⌘T", #selector(translate), key: "t", mods: .command, toggle: true)
        levelButtons = [.none: original, .light: light, .rewrite: rewrite]
        translateButton = translate
        let row1 = NSStackView(views: [original, light, rewrite, translate])

        // Row 2: where it goes.
        let copy = button("Copy  ⇧⌘C", #selector(copyText), key: "c", mods: [.command, .shift])
        let notes = button("Notes  ⌘N", #selector(saveToNotes), key: "n", mods: .command)
        let cancel = button("Cancel  Esc", #selector(cancel), key: "\u{1b}", mods: [])
        let insert = button("Insert  ⌘↩", #selector(insert), key: "\r", mods: .command)
        insert.bezelColor = .systemBlue
        actionButtons = [copy, notes, insert]
        let more = NSTextField(labelWithString: "Hold Space to add more")
        more.font = .systemFont(ofSize: 11 * s)
        more.textColor = .tertiaryLabelColor
        let row2 = NSStackView(views: [copy, notes, NSView(), more, cancel, insert])

        checkLabel.isSelectable = true
        checkLabel.isHidden = true
        checkLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        let stack = NSStackView(views: [header, scroll, checkLabel, row1, row2])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12 * s
        row1.spacing = 8 * s
        row2.spacing = 8 * s
        stack.edgeInsets = NSEdgeInsets(top: 28 + 6 * s, left: 18 * s, bottom: 18 * s, right: 18 * s)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in [header, scroll, checkLabel, row1, row2] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36 * s).isActive = true
        }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        self.window = window
        return window
    }

    private func button(_ title: String, _ action: Selector, key: String, mods: NSEvent.ModifierFlags,
                        toggle: Bool = false) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        // A push button that can be any height, so it grows with the scale.
        b.bezelStyle = .flexiblePush
        if toggle { b.setButtonType(.pushOnPushOff) }
        b.keyEquivalent = key
        b.keyEquivalentModifierMask = mods
        b.controlSize = .large
        b.font = .systemFont(ofSize: 13 * scale)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.heightAnchor.constraint(equalToConstant: 30 * scale).isActive = true
        return b
    }

    private func position(_ window: NSWindow) {
        let screen = UIScale.mouseScreen
        let area = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.minY + 90))
        window.invalidateShadow()
    }
}

/// What the versions are made from: the original text or its translation.
private enum Base: Hashable { case original, translation }

/// A floating panel that can take keyboard focus (for editing the text).
final class ReviewPanel: NSPanel {
    /// ⌘= / ⌘+ (+1), ⌘− (−1), ⌥⌘0 (0: automatic size).
    var onZoom: ((Int) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        let key = event.charactersIgnoringModifiers ?? ""
        if mods == .command, key == "=" || key == "+" { onZoom?(1); return true }
        if mods == .command, key == "-" { onZoom?(-1); return true }
        if mods == [.command, .option], key == "0" || key == "º" { onZoom?(0); return true }
        return super.performKeyEquivalent(with: event)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
