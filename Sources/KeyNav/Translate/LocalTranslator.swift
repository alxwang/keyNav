import CLlama
import Foundation

/// A downloadable model file kept in ~/Library/Application Support/KeyNav/Models.
struct ModelSpec: Equatable, Sendable {
    let id: String
    let name: String
    let fileName: String
    let url: URL
    let size: Int64
    var subfolder: String = ""

    var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KeyNav/Models", isDirectory: true)
        return subfolder.isEmpty ? base : base.appendingPathComponent(subfolder, isDirectory: true)
    }
    var path: URL { folder.appendingPathComponent(fileName) }
    var isInstalled: Bool { FileManager.default.fileExists(atPath: path.path) }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}

/// The local translation model: where it comes from and where it lives.
enum LocalModel {
    /// Community GGUF conversion of tencent/Hunyuan-MT-7B (Q4_K_M, ~4.6 GB).
    static let spec = ModelSpec(
        id: "hunyuan-mt-7b-q4km", name: "Hunyuan-MT-7B", fileName: "Hunyuan-MT-7B.Q4_K_M.gguf",
        url: URL(string: "https://huggingface.co/mradermacher/Hunyuan-MT-7B-GGUF/resolve/main/Hunyuan-MT-7B.Q4_K_M.gguf")!,
        size: 4_624_950_272)
    static var displayName: String { spec.name }
    static var fileName: String { spec.fileName }
    static var path: URL { spec.path }
    static var isInstalled: Bool { spec.isInstalled }

    /// Tencent's recommended prompt for translations to or from Chinese (from the model card).
    static func prompt(for text: String, targetCode: String) -> String {
        let target = targetCode.hasPrefix("zh") ? "中文" : "英语"
        return "把下面的文本翻译成\(target)，不要额外解释。\n\n\(text)"
    }
}

/// Sampling settings for one generation.
struct LlamaSampling: Sendable {
    var temperature: Float
    var topK: Int32
    var topP: Float
    var repeatPenalty: Float

    /// Tencent's recommended settings for Hunyuan-MT.
    static let hunyuan = LlamaSampling(temperature: 0.7, topK: 20, topP: 0.6, repeatPenalty: 1.05)
}

enum LlamaError: LocalizedError {
    case load(String), process(Int32), tokenize

    var errorDescription: String? {
        switch self {
        case .load(let m): "Couldn't load the local model: \(m)"
        case .process(let c): "Local model failed (code \(c))."
        case .tokenize: "Local model couldn't read the text."
        }
    }
}

/// Runs a GGUF model in-process with llama.cpp on the GPU (Metal). All llama.cpp calls happen on
/// one serial queue. The model loads on first use and unloads after `idleUnload` seconds unused.
final class LlamaEngine: @unchecked Sendable {
    static let shared = LlamaEngine()

    private let queue = DispatchQueue(label: "com.keynav.llama", qos: .userInitiated)
    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    private var loadedPath: String?
    private var unloadWork: DispatchWorkItem?
    private var backendReady = false
    private let idleUnload: TimeInterval = 300

