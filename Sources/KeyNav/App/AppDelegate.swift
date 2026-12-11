import AppKit
import Carbon
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = SettingsStore.shared
    let ui = AppUIState.shared
    let perms = PermissionManager.shared
    lazy var coordinator = ModeCoordinator(store: store)
    let watchlist = WatchlistPanel()
    let translator = TranslateController()
    let dictation = DictationController()
    let writingPad = WritingPad()

    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var previousFrontPID: pid_t = 0
    private var tapRetryTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        setupMainMenu()

        coordinator.router.onHotkey = { [weak self] action in
            guard let self else { return }
            if action == .translate {
                coordinator.cancel()
                translator.trigger(settings: store.settings)
                return
            }
            if action == .watchlist {
                coordinator.cancel()
                watchlist.showOrReload(settings: store.settings)
                return
            }
            if action == .write {
                coordinator.cancel()
                writingPad.toggle(settings: store.settings)
                return
            }
            // Labeling KeyNav's own panel is useless: close it and let the previous app come forward first.
            if watchlist.isVisible {
                watchlist.hide()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.runMode(action) }
            } else {
                runMode(action)
            }
        }
        // Esc closes the watchlist even if macOS didn't hand it keyboard focus.
        coordinator.router.onIdleKeyDown = { [weak self] code, flags in
            guard let self else { return false }
            let mods = Hotkey.carbonModifiers(from: flags)
            if dictation.handlesKeys {
                // Esc cancels, Tab switches quick/review mode; releasing Space finishes.
                // Other keys reach the app as usual.
                if code == KeyLayout.escape, mods == 0 {
                    DispatchQueue.main.async { self.dictation.cancel() }
                    return true
                }
                if code == KeyLayout.tab, mods == 0, dictation.isActive {
                    DispatchQueue.main.async { self.dictation.toggleMode() }
                    return true
                }
                return false
            }
            guard code == KeyLayout.escape, mods == 0 else { return false }
            if translator.panel.isVisible {
                DispatchQueue.main.async { self.translator.panel.hide() }
                return true
            }
            guard watchlist.isVisible else { return false }
            DispatchQueue.main.async { self.watchlist.hide() }
            return true
        }
        coordinator.onNeedsPermission = { [weak self] in self?.showOnboarding() }
        applyHotkeys()

        store.$settings
            .map { [$0.windowHotkey, $0.elementHotkey, $0.watchlistHotkey, $0.translateHotkey, $0.writeHotkey] }
            .combineLatest(store.$settings.map(\.paused), ui.$isRecordingHotkey)
            .removeDuplicates { $0 == $1 }
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applyHotkeys() } }
            .store(in: &cancellables)

        store.$settings.map(\.middleLongPress).removeDuplicates().sink { [weak self] on in
            self?.coordinator.router.middleLongPressEnabled = on
        }.store(in: &cancellables)

        coordinator.router.onSpaceHold = { [weak self] withOption in
            guard let self else { return }
            coordinator.cancel()
            dictation.start(settings: store.settings, review: withOption)
        }
        coordinator.router.onSpacePress = { [weak self] in
            guard let self else { return }
            dictation.prearm(settings: store.settings)
        }
        coordinator.router.onSpaceAbort = { [weak self] in self?.dictation.disarm() }
        dictation.typeIntoOwnWindow = { [weak self] text, done in
            guard let self, writingPad.isKey else { return false }
            writingPad.type(text, completion: done)
            return true
        }
        writingPad.onToast = { [weak self] in self?.dictation.toast($0) }
        // Set up a blank document in the background, so the first ⌥G opens straight into it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !writingPad.isVisible else { return }
            writingPad.prepareNewDoc(settings: store.settings)
        }
        coordinator.router.onSpaceRelease = { [weak self] in self?.dictation.spaceReleased() }
        coordinator.router.resumeSpaceHold = { [weak self] in
            // Called on the event tap's (main) thread.
            MainActor.assumeIsolated { self?.dictation.resumeIfReleasing() ?? false }
        }
        store.$settings.map { ($0.voiceEnabled, $0.spaceHoldDelay) }.removeDuplicates { $0 == $1 }.sink { [weak self] on, delay in
            self?.coordinator.router.spaceHoldEnabled = on
            self?.coordinator.router.spaceHoldDelay = delay
        }.store(in: &cancellables)

        store.$settings.map(\.dictionaryFolder).removeDuplicates().sink { [weak self] folder in
            self?.translator.loadDictionaries(folder: folder)
        }.store(in: &cancellables)

        store.$settings.map(\.snapshotCache).removeDuplicates().sink { [weak self] on in
            if !on { self?.coordinator.thumbnails.clear() }
        }.store(in: &cancellables)

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appActivated(app) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.coordinator.environmentChanged("screens")
                self?.coordinator.overlay.rebuildPanels()
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.coordinator.environmentChanged()
                self?.coordinator.thumbnails.clear()
            }
        }
        NotificationCenter.default.addObserver(forName: .keyNavClearCache, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.thumbnails.clear() }
        }

        if let front = NSWorkspace.shared.frontmostApplication { appActivated(front) }
        if !AXIsProcessTrusted() { showOnboarding() }
    }

    private func runMode(_ action: HotkeyAction) {
        switch action {
        case .windows: coordinator.toggleWindowMode()
        case .elements: coordinator.toggleElementMode()
        case .watchlist, .translate, .write: break
        }
    }

    /// Accessory apps have no visible menu bar, but the main menu still provides the standard
    /// key equivalents (⌘C, ⌘V, ⌘A, ⌘Z) to text fields in the settings and watchlist windows.
    private func setupMainMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: URL scheme

    /// keynav://translate?text=… translates the given text (used by the PopClip extension).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "keynav" {
            let action = (url.host ?? url.path).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            switch action {
            case "translate":
                guard let text = items.first(where: { $0.name == "text" })?.value else { continue }
                coordinator.cancel()
                translator.translate(text: text, settings: store.settings)
            default:
                log.notice("unknown keynav URL action \(action, privacy: .public)")
            }
        }
    }

    // MARK: Hotkeys

    private func applyHotkeys() {
        let s = store.settings
        let router = coordinator.router
        router.windowHotkey = s.windowHotkey
        router.elementHotkey = s.elementHotkey
        router.watchlistHotkey = s.watchlistHotkey
        router.translateHotkey = s.translateHotkey
        router.writeHotkey = s.writeHotkey
        router.hotkeysEnabled = !s.paused && !ui.isRecordingHotkey
        let keys = [s.windowHotkey, s.elementHotkey, s.watchlistHotkey, s.translateHotkey, s.writeHotkey]
        ui.hotkeyErrors = Set(keys.map(\.displayString)).count < keys.count
            ? ["Two shortcuts are the same; pick different ones."] : []
        statusItem.button?.appearsDisabled = s.paused
        startTapWhenTrusted()
    }

    /// The shortcut tap needs Accessibility permission; keep retrying until it's granted.
    private func startTapWhenTrusted() {
        guard !coordinator.router.isRunning else { return }
        if coordinator.router.start() { tapRetryTimer?.invalidate(); tapRetryTimer = nil; return }
        guard tapRetryTimer == nil else { return }
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.startTapWhenTrusted() }
        }
    }

    // MARK: App tracking

    private func appActivated(_ app: NSRunningApplication?) {
        guard let app else { return }
        let pid = app.processIdentifier
        guard pid != getpid() else { return }
        if previousFrontPID != 0, previousFrontPID != pid {
            coordinator.thumbnails.snapshotApp(pid: previousFrontPID)
        }
        previousFrontPID = pid
        coordinator.mru.removeAll { $0 == pid }
        coordinator.mru.insert(pid, at: 0)
        if coordinator.mru.count > 64 { coordinator.mru.removeLast() }
        coordinator.focusTracker.follow(pid: pid)
        coordinator.environmentChanged("activated \(app.bundleIdentifier ?? "?")")
    }

    // MARK: Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "KeyNav")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = store.settings

        if !AXIsProcessTrusted() {
            menu.addItem(item("⚠︎ Accessibility permission needed…", #selector(openOnboarding)))
            menu.addItem(.separator())
        }
        if IsSecureEventInputEnabled() {
            let warn = NSMenuItem(title: "Secure input is on: shortcuts are blocked", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            menu.addItem(.separator())
        }
        menu.addItem(item("Show Windows    \(s.windowHotkey.displayString)", #selector(showWindows)))
        menu.addItem(item("Label Elements    \(s.elementHotkey.displayString)", #selector(labelElements)))
        menu.addItem(item("TradingView Watchlist    \(s.watchlistHotkey.displayString)", #selector(showWatchlist)))
        menu.addItem(item("Writing Pad    \(s.writeHotkey.displayString)", #selector(showWritingPad)))
        let tr = NSMenuItem(title: "Translate Selection    \(s.translateHotkey.displayString)", action: nil, keyEquivalent: "")
        tr.isEnabled = false   // needs a selection in another app; use the shortcut
        menu.addItem(tr)
        menu.addItem(.separator())
        let pause = item("Pause KeyNav", #selector(togglePause))
        pause.state = s.paused ? .on : .off
        menu.addItem(pause)
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(item("Permissions…", #selector(openPermissions)))
        menu.addItem(.separator())
        menu.addItem(item("Quit KeyNav", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    // Menu actions are deferred so the menu closes before the overlay appears.
    @objc private func showWindows() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.coordinator.toggleWindowMode() } }
    @objc private func labelElements() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.coordinator.toggleElementMode() } }
    @objc private func showWatchlist() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.watchlist.showOrReload(settings: self.store.settings) } }
    @objc private func showWritingPad() { DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.writingPad.show(settings: self.store.settings) } }
    @objc private func togglePause() { store.settings.paused.toggle() }
    @objc private func openSettings() { showSettings(tab: nil) }
    @objc private func openPermissions() { showSettings(tab: .permissions) }
    @objc private func openOnboarding() { showOnboarding() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Windows

    func showSettings(tab: SettingsTab?) {
        if let tab { ui.selectedTab = tab }
        if settingsWindow == nil {
            let view = SettingsView(store: store, ui: ui, perms: perms)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "KeyNav Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func showOnboarding() {
        if onboardingWindow == nil {
            let view = OnboardingView(perms: perms) { [weak self] in self?.onboardingWindow?.close() }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "KeyNav Setup"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            onboardingWindow = window
        }
        NSApp.activate()
        onboardingWindow?.makeKeyAndOrderFront(nil)
    }
}
