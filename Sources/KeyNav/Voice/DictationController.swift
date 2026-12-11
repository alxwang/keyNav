import AVFoundation
import AppKit

/// Push to talk: hold Space → record with a live preview → release Space → after `releaseDelay`
/// the text goes into the focused field (or the clipboard). Pressing Space again within that
/// delay keeps recording. Tab while recording switches to review: the text opens in the review
/// window instead, to edit, clean up and send somewhere.
@MainActor
final class DictationController: NSObject {
    let panel = DictationPanel()
    let review = ReviewWindow()
    private let recorder = AudioRecorder()
    private(set) var isActive = false
    private var settings = Settings()
    private var levelTimer: Timer?
    private var previewTimer: Timer?
    private var previewBusy = false
    private var lastPreviewDuration: Double = 0
    private var session = 0   // bumps on every start/stop so stale previews are ignored
    private var releaseWork: DispatchWorkItem?
    /// Chosen with Tab while recording.
    private(set) var mode: DictationMode = .quick
    private var startInReview = false
    /// The app that was in front when dictation began: where Insert puts the text.
    private var target: NSRunningApplication?
    /// Transcribing after Space was released; Esc still cancels.
    private(set) var isFinishing = false
    /// Esc and Tab belong to dictation while this is true.
    var handlesKeys: Bool { isActive || isFinishing }

    override init() {
        super.init()
        review.onToast = { [weak self] in self?.panel.toast($0, seconds: 2.5) }
    }

    /// Tab: quick ⇄ review. (While the review window is open, dictation always adds to it.)
    func toggleMode() {
        guard isActive, mode != .append else { return }
        mode = mode == .quick ? .review : .quick
        panel.setMode(mode)
    }
    /// The mic was started on Space-down, before we knew it's a hold (see `prearm`).
    private var prearmed = false
    private(set) var prearmCount = 0

    /// Space pressed after a pause: start recording now so the first words are kept. Thrown away
    /// by `disarm()` if it turns out to be an ordinary space.
    func prearm(settings: Settings) {
        guard !isActive, !prearmed, settings.whisperModel.spec.isInstalled,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        prearmed = true
        prearmCount += 1
        // Opening the mic takes ~150 ms; off the main thread, so it never delays keystrokes.
        let recorder = recorder
        Self.micQueue.async {
            let started = Date()
            try? recorder.start()
            log.notice("mic pre-started in \(Int(Date().timeIntervalSince(started) * 1000), privacy: .public) ms")
        }
    }

    func disarm() {
        guard prearmed, !isActive else { return }
        prearmed = false
        let recorder = recorder
        Self.micQueue.async { recorder.stop() }
    }

    /// All mic start/stop calls run here, in order.
    private static let micQueue = DispatchQueue(label: "com.keynav.mic", qos: .userInitiated)
    static let releaseDelay: TimeInterval = 0.3

