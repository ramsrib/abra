// SettingsPanes.swift — Modern 2026 macOS Settings using native Form(.grouped),
// shared SettingsDraft state across panes, and a floating Save & Restart capsule bar.

import AppKit
import Combine
import SwiftUI

enum SettingsSavePhase: Equatable {
    case idle
    case saving
    case saved
    case error(String)
}

@MainActor
final class SettingsDraft: ObservableObject {
    @Published var minimal: Bool = false
    @Published var sttBackend: String = "cohere"
    @Published var repairEnabled: Bool = true
    @Published var repairProvider: String = "groq"
    @Published var repairModel: String = ""
    @Published var repairBaseUrl: String = ""
    @Published var repairApiKeyInput: String = ""
    @Published var editingApiKey: Bool = false
    @Published var fallbackProvider: String = ""
    @Published var fallbackModel: String = ""
    @Published var contextEnabled: Bool = true
    @Published var includeScreenLines: Bool = false
    @Published var memoryEnabled: Bool = true
    @Published var editWatcherEnabled: Bool = true
    @Published var useActiveAdapter: Bool = false
    @Published var phase: SettingsSavePhase = .idle

    private weak var store: AbraStore?
    private var cancellable: AnyCancellable?
    private var dismissTask: DispatchWorkItem?

    init(store: AbraStore) {
        self.store = store
        syncFromStore()
        self.cancellable = store.$config
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if !self.isDirty && self.phase != .saving {
                    self.syncFromStore()
                }
            }
    }

    func initialBackendSelection(for c: EngineConfigInfo) -> String {
        if c.sttBackend == "parakeet" || c.sttModel.lowercased().contains("parakeet") {
            return "parakeet"
        }
        return "cohere"
    }

    func syncFromStore() {
        guard let c = store?.config else { return }
        minimal = c.minimal
        sttBackend = initialBackendSelection(for: c)
        repairEnabled = c.repairEnabled
        repairProvider = c.repairProvider.isEmpty ? "none" : c.repairProvider
        repairModel = c.repairModel
        repairBaseUrl = c.repairBaseUrl
        repairApiKeyInput = ""
        editingApiKey = false
        fallbackProvider = c.repairFallbackProvider
        fallbackModel = c.repairFallbackModel
        contextEnabled = c.contextEnabled
        includeScreenLines = c.includeScreenLines
        memoryEnabled = c.memoryEnabled
        editWatcherEnabled = c.editWatcherEnabled
        useActiveAdapter = !c.sttAdapter.isEmpty
    }

    func revert() {
        syncFromStore()
        if case .error = phase { phase = .idle }
    }

    func applyProviderDefaults(newProvider: String) {
        guard let c = store?.config else { return }
        let orig = c.repairProvider.isEmpty ? "none" : c.repairProvider
        guard newProvider != orig else { return }
        if newProvider == "groq" && (repairModel.isEmpty || repairModel.hasPrefix("gemini") || repairModel.hasPrefix("claude")) {
            repairModel = "qwen/qwen3.8-27b"
        } else if newProvider == "gemini" && !repairModel.hasPrefix("gemini") {
            repairModel = "gemini-3.5-flash-lite"
        } else if newProvider == "anthropic" && !repairModel.hasPrefix("claude") {
            repairModel = "claude-haiku-4-5-20251001"
        }
    }

    func applyFallbackDefaults(newProvider: String) {
        guard let c = store?.config else { return }
        guard newProvider != c.repairFallbackProvider else { return }
        if newProvider == "gemini" && fallbackModel.isEmpty {
            fallbackModel = "gemini-3.5-flash-lite"
        } else if newProvider == "groq" && fallbackModel.isEmpty {
            fallbackModel = "qwen/qwen3.8-27b"
        } else if newProvider == "anthropic" && fallbackModel.isEmpty {
            fallbackModel = "claude-haiku-4-5-20251001"
        } else if newProvider.isEmpty {
            fallbackModel = ""
        }
    }

    var pendingUpdates: [String: Any] {
        guard let c = store?.config else { return [:] }
        var updates: [String: Any] = [:]
        if minimal != c.minimal { updates["minimal"] = minimal }
        if sttBackend != initialBackendSelection(for: c) { updates["stt_backend"] = sttBackend }
        let hadAdapter = !c.sttAdapter.isEmpty
        if useActiveAdapter != hadAdapter {
            updates["stt_adapter"] = useActiveAdapter ? "~/.abra/adapters/active" : ""
        }
        if repairEnabled != c.repairEnabled { updates["repair_enabled"] = repairEnabled }
        let origProvider = c.repairProvider.isEmpty ? "none" : c.repairProvider
        if repairProvider != origProvider { updates["repair_provider"] = repairProvider }
        if repairModel != c.repairModel { updates["repair_model"] = repairModel }
        if repairBaseUrl != c.repairBaseUrl { updates["repair_base_url"] = repairBaseUrl }
        if fallbackProvider != c.repairFallbackProvider {
            updates["repair_fallback_provider"] = fallbackProvider
        }
        if fallbackModel != c.repairFallbackModel {
            updates["repair_fallback_model"] = fallbackModel
        }
        if contextEnabled != c.contextEnabled { updates["context_enabled"] = contextEnabled }
        if includeScreenLines != c.includeScreenLines {
            updates["include_screen_lines"] = includeScreenLines
        }
        if memoryEnabled != c.memoryEnabled { updates["memory_enabled"] = memoryEnabled }
        if editWatcherEnabled != c.editWatcherEnabled {
            updates["edit_watcher_enabled"] = editWatcherEnabled
        }
        let keyTrimmed = repairApiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyTrimmed.isEmpty {
            updates["repair_api_key"] = keyTrimmed
        }
        return updates
    }

    var isDirty: Bool { !pendingUpdates.isEmpty }
    var changeCount: Int { pendingUpdates.count }

    func isDirty(for pane: Pane) -> Bool {
        let keys = Set(pendingUpdates.keys)
        guard !keys.isEmpty else { return false }
        switch pane {
        case .general:
            return keys.contains("minimal")
        case .speech:
            return !keys.isDisjoint(with: [
                "stt_backend", "repair_enabled", "repair_provider", "repair_model",
                "repair_base_url", "repair_api_key", "repair_fallback_provider", "repair_fallback_model",
            ])
        case .learning:
            return !keys.isDisjoint(with: [
                "memory_enabled", "edit_watcher_enabled", "context_enabled",
                "include_screen_lines", "stt_adapter",
            ])
        default:
            return false
        }
    }

    func save() {
        guard let store else { return }
        let updates = pendingUpdates
        guard !updates.isEmpty else { return }
        dismissTask?.cancel()
        phase = .saving
        store.onSaveConfig?(updates, true) { [weak self] err in
            guard let self else { return }
            if let err {
                self.phase = .error(err)
            } else {
                self.repairApiKeyInput = ""
                self.editingApiKey = false
                store.needsEngineRestart = false
                self.phase = .saved
                let item = DispatchWorkItem { [weak self] in
                    if self?.phase == .saved { self?.phase = .idle }
                }
                self.dismissTask = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: item)
            }
        }
    }
}

