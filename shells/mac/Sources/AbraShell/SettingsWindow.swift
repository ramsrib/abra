// SettingsWindow.swift — Native macOS Preferences window for abra.
// Uses clean icon tabs, macOS-style grouped preference rows with dividers,
// proper generous window sizing, and delta-only atomic ~/.abra/config.toml saves.

import AppKit
import SwiftUI

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case speech = "Speech & Repair"
    case learning = "Learning"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .speech: return "waveform.badge.mic"
        case .learning: return "sparkles"
        }
    }
}

private struct SettingsTabButton: View {
    let item: SettingsTab
    let active: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: item.icon)
                    .font(.system(size: 16, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.72))
                Text(item.rawValue)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(Color.primary.opacity(active ? 1.0 : 0.72))
            }
            .frame(width: 120, height: 50)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(active
                          ? Color.accentColor.opacity(0.14)
                          : (hovered ? Color.primary.opacity(0.07) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { over in hovered = over }
    }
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
            // Native macOS Preferences icon tab bar
            HStack(spacing: 8) {
                ForEach(SettingsTab.allCases) { item in
                    SettingsTabButton(item: item, active: tab == item) {
                        tab = item
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.025))

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                switch tab {
                case .general:
                    generalPane
                case .speech:
                    speechPane
                case .learning:
                    learningPane
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            // Footer bar
            HStack(spacing: 10) {
                if let banner = statusBanner {
                    HStack(spacing: 5) {
                        Image(systemName: isErrorBanner ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isErrorBanner ? .red : .green)
                        Text(banner)
                            .font(.system(size: 11.5))
                            .foregroundStyle(isErrorBanner ? .red : .secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(store.config.configPath.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.system(size: 11, design: .monospaced))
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
                    Button(saving ? "Applying…" : "Save & Restart Engine") {
                        saveEngineSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .background(Color.primary.opacity(0.02))
        }
        .frame(minWidth: 620, idealWidth: 640, minHeight: 580, idealHeight: 610)
        .onAppear { syncFromStore() }
        .onChange(of: store.config) { _ in
            if !dirty { syncFromStore() }
        }
    }

    // MARK: General Tab

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("Controls & Feedback") {
                settingsRow(
                    title: "Push-to-talk hotkey",
                    subtitle: "Hold to speak, release to transcribe. Combos like Fn+arrows pass through."
                ) {
                    Picker("", selection: $store.hotkey) {
                        ForEach(Hotkey.allCases) { choice in
                            Text(choice.rawValue).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 178)
                }

                rowDivider

                settingsToggleRow(
                    title: "Floating recording pill HUD",
                    subtitle: "Shows a compact waveform capsule while listening and transcribing.",
                    isOn: $store.hudEnabled
                )

                rowDivider

                settingsToggleRow(
                    title: "Start / stop sound cues",
                    subtitle: "Play subtle audio chimes when recording begins and ends.",
                    isOn: $store.soundsEnabled
                )

                rowDivider

                settingsToggleRow(
                    title: "Launch abra at login",
                    subtitle: "Start automatically in the menu bar when you sign in to macOS.",
                    isOn: Binding(
                        get: { store.launchAtLogin },
                        set: { store.onToggleLoginItem?($0) }
                    )
                )
            }

            settingsGroup("Performance Profile") {
                settingsToggleRow(
                    title: "Minimal mode (100% local)",
                    subtitle: "Disables live repair, session context, memory, and watchers for lowest RAM/CPU. Requires engine restart.",
                    isOn: $minimal
                )
                .onChange(of: minimal) { _ in dirty = true }
            }
        }
    }

    // MARK: Speech & Repair Tab

    private var speechPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("Local Speech-to-Text (Apple Silicon MLX)") {
                settingsRow(
                    title: "Acoustic model",
                    subtitle: sttBackend == "cohere"
                        ? "Best accuracy, native clean mode, ~2.5 GB RAM. Supports personal LoRA."
                        : "Lowest memory footprint (~1.2 GB RAM) for older or busy Macs."
                ) {
                    Picker("", selection: $sttBackend) {
                        Text("Cohere 2.0 (8-bit)").tag("cohere")
                        Text("Parakeet v3 (Low RAM)").tag("parakeet")
                    }
                    .labelsHidden()
                    .frame(width: 178)
                    .onChange(of: sttBackend) { _ in dirty = true }
                }

                rowDivider

                settingsToggleRow(
                    title: "Local pause-chunked streaming",
                    subtitle: "Transcribes completed speech segments while you keep talking for faster 10–30s dictations.",
                    isOn: $store.streamingEnabled
                )
            }

            settingsGroup("Live Repair LLM (Optional)") {
                settingsToggleRow(
                    title: "Enable live repair pass",
                    subtitle: "Fixes proper nouns, technical jargon, and punctuation right after local STT.",
                    isOn: $repairEnabled
                )
                .onChange(of: repairEnabled) { _ in dirty = true }

                if repairEnabled {
                    rowDivider

                    settingsRow(
                        title: "Provider",
                        subtitle: "Groq is fastest (~200ms); None keeps everything 100% offline."
                    ) {
                        Picker("", selection: $repairProvider) {
                            Text("Groq").tag("groq")
                            Text("Gemini").tag("gemini")
                            Text("Anthropic").tag("anthropic")
                            Text("OpenAI-compatible / Ollama").tag("openai_compat")
                            Text("None (local only)").tag("none")
                        }
                        .labelsHidden()
                        .frame(width: 210)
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
                        rowDivider

                        settingsRow(title: "Model", subtitle: nil) {
                            TextField("Model ID", text: $repairModel)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 260)
                                .onChange(of: repairModel) { _ in dirty = true }
                        }

                        if repairProvider == "openai_compat" {
                            rowDivider
                            settingsRow(title: "Base URL", subtitle: "Local Ollama, vLLM, or custom OpenAI-compatible server.") {
                                TextField("http://127.0.0.1:11434/v1", text: $repairBaseUrl)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 260)
                                    .onChange(of: repairBaseUrl) { _ in
                                        repairBaseUrlEdited = true
                                        dirty = true
                                    }
                            }
                        }

                        rowDivider

                        settingsRow(
                            title: "API key",
                            subtitle: store.config.hasRepairApiKey
                                ? "Configured (stored safely in config.toml or env)."
                                : "Not configured — paste key or export provider env var."
                        ) {
                            SecureField(
                                store.config.hasRepairApiKey ? "Configured ✓  (type to replace)" : "Paste API key",
                                text: $repairApiKeyInput
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onChange(of: repairApiKeyInput) { _ in dirty = true }
                        }

                        rowDivider

                        settingsRow(
                            title: "Fallback provider",
                            subtitle: "Used automatically if the primary provider rate-limits or times out."
                        ) {
                            HStack(spacing: 6) {
                                Picker("", selection: $fallbackProvider) {
                                    Text("None").tag("")
                                    Text("Gemini").tag("gemini")
                                    Text("Groq").tag("groq")
                                    Text("Anthropic").tag("anthropic")
                                }
                                .labelsHidden()
                                .frame(width: 96)
                                .onChange(of: fallbackProvider) { newVal in
                                    dirty = true
                                    if newVal == "gemini" && fallbackModel.isEmpty {
                                        fallbackModel = "gemini-3.5-flash-lite"
                                    }
                                }
                                TextField("Fallback model", text: $fallbackModel)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 176)
                                    .disabled(fallbackProvider.isEmpty)
                                    .onChange(of: fallbackModel) { _ in dirty = true }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Learning Tab

    private var learningPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingsGroup("Context & Self-Improving Loop") {
                settingsToggleRow(
                    title: "Personal correction memory",
                    subtitle: "Stores learned phrases in ~/.abra/memory.db and feeds relevant hints to live repair.",
                    isOn: $memoryEnabled
                )
                .onChange(of: memoryEnabled) { _ in dirty = true }

                rowDivider

                settingsToggleRow(
                    title: "Automatic edit watcher (Signal A)",
                    subtitle: "Learns when you edit a pasted prompt before sending; unedited sends are never trusted as truth.",
                    isOn: $editWatcherEnabled
                )
                .onChange(of: editWatcherEnabled) { _ in dirty = true }

                rowDivider

                settingsToggleRow(
                    title: "Temple terminal context",
                    subtitle: "Reads focused project & git files only when Temple is frontmost (zero cost if not installed).",
                    isOn: $contextEnabled
                )
                .onChange(of: contextEnabled) { _ in dirty = true }

                if contextEnabled {
                    rowDivider
                    settingsToggleRow(
                        title: "Include visible terminal screen lines (opt-in)",
                        subtitle: "Sends recent viewport lines to live repair for stronger technical accuracy. Never persisted to clips.db.",
                        isOn: $includeScreenLines
                    )
                    .onChange(of: includeScreenLines) { _ in dirty = true }
                }
            }

            settingsGroup("Personal LoRA Adapter (On-Device MLX)") {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.config.activeAdapterExists
                             ? "Active adapter: \(store.config.activeAdapterName)"
                             : "No personal LoRA adapter promoted yet")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Run `abra-finetune` (or `make finetune`) on verified clips to adapt Cohere 2.0 locally on Apple Silicon.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if store.config.activeAdapterExists && store.config.previousAdapterExists {
                        Button("Rollback") {
                            store.onRollbackAdapter? { msg in
                                statusBanner = msg
                                isErrorBanner = false
                                needsRestartBanner = true
                            }
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)

                if store.config.activeAdapterExists {
                    rowDivider
                    settingsToggleRow(
                        title: "Load personal LoRA adapter on startup",
                        subtitle: "Loads ~/.abra/adapters/active into Cohere 2.0.",
                        isOn: $useActiveAdapter
                    )
                    .onChange(of: useActiveAdapter) { _ in dirty = true }
                }
            }
        }
    }

    // MARK: Native Grouped Form Components

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                content()
            }
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            )
        }
    }

    private func settingsRow<Control: View>(
        title: String,
        subtitle: String?,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8.5)
    }

    private func settingsToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        settingsRow(title: title, subtitle: subtitle) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private var rowDivider: some View {
        Divider()
            .opacity(0.55)
            .padding(.leading, 14)
    }

    // MARK: State sync & delta-only save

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
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let store: AbraStore
    private var window: NSWindow?
    var onVisibilityChanged: (() -> Void)?

    init(store: AbraStore) {
        self.store = store
    }

    var isVisible: Bool { window?.isVisible == true }

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 610),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            w.title = "abra Settings"
            w.minSize = NSSize(width: 620, height: 580)
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.contentView = NSHostingView(rootView: SettingsView(store: store))
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        onVisibilityChanged?()
    }

    func windowWillClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.onVisibilityChanged?()
        }
    }
}