    /// Space was released: finish shortly unless it's pressed again.
    func spaceReleased() {
        guard isActive else { return }
        releaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.commit() }
        releaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseDelay, execute: work)
    }

    /// Space pressed again before the release delay ran out: keep recording.
    func resumeIfReleasing() -> Bool {
        guard isActive, let work = releaseWork, !work.isCancelled else { return false }
        work.cancel()
        releaseWork = nil
        return true
    }

    /// `review`: ⌥Space was held, so release opens the review window (Tab still switches).
    func start(settings: Settings, review: Bool = false) {
        guard !isActive, !isFinishing else { return }
        self.settings = settings
        startInReview = review
        let spec = settings.whisperModel.spec
        guard spec.isInstalled else {
            panel.toast("Download a Whisper model first: Settings → Voice.", seconds: 3)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    if granted { self.begin() } else { self.micDenied() }
                }
            }
        default:
            micDenied()
        }
    }

    private func micDenied() {
        panel.toast("KeyNav needs microphone access: System Settings → Privacy & Security → Microphone.", seconds: 4)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func begin() {
        if prearmed {
            prearmed = false   // already recording since Space went down
        } else {
            do {
                try Self.micQueue.sync { try recorder.start() }
            } catch {
                panel.toast("Couldn't start the microphone: \(error.localizedDescription)", seconds: 3)
                return
            }
        }
        isActive = true
        session += 1
        lastPreviewDuration = 0
        if review.isVisible {
            mode = .append
        } else {
            let front = NSWorkspace.shared.frontmostApplication
            let ownWindow = front?.processIdentifier == getpid()
            target = ownWindow ? nil : front
            // In KeyNav's own writing pad the page is the review, so dictation types straight in.
            mode = startInReview && !ownWindow ? .review : .quick
        }
        panel.showListening()
        panel.setMode(mode)
        log.notice("dictation started")
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self.map { $0.panel.setLevel($0.recorder.level) } }
        }
        previewTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.preview() }
        }
    }

    /// Re-transcribes everything so far, so the bar shows what Whisper hears.
    private func preview() {
        guard isActive, !previewBusy else { return }
        let duration = recorder.duration
        guard duration >= 0.8, duration - lastPreviewDuration >= 0.6 else { return }
        previewBusy = true
        lastPreviewDuration = duration
        let samples = recorder.snapshot()
        let current = session
        let spec = settings.whisperModel.spec
        let language = settings.voiceLanguage
        Task {
            defer { previewBusy = false }
            let result = try? await WhisperEngine.shared.transcribe(samples, modelPath: spec.path.path, language: language) {
                Task { @MainActor in self.panel.setText("Loading the Whisper model…", placeholder: true) }
            }
            guard current == session, isActive, let result, !result.text.isEmpty else { return }
            panel.setText(result.text)
        }
    }

    func cancel() {
        if isActive {
            stopRecording()
        } else if isFinishing {
            session += 1
            isFinishing = false
        } else {
            return
        }
        panel.hide()
        log.notice("dictation cancelled")
    }

    func commit() {
        guard isActive else { return }
        let samples = recorder.snapshot()
        stopRecording()
        guard samples.count > Int(AudioRecorder.sampleRate * 0.3) else {
            panel.toast("Didn't hear anything.")
            return
        }
        panel.setText("Finishing…", placeholder: true)
        panel.setMode(mode, finishing: true)
        let spec = settings.whisperModel.spec
        let language = settings.voiceLanguage
        let mode = mode
        let token = session
        let started = Date()
        isFinishing = true
        Task {
            do {
                let result = try await WhisperEngine.shared.transcribe(samples, modelPath: spec.path.path, language: language)
                guard token == session else { return }   // cancelled meanwhile
                log.notice("dictation transcribed \(String(format: "%.1f", Double(samples.count) / AudioRecorder.sampleRate), privacy: .public)s audio in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s, language=\(result.language, privacy: .public)")
                guard !result.text.isEmpty else { isFinishing = false; panel.toast("Didn't catch any words."); return }
                switch mode {
                case .quick:
                    deliver(result.text)
                case .review:
                    isFinishing = false
                    panel.hide()
                    review.show(text: result.text, target: target, settings: settings)
                case .append:
                    isFinishing = false
                    panel.hide()
                    review.append(result.text)
                }
            } catch {
                guard token == session else { return }
                isFinishing = false
                panel.toast(error.localizedDescription, seconds: 3)
            }
        }
    }

    /// When one of KeyNav's own windows (the writing pad) is in front it takes the text itself: returns
    /// true and later reports whether the text went in.
    var typeIntoOwnWindow: ((_ text: String, _ done: @escaping (Bool) -> Void) -> Bool)?

    func toast(_ message: String) { panel.toast(message, seconds: 2.5) }

    private func deliver(_ text: String, note: String? = nil) {
        isFinishing = false
        let handled = typeIntoOwnWindow?(text) { [weak self] ok in
            Task { @MainActor in
                guard let self else { return }
                if ok {
                    self.panel.hide()
                } else {
                    TextInserter.copy(text)
                    self.panel.toast("Copied. Click into the document, then ⌘V.", seconds: 2.5)
                }
            }
        } ?? false
        if handled { return }
        if let message = TextInserter.insert(text, chromiumBundleIDs: settings.chromiumBundleIDs, from: "dictation") {
            panel.toast(message, seconds: 2.5)
        } else if let note {
            panel.toast(note, seconds: 2.5)
        } else {
            panel.hide()
        }
    }

    private func stopRecording() {
        releaseWork?.cancel()
        releaseWork = nil
        isActive = false
        session += 1
        levelTimer?.invalidate()
        previewTimer?.invalidate()
        levelTimer = nil
        previewTimer = nil
        let recorder = recorder
        Self.micQueue.async { recorder.stop() }
    }
}

/// Shared between a running generation and the main thread.
final class GenerationState: @unchecked Sendable {
    private let lock = NSLock()
    private var _text = ""
    private var stopped = false

    var text: String {
        get { lock.lock(); defer { lock.unlock() }; return _text }
        set { lock.lock(); _text = newValue; lock.unlock() }
    }
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock() }
}
