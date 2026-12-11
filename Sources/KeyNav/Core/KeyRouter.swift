import AppKit

enum HotkeyAction { case windows, elements, watchlist, translate, write }

/// One always-on session event tap does two jobs:
///  1. Detects the global shortcuts (Carbon's RegisterEventHotKey drops the first press on
///     recent macOS, so it is not used).
///  2. While an overlay is showing, swallows keystrokes and hands them to the coordinator,
///     so KeyNav never becomes the active app and the target window keeps focus.
@MainActor
final class KeyRouter {
    /// Called for each keyDown while a mode is active. Return true to swallow the event.
    var onKeyDown: ((_ keyCode: UInt16, _ flags: CGEventFlags) -> Bool)?
    /// Called for each keyUp while a mode is active (the event is swallowed unless its keyDown passed through).
    var onKeyUp: ((_ keyCode: UInt16) -> Void)?
    /// Called for each mouse-down while a mode is active (type, button number). Return true to swallow
    /// the click (and its mouse-up); it must be quick, so defer real work.
    var onMouseDown: ((_ type: CGEventType, _ button: Int64) -> Bool)?
    /// Called when the left button is released while a mode is active (never swallowed).
    var onLeftMouseUp: (() -> Void)?
    /// Called for scroll-wheel events while a mode is active with whole steps (positive = toward the
    /// user / down, negative = up; 0 for events that don't complete a step). Return true to swallow.
    var onScroll: ((_ steps: Int) -> Bool)?
    /// Called for keyDowns while no mode is active and no shortcut matched. Return true to swallow
    /// (its keyUp is swallowed too). Must be quick; defer real work.
    var onIdleKeyDown: ((_ keyCode: UInt16, _ flags: CGEventFlags) -> Bool)?
    /// Called (asynchronously, on main) when a shortcut is pressed while idle.
    var onHotkey: ((HotkeyAction) -> Void)?

    var windowHotkey: Hotkey?
    var elementHotkey: Hotkey?
    var watchlistHotkey: Hotkey?
    var translateHotkey: Hotkey?
    var writeHotkey: Hotkey?
    /// False while paused or while the settings window records a new shortcut.
    var hotkeysEnabled = true

    /// Holding the middle button opens window mode; a quick click is replayed to the app.
    var middleLongPressEnabled = true
    static let longPressDelay: TimeInterval = 0.4
    private static let dragSlop: CGFloat = 6
    /// Marks events KeyNav posts itself so the tap lets them through.
    static let syntheticTag: Int64 = 0x4B4E_4156  // "KNAV"
    private var pendingMiddle: (location: CGPoint, work: DispatchWorkItem)?

    /// Holding Space (no modifiers) for `spaceHoldDelay` calls `onSpaceHold`; a shorter press still
    /// types a space (sent on release), and a key pressed meanwhile is typed right after it.
    var spaceHoldEnabled = false
    var spaceHoldDelay: TimeInterval = 0.6
    /// Called when a hold fires; `withOption` is true for ⌥Space (review mode) instead of plain Space.
    var onSpaceHold: ((_ withOption: Bool) -> Void)?
    /// Called when Space is released after a hold fired.
    var onSpaceRelease: (() -> Void)?
    /// Asked on a fresh Space press; returning true continues the previous hold at once
    /// (e.g. Space pressed again right after release, while dictation is still open).
    var resumeSpaceHold: (() -> Bool)?
    private var pendingSpace: DispatchWorkItem?
    /// Modifiers of the Space press being held ([] or ⌥), so a short press types the same key back.
    private var spaceFlags: CGEventFlags = []
    /// Space pressed after a pause (not mid-typing): `onSpacePress` lets dictation start the mic
    /// right away so the first words aren't lost; `onSpaceAbort` says it was only a space after all.
    var onSpacePress: (() -> Void)?
    var onSpaceAbort: (() -> Void)?
    static let prerollPause: TimeInterval = 0.4
    private var prerolled = false
    private var lastKeyDownAt: TimeInterval = 0
    private var spaceHoldFired = false
    /// Checks the real Space key while a hold is on. If macOS turns the tap off for a moment (an app or
    /// KeyNav was slow), the Space release never reaches us; without this the hold would stay on until
    /// the next Space press.
    private var spaceWatch: Timer?
    private var spaceSeenUp = 0
    /// Space was handed back to the app as a held key (e.g. Space-drag to pan); let its release through.
    private var spacePassthrough = false

    private var tap: CFMachPort?
    private(set) var isActive = false
    private var passedThroughKeys = Set<UInt16>()
    private var swallowedHotkeyKeys = Set<UInt16>()
    private var swallowedMouseUps = Set<Int64>()
    private var scrollAccumulator: Double = 0
    /// Trackpad points per highlight step.
    private let pointsPerStep: Double = 40

    var isRunning: Bool { tap != nil }

