import AVFoundation
import CWhisper
import Foundation

/// Whisper models offered for voice typing (ggml files from ggerganov/whisper.cpp).
enum WhisperModel: String, CaseIterable, Codable, Identifiable {
    case base, small, turboQ5, turbo

    var id: String { rawValue }

    var spec: ModelSpec {
        let (file, size): (String, Int64) = switch self {
        case .base: ("ggml-base.bin", 147_951_465)
        case .small: ("ggml-small.bin", 487_601_967)
        case .turboQ5: ("ggml-large-v3-turbo-q5_0.bin", 574_041_195)
        case .turbo: ("ggml-large-v3-turbo.bin", 1_624_555_275)
        }
        return ModelSpec(id: "whisper-\(rawValue)", name: title, fileName: file,
                         url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(file)")!,
                         size: size, subfolder: "whisper")
    }

    var title: String {
        switch self {
        case .base: "base"
        case .small: "small"
        case .turboQ5: "large-v3-turbo (q5_0)"
        case .turbo: "large-v3-turbo (full)"
        }
    }

    var note: String {
        switch self {
        case .base: "fastest, weak on Chinese"
        case .small: "fast, fair Chinese"
        case .turboQ5: "recommended: near-best accuracy, fast"
        case .turbo: "best accuracy, a little slower"
        }
    }
}

enum VoiceLanguage: String, CaseIterable, Codable, Identifiable {
    case auto, mixed, english, chinese

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Detect automatically"
        case .mixed: "Chinese with English words"
        case .english: "English"
        case .chinese: "Chinese"
        }
    }

    /// whisper.cpp language code. Mixed speech works best decoded as Chinese: Whisper keeps
    /// English words in English inside Chinese transcripts.
    var code: String {
        switch self {
        case .auto: "zh,en"   // detect, but only between Chinese and English (see knw.c)
        case .mixed, .chinese: "zh"
        case .english: "en"
        }
    }

    /// A short mixed example nudges Whisper toward Simplified Chinese and keeping English words as-is.
    var prompt: String? {
        switch self {
        case .english: nil
        default: "我们今天讨论一下 machine learning 和 AI 的项目，还有下周的 meeting。"
        }
    }
}

enum WhisperError: LocalizedError {
    case load, transcribe

    var errorDescription: String? {
        switch self {
        case .load: "Couldn't load the Whisper model."
        case .transcribe: "Transcription failed."
        }
    }
}

/// whisper.cpp (through the knw_* shim) on one serial queue. Loads on first use and unloads after
/// 10 idle minutes.
final class WhisperEngine: @unchecked Sendable {
    static let shared = WhisperEngine()

    private let queue = DispatchQueue(label: "com.keynav.whisper", qos: .userInitiated)
    private var ctx: UnsafeMutableRawPointer?
    private var loadedPath: String?
    private var unloadWork: DispatchWorkItem?
    private let idleUnload: TimeInterval = 600

    func transcribe(_ samples: [Float], modelPath: String, language: VoiceLanguage,
                    onLoading: (@Sendable () -> Void)? = nil) async throws -> (text: String, language: String) {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                self.unloadWork?.cancel()
                defer { self.scheduleUnload() }
                if self.loadedPath != modelPath {
                    onLoading?()
                    if let ctx = self.ctx { knw_free(ctx) }
                    self.ctx = nil
                    self.loadedPath = nil
                    let started = Date()
                    guard let ctx = knw_init(modelPath) else { c.resume(throwing: WhisperError.load); return }
                    self.ctx = ctx
                    self.loadedPath = modelPath
                    log.notice("whisper model loaded in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s")
                }
                // Whisper does poorly on very short clips: give it a little silence around the speech,
                // and skip the example prompt, which a short clip can end up echoing.
                let rate = Int(AudioRecorder.sampleRate)
                let lead = rate / 5
                let tail = max(rate / 2, 2 * rate - lead - samples.count)
                let padded = [Float](repeating: 0, count: lead) + samples + [Float](repeating: 0, count: tail)
                let prompt = samples.count >= 3 * rate ? language.prompt : nil
                var lang = [CChar](repeating: 0, count: 8)
                let threads = Int32(max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
                let out: UnsafeMutablePointer<CChar>? = padded.withUnsafeBufferPointer { buf in
                    if let prompt {
                        return prompt.withCString { knw_transcribe(self.ctx, buf.baseAddress, Int32(buf.count), language.code, $0, threads, &lang) }
                    }
                    return knw_transcribe(self.ctx, buf.baseAddress, Int32(buf.count), language.code, nil, threads, &lang)
                }
                guard let out else { c.resume(throwing: WhisperError.transcribe); return }
                let text = String(cString: out).trimmingCharacters(in: .whitespacesAndNewlines)
                knw_free_string(out)
                c.resume(returning: (text, String(cString: lang)))
            }
        }
    }

    private func scheduleUnload() {
        unloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let ctx = self.ctx else { return }
            knw_free(ctx)
            self.ctx = nil
            self.loadedPath = nil
            log.notice("whisper model unloaded (idle)")
        }
        unloadWork = work
        queue.asyncAfter(deadline: .now() + idleUnload, execute: work)
    }
}

/// Records the default microphone as 16 kHz mono float samples (Whisper's input format).
final class AudioRecorder: @unchecked Sendable {
    static let sampleRate: Double = 16_000
    /// Five minutes; anything longer is dropped.
    private static let maxSamples = Int(sampleRate * 300)

    /// A new engine per recording: a reused one keeps the format of the mic it first saw, and
    /// tapping it after the input device (or its sample rate) changes raises an exception.
    private var engine: AVAudioEngine?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var currentLevel: Float = 0

    var level: Float { lock.lock(); defer { lock.unlock() }; return currentLevel }
    var duration: Double { lock.lock(); defer { lock.unlock() }; return Double(samples.count) / Self.sampleRate }

    func snapshot() -> [Float] { lock.lock(); defer { lock.unlock() }; return samples }

    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); currentLevel = 0; lock.unlock()
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // The hardware's current format; the tap must use exactly this.
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                            channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "KeyNav", code: 1, userInfo: [NSLocalizedDescriptionKey: "No usable microphone input."])
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = outFormat.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            guard let ch = out.floatChannelData?[0], out.frameLength > 0 else { return }
            let chunk = UnsafeBufferPointer(start: ch, count: Int(out.frameLength))
            var sum: Float = 0
            for v in chunk { sum += v * v }
            let rms = sqrt(sum / Float(chunk.count))
            self.lock.lock()
            if self.samples.count < Self.maxSamples { self.samples.append(contentsOf: chunk) }
            self.currentLevel = min(1, rms * 12)
            self.lock.unlock()
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        log.notice("recording from mic at \(Int(inFormat.sampleRate), privacy: .public) Hz, \(inFormat.channelCount, privacy: .public) ch")
    }

    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }
}
