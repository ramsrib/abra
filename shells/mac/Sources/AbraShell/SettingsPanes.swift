// SettingsPanes.swift — Modern high-contrast monochrome Settings (General,
// Models, Personalization) built on AbraTheme cards, icon-tiled rows, a
// Voice Adaptation hero card with segmented progress + WER pill, Automatic
// Review controls, and a crisp inverted Save & Restart bar.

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
    @Published var repairStyle: String = "faithful"
    @Published var repairApiKeyInput: String = ""
    @Published var editingApiKey: Bool = false
    @Published var fallbackProvider: String = ""
    @Published var fallbackModel: String = ""
    @Published var contextEnabled: Bool = true
    @Published var includeScreenLines: Bool = false
    @Published var memoryEnabled: Bool = true
    @Published var editWatcherEnabled: Bool = true
    @Published var autoTeacherEnabled: Bool = false
    @Published var autoFinetuneEnabled: Bool = false
    @Published var useActiveAdapter: Bool = false
    @Published var phase: SettingsSavePhase = .idle

    private weak var store: AbraStore?
    private var baseline: EngineConfigInfo = EngineConfigInfo()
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
            .sink { [weak self] newConfig in
                guard let self, let store = self.store else { return }
                if !self.baselineLoaded {
                    self.baselineLoaded = store.configLoaded
                    self.syncFromStore()
                } else if self.phase != .saving {
                    self.mergeRefreshedConfig(newConfig)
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

    private func effectiveRepairEnabled(_ c: EngineConfigInfo) -> Bool {
        c.repairEnabled && !c.repairProvider.isEmpty && c.repairProvider != "none"
    }

    func syncFromStore() {
        guard let c = store?.config else { return }
        baseline = c
        minimal = c.minimal
        sttBackend = initialBackendSelection(for: c)
        repairEnabled = effectiveRepairEnabled(c)
        repairProvider = normalizedProvider(c.repairProvider)
        repairModel = c.repairModel
        repairBaseUrl = c.repairBaseUrl
        repairStyle = c.repairStyle
        repairApiKeyInput = ""
        editingApiKey = false
        fallbackProvider = c.repairFallbackProvider
        fallbackModel = c.repairFallbackModel
        contextEnabled = c.contextEnabled
        includeScreenLines = c.includeScreenLines
        memoryEnabled = c.memoryEnabled
        editWatcherEnabled = c.editWatcherEnabled
        autoTeacherEnabled = c.autoTeacherEnabled
        autoFinetuneEnabled = c.autoFinetuneEnabled
        useActiveAdapter = !c.sttAdapter.isEmpty
    }

    /// Merge background config updates (e.g. automatic voice model promotion) ONLY into
    /// fields the user hasn't edited, updating `baseline` so untouched fields never look dirty.
    private func mergeRefreshedConfig(_ c: EngineConfigInfo) {
        let old = baseline
        if minimal == old.minimal { minimal = c.minimal }
        if sttBackend == initialBackendSelection(for: old) {
            sttBackend = initialBackendSelection(for: c)
        }
        if repairEnabled == effectiveRepairEnabled(old) {
            repairEnabled = effectiveRepairEnabled(c)
        }
        if repairProvider == normalizedProvider(old.repairProvider) {
            repairProvider = normalizedProvider(c.repairProvider)
        }
        if repairModel == old.repairModel { repairModel = c.repairModel }
        if repairBaseUrl == old.repairBaseUrl { repairBaseUrl = c.repairBaseUrl }
        if repairStyle == old.repairStyle { repairStyle = c.repairStyle }
        if fallbackProvider == old.repairFallbackProvider {
            fallbackProvider = c.repairFallbackProvider
        }
        if fallbackModel == old.repairFallbackModel {
            fallbackModel = c.repairFallbackModel
        }
        if contextEnabled == old.contextEnabled { contextEnabled = c.contextEnabled }
        if includeScreenLines == old.includeScreenLines {
            includeScreenLines = c.includeScreenLines
        }
        if memoryEnabled == old.memoryEnabled { memoryEnabled = c.memoryEnabled }
        if editWatcherEnabled == old.editWatcherEnabled {
            editWatcherEnabled = c.editWatcherEnabled
        }
        if autoTeacherEnabled == old.autoTeacherEnabled {
            autoTeacherEnabled = c.autoTeacherEnabled
        }
        if autoFinetuneEnabled == old.autoFinetuneEnabled {
            autoFinetuneEnabled = c.autoFinetuneEnabled
        }
        if useActiveAdapter == !old.sttAdapter.isEmpty {
            useActiveAdapter = !c.sttAdapter.isEmpty
        }
        baseline = c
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
        let c = baseline
        var updates: [String: Any] = [:]
        if minimal != c.minimal { updates["minimal"] = minimal }
        if sttBackend != initialBackendSelection(for: c) { updates["stt_backend"] = sttBackend }
        let hadAdapter = !c.sttAdapter.isEmpty
        if useActiveAdapter != hadAdapter {
            updates["stt_adapter"] = useActiveAdapter ? "~/.abra/adapters/active" : ""
        }
        let origEnabled = effectiveRepairEnabled(c)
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
            if repairStyle != c.repairStyle { updates["repair_style"] = repairStyle }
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
        if autoTeacherEnabled != c.autoTeacherEnabled {
            updates["auto_teacher_enabled"] = autoTeacherEnabled
        }
        if autoFinetuneEnabled != c.autoFinetuneEnabled {
            updates["auto_finetune_enabled"] = autoFinetuneEnabled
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
                "repair_base_url", "repair_style", "repair_api_key", "repair_fallback_provider", "repair_fallback_model",
            ])
        case .learning:
            return !keys.isDisjoint(with: [
                "memory_enabled", "edit_watcher_enabled", "context_enabled",
                "include_screen_lines", "stt_adapter", "auto_teacher_enabled", "auto_finetune_enabled",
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
                self.syncFromStore()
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
    @State private var hookTesting = false
    @State private var hookTestResult: String?
    @State private var hookTestIsError = false

    var body: some View {
        SettingsScrollShell(draft: draft) {
            AbraSection(label: "Dictation") {
                AbraSettingsRow(
                    icon: "command",
                    title: "Push-to-talk key",
                    subtitle: "Hold to speak, release to paste. Fn+arrow combos still pass through."
                ) {
                    AbraMonochromeSegmentedPicker(
                        options: Hotkey.allCases,
                        selection: $store.hotkey
                    ) { $0.shortLabel }
                    .frame(width: 224)
                }

                AbraSettingsRow(
                    icon: "waveform.circle",
                    title: "Hands-free dictation",
                    subtitle: "Double-tap \(store.hotkey.shortLabel) to dictate continuously. Tap again or say \"stop listening\" to stop."
                ) {
                    Toggle("Hands-free dictation", isOn: $store.handsFreeEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "arrow.uturn.backward",
                    title: "Voice editing",
                    subtitle: "Say \"scratch that\" or \"undo that\" to erase the current thought or undo your last paste."
                ) {
                    Toggle("Voice editing", isOn: $store.voiceEditingEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "ear",
                    title: "Always-on wake word",
                    subtitle: (store.tinyAsrInstalled && store.reflexMode != .accurate)
                        ? "Passively listens on CPU for \"Hey \(store.effectiveWakeWord)\" (audio stays on-device). Opens a 10s follow-up window."
                        : "Requires TinyASR in Dual or Fast mode (Settings → Models)."
                ) {
                    Toggle("Always-on wake word", isOn: $store.wakeWordEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                        .disabled(!store.tinyAsrInstalled || store.reflexMode == .accurate)
                }

                if store.wakeWordEnabled && store.tinyAsrInstalled && store.reflexMode != .accurate {
                    AbraSettingsRow(
                        icon: "text.bubble",
                        title: "Wake phrase",
                        subtitle: "Say \"Hey \(store.effectiveWakeWord)\", \"\(store.effectiveWakeWord), <text>\", or \"\(store.effectiveWakeWord) send it\"."
                    ) {
                        TextField("", text: $store.wakeWord, prompt: Text("Abra").foregroundStyle(AbraTheme.ink3))
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                            .padding(.horizontal, 10)
                            .frame(width: 140, height: 28)
                            .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                            .accessibilityLabel("Wake phrase")
                    }
                }

                AbraSettingsRow(
                    icon: "waveform.badge.mic",
                    title: "Show recording indicator",
                    subtitle: "Floating capsule near the bottom edge while listening or transcribing."
                ) {
                    Toggle("Show recording indicator", isOn: $store.hudEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "speaker.wave.2",
                    title: "Play recording sounds",
                    subtitle: "Subtle audio cues when dictation starts and finishes.",
                    showDivider: false
                ) {
                    Toggle("Play recording sounds", isOn: $store.soundsEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }
            }

            AbraSection(label: "System") {
                AbraSettingsRow(
                    icon: "arrow.up.right.square",
                    title: "Open at login",
                    subtitle: "Keep abra ready in the menu bar when you sign in."
                ) {
                    Toggle("Open at login", isOn: Binding(
                        get: { store.launchAtLogin },
                        set: { store.onToggleLoginItem?($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "bolt.slash",
                    title: "Minimal mode",
                    subtitle: "On-device transcription only. Turns off transcript refinement, learning, and terminal context.",
                    showDivider: false
                ) {
                    Toggle("Minimal mode", isOn: $draft.minimal)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }
            }

            AbraSection(
                label: "Automation",
                footer: commandHookFooter
            ) {
                AbraSettingsRow(
                    icon: "terminal",
                    title: "Command hook",
                    subtitle: "Route voice commands to a local CLI script or webhook as JSON.",
                    showDivider: store.commandHookEnabled
                ) {
                    Toggle("Command hook", isOn: $store.commandHookEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                if store.commandHookEnabled {
                    AbraSettingsRow(
                        icon: "arrow.triangle.branch",
                        title: "Trigger",
                        subtitle: store.commandHookRouteMode == .prefixOnly
                            ? "Say \"Run command, <instruction>\" or \"Command, <instruction>\"."
                            : "Always-on wake (\"Hey \(store.effectiveWakeWord), …\") routes to hook; \(store.hotkey.shortLabel) still dictates."
                    ) {
                        AbraMonochromeSegmentedPicker(
                            options: CommandHookRouteMode.allCases,
                            selection: $store.commandHookRouteMode
                        ) { $0.label }
                        .frame(width: 170)
                    }

                    AbraSettingsRow(
                        icon: hookTestResult == nil ? "link" : (hookTestIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"),
                        title: "Target",
                        subtitle: hookTestResult ?? "Executable path (~/bin/hook) or webhook (http://127.0.0.1:8787/hook, https://…)."
                    ) {
                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $store.commandHookTarget,
                                prompt: Text("~/bin/abra-hook").foregroundStyle(AbraTheme.ink3)
                            )
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(AbraTheme.ink)
                            .padding(.horizontal, 9)
                            .frame(width: 196, height: 28)
                            .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(hookTestIsError ? AbraTheme.ink : AbraTheme.hairlineStrong, lineWidth: hookTestIsError ? 1.5 : 1))
                            .accessibilityLabel("Command hook target")
                            .onChange(of: store.commandHookTarget) { _, _ in
                                hookTestResult = nil
                                hookTestIsError = false
                            }

                            Button(hookTesting ? "Testing…" : "Test") {
                                runHookTest()
                            }
                            .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                            .disabled(hookTesting || store.commandHookTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    AbraSettingsRow(
                        icon: "text.cursor",
                        title: "Include selected text",
                        subtitle: "Reads the current selection via Accessibility (never reads password fields).",
                        showDivider: false
                    ) {
                        Toggle("Include selected text", isOn: $store.commandHookIncludeSelection)
                            .labelsHidden()
                            .toggleStyle(AbraToggleStyle())
                    }
                }
            }

            AbraSection(label: "Advanced") {
                AbraSettingsRow(
                    icon: "doc.text",
                    title: "Configuration file",
                    subtitle: displayConfigPath,
                    showDivider: false
                ) {
                    Button("Show in Finder") {
                        let expanded = (store.config.configPath as NSString).expandingTildeInPath
                        let url = URL(fileURLWithPath: expanded)
                        if FileManager.default.fileExists(atPath: expanded) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            NSWorkspace.shared.open(url.deletingLastPathComponent())
                        }
                    }
                    .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                }
            }
        }
    }

    private var displayConfigPath: String {
        store.config.configPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    private var commandHookFooter: String? {
        guard store.commandHookEnabled else { return nil }
        let minimal = store.effectiveMinimalForRemoteHooks || draft.minimal
        if case .failure(let err) = CommandHookParser.parseTarget(
            store.commandHookTarget,
            minimalMode: minimal,
            verifyExecutableExists: false
        ) {
            if err != .empty {
                return err.localizedDescription
            }
        }
        return "Sends transcript, active app, window title, and last paste as snake_case JSON on stdin (CLI) or POST body (webhook). Hooks can return status, paste, copy, or replace_last."
    }

    private func runHookTest() {
        hookTesting = true
        hookTestResult = nil
        hookTestIsError = false
        store.onTestCommandHook? { result in
            hookTesting = false
            switch result {
            case .success(let msg):
                hookTestIsError = false
                hookTestResult = "OK: \(msg)"
            case .failure(let err):
                hookTestIsError = true
                hookTestResult = "Error: \(err.localizedDescription)"
            }
        }
    }
}

// MARK: - Models Settings Pane

struct SpeechSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SettingsScrollShell(draft: draft) {
            AbraSection(
                label: "Speech recognition",
                footer: sttPrivacySummary
            ) {
                AbraSettingsRow(
                    icon: "waveform",
                    title: "Speech model",
                    subtitle: draft.sttBackend == "cohere"
                        ? "Best accuracy, ~2.5 GB memory. Supports voice adaptation."
                        : "Lighter footprint (~1.2 GB memory) for older or busy Macs."
                ) {
                    AbraMenuPicker(
                        title: "Speech model",
                        options: ["cohere", "parakeet"],
                        selection: $draft.sttBackend,
                        label: { $0 == "cohere" ? "Cohere Transcribe 2.0" : "Parakeet TDT v3" },
                        fillWidth: true
                    )
                    .frame(width: 224)
                }

                AbraSettingsRow(
                    icon: "dot.radiowaves.left.and.right",
                    title: "Transcribe while speaking",
                    subtitle: "Splits long dictations at natural pauses for lower paste latency.",
                    showDivider: false
                ) {
                    Toggle("Transcribe while speaking", isOn: $store.streamingEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }
            }

            if store.tinyAsrCompiledIn {
                AbraSection(
                    label: "Live streaming & fast local ear",
                    footer: tinyAsrFooter
                ) {
                    if !store.tinyAsrInstalled {
                        AbraSettingsRow(
                            icon: "bolt.fill",
                            title: "TinyASR CPU engine",
                            subtitle: store.tinyAsrDownloading
                                ? store.tinyAsrDownloadLabel
                                : "34 MB native CPU model for live captions in the pill, 60 ms startup, and Dual-ASR cross-check.",
                            showDivider: store.tinyAsrError != nil
                        ) {
                            if store.tinyAsrDownloading {
                                HStack(spacing: 8) {
                                    ProgressView(value: store.tinyAsrDownloadProgress)
                                        .frame(width: 96)
                                        .tint(AbraTheme.ink)
                                    Text("\(Int((store.tinyAsrDownloadProgress * 100).rounded()))%")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(AbraTheme.ink2)
                                        .frame(width: 34, alignment: .trailing)
                                }
                            } else {
                                Button("Download (~34 MB)") {
                                    store.onDownloadTinyAsr?(false)
                                }
                                .buttonStyle(AbraPrimaryButtonStyle(compact: true))
                            }
                        }

                        if let err = store.tinyAsrError, !err.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11.5))
                                Text(err)
                                    .font(.system(size: 11.5))
                                    .lineLimit(2)
                            }
                            .foregroundStyle(AbraTheme.ink2)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                        }
                    } else if store.tinyAsrDownloading || (store.tinyAsrError != nil && !store.tinyAsrLoaded) {
                        AbraSettingsRow(
                            icon: store.tinyAsrDownloading ? "arrow.down.circle" : "exclamationmark.triangle",
                            title: store.tinyAsrDownloading ? "Re-downloading TinyASR" : "TinyASR model could not load",
                            subtitle: store.tinyAsrDownloading ? store.tinyAsrDownloadLabel : (store.tinyAsrError ?? ""),
                            showDivider: false
                        ) {
                            if store.tinyAsrDownloading {
                                HStack(spacing: 8) {
                                    ProgressView(value: store.tinyAsrDownloadProgress)
                                        .frame(width: 96)
                                        .tint(AbraTheme.ink)
                                    Text("\(Int((store.tinyAsrDownloadProgress * 100).rounded()))%")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(AbraTheme.ink2)
                                        .frame(width: 34, alignment: .trailing)
                                }
                            } else {
                                Button("Re-download") {
                                    store.onDownloadTinyAsr?(true)
                                }
                                .buttonStyle(AbraPrimaryButtonStyle(compact: true))
                            }
                        }
                    } else {
                        AbraSettingsRow(
                            icon: "bolt.fill",
                            title: "Voice mode",
                            subtitle: store.reflexMode.summary,
                            showDivider: store.reflexMode != .accurate
                        ) {
                            AbraMenuPicker(
                                title: "Voice mode",
                                options: ReflexMode.allCases,
                                selection: $store.reflexMode,
                                label: { $0.title },
                                fillWidth: true
                            )
                            .frame(width: 224)
                        }

                        if store.reflexMode != .accurate {
                            AbraSettingsRow(
                                icon: "captions.bubble",
                                title: "Live captions in pill",
                                subtitle: "Show words in real time in the floating pill while you speak.",
                                showDivider: false
                            ) {
                                Toggle("Live captions in pill", isOn: $store.livePreviewEnabled)
                                    .labelsHidden()
                                    .toggleStyle(AbraToggleStyle())
                            }
                        }
                    }
                }
            }

            AbraSection(label: "Transcript refinement", footer: refinementPrivacySummary) {
                AbraSettingsRow(
                    icon: "sparkles",
                    title: "Refine transcripts",
                    subtitle: "Fixes misheard words, stutters, and punctuation before pasting.",
                    showDivider: draft.repairEnabled
                ) {
                    Toggle("Refine transcripts", isOn: $draft.repairEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                        .onChange(of: draft.repairEnabled) { _, enabled in
                            if enabled && draft.repairModel.isEmpty {
                                draft.applyProviderDefaults(newProvider: draft.repairProvider)
                            }
                        }
                }

                if draft.repairEnabled {
                    AbraSettingsRow(
                        icon: "text.alignleft",
                        title: "Style",
                        subtitle: draft.repairStyle == "crisp"
                            ? "Removes repetition and spoken ramble across sentences while keeping all details."
                            : "Fixes misheard words, stutters, and punctuation while keeping your wording."
                    ) {
                        AbraMonochromeSegmentedPicker(
                            options: RefinementStyleOption.allCases,
                            selection: Binding(
                                get: { RefinementStyleOption(rawValue: draft.repairStyle) ?? .faithful },
                                set: { draft.repairStyle = $0.rawValue }
                            )
                        ) { $0.label }
                        .frame(width: 184)
                    }

                    AbraSettingsRow(icon: "server.rack", title: "Provider") {
                        AbraMenuPicker(
                            title: "Provider",
                            options: ["groq", "gemini", "anthropic", "openai_compat"],
                            selection: $draft.repairProvider,
                            label: { providerPickerLabel($0) },
                            fillWidth: true
                        )
                        .frame(width: 224)
                        .onChange(of: draft.repairProvider) { _, newVal in
                            draft.applyProviderDefaults(newProvider: newVal)
                        }
                    }

                    AbraSettingsRow(icon: "cpu", title: "Model") {
                        TextField("", text: $draft.repairModel, prompt: Text("qwen/qwen3.8-27b").foregroundStyle(AbraTheme.ink3))
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(AbraTheme.ink)
                            .padding(.horizontal, 10)
                            .frame(width: 224, height: 28)
                            .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                            .accessibilityLabel("Model")
                    }

                    if draft.repairProvider == "openai_compat" {
                        AbraSettingsRow(icon: "link", title: "Base URL") {
                            TextField("", text: $draft.repairBaseUrl, prompt: Text("http://127.0.0.1:11434/v1").foregroundStyle(AbraTheme.ink3))
                                .labelsHidden()
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(AbraTheme.ink)
                                .padding(.horizontal, 10)
                                .frame(width: 224, height: 28)
                                .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                                .accessibilityLabel("Base URL")
                                .onChange(of: draft.repairBaseUrl) {
                                    draft.repairApiKeyInput = ""
                                }
                        }
                    }

                    apiKeyRow

                    AbraSettingsRow(
                        icon: "arrow.triangle.branch",
                        title: "Backup provider",
                        showDivider: !draft.fallbackProvider.isEmpty
                    ) {
                        AbraMenuPicker(
                            title: "Backup provider",
                            options: ["", "gemini", "groq", "anthropic"],
                            selection: $draft.fallbackProvider,
                            label: { fallbackPickerLabel($0) },
                            fillWidth: true
                        )
                        .frame(width: 224)
                        .onChange(of: draft.fallbackProvider) { _, newVal in
                            draft.applyFallbackDefaults(newProvider: newVal)
                        }
                    }

                    if !draft.fallbackProvider.isEmpty {
                        AbraSettingsRow(icon: "cpu", title: "Backup model", showDivider: false) {
                            TextField("", text: $draft.fallbackModel, prompt: Text("gemini-3.5-flash-lite").foregroundStyle(AbraTheme.ink3))
                                .labelsHidden()
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(AbraTheme.ink)
                                .padding(.horizontal, 10)
                                .frame(width: 224, height: 28)
                                .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                                .accessibilityLabel("Backup model")
                        }
                    }
                }
            }
            .disabled(draft.minimal)
            .opacity(draft.minimal ? 0.55 : 1)
        }
    }

    private var tinyAsrFooter: String {
        if !store.tinyAsrInstalled {
            return "Stored in ~/.abra/models/tinyasr/ with SHA-256 verification. Runs 100% on CPU."
        }
        if let err = store.tinyAsrError, !store.tinyAsrLoaded {
            return "Local files may be corrupted (\(err)). Re-download to repair."
        }
        if store.reflexMode == .accurate {
            return "Installed (~37 MB on disk), currently paused in Accurate (MLX only) mode."
        }
        if store.tinyAsrLoaded {
            return "Loaded in \(Int(store.tinyAsrLoadMs.rounded())) ms · ~200 MB CPU memory · 100% on-device."
        }
        return "Loading native CPU model…"
    }

    private var sttPrivacySummary: String {
        let hasRuntime = !store.status.sttBackend.isEmpty
        if hasRuntime {
            if store.status.sttBackend == "http" {
                return "A custom remote speech server is active; recorded audio is posted to that HTTP endpoint."
            }
            return "Audio is transcribed locally on Apple Silicon (unless Background review is enabled separately in Personalization)."
        }
        if !draft.minimal && store.config.sttBackend == "http" {
            return "A custom remote speech server is configured; recorded audio is posted to that HTTP endpoint."
        }
        return "Audio is transcribed locally on Apple Silicon by default (unless you configure a custom remote speech server or enable Background review)."
    }

    private func isLoopbackEndpoint(_ rawURL: String) -> Bool {
        guard let host = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private var refinementPrivacySummary: String {
        let hasRuntime = !store.status.sttBackend.isEmpty
        if hasRuntime {
            let runtimeRepair = store.status.repairProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let runtimeRepairActive = !runtimeRepair.isEmpty && runtimeRepair != "none"
            let runtimeFallback = store.status.repairFallbackProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let runtimeAutoTeacher = store.learning.autoTeacherEnabled

            if runtimeRepairActive {
                let isLocalRuntime = runtimeRepair == "openai_compat" && store.status.repairIsLocal
                var line = isLocalRuntime
                    ? "Active runtime sends transcript text and enabled context to your local endpoint."
                    : "Active runtime sends transcript text and enabled context to \(displayProviderName(runtimeRepair))."
                if !runtimeFallback.isEmpty {
                    line += " \(displayProviderName(runtimeFallback)) is active as fallback if unavailable."
                }
                if !draft.repairEnabled || draft.minimal {
                    line += " (Active via runtime override.)"
                }
                if runtimeAutoTeacher {
                    line += " Background review is also active."
                }
                return line
            }
            if store.status.minimal {
                return "Off while Minimal mode is active."
            }
            if runtimeAutoTeacher {
                return "Transcript refinement is off. Background review is active separately in Personalization."
            }
            return "Transcript refinement is off. No transcript text is sent for cloud refinement."
        }

        if draft.minimal {
            return "Off while Minimal mode is enabled."
        }
        if !draft.repairEnabled {
            if draft.autoTeacherEnabled {
                return "Transcript refinement is off. Background review is enabled separately in Personalization."
            }
            return "Transcript refinement is off. No transcript text is sent for cloud refinement."
        }
        let primaryName = displayProviderName(draft.repairProvider)
        let isLocalCustom = draft.repairProvider == "openai_compat"
            && isLoopbackEndpoint(draft.repairBaseUrl)
        var line = isLocalCustom
            ? "Sends transcript text and enabled context to your local endpoint."
            : "Sends transcript text and enabled context to \(primaryName)."
        if !draft.fallbackProvider.isEmpty {
            line += " \(displayProviderName(draft.fallbackProvider)) is used if unavailable."
        }
        if draft.autoTeacherEnabled {
            line += " Background review is also active."
        }
        return line
    }

    private func providerPickerLabel(_ raw: String) -> String {
        switch raw {
        case "groq": return "Groq"
        case "gemini": return "Gemini"
        case "anthropic": return "Anthropic"
        case "openai_compat": return "OpenAI-compatible / Ollama"
        default: return raw.capitalized
        }
    }

    private func fallbackPickerLabel(_ raw: String) -> String {
        switch raw {
        case "": return "None"
        case "gemini": return "Gemini"
        case "groq": return "Groq"
        case "anthropic": return "Anthropic"
        default: return raw.capitalized
        }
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
        AbraSettingsRow(icon: "key", title: "API key") {
            if savedKeyMatchesDraft && !draft.editingApiKey {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        AbraStatusDot(style: .solid, size: 6)
                        Text("Configured")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(AbraTheme.ink2)
                    }
                    Button("Replace…") {
                        draft.editingApiKey = true
                    }
                    .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                }
            } else {
                HStack(spacing: 8) {
                    SecureField("", text: $draft.repairApiKeyInput, prompt: Text("Paste API key").foregroundStyle(AbraTheme.ink3))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(AbraTheme.ink)
                        .padding(.horizontal, 10)
                        .frame(width: 224, height: 28)
                        .background(AbraTheme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                        .accessibilityLabel("API key")
                    if savedKeyMatchesDraft {
                        Button("Cancel") {
                            draft.repairApiKeyInput = ""
                            draft.editingApiKey = false
                        }
                        .buttonStyle(AbraGhostButtonStyle(compact: true))
                    }
                }
            }
        }
    }
}

// MARK: - Personalization Settings Pane

struct LearningSettingsPane: View {
    @ObservedObject var store: AbraStore
    @ObservedObject var draft: SettingsDraft
    @State private var actionNotice: String?
    @State private var teacherNotice: String?
    @State private var showTrainHelp = false
    @State private var memoryRowHovered = false

    private var verifiedCount: Int {
        max(store.learning.verifiedClips, store.status.verifiedClipCount)
    }

    private var minClipsTarget: Int {
        max(1, store.learning.minClipsForFinetune)
    }

    var body: some View {
        SettingsScrollShell(draft: draft) {
            voiceAdaptationSection
                .disabled(draft.minimal)
                .opacity(draft.minimal ? 0.55 : 1)

            automaticReviewSection
                .disabled(draft.minimal)
                .opacity(draft.minimal ? 0.55 : 1)

            AbraSection(
                label: "Correction memory",
                footer: draft.minimal ? "Off while Minimal mode is enabled." : nil
            ) {
                AbraSettingsRow(
                    icon: "bookmark",
                    title: "Remember corrections",
                    subtitle: "Applies your past corrections to improve future dictations."
                ) {
                    Toggle("Remember corrections", isOn: $draft.memoryEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "pencil.line",
                    title: "Learn from my edits",
                    subtitle: "Detects changes you make before sending. Only edited pastes are learned."
                ) {
                    Toggle("Learn from my edits", isOn: $draft.editWatcherEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                Button {
                    store.selectedPane = .memory
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                            .frame(width: 28, height: 28)
                            .background(AbraTheme.fillSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                        Text("Learned corrections")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(AbraTheme.ink)
                        Spacer()
                        Text("\(store.status.memoryCount)")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AbraTheme.ink2)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(memoryRowHovered ? AbraTheme.ink : AbraTheme.ink3)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .frame(minHeight: 46)
                    .background(memoryRowHovered ? AbraTheme.fillSubtle : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { memoryRowHovered = $0 }
            }
            .disabled(draft.minimal)
            .opacity(draft.minimal ? 0.55 : 1)

            AbraSection(label: "Terminal context") {
                AbraSettingsRow(
                    icon: "terminal",
                    title: "Use Temple project context",
                    subtitle: "Reads the focused project name, recent git files, and recent conversation turns when Temple is frontmost."
                ) {
                    Toggle("Use Temple project context", isOn: $draft.contextEnabled)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }

                AbraSettingsRow(
                    icon: "text.alignleft",
                    title: "Include visible terminal text",
                    subtitle: "Sends recent terminal lines to your refinement provider for technical accuracy. Never saved to disk.",
                    showDivider: false
                ) {
                    Toggle("Include visible terminal text", isOn: $draft.includeScreenLines)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }
                .disabled(!draft.contextEnabled)
                .opacity(draft.contextEnabled ? 1 : 0.55)
            }
            .disabled(draft.minimal)
            .opacity(draft.minimal ? 0.55 : 1)
        }
    }

    // MARK: Voice Adaptation Hero Card

    private var liveAdapterDisplay: (label: String, name: String) {
        let livePath = store.status.sttAdapter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !livePath.isEmpty {
            let name = URL(fileURLWithPath: livePath).lastPathComponent
            return ("ACTIVE VOICE MODEL", name.isEmpty ? livePath : name)
        }
        if store.config.activeAdapterExists {
            return ("SAVED VOICE MODEL (INACTIVE)", store.config.activeAdapterName)
        }
        return ("ON-DEVICE VOICE MODEL", "Base \(store.status.shortSttName)")
    }

    private var voiceAdaptationSection: some View {
        let lrn = store.learning
        let readyToTrain = verifiedCount >= minClipsTarget && lrn.finetuneSupported
        let modelDisplay = liveAdapterDisplay
        return AbraSection(label: "Voice adaptation") {
            VStack(alignment: .leading, spacing: 14) {
                // Hero header: runtime-loaded voice model + inverted WER improvement pill
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(modelDisplay.label)
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(AbraTheme.ink3)
                        Text(modelDisplay.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AbraTheme.ink)
                    }

                    Spacer(minLength: 8)

                    if let before = lrn.finetuneLastWerBefore, let after = lrn.finetuneLastWerAfter {
                        let bPct = before * 100.0
                        let aPct = after * 100.0
                        let diff = aPct - bPct
                        HStack(spacing: 8) {
                            Text(String(format: "%.1f%% → %.1f%%", bPct, aPct))
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(AbraTheme.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background {
                                    let pill = RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    pill
                                        .fill(AbraTheme.cardRaised)
                                        .overlay(pill.strokeBorder(AbraTheme.hairlineStrong, lineWidth: 1))
                                }
                            if diff < -0.05 {
                                Text(String(format: "\u{2212}%.1f pts", abs(diff)))
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(AbraTheme.ink2)
                            }
                        }
                    }
                }

                // Segmented progress toward verified clip threshold
                VStack(alignment: .leading, spacing: 6) {
                    AbraSegmentedProgressBar(current: verifiedCount, target: minClipsTarget, segments: 25)
                    HStack {
                        Text(
                            verifiedCount >= minClipsTarget
                                ? "\(verifiedCount) verified clips"
                                : "\(verifiedCount) of \(minClipsTarget) verified clips"
                        )
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(AbraTheme.ink2)
                        Spacer()
                        Text(adaptationProgressNote)
                            .font(.system(size: 12))
                            .foregroundStyle(AbraTheme.ink3)
                    }
                }

                if let statusLine = finetuneStatusLine {
                    HStack(spacing: 7) {
                        if lrn.finetuneRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            AbraStatusDot(
                                style: lrn.finetuneLastStatus == "error" || lrn.finetuneLastStatus == "timeout"
                                    ? .warning
                                    : (lrn.finetuneLastStatus == "promoted" ? .solid : .ring),
                                size: 6.5
                            )
                        }
                        Text(statusLine)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(AbraTheme.ink2)
                            .lineLimit(2)
                    }
                }
            }
            .padding(16)

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            if store.config.activeAdapterExists {
                AbraSettingsRow(
                    icon: "waveform.and.person.filled",
                    title: "Use custom voice model",
                    subtitle: "Applies your personalized MLX LoRA adapter when loading Cohere Transcribe 2.0."
                ) {
                    Toggle("Use custom voice model", isOn: $draft.useActiveAdapter)
                        .labelsHidden()
                        .toggleStyle(AbraToggleStyle())
                }
            }

            AbraSettingsRow(
                icon: "clock.badge.checkmark",
                title: "Adapt voice model automatically",
                subtitle: "Trains locally at most once per day on AC power when 25+ new verified clips arrive. Only promotes if held-out WER improves.",
                showDivider: false
            ) {
                Toggle("Adapt voice model automatically", isOn: $draft.autoFinetuneEnabled)
                    .labelsHidden()
                    .toggleStyle(AbraToggleStyle())
            }

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            HStack(spacing: 10) {
                Button(lrn.finetuneRunning ? "Training…" : "Train now") {
                    actionNotice = nil
                    store.onRunFinetuneNow? { err in
                        if let err { actionNotice = err }
                    }
                }
                .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                .disabled(!readyToTrain || lrn.finetuneRunning || !store.engineReady)

                if store.config.activeAdapterExists && store.config.previousAdapterExists {
                    Button("Roll back") {
                        actionNotice = nil
                        store.onRollbackAdapter? { msg in
                            actionNotice = msg
                        }
                    }
                    .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                    .disabled(lrn.finetuneRunning)
                }

                Spacer()

                Button {
                    showTrainHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(AbraTheme.ink3)
                }
                .buttonStyle(.plain)
                .help("How on-device voice adaptation works")
                .popover(isPresented: $showTrainHelp, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("On-device voice adaptation")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AbraTheme.ink)
                        Text("Fine-tunes Cohere Transcribe 2.0 locally on Apple Silicon using MLX LoRA and your verified clips. New models are evaluated on a persistent held-out split and promoted only when WER improves.")
                            .font(.system(size: 12))
                            .foregroundStyle(AbraTheme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(width: 320)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AbraTheme.cardRaised)
        }
    }

    private var adaptationProgressNote: String {
        if !store.learning.finetuneSupported {
            return "Requires Cohere Transcribe 2.0"
        }
        if verifiedCount >= minClipsTarget {
            return "Ready to adapt"
        }
        let remaining = minClipsTarget - verifiedCount
        return "\(remaining) more needed"
    }

    private var finetuneStatusLine: String? {
        if let actionNotice, !actionNotice.isEmpty { return actionNotice }
        let lrn = store.learning
        if lrn.finetuneRunning { return "Training locally on Apple Silicon…" }
        guard lrn.finetuneLastStatus != "idle" else { return nil }
        let age = formatRelativeAge(lrn.finetuneLastRunAt)
        let when = age.isEmpty ? "" : "\(age) ago · "
        switch lrn.finetuneLastStatus {
        case "promoted":
            return "Promoted \(when)held-out WER improved"
        case "rejected":
            return "Skipped \(when)\(lrn.finetuneLastError.isEmpty ? "base model remained better" : lrn.finetuneLastError)"
        case "not_ready":
            return lrn.finetuneLastError
        case "timeout", "error", "cancelled":
            return lrn.finetuneLastError.isEmpty ? "Last run: \(lrn.finetuneLastStatus)" : lrn.finetuneLastError
        default:
            return nil
        }
    }

    // MARK: Automatic Review Card

    private var automaticReviewSection: some View {
        let lrn = store.learning
        return AbraSection(
            label: "Background review",
            footer: "Both automatic review and Run now upload saved audio recordings and transcripts to your configured Gemini teacher model for audit."
        ) {
            AbraSettingsRow(
                icon: "checkmark.bubble",
                title: "Review recordings automatically",
                subtitle: "Sends recent recordings to Gemini every 6 hours while idle and queues real word mismatches in Review.",
                showDivider: false
            ) {
                Toggle("Review recordings automatically", isOn: $draft.autoTeacherEnabled)
                    .labelsHidden()
                    .toggleStyle(AbraToggleStyle())
            }

            Rectangle().fill(AbraTheme.hairline).frame(height: 1)

            HStack(spacing: 10) {
                if lrn.teacherRunning {
                    ProgressView().controlSize(.mini)
                    Text("Reviewing recent recordings…")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(AbraTheme.ink2)
                } else {
                    AbraStatusDot(
                        style: lrn.teacherPaused || lrn.teacherLastStatus == "error"
                            ? .warning
                            : (lrn.teacherLastStatus == "ok" ? .solid : .ring),
                        size: 6.5
                    )
                    Text(teacherStatusSummary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(AbraTheme.ink2)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Button(lrn.teacherRunning ? "Running…" : "Run now") {
                    teacherNotice = nil
                    store.onRunTeacherNow? { err in
                        if let err { teacherNotice = err }
                    }
                }
                .buttonStyle(AbraSecondaryButtonStyle(compact: true))
                .disabled(lrn.teacherRunning || !store.engineReady)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AbraTheme.cardRaised)
        }
    }

    private var teacherStatusSummary: String {
        if let teacherNotice, !teacherNotice.isEmpty { return teacherNotice }
        let lrn = store.learning
        if lrn.teacherPaused {
            return lrn.teacherLastError.isEmpty
                ? "Paused · check Gemini API key"
                : "Paused · \(lrn.teacherLastError)"
        }
        if lrn.teacherLastStatus == "error" {
            return lrn.teacherLastError.isEmpty ? "Last review hit an error" : lrn.teacherLastError
        }
        if lrn.teacherLastStatus == "ok" {
            let age = formatRelativeAge(lrn.teacherLastRunAt)
            let when = age.isEmpty ? "" : "\(age) ago · "
            return "Last run \(when)\(lrn.teacherLastProcessed) checked · \(lrn.teacherLastFlagged) queued"
        }
        if lrn.unreviewedClips > 0 {
            return "Never run yet · \(lrn.unreviewedClips) clips waiting"
        }
        return "Idle · no unreviewed clips"
    }
}

// MARK: - Shared Scroll Shell + Crisp Monochrome Inset Save Bar

private struct SettingsScrollShell<Content: View>: View {
    @ObservedObject var draft: SettingsDraft
    @ViewBuilder let content: () -> Content

    private var showBar: Bool {
        draft.isDirty || draft.phase != .idle
    }

    var body: some View {
        GeometryReader { geo in
            let colWidth = min(640, max(320, geo.size.width - 56))
            let leading = max(28, floor((geo.size.width - colWidth) / 2))
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    content()
                }
                .frame(width: colWidth, alignment: .leading)
                .padding(.leading, leading)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .modifier(SoftTopScrollEdgeModifier())
        }
        .background(AbraTheme.canvas)
        .disabled(draft.phase == .saving)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showBar {
                SettingsSaveBar(draft: draft)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: showBar)
    }
}

private enum RefinementStyleOption: String, CaseIterable, Identifiable {
    case faithful
    case crisp
    var id: String { rawValue }
    var label: String { self == .crisp ? "Crisp" : "Faithful" }
}

private struct SoftTopScrollEdgeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            content
        }
    }
}

private struct SettingsSaveBar: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(AbraTheme.hairlineStrong)
                .frame(height: 1)

            HStack(spacing: 12) {
                switch draft.phase {
                case .saving:
                    ProgressView()
                        .controlSize(.small)
                    Text("Saving & restarting engine…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AbraTheme.ink)
                    Spacer()

                case .saved:
                    AbraStatusDot(style: .solid, size: 7)
                    Text("Saved")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AbraTheme.ink)
                    Spacer()

                case .error(let msg):
                    AbraStatusDot(style: .warning, size: 8)
                    Text(msg)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(AbraTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    Button("Discard") { draft.revert() }
                        .buttonStyle(AbraGhostButtonStyle())
                    Button("Retry") { draft.save() }
                        .buttonStyle(AbraPrimaryButtonStyle())

                case .idle:
                    HStack(spacing: 7) {
                        AbraStatusDot(style: .solid, size: 6.5)
                        Text("\(draft.changeCount) unsaved \(draft.changeCount == 1 ? "change" : "changes") · restarts engine")
                            .font(.system(size: 12.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(AbraTheme.ink2)
                    }
                    Spacer()
                    Button("Discard") { draft.revert() }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(AbraGhostButtonStyle())
                    Button {
                        draft.save()
                    } label: {
                        HStack(spacing: 7) {
                            Text("Save & Restart")
                            AbraKeycap(label: "⌘S")
                        }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(AbraPrimaryButtonStyle())
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(AbraTheme.cardRaised)
        }
    }
}
