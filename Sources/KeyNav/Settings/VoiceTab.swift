import AVFoundation
import SwiftUI

struct VoiceTab: View {
    @ObservedObject var store: SettingsStore
    @State private var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

    var body: some View {
        Form {
            Section("Voice typing") {
                Toggle("Hold Space to dictate", isOn: $store.settings.voiceEnabled)
                LabeledContent("Hold for") {
                    HStack {
                        Slider(value: $store.settings.spaceHoldDelay, in: 0.3...1.5, step: 0.1)
                        Text(String(format: "%.1f s", store.settings.spaceHoldDelay)).monospacedDigit().frame(width: 44)
                    }
                }
                Text("Hold Space and talk; release Space and, 0.3 s later, the text goes into the focused text field (or onto the clipboard if no field is focused). Hold ⌥Space instead to open the review window on release. Press Space again within 0.3 s to keep talking. Tab switches between quick and review mode. Esc cancels. A short Space or ⌥Space press still types as usual, and Space-drag (panning in design apps) still works.")
                    .font(.callout).foregroundStyle(.secondary)
                micRow
            }

            Section("Language") {
                Picker("Spoken language", selection: $store.settings.voiceLanguage) {
                    ForEach(VoiceLanguage.allCases) { Text($0.title).tag($0) }
                }
                Text("Detect automatically picks one language per recording. If you mix Chinese and English in one sentence and English words come out translated or garbled, choose “Chinese with English words”.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Review window (hold ⌥Space, or press Tab while dictating)") {
                Text("Quick mode (see-through bar): release Space and the text is inserted as said. Hold ⌥Space (or press Tab while talking) for review mode (solid bar): the text opens in a window where you can edit it, clean it up (⌘1 light cleanup, ⌘2 rewrite, ⌘0 original) and send it: Insert ⌘↩, Copy ⇧⌘C, Translate ⌘T, or Notes ⌘N. After translating, ⌘1 and ⌘2 work on the translation. Size: larger on external monitors (read from farther away); ⌘= / ⌘− in the window adjust it per kind of screen, ⌥⌘0 resets (a new note titled with the date, time and place). Hold Space in the window to add more.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("Cleanup model").font(.headline)
                Picker("Model", selection: $store.settings.polishModel) {
                    ForEach(PolishModel.allCases) { m in
                        Text("\(m.title) · \(m.spec.sizeText) · \(m.note)").tag(m)
                    }
                }
                ModelRow(downloader: ModelDownloader.for(store.settings.polishModel.spec))
                    .id(store.settings.polishModel)
                Toggle("Check wording before I send it", isOn: $store.settings.reviewCheck)
                Text("Uses the cleanup model to flag unfair stereotypes, misleading or unsupported claims, and unfinished work described as done. It only points them out under the text and never changes it.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Whisper model (runs on this Mac)") {
                Picker("Model", selection: $store.settings.whisperModel) {
                    ForEach(WhisperModel.allCases) { m in
                        Text("\(m.title) · \(m.spec.sizeText) · \(m.note)").tag(m)
                    }
                }
                ModelRow(downloader: ModelDownloader.for(store.settings.whisperModel.spec))
                    .id(store.settings.whisperModel)
            }
        }
        .formStyle(.grouped)
        .onAppear { micStatus = AVCaptureDevice.authorizationStatus(for: .audio) }
    }

    @ViewBuilder private var micRow: some View {
        switch micStatus {
        case .authorized:
            Label("Microphone access granted", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .notDetermined:
            HStack {
                Text("Microphone access hasn't been asked yet.")
                Spacer()
                Button("Allow…") {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in
                        Task { @MainActor in micStatus = AVCaptureDevice.authorizationStatus(for: .audio) }
                    }
                }
            }
        default:
            HStack {
                Text("Microphone access is off.").foregroundStyle(.red)
                Spacer()
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }
            }
        }
    }
}

/// Download / progress / delete controls for one model file.
struct ModelRow: View {
    @ObservedObject var downloader: ModelDownloader

    var body: some View {
        Group {
            switch downloader.state {
            case .installed:
                HStack {
                    Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([downloader.spec.path]) }
                    Button("Delete", role: .destructive) { downloader.delete() }
                }
            case .downloading(let p):
                HStack {
                    ProgressView(value: p)
                    Text("\(Int(p * 100))% of \(downloader.spec.sizeText)").monospacedDigit().foregroundStyle(.secondary)
                    Button("Cancel") { downloader.cancel() }
                }
            case .notInstalled, .failed:
                HStack {
                    Text("Not downloaded (\(downloader.spec.sizeText) from Hugging Face).")
                    Spacer()
                    Button("Download") { downloader.start() }
                }
                if case .failed(let m) = downloader.state { Text(m).font(.caption).foregroundStyle(.red) }
            }
        }
        .onAppear { downloader.refresh() }
    }
}
