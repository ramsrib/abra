// SettingsWindow.swift — Native tabbed macOS Preferences window for abra.
// Shell preferences (hotkey, HUD, sounds, streaming, login item) apply live;
// engine preferences write atomically to ~/.abra/config.toml (0600) and restart
// abra-engine cleanly in-place.

import AppKit
import SwiftUI

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case speech = "Speech & Repair"
    case learning = "Learning"
    var id: String { rawValue }
}

struct SettingsView: View {
    @ObservedObject var store: AbraStore
    @State private var tab: SettingsTab = .general

    // Draft engine settings (committed via config_set)
    @State private var minimal = false
    @State private var sttBackend = "cohere"
    @State private var repairEnabled = true
    @State private var repairProvider = "groq"
    @State private var repairModel = ""
    @State private var repairBaseUrl = ""
    @State private var repairBaseUrlEdited = false
    @State private var repairApiKeyInput = ""
    @State private var fallbackProvider = ""
    @State private var fallbackModel = ""
    @State private var contextEnabled = true
    @State private var includeScreenLines = false
    @State private var memoryEnabled = true
    @State private var editWatcherEnabled = true
    @State private var useActiveAdapter = false

    @State private var dirty = false
    @State private var saving = false
    @State private var needsRestartBanner = false
    @State private var statusBanner: String?
    @State private var isErrorBanner = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(SettingsTab.allCases) { t in
                    Text(t.rawValue).tag(t)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 340)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .general:
                        generalPane
                    case .speech:
                        speechPane
                    case .learning:
                        learningPane
                    }
                }
                .padding(18)
            }

            Divider()

            HStack(spacing: 10) {
                if let banner = statusBanner {
                    Text(banner)
                        .font(.system(size: 11.5))
                        .foregroundStyle(isErrorBanner ? .red : .secondary)
                        .lineLimit(1)
                } else {
                    Text(store.config.configPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if needsRestartBanner && !dirty {
                    Button("Restart Engine") {
                        needsRestartBanner = false
                        statusBanner = "Restarting engine…"
                        isErrorBanner = false
                        store.onRestartEngine?()
                    }
                    .buttonStyle(.borderedProminent)
                }
                if dirty {
                    Button("Revert") {
                        syncFromStore()
                    }
                    .controlSize(.regular)

                    Button(saving ? "Applying…" : "Save & Restart Engine") {
                        saveEngineSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 520, height: 430)
        .onAppear { syncFromStore() }
        .onChange(of: store.config) { _ in
            if !dirty { syncFromStore() }
        }
    }

    // MARK: General Tab

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("Controls & Feedback")
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Push-to-talk hotkey")
                    Spacer()
                    Picker("", selection: $store.hotkey) {
                        ForEach(Hotkey.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                }

                Toggle("Show floating recording pill HUD", isOn: $store.hudEnabled)
                Toggle("Play start / stop sound cues", isOn: $store.soundsEnabled)
                Toggle("Launch abra at login", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.onToggleLoginItem?($0) }
                ))
            }
            .padding(12)
            .background(cardBg)

            sectionHeader("Performance Profile")
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Minimal mode (100% local, disables repair, context & watchers)", isOn: $minimal)
                    .onChange(of: minimal) { _ in dirty = true }
                Text("Use Minimal mode on tight memory or completely offline environments. Takes effect after restarting the engine.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(cardBg)
        }
    }

    // MARK: Speech & Repair Tab

    private var speechPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("Local Speech-to-Text (Apple Silicon MLX)")
            VStack(alignment: .leading, spacing: 10) {
                Picker("Model", selection: $sttBackend) {
                    Text("Cohere 2.0 (8-bit · Best accuracy, ~2.5 GB RAM)").tag("cohere")
                    Text("Parakeet v3 (Low RAM fallback, ~1.2 GB RAM)").tag("parakeet")
                }
                .onChange(of: sttBackend) { _ in dirty = true }

                Toggle("Local pause-chunked streaming (faster on 10–30s dictations)", isOn: $store.streamingEnabled)
            }
            .padding(12)
            .background(cardBg)

            sectionHeader("Live Repair LLM (Optional)")
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Enable live repair pass", isOn: $repairEnabled)
                    .onChange(of: repairEnabled) { _ in dirty = true }

                if repairEnabled {
                    HStack {
                        Text("Provider")
                        Spacer()
                        Picker("", selection: $repairProvider) {
                            Text("Groq (fastest, ~200ms)").tag("groq")
                            Text("Gemini (3.5 Flash Lite)").tag("gemini")
                            Text("Anthropic (Claude Haiku)").tag("anthropic")
                            Text("OpenAI-compatible / Ollama").tag("openai_compat")
                            Text("None (local only)").tag("none")
                        }
                        .labelsHidden()
                        .frame(width: 220)
                        .onChange(of: repairProvider) { newVal in
                            dirty = true
                            if newVal == "groq" && (repairModel.isEmpty || repairModel.hasPrefix("gemini") || repairModel.hasPrefix("claude")) {
                                repairModel = "qwen/qwen3.8-27b"
                            } else if newVal == "gemini" && !repairModel.hasPrefix("gemini") {
                                repairModel = "gemini-3.5-flash-lite"
                            } else if newVal == "anthropic" && !repairModel.hasPrefix("claude") {
                                repairModel = "claude-haiku-4-5-20251001"
                            }
                        }
                    }

                    if repairProvider != "none" {
                        HStack {
                            Text("Model")
                            Spacer()
                            TextField("Model ID", text: $repairModel)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                                .onChange(of: repairModel) { _ in dirty = true }
                        }

                        if repairProvider == "openai_compat" {
                            HStack {
                                Text("Base URL")
                                Spacer()
                                TextField("http://127.0.0.1:11434/v1", text: $repairBaseUrl)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 220)
                                    .onChange(of: repairBaseUrl) { _ in
                                        repairBaseUrlEdited = true
                                        dirty = true
                                    }
                            }
                        }

                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("API Key")
                                Text(store.config.hasRepairApiKey ? "Configured ✓" : "Not set (or set via env)")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(store.config.hasRepairApiKey ? .green : .secondary)
                            }
                            Spacer()
                            SecureField(store.config.hasRepairApiKey ? "Leave blank to keep existing" : "Paste API key",
                                        text: $repairApiKeyInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                                .onChange(of: repairApiKeyInput) { _ in dirty = true }
                        }

                        HStack {
                            Text("Fallback")
                            Spacer()
                            Picker("", selection: $fallbackProvider) {
                                Text("None").tag("")
                                Text("Gemini").tag("gemini")
                                Text("Groq").tag("groq")
                                Text("Anthropic").tag("anthropic")
                            }
                            .labelsHidden()
                            .frame(width: 100)
                            .onChange(of: fallbackProvider) { newVal in
                                dirty = true
                                if newVal == "gemini" && fallbackModel.isEmpty {
                                    fallbackModel = "gemini-3.5-flash-lite"
                                }
                            }
                            TextField("Fallback model", text: $fallbackModel)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 112)
                                .disabled(fallbackProvider.isEmpty)
                                .onChange(of: fallbackModel) { _ in dirty = true }
                        }
                    }
                }
            }
            .padding(12)
            .background(cardBg)
        }
    }

    // MARK: Learning Tab

    private var learningPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeader("Context & Self-Improving Loop")
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Personal correction memory (~/.abra/memory.db)", isOn: $memoryEnabled)
                    .onChange(of: memoryEnabled) { _ in dirty = true }
                Toggle("Signal A edit watcher (learns when you edit pasted prompts)", isOn: $editWatcherEnabled)
                    .onChange(of: editWatcherEnabled) { _ in dirty = true }
                Toggle("Temple terminal context (only when Temple is frontmost)", isOn: $contextEnabled)
                    .onChange(of: contextEnabled) { _ in dirty = true }
                if contextEnabled {
                    Toggle("Include live visible terminal screen lines (opt-in, never stored)", isOn: $includeScreenLines)
                        .padding(.leading, 16)
                        .onChange(of: includeScreenLines) { _ in dirty = true }
                }
            }
            .padding(12)
            .background(cardBg)

            sectionHeader("Personal LoRA Adapter (On-Device MLX)")
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.config.activeAdapterExists
                             ? "Active adapter: \(store.config.activeAdapterName)"
                             : "No personal LoRA adapter promoted yet")
                            .font(.system(size: 12, weight: .medium))
                        Text("Train locally anytime with `abra-finetune` (or `make finetune`) once verified clips accumulate.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                if store.config.activeAdapterExists {
                    Toggle("Load ~/.abra/adapters/active on startup", isOn: $useActiveAdapter)
                        .onChange(of: useActiveAdapter) { _ in dirty = true }

                    if store.config.previousAdapterExists {
                        Button("Rollback to Previous Adapter") {
                            store.onRollbackAdapter? { msg in
                                statusBanner = msg
                                isErrorBanner = false
                                needsRestartBanner = true
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(12)
            .background(cardBg)
        }
    }

    // MARK: Helpers

    private var cardBg: some View {
        RoundedRectangle(cornerRadius: 9)
            .fill(Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func initialBackendSelection(for c: EngineConfigInfo) -> String {
        if c.sttBackend == "parakeet" || c.sttModel.lowercased().contains("parakeet") {
            return "parakeet"
        }
        return "cohere"
    }

    private func syncFromStore() {
        let c = store.config
        minimal = c.minimal
        sttBackend = initialBackendSelection(for: c)
        repairEnabled = c.repairEnabled
        repairProvider = c.repairProvider.isEmpty ? "none" : c.repairProvider
        repairModel = c.repairModel
        repairBaseUrl = c.repairBaseUrl
        repairBaseUrlEdited = false
        repairApiKeyInput = ""
        fallbackProvider = c.repairFallbackProvider
        fallbackModel = c.repairFallbackModel
        contextEnabled = c.contextEnabled
        includeScreenLines = c.includeScreenLines
        memoryEnabled = c.memoryEnabled
        editWatcherEnabled = c.editWatcherEnabled
        useActiveAdapter = !c.sttAdapter.isEmpty
        dirty = false
    }

    private func saveEngineSettings() {
        let c = store.config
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
        if repairBaseUrlEdited && repairBaseUrl != c.repairBaseUrl {
            updates["repair_base_url"] = repairBaseUrl
        }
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
        guard !updates.isEmpty else {
            dirty = false
            return
        }
        saving = true
        statusBanner = nil
        store.onSaveConfig?(updates, true) { err in
            saving = false
            if let err {
                statusBanner = err
                isErrorBanner = true
            } else {
                repairApiKeyInput = ""
                repairBaseUrlEdited = false
                dirty = false
                needsRestartBanner = false
                statusBanner = "Saved — restarting engine…"
                isErrorBanner = false
            }
        }
    }
}

@MainActor
final class SettingsWindowController {
    private let store: AbraStore
    private var window: NSWindow?

    init(store: AbraStore) {
        self.store = store
    }

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 430),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            w.title = "abra Settings"
            w.isReleasedWhenClosed = false
            w.center()
            w.contentView = NSHostingView(rootView: SettingsView(store: store))
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