    /// Generates a reply to `prompt` (a single user turn). `onText` gets the text so far and returns
    /// false to stop. `onLoading` is called if the model has to be loaded first.
    /// `system` is an optional system turn; `replyPrefix` is put at the start of the assistant's
    /// reply (e.g. an empty think block, so a hybrid reasoning model answers directly).
    func generate(prompt: String, system: String? = nil, replyPrefix: String = "",
                  sampling: LlamaSampling = .hunyuan, modelPath: String, maxTokens: Int = 2048,
                  onLoading: @escaping @Sendable () -> Void,
                  onText: @escaping @Sendable (String) -> Bool) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    self.unloadWork?.cancel()
                    if self.loadedPath != modelPath {
                        onLoading()
                        try self.load(modelPath)
                    }
                    let text = self.applyTemplate(system: system, user: prompt) + replyPrefix
                    try self.run(text: text, sampling: sampling, maxTokens: maxTokens, onText: onText)
                    self.scheduleUnload()
                    c.resume()
                } catch {
                    self.scheduleUnload()
                    c.resume(throwing: error)
                }
            }
        }
    }

    // MARK: Loading

    private func load(_ path: String) throws {
        unload()
        if !backendReady {
            llama_log_set({ level, text, _ in
                // Keep errors only; llama.cpp is chatty at info level.
                if level == GGML_LOG_LEVEL_ERROR, let text {
                    log.error("llama: \(String(cString: text), privacy: .public)")
                }
            }, nil)
            llama_backend_init()
            backendReady = true
        }
        let started = Date()
        var mp = llama_model_default_params()
        mp.n_gpu_layers = -1   // all layers on the GPU
        guard let m = llama_model_load_from_file(path, mp) else { throw LlamaError.load("not a valid GGUF model") }
        var cp = llama_context_default_params()
        cp.n_ctx = 4096
        cp.n_batch = 2048
        cp.n_ubatch = 512
        let perf = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        cp.n_threads = Int32(perf)
        cp.n_threads_batch = Int32(perf)
        guard let c = llama_init_from_model(m, cp) else {
            llama_model_free(m)
            throw LlamaError.load("couldn't create a context")
        }
        model = m
        ctx = c
        loadedPath = path
        log.notice("local model loaded in \(String(format: "%.2f", Date().timeIntervalSince(started)), privacy: .public)s")
    }

    private func unload() {
        if let ctx { llama_free(ctx) }
        if let model { llama_model_free(model) }
        ctx = nil
        model = nil
        loadedPath = nil
    }

    private func scheduleUnload() {
        unloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.model != nil else { return }
            self.unload()
            log.notice("local model unloaded (idle)")
        }
        unloadWork = work
        queue.asyncAfter(deadline: .now() + idleUnload, execute: work)
    }

    // MARK: Generation

    private func applyTemplate(system: String?, user: String) -> String {
        let raw = [system, user].compactMap { $0 }.joined(separator: "\n\n")
        guard let model, let tmpl = llama_model_chat_template(model, nil) else { return raw }
        let turns = (system.map { [("system", $0)] } ?? []) + [("user", user)]
        let strings = turns.map { (strdup($0.0), strdup($0.1)) }
        defer { strings.forEach { free($0.0); free($0.1) } }
        var msgs = strings.map { llama_chat_message(role: $0.0, content: $0.1) }
        var buf = [CChar](repeating: 0, count: raw.utf8.count * 2 + 512)
        var n = llama_chat_apply_template(tmpl, &msgs, msgs.count, true, &buf, Int32(buf.count))
        if n > Int32(buf.count) {
            buf = [CChar](repeating: 0, count: Int(n) + 1)
            n = llama_chat_apply_template(tmpl, &msgs, msgs.count, true, &buf, Int32(buf.count))
        }
        guard n > 0 else { return raw }   // template unknown to llama.cpp: use the raw prompt
        return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func tokenize(_ text: String, vocab: OpaquePointer) throws -> [llama_token] {
        let len = Int32(text.utf8.count)
        let needed = -llama_tokenize(vocab, text, len, nil, 0, true, true)
        guard needed > 0 else { throw LlamaError.tokenize }
        var tokens = [llama_token](repeating: 0, count: Int(needed))
        let n = llama_tokenize(vocab, text, len, &tokens, needed, true, true)
        guard n > 0 else { throw LlamaError.tokenize }
        return Array(tokens.prefix(Int(n)))
    }

    private func run(text: String, sampling: LlamaSampling, maxTokens: Int, onText: @Sendable (String) -> Bool) throws {
        guard let model, let ctx, let vocab = llama_model_get_vocab(model) else { throw LlamaError.load("not loaded") }
        llama_memory_clear(llama_get_memory(ctx), true)

        let tokens = try tokenize(text, vocab: vocab)
        let nCtx = Int(llama_n_ctx(ctx))
        guard tokens.count < nCtx - 16 else { throw LlamaError.load("text too long for the local model") }

        guard let batch = llama_batch_ext_init(ctx) else { throw LlamaError.load("couldn't allocate a batch") }
        defer { llama_batch_ext_free(batch) }

        // Prompt, in chunks of n_batch; logits only for the very last token.
        let chunk = max(1, Int(llama_n_batch(ctx)))
        var pos: llama_pos = 0
        var start = 0
        while start < tokens.count {
            llama_batch_ext_clear(batch)
            let end = min(start + chunk, tokens.count)
            for i in start..<end {
                let idx = llama_batch_ext_add_token(batch, 0, tokens[i])
                guard idx >= 0 else { throw LlamaError.process(idx) }
                var p = pos
                _ = llama_batch_ext_set_pos(batch, idx, &p)
                if i == tokens.count - 1 { _ = llama_batch_ext_set_output_logits(batch, idx, true) }
                pos += 1
            }
            let r = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch)
            guard r == 0 else { throw LlamaError.process(r) }
            start = end
        }

        let smpl = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(smpl) }
        llama_sampler_chain_add(smpl, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab), 64, sampling.repeatPenalty, 0, 0))
        llama_sampler_chain_add(smpl, llama_sampler_init_top_k(sampling.topK))
        llama_sampler_chain_add(smpl, llama_sampler_init_top_p(sampling.topP, 1))
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(sampling.temperature))
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(UInt32.max))

        var bytes: [UInt8] = []
        var piece = [CChar](repeating: 0, count: 256)
        for _ in 0..<min(maxTokens, nCtx - Int(pos) - 1) {
            let tok = llama_sampler_sample(smpl, ctx, -1)
            if llama_vocab_is_eog(vocab, tok) { break }
            let n = llama_token_to_piece(vocab, tok, &piece, Int32(piece.count), 0, false)
            if n > 0 { bytes.append(contentsOf: piece.prefix(Int(n)).map { UInt8(bitPattern: $0) }) }
            if let text = Self.decodablePrefix(bytes), !onText(text) { break }

            llama_batch_ext_clear(batch)
            let idx = llama_batch_ext_add_token(batch, 0, tok)
            guard idx >= 0 else { throw LlamaError.process(idx) }
            var p = pos
            _ = llama_batch_ext_set_pos(batch, idx, &p)
            _ = llama_batch_ext_set_output_logits(batch, idx, true)
            pos += 1
            let r = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch)
            guard r == 0 else { throw LlamaError.process(r) }
        }
    }

    /// The longest prefix of `bytes` that is valid UTF-8 (a token can end mid-character).
    static func decodablePrefix(_ bytes: [UInt8]) -> String? {
        for cut in 0...min(3, bytes.count) {
            if let s = String(bytes: bytes.dropLast(cut), encoding: .utf8) { return s }
        }
        return nil
    }
}

