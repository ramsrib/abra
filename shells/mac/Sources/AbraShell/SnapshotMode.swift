// SnapshotMode.swift — Headless visual-inspection renderer (`ABRA_SNAPSHOT_DIR=<dir>`).
// Renders every SwiftUI view (Popover, HUD, Settings tabs, Library tabs) to 2x PNGs
// so every UI change can be visually verified before shipping.

#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum SnapshotMode {
    static func runIfRequested() -> Bool {
        guard let dir = ProcessInfo.processInfo.environment["ABRA_SNAPSHOT_DIR"], !dir.isEmpty else {
            return false
        }
        let outDir = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let store = makeSampleStore()

        // 1) Menu Bar Popover (Light & Dark)
        render(MenuBarPopoverView(store: store), size: NSSize(width: 288, height: 310),
               to: outDir.appendingPathComponent("popover.png"), autoHeight: true)
        render(MenuBarPopoverView(store: store), size: NSSize(width: 288, height: 310),
               to: outDir.appendingPathComponent("popover-dark.png"), autoHeight: true, appearance: .darkAqua)

        // 2) Floating HUD states
        store.hudPhase = .recording
        store.hudLevels = [0.35, 0.72, 0.95, 0.68, 0.40]
        render(RecordingHUDView(store: store).padding(12).background(Color(red: 0.14, green: 0.16, blue: 0.20)),
               size: NSSize(width: 220, height: 76),
               to: outDir.appendingPathComponent("hud-recording.png"), autoHeight: true)
        store.hudPhase = .hidden

        // 3) Settings (all 3 tabs + max-height openai_compat variant)
        render(SettingsView(store: store, initialTab: .general), size: NSSize(width: 640, height: 660),
               to: outDir.appendingPathComponent("settings-general.png"))
        render(SettingsView(store: store, initialTab: .speech), size: NSSize(width: 640, height: 660),
               to: outDir.appendingPathComponent("settings-speech.png"))
        render(SettingsView(store: store, initialTab: .learning), size: NSSize(width: 640, height: 660),
               to: outDir.appendingPathComponent("settings-learning.png"))
        let ollamaStore = makeSampleStore()
        ollamaStore.config = EngineConfigInfo([
            "config_path": "~/.abra/config.toml",
            "minimal": false,
            "stt_backend": "cohere",
            "stt_model": "mlx-community/cohere-transcribe-2.0-8bit",
            "repair_enabled": true,
            "repair_provider": "openai_compat",
            "repair_model": "qwen3:8b",
            "repair_base_url": "http://127.0.0.1:11434/v1",
            "repair_fallback_provider": "gemini",
            "repair_fallback_model": "gemini-3.5-flash-lite",
            "has_repair_api_key": false,
            "context_enabled": true,
            "include_screen_lines": false,
            "memory_enabled": true,
            "edit_watcher_enabled": true,
            "active_adapter_exists": false,
        ])
        render(SettingsView(store: ollamaStore, initialTab: .speech), size: NSSize(width: 640, height: 660),
               to: outDir.appendingPathComponent("settings-speech-ollama.png"))

        // 4) Library (all 4 tabs)
        for tab in LibraryTab.allCases {
            store.selectedLibraryTab = tab
            render(LibraryView(store: store), size: NSSize(width: 700, height: 540),
                   to: outDir.appendingPathComponent("library-\(tab.rawValue.lowercased()).png"))
        }

        print("snapshots written to \(outDir.path)")
        return true
    }

    private static func makeSampleStore() -> AbraStore {
        let s = AbraStore()
        s.engineReady = true
        s.status = EngineStatusInfo([
            "stt_backend": "cohere",
            "stt_model": "mlx-community/cohere-transcribe-2.0-8bit",
            "repair_provider": "groq",
            "repair_model": "qwen/qwen3.8-27b",
            "context_enabled": true,
            "memory_enabled": true,
            "memory_count": 3,
            "edit_watcher_enabled": true,
            "flagged_count": 2,
        ])
        s.config = EngineConfigInfo([
            "config_path": "~/.abra/config.toml",
            "minimal": false,
            "stt_backend": "cohere",
            "stt_model": "mlx-community/cohere-transcribe-2.0-8bit",
            "repair_enabled": true,
            "repair_provider": "groq",
            "repair_model": "qwen/qwen3.8-27b",
            "repair_fallback_provider": "gemini",
            "repair_fallback_model": "gemini-3.5-flash-lite",
            "has_repair_api_key": true,
            "has_fallback_api_key": true,
            "context_enabled": true,
            "include_screen_lines": false,
            "memory_enabled": true,
            "edit_watcher_enabled": true,
            "active_adapter_exists": false,
        ])
        s.recentClips = [
            RecentClipItem([
                "clip_id": 954, "duration_s": 4.0, "stt_ms": 320.0, "repair_ms": 210.0,
                "raw_text": "check this clot session on tempo",
                "final_text": "Check this Claude session on Temple.",
                "corrected": "", "status": "unedited_send", "repaired": true, "project": "abra",
            ])!,
            RecentClipItem([
                "clip_id": 953, "duration_s": 11.4, "stt_ms": 390.0, "repair_ms": 228.0,
                "raw_text": "Yeah, figure out the best way if you want to run like through.",
                "final_text": "Figure out the best way to run it cleanly.",
                "corrected": "Figure out the best way to run it cleanly.",
                "status": "user_edit", "repaired": true, "project": "abra",
            ])!,
        ]
        s.dictRules = [
            DictRule(["from": "a bra", "to": "abra", "builtin": true])!,
            DictRule(["from": "aux length", "to": "oxlint", "builtin": false])!,
        ]
        s.memoryEntries = [
            MemoryEntry(["id": 1, "heard": "clot", "corrected": "Claude", "context_hint": "abra", "source": "user_edit", "count": 3, "last_seen_at": "2026-12-14"])!,
        ]
        s.reviewItems = [
            ReviewItem([
                "clip_id": 918, "duration_s": 7.4, "project": "abra", "teacher_model": "gemini-4-neon",
                "final_text": "I think for STT, I want to stick with the local as much as possible.",
                "teacher_text": "I think for STT, I want to stick with local as much as possible.",
                "diff": "I think for STT, I want to stick with [-the] local as much as possible.",
            ])!,
            ReviewItem([
                "clip_id": 917, "duration_s": 13.9, "project": "abra", "teacher_model": "gemini-4-neon",
                "final_text": "By the way, you mentioned that you're using persistent HTTPS keep-alive pool, right? I wonder if there is something like a WebSocket or some other real-time way to do that part.",
                "teacher_text": "By the way, you mentioned that you're using persistent HTTPS keep-alive pool, right? I wonder if there's something like a WebSocket or some other real-time way to do that part.",
                "diff": "By the way, you mentioned that you're using persistent HTTPS keep-alive pool, right? I wonder if [there is -> there's] something like a WebSocket or some other real-time way to do that part.",
            ])!,
        ]
        return s
    }

    private static func render<V: View>(
        _ view: V,
        size: NSSize,
        to url: URL,
        autoHeight: Bool = false,
        appearance: NSAppearance.Name = .aqua
    ) {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        var finalSize = size
        if autoHeight {
            let fit = host.fittingSize
            finalSize = NSSize(width: max(size.width, fit.width), height: fit.height)
            host.frame = NSRect(origin: .zero, size: finalSize)
            host.layoutSubtreeIfNeeded()
        }
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: finalSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: appearance)
        win.contentView = host
        win.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }
}
#endif
