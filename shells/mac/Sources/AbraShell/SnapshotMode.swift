// SnapshotMode.swift — Debug-only headless visual-inspection renderer (`ABRA_SNAPSHOT_DIR=<dir>`).
// Renders the unified sidebar window across every Pane in Light & Dark mode, plus
// the Menu Bar Popover and Floating Recording HUD.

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
        let draft = SettingsDraft(store: store)

        // 1) Menu Bar Popover (Light & Dark — rendered over a realistic neutral surface)
        renderSwiftUI(
            MenuBarPopoverView(store: store)
                .background(Color(nsColor: .windowBackgroundColor)),
            size: NSSize(width: 272, height: 240),
            to: outDir.appendingPathComponent("popover-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        renderSwiftUI(
            MenuBarPopoverView(store: store)
                .background(Color(nsColor: .windowBackgroundColor)),
            size: NSSize(width: 272, height: 240),
            to: outDir.appendingPathComponent("popover-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )

        // 2) Unified Main Window across panes (Light & Dark)
        let panesToCapture: [(Pane, String, NSAppearance.Name)] = [
            (.general, "window-general-light.png", .aqua),
            (.speech, "window-speech-light.png", .aqua),
            (.speech, "window-speech-dark.png", .darkAqua),
            (.learning, "window-learning-light.png", .aqua),
            (.review, "window-review-light.png", .aqua),
            (.review, "window-review-dark.png", .darkAqua),
            (.history, "window-history-light.png", .aqua),
            (.dictionary, "window-dictionary-light.png", .aqua),
            (.memory, "window-memory-light.png", .aqua),
        ]
        for (pane, name, app) in panesToCapture {
            store.selectedPane = pane
            renderUnifiedWindow(
                store: store,
                draft: draft,
                size: NSSize(width: 960, height: 640),
                to: outDir.appendingPathComponent(name),
                appearance: app
            )
        }

        // 3) Settings dirty state with inset Save & Restart bar
        let dirtyDraft = SettingsDraft(store: store)
        dirtyDraft.repairModel = "llama-3.3-70b-versatile"
        store.selectedPane = .speech
        renderUnifiedWindow(
            store: store,
            draft: dirtyDraft,
            size: NSSize(width: 960, height: 640),
            to: outDir.appendingPathComponent("window-speech-dirty-light.png"),
            appearance: .aqua
        )

        print("snapshots written to \(outDir.path)")
        return true
    }

    private static func makeSampleStore() -> AbraStore {
        let s = AbraStore()
        s.engineReady = true
        s.reviewedThisSession = 12
        s.reviewTotal = 148
        s.recentTotal = 342
        s.reviewProjects = [
            ProjectCount(name: "abra", count: 124),
            ProjectCount(name: "temple", count: 24),
        ]
        s.status = EngineStatusInfo([
            "stt_backend": "cohere",
            "stt_model": "mlx-community/cohere-transcribe-2.0-8bit",
            "repair_provider": "groq",
            "repair_model": "qwen/qwen3.8-27b",
            "context_enabled": true,
            "memory_enabled": true,
            "memory_count": 2,
            "edit_watcher_enabled": true,
            "flagged_count": 148,
            "clip_status_counts": [
                "teacher_approved": 182,
                "user_edit": 32,
                "flagged": 148,
            ],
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

        let nowIso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600 * 2))
        let oldIso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600 * 18))

        s.recentClips = [
            RecentClipItem([
                "clip_id": 954, "file": "sample.wav", "audio_path": "/System/Library/Sounds/Pop.aiff",
                "started_at": nowIso, "duration_s": 4.0, "stt_ms": 320.0, "repair_ms": 210.0,
                "raw_text": "check this clot session on tempo",
                "final_text": "Check this Claude session on Temple.",
                "corrected": "", "status": "unedited_send", "repaired": true, "project": "abra",
            ])!,
            RecentClipItem([
                "clip_id": 953, "file": "sample2.wav", "audio_path": "/System/Library/Sounds/Pop.aiff",
                "started_at": oldIso, "duration_s": 11.4, "stt_ms": 390.0, "repair_ms": 228.0,
                "raw_text": "Yeah, figure out the best way if you want to run like through.",
                "final_text": "Figure out the best way to run it cleanly.",
                "corrected": "Figure out the best way to run it cleanly.",
                "status": "user_edit", "repaired": true, "project": "abra",
            ])!,
        ]
        s.dictRules = [
            DictRule(["from": "a bra", "to": "abra", "builtin": true])!,
            DictRule(["from": "aux length", "to": "oxlint", "builtin": false])!,
            DictRule(["from": "ctu", "to": "CPU", "builtin": false])!,
        ]
        s.memoryEntries = [
            MemoryEntry(["id": 1, "heard": "clot", "corrected": "Claude", "context_hint": "abra", "source": "user_edit", "count": 5, "last_seen_at": nowIso])!,
            MemoryEntry(["id": 2, "heard": "tempo", "corrected": "Temple", "context_hint": "abra", "source": "teacher_approved", "count": 3, "last_seen_at": oldIso])!,
        ]
        s.reviewItems = [
            ReviewItem([
                "clip_id": 918, "file": "20261214-101010.wav",
                "audio_path": "/System/Library/Sounds/Pop.aiff",
                "started_at": nowIso, "duration_s": 7.4, "project": "abra", "teacher_model": "gemini-4-neon",
                "final_text": "Check this clot session on tempo and inspect arr[0] in the buffer.",
                "teacher_text": "Check this Claude session on Temple and inspect arr[1] in the buffer.",
                "diff": "",
                "segments": [
                    ["kind": "same", "text": "Check this"],
                    ["kind": "delete", "text": "clot"],
                    ["kind": "insert", "text": "Claude"],
                    ["kind": "same", "text": "session on"],
                    ["kind": "delete", "text": "tempo"],
                    ["kind": "insert", "text": "Temple"],
                    ["kind": "same", "text": "and inspect"],
                    ["kind": "delete", "text": "arr[0]"],
                    ["kind": "insert", "text": "arr[1]"],
                    ["kind": "same", "text": "in the buffer."],
                ],
                "changed_words": 3,
            ])!,
            ReviewItem([
                "clip_id": 917, "file": "20261214-093000.wav",
                "audio_path": "/System/Library/Sounds/Pop.aiff",
                "started_at": oldIso, "duration_s": 13.9, "project": "abra", "teacher_model": "gemini-4-neon",
                "final_text": "By the way, you mentioned using aux length over a persistent keep-alive pool.",
                "teacher_text": "By the way, you mentioned using oxlint over a persistent keep-alive pool.",
                "diff": "",
                "segments": [
                    ["kind": "same", "text": "By the way, you mentioned using"],
                    ["kind": "delete", "text": "aux length"],
                    ["kind": "insert", "text": "oxlint"],
                    ["kind": "same", "text": "over a persistent keep-alive pool."],
                ],
                "changed_words": 2,
            ])!,
            ReviewItem([
                "clip_id": 916, "file": "20261214-082000.wav",
                "audio_path": "/System/Library/Sounds/Pop.aiff",
                "started_at": oldIso, "duration_s": 5.2, "project": "temple", "teacher_model": "gemini-4-neon",
                "final_text": "Switch the socket protocol to frame four on startup.",
                "teacher_text": "Switch the socket protocol to frame five on startup.",
                "diff": "",
                "segments": [
                    ["kind": "same", "text": "Switch the socket protocol to frame"],
                    ["kind": "delete", "text": "four"],
                    ["kind": "insert", "text": "five"],
                    ["kind": "same", "text": "on startup."],
                ],
                "changed_words": 1,
            ])!,
        ]
        return s
    }

    private final class SnapshotToolbarDelegate: NSObject, NSToolbarDelegate {
        private static let refreshId = NSToolbarItem.Identifier("snap.refresh")
        var showRefresh: Bool = true
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            showRefresh
                ? [.sidebarTrackingSeparator, .flexibleSpace, Self.refreshId]
                : [.sidebarTrackingSeparator, .flexibleSpace]
        }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.sidebarTrackingSeparator, .flexibleSpace, Self.refreshId]
        }
        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            guard itemIdentifier == Self.refreshId else { return nil }
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
            return item
        }
    }

    private static func subtitle(for store: AbraStore) -> String {
        switch store.selectedPane {
        case .review:
            return "\(store.reviewTotal) to review · \(store.reviewedThisSession) done"
        case .history:
            return "\(store.recentTotal) clips"
        case .dictionary:
            return "\(store.dictRules.count) rules"
        case .memory:
            return "\(store.memoryEntries.count) learned"
        default:
            return ""
        }
    }

    private static func renderUnifiedWindow(
        store: AbraStore,
        draft: SettingsDraft,
        size: NSSize,
        to url: URL,
        appearance: NSAppearance.Name
    ) {
        let split = NSSplitViewController()
        let sideVC = NSHostingController(rootView: SidebarView(store: store, draft: draft))
        sideVC.sizingOptions = []
        let side = NSSplitViewItem(sidebarWithViewController: sideVC)
        side.minimumThickness = 212
        side.maximumThickness = 212
        side.allowsFullHeightLayout = true
        side.titlebarSeparatorStyle = .none

        let detailVC = NSHostingController(rootView: DetailRootView(store: store, draft: draft))
        detailVC.sizingOptions = []
        let detail = NSSplitViewItem(viewController: detailVC)
        detail.minimumThickness = 600
        detail.titlebarSeparatorStyle = .automatic

        split.addSplitViewItem(side)
        split.addSplitViewItem(detail)

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: appearance)
        win.contentViewController = split
        win.setContentSize(size)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .visible
        win.toolbarStyle = .unified
        win.title = store.selectedPane.title
        win.subtitle = subtitle(for: store)

        let tbDel = SnapshotToolbarDelegate()
        tbDel.showRefresh = !store.selectedPane.isSettings
        let tb = NSToolbar(identifier: "snapshot.\(store.selectedPane.rawValue)")
        tb.delegate = tbDel
        tb.displayMode = .iconOnly
        win.toolbar = tb
        split.splitView.setPosition(212, ofDividerAt: 0)
        win.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        win.layoutIfNeeded()
        win.displayIfNeeded()

        guard let content = win.contentView?.superview ?? win.contentView else { return }
        content.layoutSubtreeIfNeeded()
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    private static func renderSwiftUI<V: View>(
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