/// Downloads one model file with progress. One downloader per model (`ModelDownloader.for`).
@MainActor
final class ModelDownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    private static var all: [String: ModelDownloader] = [:]

    static func `for`(_ spec: ModelSpec) -> ModelDownloader {
        if let d = all[spec.id] { return d }
        let d = ModelDownloader(spec: spec)
        all[spec.id] = d
        return d
    }

    enum State: Equatable {
        case notInstalled, downloading(Double), installed, failed(String)
    }

    let spec: ModelSpec
    @Published private(set) var state: State
    private var task: URLSessionDownloadTask?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)

    private init(spec: ModelSpec) {
        self.spec = spec
        self.state = spec.isInstalled ? .installed : .notInstalled
    }

    func refresh() { if task == nil { state = spec.isInstalled ? .installed : .notInstalled } }

    func start() {
        guard task == nil else { return }
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        let needed = spec.size + 1_000_000_000
        if free > 0, free < needed {
            state = .failed("Not enough disk space: need about \(needed / 1_000_000_000) GB free, have \(free / 1_000_000_000) GB.")
            return
        }
        state = .downloading(0)
        task = session.downloadTask(with: spec.url)
        task?.resume()
        log.notice("model download started: \(self.spec.id, privacy: .public)")
    }

    func cancel() {
        task?.cancel()
        task = nil
        state = .notInstalled
    }

    func delete() {
        try? FileManager.default.removeItem(at: spec.path)
        state = .notInstalled
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        MainActor.assumeIsolated {
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : spec.size
            if task != nil { state = .downloading(Double(totalBytesWritten) / Double(total)) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temporary file is deleted when this returns, so move it now.
        MainActor.assumeIsolated {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            var error: String?
            if status == 200 {
                do {
                    try FileManager.default.createDirectory(at: spec.folder, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: spec.path)
                    try FileManager.default.moveItem(at: location, to: spec.path)
                } catch let e { error = e.localizedDescription }
            } else {
                error = "Download failed (HTTP \(status))."
            }
            task = nil
            state = error.map { .failed($0) } ?? .installed
            log.notice("model download finished \(self.spec.id, privacy: .public): \(error ?? "ok", privacy: .public)")
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled else { return }
        MainActor.assumeIsolated {
            self.task = nil
            state = .failed(error.localizedDescription)
        }
    }
}
