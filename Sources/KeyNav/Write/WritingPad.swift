import AppKit
import WebKit

/// A floating window with a web writing app (Grammarly's editor by default). The web view uses the
/// default persistent data store, so a login done once inside the pad is remembered across launches.
/// The window is created on first use and only hidden afterwards, so it reopens instantly with the
/// document still open.
///
/// The shortcut opens it. Esc (or the shortcut again) closes it, asking first if something was
/// written. ⌘↩ puts the document's text into the app that was in front before. Dictation while the
/// pad is in front types into the document.
///
/// With "new document each time", one blank Grammarly document is kept ready (its address is saved,
/// so it is reused after a restart too). It is only replaced once something has been written in it,
/// so blank "Untitled" documents don't pile up on the site.
@MainActor
final class WritingPad: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    nonisolated static let defaultURL = "https://app.grammarly.com/"

    private var window: NSPanel?
    private var webView: WKWebView?
    private var loadedURL: URL?
    private var keyMonitor: Any?
    private var popups: [(web: WKWebView, window: NSPanel)] = []
    /// The app that was in front before the pad opened; it gets focus (and ⌘↩ text) back.
    private var previousApp: NSRunningApplication?
    private var chromiumBundleIDs: [String] = []
    var onToast: ((String) -> Void)?
    /// Set while loading the home page: when it finishes, click its New doc button.
    private var wantsNewDoc = false
    /// A blank document is set up while the pad is hidden, so opening it is instant.
    private enum NewDoc { case none, preparing, ready }
    private var newDoc = NewDoc.none
    private var newDocEnabled = false
    /// Set while loading the saved blank document: when it finishes, check it is still blank.
    private var wantsBlankCheck = false
    private var confirming = false
    /// New doc was clicked: the next page the pad loads is the new document.
    private var awaitingNewDoc = false
    private static let blankDocKey = "writingPadBlankDoc"
    private var blankDocURL: URL? {
        get { UserDefaults.standard.string(forKey: Self.blankDocKey).flatMap(URL.init(string:)) }
        set { UserDefaults.standard.set(newValue?.absoluteString, forKey: Self.blankDocKey) }
    }
    private static let messageName = "keynavPad"

    var isVisible: Bool { window?.isVisible == true }
    /// The pad is the window the user is typing in.
    var isKey: Bool { window?.isKeyWindow == true }

    func toggle(settings: Settings) {
        if isVisible && NSApp.isActive && isKey { requestClose(); return }
        show(settings: settings)
    }

    func show(settings: Settings) {
        chromiumBundleIDs = settings.chromiumBundleIDs
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != getpid() { previousApp = front }

        let window = self.window ?? makeWindow()
        placeOnMouseScreen(window)
        newDocEnabled = settings.writingPadNewDoc
        if newDocEnabled {
            // Normally a blank document is already waiting (prepared while hidden); else make one now.
            if newDoc == .none { prepareNewDoc(settings: settings) }
        } else {
            let url = Self.pageURL(settings)
            if url != loadedURL {
                loadedURL = url
                webView?.load(URLRequest(url: url))
            }
        }
        // Cooperative NSApp.activate() is often refused for a background (accessory) app; force it.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(webView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let window = self.window, window.isVisible, !window.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self.webView)
        }
        installKeyMonitor()
        focusEditor()
        log.notice("writing pad shown (\(String(describing: self.newDoc), privacy: .public))")
    }

    private static func pageURL(_ settings: Settings) -> URL {
        URL(string: settings.writingPadURL.trimmingCharacters(in: .whitespaces)) ?? URL(string: defaultURL)!
    }

    /// Gets a blank document ready in the (hidden) pad, so the next open shows it at once: the saved
    /// blank document if it is still blank, else a new one from the home page's New doc button.
    /// Also called shortly after launch.
    func prepareNewDoc(settings: Settings, reuseSaved: Bool = true) {
        guard settings.writingPadNewDoc else { return }
        newDocEnabled = true
        let window = self.window ?? makeWindow()
        if !window.isVisible { placeOnMouseScreen(window) }   // give the page a real size to lay out in
        newDoc = .preparing
        let url: URL
        if reuseSaved, let saved = blankDocURL {
            url = saved
            wantsBlankCheck = true
        } else {
            url = Self.pageURL(settings)
            wantsNewDoc = true
        }
        loadedURL = url
        webView?.load(URLRequest(url: url))
    }

    /// Grammarly's editor (a Slate text box); other editors as a fallback.
    private static let editorJS = "(document.querySelector('.kr-slate-editor[role=\"textbox\"]') || document.querySelector('.ql-editor') || document.querySelector('[contenteditable=\"true\"]'))"

    private func focusEditor() {
        webView?.evaluateJavaScript("(() => { const el = \(Self.editorJS); if (el) el.focus(); })()")
    }

    func hide() {
        guard let window, window.isVisible else { return }
        removeKeyMonitor()
        window.orderOut(nil)
        previousApp?.activate()
        log.notice("writing pad hidden")
        guard newDocEnabled, newDoc != .preparing else { return }
        // Keep the document if nothing was written in it; otherwise it is the user's now, and a fresh
        // one is set up for next time.
        textLength { [weak self] length in
            guard let self, !self.isVisible, self.newDoc != .preparing else { return }
            if length == 0 { self.newDoc = .ready; return }
            self.retireUsedDoc()
        }
    }

    // MARK: Document names

    /// Name of the blank document kept ready, so it's easy to recognize (and leave alone) on the site.
    static let blankName = "KeyNav Writing Pad · blank, don't edit"

    /// Something was written in the waiting document: give it a title that sums it up, then set up a
    /// new blank document for next time.
    private func retireUsedDoc() {
        newDoc = .preparing   // nothing else starts a new document meanwhile
        blankDocURL = nil
        webView?.evaluateJavaScript(Self.textJS) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let text = (result as? String) ?? ""
                let settings = SettingsStore.shared.settings
                Task { @MainActor in
                    let title = await DocTitle.make(for: text, settings: settings)
                    self.rename(to: title) {
                        // Give the site a moment to save the name before the page is replaced.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                            self?.prepareNewDoc(settings: SettingsStore.shared.settings, reuseSaved: false)
                        }
                    }
                }
            }
        }
    }

    /// Sets the document's name in Grammarly's name field, the way typing it would.
    private func rename(to name: String, then done: (() -> Void)? = nil) {
        let js = """
        (() => {
          const fields = [...document.querySelectorAll('input[aria-label="Document name"]')];
          if (!fields.length) return 'no name field';
          const name = \(Self.jsString(name));
          if (fields.every(f => f.value === name)) return 'same';
          const set = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
          for (const f of fields) {
            f.focus();
            set.call(f, name);
            f.dispatchEvent(new Event('input', { bubbles: true }));
            f.dispatchEvent(new Event('change', { bubbles: true }));
            f.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
            f.blur();
          }
          return 'renamed';
        })()
        """
        webView?.evaluateJavaScript(js) { result, error in
            MainActor.assumeIsolated {
                let outcome = (result as? String) ?? error?.localizedDescription ?? "?"
                log.notice("writing pad rename: \(outcome, privacy: .public)")
                done?()
            }
        }
    }

    /// Characters in the document, or -1 if there is no editor on the page.
    private func textLength(_ done: @escaping (Int) -> Void) {
        guard let webView else { done(-1); return }
        webView.evaluateJavaScript("(() => { const el = \(Self.editorJS); return el ? el.innerText.trim().length : -1; })()") { result, _ in
            MainActor.assumeIsolated { done((result as? Int) ?? -1) }
        }
    }

    /// Esc, ⌘W, the close button or the shortcut: close at once if nothing was written, else ask.
    func requestClose() {
        guard isVisible, !confirming else { return }
        textLength { [weak self] length in
            guard let self, self.isVisible else { return }
            guard length > 0, let window = self.window else { self.hide(); return }
            self.confirming = true
            let alert = NSAlert()
            alert.messageText = "Close the writing pad?"
            alert.informativeText = "Grammarly keeps what you wrote in your documents. To use it here, press ⌘↩ instead: it goes into the app you came from."
            alert.addButton(withTitle: "Close")
            let keep = alert.addButton(withTitle: "Keep Writing")
            keep.keyEquivalent = "\u{1b}"
            alert.beginSheetModal(for: window) { [weak self] response in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.confirming = false
                    if response == .alertFirstButtonReturn { self.hide() } else { self.focusEditor() }
                }
            }
        }
    }

    /// Types `text` at the cursor in the document (used by dictation). False if there is no text field
    /// with focus in the page.
    func type(_ text: String, completion: @escaping (Bool) -> Void) {
        guard let webView, isKey else { completion(false); return }
        let js = """
        (() => {
          const el = document.activeElement;
          if (!el || !(el.isContentEditable || el.tagName === 'TEXTAREA' || el.tagName === 'INPUT')) return false;
          return document.execCommand('insertText', false, \(Self.jsString(text)));
        })()
        """
        webView.evaluateJavaScript(js) { result, error in
            if let error { log.error("writing pad typing failed: \(error.localizedDescription, privacy: .public)") }
            completion((result as? Bool) == true)
        }
    }

    /// ⌘↩: the document's text goes into the app that was in front before.
    private func sendToPreviousApp() {
        guard let webView else { return }
        webView.evaluateJavaScript(Self.textJS) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let text = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !text.isEmpty else {
                    self.onToast?("Couldn't find the document text. Select it, then ⌘C.")
                    return
                }
                guard let target = self.previousApp else {
                    TextInserter.copy(text)
                    self.onToast?("Copied. No app to put it into.")
                    return
                }
                self.hide()
                target.activate()
                let ids = self.chromiumBundleIDs
                // Give the app a moment to bring its window and text field back into focus.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    if let message = TextInserter.insert(text, chromiumBundleIDs: ids, from: "writing pad") {
                        self?.onToast?(message)
                    }
                }
            }
        }
    }

    private static let textJS = "(() => { const el = \(editorJS); return el ? el.innerText : null; })()"

    private static func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return "\(array)[0]"
    }

    // MARK: Setup

    private func makeWindow() -> NSPanel {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // persistent cookies: stay logged in
        // Present as Safari so the site doesn't treat the embedded view as an unsupported browser.
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        config.userContentController.add(self, name: Self.messageName)
        // Keep running while hidden, so the next blank document can be set up in the background.
        config.preferences.inactiveSchedulingPolicy = .none
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true

        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Writing Pad      Esc close    ⌘↩ insert into the app you came from"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = web
        window.delegate = self
        window.minSize = NSSize(width: 520, height: 400)
        if !window.setFrameUsingName(Self.frameName) { window.setFrame(Self.defaultFrame(on: Self.mouseScreen()), display: false) }
        window.setFrameAutosaveName(Self.frameName)

        self.window = window
        self.webView = web
        return window
    }

    private static let frameName = "KeyNavWritingPad.v2"   // v2: wider default; drops the old saved size

    private static func mouseScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    }

    /// Up to 1440 pt wide (90% of the screen at most) and 85% of the screen's height, centered.
    private static func defaultFrame(on screen: NSScreen?) -> NSRect {
        let v = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let w = min(1440, v.width * 0.9), h = min(1100, v.height * 0.85)
        return NSRect(x: v.midX - w / 2, y: v.midY - h / 2, width: w, height: h)
    }

    /// Keep the user's size and place, unless the window is on another screen than the mouse: then
    /// center it (same size, made to fit) on the mouse's screen.
    private func placeOnMouseScreen(_ window: NSWindow) {
        guard let screen = Self.mouseScreen(), !screen.visibleFrame.contains(window.frame) else { return }
        let v = screen.visibleFrame
        let w = min(window.frame.width, v.width), h = min(window.frame.height, v.height)
        window.setFrame(NSRect(x: v.midX - w / 2, y: v.midY - h / 2, width: w, height: h), display: false)
    }

    // MARK: Keys

    /// Esc and ⌘W close (asking first if something was written), ⌘↩ sends the text, ⌘R reloads.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == KeyLayout.escape, mods.isEmpty { self.requestClose(); return nil }
            guard mods == .command else { return event }
            if event.keyCode == KeyLayout.returnKey { self.sendToPreviousApp(); return nil }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w": self.requestClose(); return nil
            case "r": self.webView?.reload(); return nil
            default: return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === window {
            requestClose()
            return false
        }
        if let i = popups.firstIndex(where: { $0.window === sender }) { closePopup(at: i) }
        return false
    }

    // MARK: WKUIDelegate

    /// Pop-ups (Google/Apple sign-in) open in a real child window built from the configuration
    /// WebKit hands us, so `window.opener` works and the sign-in result reaches the main page.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.uiDelegate = self
        child.navigationDelegate = self
        let size = NSSize(width: CGFloat(windowFeatures.width?.doubleValue ?? 500),
                          height: CGFloat(windowFeatures.height?.doubleValue ?? 650))
        let popup = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        popup.title = "Sign in"
        popup.level = .floating + 1
        popup.isReleasedWhenClosed = false
        popup.hidesOnDeactivate = false
        popup.contentView = child
        popup.delegate = self
        if let window {
            let f = window.frame
            popup.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
        } else {
            popup.center()
        }
        popup.makeKeyAndOrderFront(nil)
        popups.append((child, popup))
        return child
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let i = popups.firstIndex(where: { $0.web === webView }) { closePopup(at: i) }
    }

    private func closePopup(at index: Int) {
        let (web, popup) = popups.remove(at: index)
        web.stopLoading()
        popup.delegate = nil
        popup.orderOut(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: New document

    /// Waits up to 15 s for the app to draw its New doc button, then clicks it. Reports what it did.
    private static let clickNewDocJS = """
    (() => {
      const post = (m) => window.webkit.messageHandlers.\(messageName).postMessage(m);
      const label = (el) => (el.getAttribute('aria-label') || el.innerText || '').trim().toLowerCase();
      const find = () => {
        const els = [...document.querySelectorAll('a, button, [role="button"]')];
        return els.find(el => ['new doc', 'new document'].includes(label(el)))
          || els.find(el => label(el) === 'new');
      };
      let tries = 0;
      const timer = setInterval(() => {
        const el = find();
        if (el) {
          clearInterval(timer);
          const from = location.href;
          el.click();
          post('clicked "' + label(el) + '"');
          // The app opens the document in place; report its address once it changes.
          let waits = 0;
          const wait = setInterval(() => {
            if (location.href !== from) { clearInterval(wait); post('opened ' + location.href); }
            else if (++waits > 40) { clearInterval(wait); post('no document opened'); }
          }, 250);
        }
        else if (++tries > 60) { clearInterval(timer); post('no New doc button on ' + location.pathname); }
      }, 250);
    })()
    """

    /// Waits up to 15 s for the saved document's editor, then reports whether it is still blank.
    private static let checkBlankJS = """
    (() => {
      const post = (m) => window.webkit.messageHandlers.\(messageName).postMessage(m);
      let tries = 0;
      const timer = setInterval(() => {
        const el = \(editorJS);
        if (el) {
          clearInterval(timer);
          post(el.innerText.trim().length === 0 ? 'blank' : 'used');
        }
        else if (++tries > 60) { clearInterval(timer); post('no editor'); }
      }, 250);
    })()
    """

    /// The name field appears a little after the editor; then put the cursor back in the text.
    private func nameBlankDocSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.newDoc == .ready else { return }
            self.rename(to: Self.blankName) { [weak self] in
                guard let self, self.isVisible else { return }
                self.focusEditor()
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = String(describing: message.body)
        if body.hasPrefix("opened "), let url = URL(string: String(body.dropFirst(7))) {
            awaitingNewDoc = false
            log.notice("writing pad new doc opened at \(url.path, privacy: .public)")
            blankDocURL = url
            newDoc = .ready
            nameBlankDocSoon()
        } else {
            log.notice("writing pad new doc: \(body, privacy: .public)")
            switch body {
            case "blank":
                newDoc = .ready
                nameBlankDocSoon()
            case "used":
                // The saved document was written in elsewhere: name it, then make a new one.
                retireUsedDoc()
                return
            case "no editor":
                // The saved document is gone: make a new one.
                blankDocURL = nil
                prepareNewDoc(settings: SettingsStore.shared.settings, reuseSaved: false)
                return
            case _ where body.hasPrefix("clicked"):
                // The document opens either in place ("opened" follows) or as a new page load (see didFinish).
                awaitingNewDoc = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                    guard let self, self.awaitingNewDoc else { return }
                    self.awaitingNewDoc = false
                    log.notice("writing pad new doc: address not seen")
                    self.newDoc = .ready
                }
                return
            // Clicked, but the address didn't change: use the document, just don't save its address
            // (clicking again would only make another one).
            case "no document opened":
                guard awaitingNewDoc else { return }   // the page load already reported it
                awaitingNewDoc = false
                newDoc = .ready
            default: newDoc = .none
            }
        }
        if newDoc == .ready, isVisible {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.focusEditor() }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        if awaitingNewDoc, let url = webView.url, url != loadedURL {
            awaitingNewDoc = false
            log.notice("writing pad new doc opened at \(url.path, privacy: .public)")
            blankDocURL = url
            newDoc = .ready
            nameBlankDocSoon()
            return
        }
        if wantsNewDoc {
            wantsNewDoc = false
            webView.evaluateJavaScript(Self.clickNewDocJS)
        } else if wantsBlankCheck {
            wantsBlankCheck = false
            webView.evaluateJavaScript(Self.checkBlankJS)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        log.error("writing pad load failed: \(error.localizedDescription, privacy: .public)")
        if webView === self.webView { loadedURL = nil }   // retry on next open
    }
}

/// A short title for a finished document, made by the local cleanup model (the text stays on this Mac).
enum DocTitle {
    static let system = "You name documents. Read the text and reply with a short title of at most 8 words, in the same language as the text. Reply with the title only: no quotes, no label, no ending punctuation."

    static func make(for text: String, settings: Settings) async -> String {
        let source = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3000))
        guard !source.isEmpty else { return fallback(source) }
        let spec = settings.polishModel.spec
        guard spec.isInstalled else { return fallback(source) }
        let state = GenerationState()
        do {
            try await LlamaEngine.shared.generate(
                prompt: "Text:\n\(source)", system: system,
                replyPrefix: Polisher.replyPrefix, sampling: Polisher.sampling,
                modelPath: spec.path.path, maxTokens: 40,
                onLoading: {},
                onText: { partial in state.text = partial; return true })
        } catch {
            log.error("writing pad title failed: \(error.localizedDescription, privacy: .public)")
            return fallback(source)
        }
        let title = clean(state.text)
        return title.isEmpty ? fallback(source) : title
    }

    /// First line of the model's answer, without quotes, labels or an ending period; at most 60 characters.
    static func clean(_ output: String) -> String {
        var s = Polisher.clean(output)
        s = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        for label in ["Title:", "标题：", "标题:"] where s.hasPrefix(label) { s = String(s.dropFirst(label.count)) }
        let wrappers = CharacterSet(charactersIn: "\"'“”‘’「」《》*#.。!！").union(.whitespaces)
        s = s.trimmingCharacters(in: wrappers)
        return String(s.prefix(60))
    }

    /// Without the model: the first line, cut to 40 characters.
    static func fallback(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let cut = line.trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? "Writing Pad note" : (cut.count > 40 ? String(cut.prefix(40)) + "…" : cut)
    }
}