// MARK: - General Settings Pane

struct GeneralSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section {
                LabeledContent("Push-to-talk key") {
                    Picker("Push-to-talk key", selection: $store.hotkey) {
                        ForEach(Hotkey.allCases) { choice in
                            Text(choice.shortLabel).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }

                Toggle(isOn: $store.hudEnabled) {
                    Text("Show recording HUD")
                    Text("Compact waveform capsule while listening and transcribing.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $store.soundsEnabled) {
                    Text("Start and stop sound cues")
                    Text("Subtle audio chimes when recording begins and ends.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Dictation")
            } footer: {
                sectionFooter("Hold to speak, release to paste. Combos like Fn+arrows still pass through.")
            }

            Section("System") {
                Toggle(isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.onToggleLoginItem?($0) }
                )) {
                    Text("Launch abra at login")
                    Text("Start automatically in the menu bar when you sign in.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: $draft.minimal) {
                    Text("Minimal mode")
                    Text("Runs 100% locally with lowest memory and CPU usage.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Performance")
            } footer: {
                sectionFooter("Turns off live repair, session context, correction memory, and edit watchers. Applies after engine restart.")
            }

            Section("Files") {
                LabeledContent("Configuration") {
                    HStack(spacing: 10) {
                        Text(displayConfigPath)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        Button("Reveal in Finder") {
                            let expanded = (store.config.configPath as NSString).expandingTildeInPath
                            let url = URL(fileURLWithPath: expanded)
                            if FileManager.default.fileExists(atPath: expanded) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } else {
                                NSWorkspace.shared.open(url.deletingLastPathComponent())
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var displayConfigPath: String {
        store.config.configPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}

// MARK: - Speech & Repair Settings Pane

struct SpeechSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section {
                Picker(selection: $draft.sttBackend) {
                    Text("Cohere Transcribe 2.0 (8-bit)").tag("cohere")
                    Text("Parakeet TDT v3 (Low memory)").tag("parakeet")
                } label: {
                    Text("Acoustic model")
                    Text(draft.sttBackend == "cohere"
                         ? "Best accuracy, clean formatting, ~2.5 GB RAM. Supports voice adaptation."
                         : "Lowest footprint (~1.2 GB RAM) for older or busy Macs.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .pickerStyle(.menu)

                Toggle(isOn: $store.streamingEnabled) {
                    Text("Pause-chunked streaming")
                    Text("Transcribes finished segments while you keep speaking for faster long dictations.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Transcription")
            } footer: {
                sectionFooter("Runs on-device with Apple Silicon MLX. Switching models applies after engine restart.")
            }

            Section {
                Toggle(isOn: $draft.repairEnabled) {
                    Text("Enable AI cleanup")
                    Text("Fixes proper nouns, technical terms, and punctuation right after local transcription.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if draft.repairEnabled {
                    Picker("Provider", selection: $draft.repairProvider) {
                        Text("Groq").tag("groq")
                        Text("Gemini").tag("gemini")
                        Text("Anthropic").tag("anthropic")
                        Text("OpenAI-compatible / Ollama").tag("openai_compat")
                        Text("None (local only)").tag("none")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: draft.repairProvider) { newVal in
                        draft.applyProviderDefaults(newProvider: newVal)
                    }

                    if draft.repairProvider != "none" {
                        TextField("Model", text: $draft.repairModel, prompt: Text("qwen/qwen3.8-27b"))

                        if draft.repairProvider == "openai_compat" {
                            TextField("Base URL", text: $draft.repairBaseUrl, prompt: Text("http://127.0.0.1:11434/v1"))
                        }

                        apiKeyRow
                    }
                }
            } header: {
                Text("AI post-processing")
            } footer: {
                if draft.minimal {
                    sectionFooter("Off while Minimal mode is enabled.")
                } else {
                    sectionFooter("Groq is fastest (~200 ms). Applies after engine restart.")
                }
            }
            .disabled(draft.minimal)

            if draft.repairEnabled && draft.repairProvider != "none" {
                Section {
                    Picker("Fallback provider", selection: $draft.fallbackProvider) {
                        Text("None").tag("")
                        Text("Gemini").tag("gemini")
                        Text("Groq").tag("groq")
                        Text("Anthropic").tag("anthropic")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: draft.fallbackProvider) { newVal in
                        draft.applyFallbackDefaults(newProvider: newVal)
                    }

                    if !draft.fallbackProvider.isEmpty {
                        TextField("Fallback model", text: $draft.fallbackModel, prompt: Text("gemini-3.5-flash-lite"))
                    }
                } header: {
                    Text("Fallback")
                } footer: {
                    sectionFooter("Used automatically if the primary provider rate-limits or times out.")
                }
                .disabled(draft.minimal)
            }
        }
    }

    @ViewBuilder
    private var apiKeyRow: some View {
        if store.config.hasRepairApiKey && !draft.editingApiKey {
            LabeledContent("API key") {
                HStack(spacing: 10) {
                    Label("Saved in config.toml", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(Color(nsColor: .systemGreen))
                    Button("Replace…") {
                        draft.editingApiKey = true
                    }
                    .controlSize(.small)
                }
            }
        } else {
            LabeledContent("API key") {
                HStack(spacing: 8) {
                    SecureField("Paste API key", text: $draft.repairApiKeyInput)
                        .multilineTextAlignment(.trailing)
                    if store.config.hasRepairApiKey {
                        Button("Cancel") {
                            draft.repairApiKeyInput = ""
                            draft.editingApiKey = false
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }
}

// MARK: - Learning Settings Pane

struct LearningSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft
    @State private var rollbackNote: String?

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section {
                Toggle(isOn: $draft.memoryEnabled) {
                    Text("Correction memory")
                    Text("Stores learned phrases in ~/.abra/memory.db and injects relevant hints into live repair.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Learned corrections") {
                    HStack(spacing: 10) {
                        Text("\(store.status.memoryCount)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button("View in Memory →") {
                            store.selectedPane = .memory
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Correction memory")
            } footer: {
                if draft.minimal {
                    sectionFooter("Off while Minimal mode is enabled.")
                }
            }
            .disabled(draft.minimal)

            Section {
                Toggle(isOn: $draft.editWatcherEnabled) {
                    Text("Automatic edit watcher")
                    Text("Learns when you edit a pasted prompt before sending. Unedited sends are never treated as ground truth.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Edit watcher")
            }
            .disabled(draft.minimal)

            Section {
                Toggle(isOn: $draft.contextEnabled) {
                    Text("Temple terminal context")
                    Text("Reads focused project and git files only when Temple is frontmost. Zero cost if not installed.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $draft.includeScreenLines) {
                    Text("Include visible terminal screen lines")
                    Text("Sends recent viewport lines to live repair for stronger technical accuracy. Never persisted to disk.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .disabled(!draft.contextEnabled)
            } header: {
                Text("Terminal context")
            } footer: {
                sectionFooter("Applies after engine restart.")
            }
            .disabled(draft.minimal)

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if store.config.activeAdapterExists && store.config.previousAdapterExists {
                            Button("Rollback") {
                                store.onRollbackAdapter? { msg in
                                    rollbackNote = msg
                                    store.needsEngineRestart = true
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                } label: {
                    Label(
                        store.config.activeAdapterExists
                            ? "Active voice model: \(store.config.activeAdapterName)"
                            : "No custom voice model trained yet",
                        systemImage: "cpu"
                    )
                    if let rollbackNote {
                        Text(rollbackNote)
                            .font(.subheadline)
                            .foregroundStyle(Color(nsColor: .systemOrange))
                    }
                }

                LabeledContent("Verified clips") {
                    Text("\(store.status.verifiedClipCount)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if store.config.activeAdapterExists {
                    Toggle(isOn: $draft.useActiveAdapter) {
                        Text("Use custom voice model")
                        Text("Loads your fine-tuned weights (~/.abra/adapters/active) into Cohere Transcribe 2.0.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Voice adaptation")
            } footer: {
                sectionFooter("Fine-tunes Cohere Transcribe 2.0 on your verified clips using local MLX LoRA (abra-finetune or make finetune).")
            }
        }
    }
}

private func sectionFooter(_ text: String) -> some View {
    Text(verbatim: text)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 2)
}

// MARK: - Shared Settings Form Shell + Floating Capsule Bar

private struct SettingsFormShell<Content: View>: View {
    @ObservedObject var draft: SettingsDraft
    @ViewBuilder let content: () -> Content

    private var showBar: Bool {
        draft.isDirty || draft.phase != .idle
    }

    var body: some View {
        Form {
            content()
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: showBar ? 72 : 0)
        }
        .overlay(alignment: .bottom) {
            if showBar {
                FloatingSaveBar(draft: draft)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showBar)
    }
}

private struct FloatingSaveBar: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        HStack(spacing: 12) {
            switch draft.phase {
            case .saving:
                ProgressView()
                    .controlSize(.small)
                Text("Saving & restarting engine…")
                    .font(.callout)
                Spacer(minLength: 12)

            case .saved:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color(nsColor: .systemGreen))
                Text("Saved — engine restarting")
                    .font(.callout)
                Spacer(minLength: 12)

            case .error(let msg):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .systemRed))
                Text(msg)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button("Revert") { draft.revert() }
                Button("Retry") { draft.save() }
                    .buttonStyle(.borderedProminent)

            case .idle:
                Image(systemName: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                Text("\(draft.changeCount) unsaved \(draft.changeCount == 1 ? "change" : "changes") · engine will restart")
                    .font(.callout)
                    .monospacedDigit()
                Spacer(minLength: 16)
                Button("Revert") { draft.revert() }
                    .keyboardShortcut(.cancelAction)
                Button("Save & Restart") { draft.save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .frame(height: 44)
        .frame(maxWidth: 540)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay {
                    if case .error = draft.phase {
                        Capsule().fill(Color(nsColor: .systemRed).opacity(0.12))
                    }
                }
        }
        .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
    }
}
