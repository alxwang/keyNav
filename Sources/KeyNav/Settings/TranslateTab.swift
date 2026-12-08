import AppKit
import SwiftUI

struct TranslateTab: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var ui: AppUIState
    @State private var dictionaries: [DictionaryLibrary.Info] = DictionaryLibrary.shared.infos
    @State private var loadErrors: [String] = []
    @State private var loading = false
    @State private var apiKey = ""
    @State private var keySaved = Keychain.get(Keychain.openAIAccount) != nil
    @State private var keyMessage: String?
    @State private var models: [String] = []
    @State private var loadingModels = false
    @State private var modelError: String?
    @ObservedObject private var downloader = ModelDownloader.for(LocalModel.spec)

    private var folderURL: URL {
        URL(fileURLWithPath: (store.settings.dictionaryFolder as NSString).expandingTildeInPath)
    }

    var body: some View {
        Form {
            Section("Shortcut") {
                HotkeyRecorder(title: "Translate selected text", hotkey: $store.settings.translateHotkey, ui: ui)
                Text("Select text in any app and press the shortcut. One word is looked up in your dictionaries (falling back to the web if none has it), a short phrase goes to Google Translate (MyMemory as backup), and a sentence or paragraph goes to OpenAI. English becomes Chinese; Chinese becomes English. Esc or a click elsewhere closes the result.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Dictionaries (StarDict)") {
                LabeledContent("Folder") {
                    HStack {
                        Text(store.settings.dictionaryFolder).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                        Button("Show") { NSWorkspace.shared.open(folderURL) }
                        Button(loading ? "Loading…" : "Reload", action: reload).disabled(loading)
                    }
                }
                if dictionaries.isEmpty {
                    Text(loading ? "Loading…" : "No dictionaries found. Put StarDict folders (.ifo, .idx, .dict.dz) in the folder above, then Reload.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(dictionaries) { d in
                    Toggle(isOn: enabledBinding(d.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name)
                            Text("\(d.wordCount.formatted()) words · \(d.id)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ForEach(loadErrors, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
            }

            Section("Sentences and paragraphs") {
                Picker("Translate with", selection: $store.settings.aiEngine) {
                    ForEach(AIEngine.allCases) { Text($0.title).tag($0) }
                }
                if store.settings.aiEngine == .local { localModelRows }
            }

            Section("OpenAI") {
                HStack {
                    SecureField(keySaved ? "Key saved in Keychain (enter a new one to replace)" : "API key (sk-…)", text: $apiKey)
                    Button("Save") {
                        keySaved = Keychain.set(Keychain.openAIAccount, apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                            && !apiKey.isEmpty
                        keyMessage = keySaved ? "Saved." : "Couldn't save to Keychain."
                        apiKey = ""
                        if keySaved { fetchModels() }
                    }.disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if keySaved {
                        Button("Remove") {
                            Keychain.set(Keychain.openAIAccount, nil)
                            keySaved = false
                            keyMessage = "Removed."
                            models = []
                        }
                    }
                }
                if let keyMessage { Text(keyMessage).font(.caption).foregroundStyle(.secondary) }
                if keySaved {
                    HStack {
                        Picker("Model", selection: $store.settings.openAIModel) {
                            // Keep the current choice listed even if the key can't see it.
                            if !models.contains(store.settings.openAIModel) {
                                Text(store.settings.openAIModel).tag(store.settings.openAIModel)
                            }
                            ForEach(models, id: \.self) { Text($0).tag($0) }
                        }
                        Button(loadingModels ? "Loading…" : "Refresh", action: fetchModels).disabled(loadingModels)
                    }
                    if let modelError { Text(modelError).font(.caption).foregroundStyle(.red) }
                    else if !models.isEmpty, !models.contains(store.settings.openAIModel) {
                        Text("“\(store.settings.openAIModel)” isn't available to this key; pick another.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("Save a key to choose the model.").font(.callout).foregroundStyle(.secondary)
                }
                Text("Speed: reasoning models (GPT-5, o-series) are asked for the lowest reasoning effort. Non-reasoning models such as gpt-4.1-mini or gpt-4o-mini usually start answering fastest.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("The key is stored in your macOS Keychain, not in KeyNav's settings or exports. Selected text is sent to OpenAI (sentences) or Google/MyMemory (phrases); single words never leave your Mac unless no dictionary has them.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            dictionaries = DictionaryLibrary.shared.infos
            loadErrors = DictionaryLibrary.shared.errors
            if dictionaries.isEmpty { reload() }
            if keySaved, models.isEmpty { fetchModels() }
            downloader.refresh()
        }
    }

    @ViewBuilder private var localModelRows: some View {
        switch downloader.state {
        case .installed:
            LabeledContent("Model") {
                HStack {
                    Text("\(LocalModel.displayName) · \(LocalModel.fileName)").foregroundStyle(.secondary)
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([LocalModel.path]) }
                    Button("Delete", role: .destructive) { downloader.delete() }
                }
            }
            Text("Runs on this Mac's GPU with llama.cpp: free, offline and private. It loads on first use (a few seconds) and unloads after 5 idle minutes to free memory.")
                .font(.callout).foregroundStyle(.secondary)
        case .downloading(let p):
            HStack {
                ProgressView(value: p)
                Text("\(Int(p * 100))% of 4.6 GB").monospacedDigit().foregroundStyle(.secondary)
                Button("Cancel") { downloader.cancel() }
            }
        case .notInstalled, .failed:
            HStack {
                Text("\(LocalModel.displayName) isn't downloaded yet (4.6 GB from Hugging Face).")
                Spacer()
                Button("Download") { downloader.start() }
            }
            if case .failed(let m) = downloader.state { Text(m).font(.caption).foregroundStyle(.red) }
            Text("Tencent's translation model, converted to GGUF (Q4_K_M) by mradermacher. Check the model's license on Hugging Face if that matters for your use.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func fetchModels() {
        guard let key = Keychain.get(Keychain.openAIAccount) else { return }
        loadingModels = true
        modelError = nil
        Task {
            do {
                models = try await OpenAITranslator.listModels(key: key)
                if models.isEmpty { modelError = "This key has no chat models." }
            } catch {
                modelError = error.localizedDescription
            }
            loadingModels = false
        }
    }

    private func enabledBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !store.settings.disabledDictionaries.contains(id) },
            set: { on in
                var set = Set(store.settings.disabledDictionaries)
                if on { set.remove(id) } else { set.insert(id) }
                store.settings.disabledDictionaries = set.sorted()
            })
    }

    private func reload() {
        loading = true
        let url = folderURL
        Task.detached(priority: .userInitiated) {
            let infos = DictionaryLibrary.shared.load(folder: url)
            let errs = DictionaryLibrary.shared.errors
            await MainActor.run {
                dictionaries = infos
                loadErrors = errs
                loading = false
            }
        }
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = folderURL
        p.prompt = "Use Folder"
        guard p.runModal() == .OK, let url = p.url else { return }
        store.settings.dictionaryFolder = (url.path as NSString).abbreviatingWithTildeInPath
        reload()
    }
}
