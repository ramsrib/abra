// SettingsPanes.swift — Consolidated 2026 macOS Settings using native Form(.grouped),
// plain product copy, clear on-device vs. cloud disclosure, and a non-overlapping
// bottom inset save bar matching Review & History.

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
    @Published var repairEnabled: Bool = false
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
    private var baselineLoaded: Bool = false
    private var cancellable: AnyCancellable?
    private var dismissTask: DispatchWorkItem?

    init(store: AbraStore) {
        self.store = store
        self.baselineLoaded = store.configLoaded
        syncFromStore()
        self.cancellable = store.$config
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, let store = self.store else { return }
                if !self.baselineLoaded || (!self.isDirty && self.phase != .saving) {
                    self.baselineLoaded = store.configLoaded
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

    private func normalizedProvider(_ raw: String) -> String {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if p.isEmpty || p == "none" { return "groq" }
        return p
    }

    func syncFromStore() {
        guard let c = store?.config else { return }
        minimal = c.minimal
        sttBackend = initialBackendSelection(for: c)
        let effectiveEnabled = c.repairEnabled && !c.repairProvider.isEmpty && c.repairProvider != "none"
        repairEnabled = effectiveEnabled
        repairProvider = normalizedProvider(c.repairProvider)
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
        repairApiKeyInput = ""
        editingApiKey = false
        if newProvider != "openai_compat" {
            repairBaseUrl = ""
        }
        guard let c = store?.config else { return }
        if newProvider == "groq" && (repairModel.isEmpty || repairModel.hasPrefix("gemini") || repairModel.hasPrefix("claude")) {
            repairModel = "qwen/qwen3.8-27b"
        } else if newProvider == "gemini" && (repairModel.isEmpty || !repairModel.hasPrefix("gemini")) {
            repairModel = "gemini-3.5-flash-lite"
        } else if newProvider == "anthropic" && (repairModel.isEmpty || !repairModel.hasPrefix("claude")) {
            repairModel = "claude-haiku-4-5-20251001"
        } else if newProvider == "openai_compat" && newProvider != normalizedProvider(c.repairProvider) {
            if repairModel == "qwen/qwen3.8-27b" || repairModel == "gemini-3.5-flash-lite" || repairModel == "claude-haiku-4-5-20251001" {
                repairModel = ""
            }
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
        let origEnabled = c.repairEnabled && !c.repairProvider.isEmpty && c.repairProvider != "none"
        if repairEnabled != origEnabled {
            updates["repair_enabled"] = repairEnabled
            if repairEnabled {
                updates["repair_provider"] = repairProvider
            }
        }
        if repairEnabled {
            if repairProvider != normalizedProvider(c.repairProvider) {
                updates["repair_provider"] = repairProvider
            }
            if repairModel != c.repairModel { updates["repair_model"] = repairModel }
            let effBaseUrl = repairProvider == "openai_compat" ? repairBaseUrl : ""
            if effBaseUrl != c.repairBaseUrl { updates["repair_base_url"] = effBaseUrl }
            if fallbackProvider != c.repairFallbackProvider {
                updates["repair_fallback_provider"] = fallbackProvider
            }
            if fallbackModel != c.repairFallbackModel {
                updates["repair_fallback_model"] = fallbackModel
            }
            let keyTrimmed = repairApiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !keyTrimmed.isEmpty {
                updates["repair_api_key"] = keyTrimmed
            }
        }
        if contextEnabled != c.contextEnabled { updates["context_enabled"] = contextEnabled }
        if includeScreenLines != c.includeScreenLines {
            updates["include_screen_lines"] = includeScreenLines
        }
        if memoryEnabled != c.memoryEnabled { updates["memory_enabled"] = memoryEnabled }
        if editWatcherEnabled != c.editWatcherEnabled {
            updates["edit_watcher_enabled"] = editWatcherEnabled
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

// MARK: - General Settings Pane (3 compact sections)

struct GeneralSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section("Dictation") {
                LabeledContent {
                    Picker("Push-to-talk key", selection: $store.hotkey) {
                        ForEach(Hotkey.allCases) { choice in
                            Text(choice.shortLabel).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                } label: {
                    Text("Push-to-talk key")
                    Text("Hold to speak, release to paste. Fn+arrow combos still pass through.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Toggle("Show recording indicator", isOn: $store.hudEnabled)
                Toggle("Play recording sounds", isOn: $store.soundsEnabled)
            }

            Section("System") {
                Toggle("Open at login", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.onToggleLoginItem?($0) }
                ))

                Toggle(isOn: $draft.minimal) {
                    Text("Minimal mode")
                    Text("Uses on-device transcription only. Turns off AI cleanup, learning, and terminal context.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Advanced") {
                LabeledContent("Configuration file") {
                    HStack(spacing: 10) {
                        Text(displayConfigPath)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        Button("Show in Finder") {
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

// MARK: - Models Settings Pane (2 cohesive sections)

struct SpeechSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section {
                Picker(selection: $draft.sttBackend) {
                    Text("Cohere Transcribe 2.0").tag("cohere")
                    Text("Parakeet TDT v3").tag("parakeet")
                } label: {
                    Text("Speech model")
                    Text(draft.sttBackend == "cohere"
                         ? "Best accuracy, ~2.5 GB memory. Supports voice adaptation."
                         : "Lighter footprint (~1.2 GB memory) for older or busy Macs.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .pickerStyle(.menu)

                Toggle(isOn: $store.streamingEnabled) {
                    Text("Transcribe while speaking")
                    Text("Faster on long dictations.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("On-device transcription")
            } footer: {
                sectionFooter("Audio is transcribed locally on Apple Silicon and never leaves your Mac for speech recognition.")
            }

            Section {
                Toggle(isOn: $draft.repairEnabled) {
                    Text("Clean up transcripts")
                    Text("Fixes proper nouns, technical terms, and punctuation after transcription.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .onChange(of: draft.repairEnabled) { _, enabled in
                    if enabled && draft.repairModel.isEmpty {
                        draft.applyProviderDefaults(newProvider: draft.repairProvider)
                    }
                }

                if draft.repairEnabled {
                    Picker("Provider", selection: $draft.repairProvider) {
                        Text("Groq").tag("groq")
                        Text("Gemini").tag("gemini")
                        Text("Anthropic").tag("anthropic")
                        Text("OpenAI-compatible / Ollama").tag("openai_compat")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: draft.repairProvider) { _, newVal in
                        draft.applyProviderDefaults(newProvider: newVal)
                    }

                    LabeledContent("Model") {
                        TextField("", text: $draft.repairModel, prompt: Text("qwen/qwen3.8-27b"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 240)
                    }

                    if draft.repairProvider == "openai_compat" {
                        LabeledContent("Base URL") {
                            TextField("", text: $draft.repairBaseUrl, prompt: Text("http://127.0.0.1:11434/v1"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                                .onChange(of: draft.repairBaseUrl) {
                                    draft.repairApiKeyInput = ""
                                }
                        }
                    }

                    apiKeyRow

                    Picker("Backup provider", selection: $draft.fallbackProvider) {
                        Text("None").tag("")
                        Text("Gemini").tag("gemini")
                        Text("Groq").tag("groq")
                        Text("Anthropic").tag("anthropic")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: draft.fallbackProvider) { _, newVal in
                        draft.applyFallbackDefaults(newProvider: newVal)
                    }

                    if !draft.fallbackProvider.isEmpty {
                        LabeledContent("Backup model") {
                            TextField("", text: $draft.fallbackModel, prompt: Text("gemini-3.5-flash-lite"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                        }
                    }
                }
            } header: {
                Text("AI cleanup")
            } footer: {
                sectionFooter(cleanupPrivacySummary)
            }
            .disabled(draft.minimal)
        }
    }

    private var cleanupPrivacySummary: String {
        if draft.minimal {
            return "Off while Minimal mode is enabled."
        }
        if !draft.repairEnabled {
            return "Off. Transcripts stay 100% on this Mac."
        }
        let primaryName = displayProviderName(draft.repairProvider)
        let isLocalCustom = draft.repairProvider == "openai_compat"
            && (draft.repairBaseUrl.contains("127.0.0.1") || draft.repairBaseUrl.contains("localhost"))
        var line = isLocalCustom
            ? "Sends transcript text and enabled context to your local endpoint."
            : "Sends transcript text and enabled context to \(primaryName)."
        if !draft.fallbackProvider.isEmpty {
            line += " \(displayProviderName(draft.fallbackProvider)) is used if unavailable."
        }
        return line
    }

    private func displayProviderName(_ raw: String) -> String {
        switch raw {
        case "groq": return "Groq"
        case "gemini": return "Gemini"
        case "anthropic": return "Anthropic"
        case "openai_compat": return "your configured endpoint"
        default: return raw.capitalized
        }
    }

    private var savedKeyMatchesDraft: Bool {
        let c = store.config
        guard c.hasRepairApiKey else { return false }
        let savedProv = c.repairProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if draft.repairProvider != savedProv { return false }
        if draft.repairProvider == "openai_compat" && draft.repairBaseUrl != c.repairBaseUrl {
            return false
        }
        return true
    }

    @ViewBuilder
    private var apiKeyRow: some View {
        if savedKeyMatchesDraft && !draft.editingApiKey {
            LabeledContent("API key") {
                HStack(spacing: 10) {
                    Label("API key configured", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Replace…") {
                        draft.editingApiKey = true
                    }
                    .controlSize(.small)
                }
            }
        } else {
            LabeledContent("API key") {
                HStack(spacing: 8) {
                    SecureField("", text: $draft.repairApiKeyInput, prompt: Text("Paste API key"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                    if savedKeyMatchesDraft {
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

// MARK: - Personalization Settings Pane (3 cohesive sections)

struct LearningSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft
    @State private var rollbackNote: String?
    @State private var showTrainHelp = false

    var body: some View {
        SettingsFormShell(draft: draft) {
            Section {
                Toggle(isOn: $draft.memoryEnabled) {
                    Text("Remember corrections")
                    Text("Uses your previous corrections to improve future dictations.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $draft.editWatcherEnabled) {
                    Text("Learn from my edits")
                    Text("Learns from changes you make to dictated text before sending. Only edited pastes are learned.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Button {
                    store.selectedPane = .memory
                } label: {
                    HStack {
                        Text("Learned corrections")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(store.status.memoryCount)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("Learning")
            } footer: {
                if draft.minimal {
                    sectionFooter("Off while Minimal mode is enabled.")
                }
            }
            .disabled(draft.minimal)

            Section {
                Toggle(isOn: $draft.contextEnabled) {
                    Text("Use Temple project context")
                    Text("Reads the focused project name and recent git files when Temple is frontmost.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $draft.includeScreenLines) {
                    Text("Include visible terminal text")
                    Text("Sends recent terminal lines to AI cleanup for stronger technical accuracy. Never saved to disk.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .disabled(!draft.contextEnabled)
            } header: {
                Text("Terminal context")
            }
            .disabled(draft.minimal)

            Section("Voice adaptation") {
                LabeledContent {
                    HStack(spacing: 8) {
                        if store.config.activeAdapterExists && store.config.previousAdapterExists {
                            Button("Restore previous model") {
                                store.onRollbackAdapter? { msg in
                                    rollbackNote = msg
                                    store.needsEngineRestart = true
                                }
                            }
                            .controlSize(.small)
                        }
                        Button {
                            showTrainHelp = true
                        } label: {
                            Image(systemName: "questionmark.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("How to train a custom voice model")
                        .popover(isPresented: $showTrainHelp, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("On-device voice adaptation")
                                    .font(.headline)
                                Text(verbatim: "Run `abra-finetune` (or `make finetune`) in a terminal to fine-tune Cohere Transcribe 2.0 locally on your verified clips using Apple Silicon MLX LoRA.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(14)
                            .frame(width: 310)
                        }
                    }
                } label: {
                    Text(
                        store.config.activeAdapterExists
                            ? "Active voice model: \(store.config.activeAdapterName)"
                            : "No custom voice model trained yet"
                    )
                    if let rollbackNote {
                        Text(rollbackNote)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        let n = store.status.verifiedClipCount
                        Text(n >= 20 ? "\(n) verified clips · ready to train" : "\(n) verified clips")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if store.config.activeAdapterExists {
                    Toggle(isOn: $draft.useActiveAdapter) {
                        Text("Use custom voice model")
                        Text("Applies your fine-tuned voice model when loading Cohere Transcribe 2.0.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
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

// MARK: - Shared Settings Form Shell + Non-Overlapping Inset Save Bar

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
        .disabled(draft.phase == .saving)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showBar {
                SettingsSaveBar(draft: draft)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: showBar)
    }
}

private struct SettingsSaveBar: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                switch draft.phase {
                case .saving:
                    ProgressView()
                        .controlSize(.small)
                    Text("Saving & restarting…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()

                case .saved:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                    Text("Saved")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()

                case .error(let msg):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                    Text(msg)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Revert") { draft.revert() }
                    Button("Retry") { draft.save() }
                        .buttonStyle(.borderedProminent)

                case .idle:
                    Text("\(draft.changeCount) unsaved \(draft.changeCount == 1 ? "change" : "changes")")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Revert") { draft.revert() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save & Restart") { draft.save() }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.regular)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}