    /// Creates and enables the tap. Needs Accessibility permission; returns false without it.
    @discardableResult
    func start() -> Bool {
        if tap == nil {
            let types: [CGEventType] = [
                .keyDown, .keyUp, .flagsChanged, .scrollWheel,
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .leftMouseUp,
            ]
            let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: keyTapCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque())
            else { return false }
            tap = port
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
            log.notice("event tap started")
        }
        CGEvent.tapEnable(tap: tap!, enable: true)
        return true
    }

    /// Start capturing keys for an overlay.
    @discardableResult
    func enable() -> Bool {
        guard start() else { return false }
        passedThroughKeys.removeAll()
        scrollAccumulator = 0
        isActive = true
        return true
    }

    /// Stop capturing keys (the tap keeps running for shortcuts).
    func disable() {
        isActive = false
    }

    private static func postMiddle(_ types: [CGEventType], at location: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in types {
            guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                                  mouseButton: .center) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            e.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
            e.post(tap: .cgSessionEventTap)
        }
    }

    /// One step per wheel notch; trackpads step every `pointsPerStep` points, ignoring momentum.
    private func scrollSteps(_ event: CGEvent) -> Int {
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 {
            let lines = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            return lines > 0 ? -1 : lines < 0 ? 1 : 0
        }
        if event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 { return 0 }
        if event.getIntegerValueField(.scrollWheelEventScrollPhase) == 1 { scrollAccumulator = 0 }  // began
        scrollAccumulator -= event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let steps = Int(scrollAccumulator / pointsPerStep)
        scrollAccumulator -= Double(steps) * pointsPerStep
        return steps
    }

    private static func postKey(_ code: UInt16, down: Bool, flags: CGEventFlags = []) {
        guard let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down)
        else { return }
        e.flags = flags
        e.setIntegerValueField(.eventSourceUserData, value: syntheticTag)
        e.post(tap: .cgSessionEventTap)
    }

    private func beginSpaceHold() {
        spaceHoldFired = true
        spaceSeenUp = 0
        spaceWatch?.invalidate()
        spaceWatch = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSpaceStillDown() }
        }
    }

    private func endSpaceHold() {
        spaceHoldFired = false
        spaceWatch?.invalidate()
        spaceWatch = nil
    }

    /// Two readings in a row (0.1 s apart) so a release that is still on its way to the tap wins.
    private func checkSpaceStillDown() {
        guard spaceHoldFired else { endSpaceHold(); return }
        if CGEventSource.keyState(.hidSystemState, key: CGKeyCode(KeyLayout.space)) {
            spaceSeenUp = 0
            return
        }
        spaceSeenUp += 1
        guard spaceSeenUp >= 2 else { return }
        log.notice("Space release missed by the event tap; finishing the hold from the key state")
        endSpaceHold()
        onSpaceRelease?()
    }

    /// nil = not handled here. See `spaceHoldEnabled`.
    private func abortPreroll() {
        guard prerolled else { return }
        prerolled = false
        DispatchQueue.main.async { [weak self] in self?.onSpaceAbort?() }
    }

    private func spaceHoldKeyDown(_ code: UInt16, isRepeat: Bool, sinceLastKey: TimeInterval, event: CGEvent) -> Bool? {
        if code == KeyLayout.space {
            if spacePassthrough { return false }                       // app owns this held Space
            if pendingSpace != nil || spaceHoldFired { return true }   // auto-repeat while held
            let mods: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            let held = event.flags.intersection(mods)
            // Plain Space, or ⌥Space when it isn't one of the shortcuts.
            let withOption = held == .maskAlternate && matchHotkey(code, event.flags) == nil
            guard spaceHoldEnabled, hotkeysEnabled, !isRepeat, held.isEmpty || withOption else { return nil }
            spaceFlags = withOption ? .maskAlternate : []
            if resumeSpaceHold?() == true {
                beginSpaceHold()
                return true
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pendingSpace != nil else { return }
                self.pendingSpace = nil
                self.prerolled = false
                self.beginSpaceHold()
                self.onSpaceHold?(self.spaceFlags == .maskAlternate)
            }
            pendingSpace = work
            if sinceLastKey >= Self.prerollPause {
                prerolled = true
                DispatchQueue.main.async { [weak self] in self?.onSpacePress?() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + spaceHoldDelay, execute: work)
            return true
        }
        guard let pending = pendingSpace else { return nil }
        // Another key while Space is down (fast typing): type the space, then this key, in order.
        pending.cancel()
        pendingSpace = nil
        abortPreroll()
        Self.postKey(KeyLayout.space, down: true, flags: spaceFlags)
        Self.postKey(KeyLayout.space, down: false, flags: spaceFlags)
        if let copy = event.copy() {
            copy.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
            copy.post(tap: .cgSessionEventTap)
        }
        return true
    }

    private func matchHotkey(_ code: UInt16, _ flags: CGEventFlags) -> HotkeyAction? {
        guard hotkeysEnabled else { return nil }
        if windowHotkey?.matches(keyCode: code, flags: flags) == true { return .windows }
        if elementHotkey?.matches(keyCode: code, flags: flags) == true { return .elements }
        if watchlistHotkey?.matches(keyCode: code, flags: flags) == true { return .watchlist }
        if translateHotkey?.matches(keyCode: code, flags: flags) == true { return .translate }
        if writeHotkey?.matches(keyCode: code, flags: flags) == true { return .write }
        return nil
    }

    /// Returns true to swallow.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag { return false }
        if pendingSpace != nil, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
            // Space held while clicking (e.g. Space-drag to pan in design apps): give Space back as held.
            pendingSpace?.cancel()
            pendingSpace = nil
            abortPreroll()
            spacePassthrough = true
            Self.postKey(KeyLayout.space, down: true, flags: spaceFlags)
        }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            log.notice("event tap turned off by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)), Space held: \(self.spaceHoldFired, privacy: .public); turning it on again")
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false

        case .keyDown:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            if !isActive {
                let now = ProcessInfo.processInfo.systemUptime
                let sinceLastKey = now - lastKeyDownAt
                if !isRepeat { lastKeyDownAt = now }
                if let handled = spaceHoldKeyDown(code, isRepeat: isRepeat, sinceLastKey: sinceLastKey, event: event) {
                    return handled
                }
                guard let action = matchHotkey(code, event.flags) else {
                    guard !isRepeat, onIdleKeyDown?(code, event.flags) == true else { return false }
                    swallowedHotkeyKeys.insert(code)
                    return true
                }
                swallowedHotkeyKeys.insert(code)
                if !isRepeat {
                    DispatchQueue.main.async { [weak self] in self?.onHotkey?(action) }
                }
                return true
            }

            if isRepeat { return !passedThroughKeys.contains(code) }
            let swallow = onKeyDown?(code, event.flags) ?? true
            if !swallow { passedThroughKeys.insert(code) }
            return swallow

        case .otherMouseDown where !isActive:
            guard middleLongPressEnabled, hotkeysEnabled,
                  event.getIntegerValueField(.mouseEventButtonNumber) == 2 else { return false }
            let location = event.location
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pendingMiddle != nil else { return }
                self.pendingMiddle = nil
                self.swallowedMouseUps.insert(2)   // the eventual release belongs to us
                self.onHotkey?(.windows)
            }
            pendingMiddle?.work.cancel()
            pendingMiddle = (location, work)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.longPressDelay, execute: work)
            return true

        case .otherMouseDragged:
            guard let pending = pendingMiddle else { return false }
            let p = event.location
            guard hypot(p.x - pending.location.x, p.y - pending.location.y) > Self.dragSlop else { return true }
            // It's a middle-drag: hand the press back to the app and let the drag continue.
            pending.work.cancel()
            pendingMiddle = nil
            Self.postMiddle([.otherMouseDown], at: pending.location)
            return true

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard isActive else { return false }
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            let swallow = onMouseDown?(type, button) ?? false
            if swallow { swallowedMouseUps.insert(button) }
            return swallow

        case .leftMouseUp:
            if isActive { onLeftMouseUp?() }
            return false

        case .otherMouseUp:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            if button == 2, let pending = pendingMiddle {
                // Released before the long-press delay: replay it as an ordinary middle click.
                pending.work.cancel()
                pendingMiddle = nil
                Self.postMiddle([.otherMouseDown, .otherMouseUp], at: pending.location)
                return true
            }
            return swallowedMouseUps.remove(button) != nil

        case .scrollWheel:
            guard isActive, let onScroll else { return false }
            return onScroll(scrollSteps(event))

        case .keyUp:
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            if code == KeyLayout.space {
                if let pending = pendingSpace {
                    // A short press: type the space now.
                    pending.cancel()
                    pendingSpace = nil
                    abortPreroll()
                    Self.postKey(KeyLayout.space, down: true, flags: spaceFlags)
                    Self.postKey(KeyLayout.space, down: false, flags: spaceFlags)
                    return true
                }
                if spaceHoldFired {
                    endSpaceHold()
                    DispatchQueue.main.async { [weak self] in self?.onSpaceRelease?() }
                    return true
                }
                if spacePassthrough { spacePassthrough = false; return false }
            }
            if swallowedHotkeyKeys.remove(code) != nil { return true }
            guard isActive else { return false }
            if passedThroughKeys.remove(code) != nil { return false }
            onKeyUp?(code)
            return true

        default:
            return false
        }
    }
}

private let keyTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let router = Unmanaged<KeyRouter>.fromOpaque(refcon).takeUnretainedValue()
    let swallow = MainActor.assumeIsolated { router.handle(type: type, event: event) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
