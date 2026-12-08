import AVFoundation
import AppKit

/// Push to talk: hold Space → record with a live preview → release Space → after `releaseDelay`
/// the text goes into the focused field (or the clipboard). Pressing Space again within that
/// delay keeps recording.
@MainActor
final class DictationController {
    let panel = DictationPanel()
    private let recorder = AudioRecorder()
    private(set) var isActive = false
    private var settings = Settings()
    private var levelTimer: Timer?
    private var previewTimer: Timer?
    private var previewBusy = false
    private var lastPreviewDuration: Double = 0
    private var session = 0   // bumps on every start/stop so stale previews are ignored
    private var releaseWork: DispatchWorkItem?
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

    func start(settings: Settings) {
        guard !isActive else { return }
        self.settings = settings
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
        panel.showListening()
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
        guard isActive else { return }
        stopRecording()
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
        let spec = settings.whisperModel.spec
        let language = settings.voiceLanguage
        let chromium = settings.chromiumBundleIDs
        let started = Date()
        Task {
            do {
                let result = try await WhisperEngine.shared.transcribe(samples, modelPath: spec.path.path, language: language)
                log.notice("dictation transcribed \(String(format: "%.1f", Double(samples.count) / AudioRecorder.sampleRate), privacy: .public)s audio in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s, language=\(result.language, privacy: .public)")
                guard !result.text.isEmpty else { panel.toast("Didn't catch any words."); return }
                deliver(result.text, chromiumBundleIDs: chromium)
            } catch {
                panel.toast(error.localizedDescription, seconds: 3)
            }
        }
    }

    private func deliver(_ text: String, chromiumBundleIDs: [String]) {
        if TextInserter.hasFocusedTextField(chromiumBundleIDs: chromiumBundleIDs) {
            panel.hide()
            TextInserter.paste(text)
            log.notice("dictation pasted \(text.count) chars")
        } else {
            TextInserter.copy(text)
            panel.toast("No text field is focused, so the text is on the clipboard.", seconds: 2.5)
            log.notice("dictation copied \(text.count) chars")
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
