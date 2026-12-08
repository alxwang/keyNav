import AppKit

/// Shortcut → read the selection → pick a translator by size → show the result.
@MainActor
final class TranslateController {
    let panel = TranslatePanel()
    private var task: Task<Void, Never>?
    private var loadedFolder: String?

    /// Loads the dictionaries in the background (on launch, and when the folder changes).
    func loadDictionaries(folder: String, force: Bool = false, done: (@MainActor ([DictionaryLibrary.Info]) -> Void)? = nil) {
        guard force || folder != loadedFolder else { done?(DictionaryLibrary.shared.infos); return }
        loadedFolder = folder
        let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath)
        Task.detached(priority: .utility) {
            let infos = DictionaryLibrary.shared.load(folder: url)
            await MainActor.run { done?(infos) }
        }
    }

    func trigger(settings: Settings) {
        task?.cancel()
        localStop?.stop()
        if Keychain.get(Keychain.openAIAccount) != nil { OpenAITranslator.warmUp() }
        SelectionReader.read(copyFirstBundleIDs: settings.chromiumBundleIDs) { [weak self] selection in
            guard let self else { return }
            guard let selection else {
                panel.show(source: "", selection: nil)
                panel.setError("No selected text found. Select some text first.")
                return
            }
            panel.show(source: selection.text, selection: selection.bounds)
            task = Task { await self.translate(selection.text, settings: settings) }
        }
    }

    /// Translates text handed in from outside (the keynav://translate URL, used by the PopClip
    /// extension). The card appears at the mouse, which is where PopClip's bar was.
    func translate(text: String, settings: Settings) {
        task?.cancel()
        localStop?.stop()
        let t = String(text.prefix(5000))
        guard !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        panel.show(source: t, selection: nil)
        task = Task { await self.translate(t, settings: settings) }
    }

    private func translate(_ raw: String, settings: Settings) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = TextClassifier.route(text)
        let target = TextClassifier.target(for: text)
        log.notice("translate route=\(String(describing: route), privacy: .public) chars=\(text.count)")

        if route == .dictionary {
            let disabled = Set(settings.disabledDictionaries)
            let found = await Task.detached(priority: .userInitiated) {
                DictionaryLibrary.shared.lookup(text, disabled: disabled)
            }.value
            if Task.isCancelled { return }
            if let found {
                showDictionary(word: text, found)
                return
            }
            // Not in any dictionary: fall through to the web translator.
        }

        if route != .ai {
            do {
                let r = try await FreeTranslator.translate(text, target: target.code)
                if Task.isCancelled { return }
                let note = route == .dictionary ? " · not in your dictionaries" : ""
                showPlain(r.text, footer: r.service + note)
                return
            } catch {
                if Task.isCancelled { return }
                log.error("free translation failed: \(error.localizedDescription, privacy: .public)")
                // Fall back to the sentence translator if one is usable.
                let localReady = settings.aiEngine == .local && LocalModel.isInstalled
                guard localReady || Keychain.get(Keychain.openAIAccount) != nil else {
                    panel.setError("Translation service unavailable: \(error.localizedDescription)")
                    return
                }
            }
        }

        if settings.aiEngine == .local {
            await translateLocally(text, targetCode: target.code)
            return
        }

        guard let key = Keychain.get(Keychain.openAIAccount), !key.isEmpty else {
            log.notice("translate: no OpenAI key")
            panel.setError(TranslateError.noKey.localizedDescription)
            return
        }
        let model = settings.openAIModel.trimmingCharacters(in: .whitespaces).isEmpty ? Settings().openAIModel : settings.openAIModel
        do {
            try await OpenAITranslator.translate(text, targetName: target.name, model: model, key: key) { [weak self] partial in
                self?.showPlain(partial, footer: "OpenAI \(model) …")
            }
            if Task.isCancelled { return }
            log.notice("openai translation done (\(self.currentPlain?.count ?? 0) chars)")
            if let current = currentPlain { showPlain(current, footer: "OpenAI \(model)") }
        } catch is CancellationError {
        } catch {
            if Task.isCancelled { return }
            log.error("openai translation failed: \(error.localizedDescription, privacy: .public)")
            panel.setError(error.localizedDescription, footer: "OpenAI \(model)")
        }
    }

    private var currentPlain: String?

    /// Lets the llama.cpp thread notice that this translation was replaced or the card closed.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func stop() { lock.lock(); stopped = true; lock.unlock() }
    }
    private var localStop: StopFlag?

    private func translateLocally(_ text: String, targetCode: String) async {
        let footer = "\(LocalModel.displayName) (local)"
        guard LocalModel.isInstalled else {
            panel.setError("The local model isn't downloaded yet. Download it in Settings → Translate.")
            return
        }
        localStop?.stop()
        let stop = StopFlag()
        localStop = stop
        let started = Date()
        var firstText: TimeInterval?
        do {
            try await LlamaEngine.shared.generate(
                prompt: LocalModel.prompt(for: text, targetCode: targetCode),
                modelPath: LocalModel.path.path,
                onLoading: { [weak self] in
                    Task { @MainActor in self?.panel.setStatus("Loading \(LocalModel.displayName)… (first use takes a few seconds)") }
                },
                onText: { [weak self] partial in
                    Task { @MainActor in
                        guard let self, !stop.isStopped else { return }
                        if firstText == nil { firstText = Date().timeIntervalSince(started) }
                        self.showPlain(partial, footer: footer + " …")
                    }
                    return !stop.isStopped
                })
            guard !stop.isStopped, !Task.isCancelled else { return }
            let total = Date().timeIntervalSince(started)
            log.notice("local translation first=\(String(format: "%.2f", firstText ?? -1), privacy: .public)s total=\(String(format: "%.2f", total), privacy: .public)s")
            // Let queued partial updates land, then mark it finished.
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let current = currentPlain, !stop.isStopped { showPlain(current, footer: footer) }
        } catch {
            guard !stop.isStopped else { return }
            log.error("local translation failed: \(error.localizedDescription, privacy: .public)")
            panel.setError(error.localizedDescription, footer: footer)
        }
    }

    private func showPlain(_ text: String, footer: String) {
        currentPlain = text
        panel.setBody(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor,
        ]), plain: text, footer: footer)
    }

    private func showDictionary(word: String, _ found: (headword: String, entries: [DictionaryLibrary.Entry])) {
        let body = NSMutableAttributedString()
        let title = found.headword == word ? word : "\(word) → \(found.headword)"
        body.append(NSAttributedString(string: title + "\n", attributes: [
            .font: NSFont.boldSystemFont(ofSize: 17), .foregroundColor: NSColor.labelColor,
        ]))
        var plain: [String] = []
        for e in found.entries {
            body.append(NSAttributedString(string: "\n" + e.dictionary + "\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.controlAccentColor,
            ]))
            body.append(NSAttributedString(string: e.text + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor,
            ]))
            plain.append(e.text)
        }
        currentPlain = nil
        panel.setBody(body, plain: plain.first ?? "",
                      footer: "\(found.entries.count) dictionar\(found.entries.count == 1 ? "y" : "ies")")
    }
}
