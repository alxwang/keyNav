import AppKit
import WebKit

/// A floating panel that shows a TradingView page (by default the chart page, whose right sidebar
/// is the user's watchlist). The web view uses the default persistent data store, so a login done
/// once inside the panel is remembered across launches. The panel is created on first use and only
/// hidden afterwards, so it reopens instantly with the page still live.
@MainActor
final class WatchlistPanel: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    nonisolated static let defaultURL = "https://www.tradingview.com/chart/"

    private var panel: NSPanel?
    private var webView: WKWebView?
    private var loadedURL: URL?
    private var keyMonitor: Any?
    /// When the panel was last hidden. Its page is suspended from then on.
    private var hiddenAt: Date?
    /// Hidden longer than this, the live price connection is likely dead: reload on open.
    private static let staleAfter: TimeInterval = 30
    private var popups: [(web: WKWebView, window: NSPanel)] = []
    /// The app that was in front before the panel opened; it gets focus back on close.
    private var previousApp: NSRunningApplication?

    var isVisible: Bool { panel?.isVisible == true }

    private static func isTradingView(_ url: URL?) -> Bool {
        guard let host = url?.host else { return false }
        return host == "tradingview.com" || host.hasSuffix(".tradingview.com")
    }

    /// Whether the page closes popups that appear on their own.
    private var autoClosePopups = true

    /// Opens the panel, or force-reloads the page if it's already open. Only Esc closes it.
    func showOrReload(settings: Settings) {
        guard isVisible else { show(settings: settings); return }
        autoClosePopups = settings.watchlistAutoClosePopups
        let url = URL(string: settings.watchlistURL.trimmingCharacters(in: .whitespaces)) ?? URL(string: Self.defaultURL)!
        if url != loadedURL || !Self.isTradingView(webView?.url) {
            loadedURL = url
            webView?.load(URLRequest(url: url))
        } else {
            webView?.reloadFromOrigin()
        }
        log.notice("watchlist reloaded")
    }

    func show(settings: Settings) {
        let urlString = settings.watchlistURL
        autoClosePopups = settings.watchlistAutoClosePopups
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != getpid() { previousApp = front }

        let panel = self.panel ?? makePanel()
        let url = URL(string: urlString.trimmingCharacters(in: .whitespaces)) ?? URL(string: Self.defaultURL)!
        // Also recover if the main page was left on a blank or non-TradingView page (e.g. a sign-in leftover).
        let stale = hiddenAt.map { Date().timeIntervalSince($0) > Self.staleAfter } ?? false
        hiddenAt = nil
        if url != loadedURL || !Self.isTradingView(webView?.url) || stale {
            loadedURL = url
            webView?.load(URLRequest(url: url))
        }
        webView?.evaluateJavaScript(PopupCloser.setEnabledJS(autoClosePopups))
        fillMouseScreen(panel)
        // Cooperative NSApp.activate() is often refused for a background (accessory) app; force it.
        NSApp.activate(ignoringOtherApps: true)
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(webView)
        // Activation completes asynchronously; make sure the panel ends up key once it has.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let panel = self.panel, panel.isVisible, !panel.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(self.webView)
        }
        installKeyMonitor()
        log.notice("watchlist shown")
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        removeKeyMonitor()
        panel.orderOut(nil)
        hiddenAt = Date()
        previousApp?.activate()
        previousApp = nil
        log.notice("watchlist hidden")
    }

    // MARK: Setup

    private func makePanel() -> NSPanel {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()   // persistent cookies: stay logged in
        // Present as Safari so the site doesn't treat the embedded view as an unsupported browser.
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        // Hidden pages are suspended (WebKit's default), so nothing runs in the background. The price
        // stream doesn't survive a long suspension, so show() reloads after `staleAfter`.
        config.preferences.inactiveSchedulingPolicy = .suspend
        config.userContentController.addUserScript(PopupCloser.userScript)
        config.userContentController.add(self, name: PopupCloser.messageName)
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true

        web.underPageBackgroundColor = .black

        // Borderless and covering the whole screen (menu bar and Dock too); Esc, ⌘W or the shortcut close it.
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.borderless],
            backing: .buffered, defer: false)
        panel.title = "TradingView Watchlist"
        panel.level = .mainMenu + 1
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = .black
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = web
        panel.delegate = self

        self.panel = panel
        self.webView = web
        return panel
    }

    /// Fill the screen the mouse is on.
    private func fillMouseScreen(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        panel.setFrame(screen.frame, display: false)
    }

    // MARK: Keys

    /// Esc closes the panel, ⌘R reloads. Only while the panel is the key window.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == KeyLayout.escape && mods.isEmpty { self.hide(); return nil }
            if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
                if key == "r" { self.webView?.reload(); return nil }
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === panel {
            hide()
            return false
        }
        // A pop-up closed by the user.
        if let i = popups.firstIndex(where: { $0.window === sender }) { closePopup(at: i) }
        return false
    }

    // MARK: WKUIDelegate

    /// Pop-ups (Google/Apple sign-in) open in a real child window built from the configuration
    /// WebKit hands us, so `window.opener` works and the sign-in result reaches the main page.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let child = WKWebView(frame: .zero, configuration: configuration)
        child.underPageBackgroundColor = .black
        child.uiDelegate = self
        child.navigationDelegate = self

        let size = NSSize(width: CGFloat(windowFeatures.width?.doubleValue ?? 500),
                          height: CGFloat(windowFeatures.height?.doubleValue ?? 650))
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .resizable],
                             backing: .buffered, defer: false)
        window.title = "Sign in"
        window.level = .mainMenu + 2
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.contentView = child
        window.delegate = self
        if let panel {
            let f = panel.frame
            window.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        popups.append((child, window))
        log.notice("watchlist pop-up opened")
        return child
    }

    /// The pop-up called `window.close()` (normal end of a sign-in flow).
    func webViewDidClose(_ webView: WKWebView) {
        if let i = popups.firstIndex(where: { $0.web === webView }) { closePopup(at: i) }
    }

    private func closePopup(at index: Int) {
        let (web, window) = popups.remove(at: index)
        web.stopLoading()
        window.delegate = nil
        window.orderOut(nil)
        log.notice("watchlist pop-up closed")
        panel?.makeKeyAndOrderFront(nil)
        // If the page didn't pick up the sign-in by itself, a reload shows the logged-in state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let web = self.webView, !Self.isTradingView(web.url) else { return }
            if let url = self.loadedURL { web.load(URLRequest(url: url)) }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        log.error("watchlist load failed: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        webView.evaluateJavaScript(PopupCloser.setEnabledJS(autoClosePopups))
    }

    // MARK: WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        log.notice("watchlist popup closer: \(String(describing: message.body), privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        log.error("watchlist load failed: \(error.localizedDescription, privacy: .public)")
        loadedURL = nil   // retry on next open
    }
}

/// Borderless windows can't take keyboard focus by default; this one must (for login and the watchlist).
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
