// main.swift — AppDelegate orchestrating the menu bar popover, floating
// Recording HUD, Library & Settings windows, CoreAudio capture, hotkey tap,
// and EngineClient stdio protocol.

import AppKit
import AVFoundation
import Foundation
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var popoverHost: NSHostingController<AnyView>!
    private var tooltip: StatusTooltip!
    private let store = AbraStore()
    nonisolated private let engineClient = EngineClient()
    nonisolated private let audio = AudioCapture()
    nonisolated private let tinyAsr = TinyASRRuntime()
    private let hotkey = HotkeyTap()
    nonisolated private let work = DispatchQueue(label: "abra.transcribe")

    private lazy var hud = RecordingHUDController(store: store)
    private lazy var mainWindow = MainWindowController(store: store)

    private var pendingStartTone: DispatchWorkItem?
    private var startTonePlayed = false
    private let launchedAt = Date()
    private var recording = false
    private var captureId = 0
    private var captureStarted: TimeInterval = 0
    private var captureFailed = false
    private var currentStreamId: String?
    private var streamTimer: DispatchSourceTimer?
    private var reflexTimer: DispatchSourceTimer?
    private var activeReflexToken: Int?
    private var handsFreeActive = false
    private var handsFreeToken: Int?
    private var handsFreeSessionId: Int = 0
    private var flushingHandsFreeId: Int?
    private var handsFreeIdleTimer: DispatchWorkItem?
    private var audioReady = false
    private var wakeState: WakeListeningState = .off
    private var wakeToken: Int?
    private var wakeSessionId: Int = 0
    private var flushingWakeToken: Int?
    private var suppressNextEngagedWakeChime = false
    private var processingCaptureId: Int?
    private var foregroundCaptureGen = 0
    private var hookGen = 0
    private var polishGen = 0
    private var userInputGen = 0
    private var polishReplacing = false
    private var polishDraining = false
    private var activePolishAbortGuard: PolishAbortGuard?
    private var deferredPostPolishActions: [@MainActor () -> Void] = []
    private var appActivateObserver: Any?
    private var wakeStartRetryCount = 0
    private var wakeFollowUpTimer: DispatchWorkItem?
    private var wakeBareEngageTimer: DispatchWorkItem?
    private var wakeBareEngageIsFast = false
    private var wakeResumeWork: DispatchWorkItem?
    private var wakeReloadDebounce: DispatchWorkItem?
    private var wakePreviewShowing = false
    private var wakePausedBySystemSleep = false
    private let wakeFollowUpSeconds: TimeInterval = 10.0
    private var sleepObserver: Any?
    private var wakeObserver: Any?
    private var mouseClickMonitor: Any?
    private let lastPasteBuffer = LastPasteBuffer()
    private var learningPollTimer: Timer?
    private var learningIdleTimer: Timer?
    private var learningPollInFlight = false
    private var learningPollWaiters: [(Bool) -> Void] = []
    private var refreshClearTask: DispatchWorkItem?
    private var engineGeneration: Int = 0
    private var hasSeenLearningSnapshot = false
    private var wasTeacherRunning = false
    private var wasFinetuneRunning = false
    private var lastTeacherRunAt: String = ""
    private var lastFinetuneRunAt: String = ""
    private var lastLearningFlaggedCount: Int = -1
    private var lastAdapterSwapSeq: Int = -1
    private var historyQuery: String = ""
    private var historyQueryGen: Int = 0
    private var pendingOpenPane: Pane?
    private var pendingActivateMainWindow = false
    nonisolated(unsafe) private var activeStreamId: String?  // work-queue-only

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            tooltip = StatusTooltip(btn)
            btn.action = #selector(togglePopover(_:))
            btn.target = self
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        let host = NSHostingController(
            rootView: AnyView(MenuBarPopoverView(store: store).tint(AbraTheme.ink))
        )
        host.sizingOptions = .preferredContentSize
        pop.contentViewController = host
        self.popoverHost = host
        self.popover = pop
        syncPopoverContentSize()

        wireStoreCallbacks()
        setIcon("hourglass", help: "abra: setting up…")
        initTinyAsr()

        if !FileManager.default.fileExists(
            atPath: repoRoot.appendingPathComponent("pyproject.toml").path) {
            let alert = NSAlert()
            alert.messageText = "abra needs its engine"
            alert.informativeText = """
            The transcription engine wasn't found on this Mac.

            Easiest fix — install via Homebrew (sets up everything):
                brew install ramsrib/tap/abra

            Or set it up manually:
                git clone https://github.com/ramsrib/abra ~/.abra/engine
                cd ~/.abra/engine && uv sync
            """
            alert.addButton(withTitle: "Open Setup Guide")
            alert.addButton(withTitle: "Quit")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "https://github.com/ramsrib/abra#install")!)
            }
            exit(1)
        }

        store.engineStateLabel = "Loading model…"
        engineClient.onReady = { [self] _ in
            engineGeneration += 1
            learningPollInFlight = false
            drainLearningWaiters(ok: false)
            store.engineReady = true
            store.errorMessage = nil
            store.engineStateLabel = "Ready"
            if !handsFreeActive && wakeState == .off && !recording {
                restoreRestingIcon()
            }
            refreshAll()
            startLearningIdleTimer()
        }
        engineClient.onRestarting = { [self] in
            engineGeneration += 1
            learningPollInFlight = false
            drainLearningWaiters(ok: false)
            cancelManualRefresh()
            store.engineReady = false
            store.engineStateLabel = "Restarting engine…"
            stopStreamTimer()
            stopLearningPolling()
            currentStreamId = nil
            work.async { [self] in activeStreamId = nil }
            if !handsFreeActive && wakeState == .off {
                setIcon("hourglass", help: "abra: engine restarting…")
            }
        }
        engineClient.onGaveUp = { [self] in
            engineGeneration += 1
            learningPollInFlight = false
            drainLearningWaiters(ok: false)
            cancelManualRefresh()
            stopLearningPolling()
            store.engineReady = false
            fail("engine keeps crashing — see ~/Library/Logs/abra-shell.log")
        }
        engineClient.start()

        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async { self.finishSetup() }
        }
    }

    // MARK: Popover & UI wiring

    private func syncPopoverContentSize() {
        let fit = popoverHost.sizeThatFits(in: NSSize(width: 280, height: CGFloat.greatestFiniteMagnitude))
        if fit.width > 0 && fit.height > 0 {
            popover.contentSize = fit
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            pendingActivateMainWindow = false
            refreshQuick()
            syncPopoverContentSize()
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .maxY)
            if !recording {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func popoverWillShow(_ notification: Notification) {
        refreshQuick()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let pane = pendingOpenPane else { return }
        pendingOpenPane = nil
        openMainWindowAndActivate(pane: pane)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard pendingActivateMainWindow && !popover.isShown else { return }
        pendingActivateMainWindow = false
        mainWindow.focusIfVisible()
    }

    private func openMainWindowAndActivate(pane: Pane) {
        pendingActivateMainWindow = true
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        mainWindow.show(pane: pane)
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        DispatchQueue.main.async { [self] in
            guard pendingActivateMainWindow && !popover.isShown else { return }
            NSApp.activate()
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            mainWindow.focusIfVisible()
            if NSApp.isActive {
                pendingActivateMainWindow = false
            }
        }
    }

    private func syncActivationPolicy(activate: Bool = false) {
        let anyWindowOpen = mainWindow.isVisible
        let target: NSApplication.ActivationPolicy = anyWindowOpen ? .regular : .accessory
        if NSApp.activationPolicy() != target {
            NSApp.setActivationPolicy(target)
        }
        if activate && anyWindowOpen {
            NSApp.activate()
            NSRunningApplication.current.activate(options: [.activateAllWindows])
        }
    }

    private func wireStoreCallbacks() {
        mainWindow.onVisibilityChanged = { [self] in
            if !mainWindow.isVisible {
                pendingActivateMainWindow = false
            }
            syncActivationPolicy()
        }
        hotkey.hotkey = store.hotkey
        store.onHotkeyChanged = { [self] choice in
            hotkey.hotkey = choice
        }
        store.onHudDisabled = { [self] in
            hud.hide()
        }
        store.onRefreshAll = { [self] in
            triggerManualRefresh()
        }
        store.onOpenPane = { [self] pane in
            refreshAll()
            if popover.isShown {
                pendingOpenPane = pane
                popover.performClose(nil)
            } else {
                openMainWindowAndActivate(pane: pane)
            }
        }
        store.onLoadMoreReview = { [self] in
            guard store.engineReady, let cursor = store.reviewNextCursor else { return }
            work.async { [self] in
                let rev = engineClient.request("review_list", ["limit": 500, "before_id": cursor])
                DispatchQueue.main.async { [self] in
                    if let rev, rev["ok"] as? Bool == true {
                        let more = (rev["items"] as? [Any] ?? []).compactMap(ReviewItem.init)
                        let existing = Set(store.reviewItems.map(\.clipId))
                        store.reviewItems.append(contentsOf: more.filter { !existing.contains($0.clipId) })
                        store.reviewTotal = rev["total"] as? Int ?? store.reviewItems.count
                        store.reviewNextCursor = rev["next_cursor"] as? Int
                    }
                }
            }
        }
        store.onLoadMoreHistory = { [self] in
            guard store.engineReady, let cursor = store.recentNextCursor else { return }
            let query = historyQuery
            let gen = historyQueryGen
            work.async { [self] in
                var params: [String: Any] = ["limit": 100, "before_id": cursor]
                if !query.isEmpty { params["query"] = query }
                let rec = engineClient.request("recent_clips", params)
                DispatchQueue.main.async { [self] in
                    guard gen == historyQueryGen else { return }
                    if let rec, rec["ok"] as? Bool == true {
                        let more = (rec["clips"] as? [Any] ?? []).compactMap(RecentClipItem.init)
                        let existing = Set(store.recentClips.map(\.clipId))
                        store.recentClips.append(contentsOf: more.filter { !existing.contains($0.clipId) })
                        store.recentTotal = rec["total"] as? Int ?? store.recentClips.count
                        store.recentNextCursor = rec["next_cursor"] as? Int
                    }
                }
            }
        }
        store.onSearchHistory = { [self] query in
            historyQuery = query
            historyQueryGen += 1
            let gen = historyQueryGen
            guard store.engineReady else { return }
            work.async { [self] in
                var params: [String: Any] = ["limit": 100]
                if !query.isEmpty { params["query"] = query }
                let rec = engineClient.request("recent_clips", params)
                DispatchQueue.main.async { [self] in
                    guard gen == historyQueryGen else { return }
                    if let rec, rec["ok"] as? Bool == true {
                        store.recentClips = (rec["clips"] as? [Any] ?? []).compactMap(RecentClipItem.init)
                        store.recentTotal = rec["total"] as? Int ?? store.recentClips.count
                        store.recentNextCursor = rec["next_cursor"] as? Int
                    }
                }
            }
        }
        store.onToggleLoginItem = { [self] enable in
            do {
                if enable {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                store.launchAtLogin = SMAppService.mainApp.status == .enabled
            } catch {
                store.launchAtLogin = SMAppService.mainApp.status == .enabled
                store.showToast("Launch at login: \(error.localizedDescription)")
            }
        }
        store.onCorrectClip = { [self] clipId, text, done in
            work.async { [self] in
                let resp = engineClient.request("correct_clip", [
                    "clip_id": clipId,
                    "corrected_text": text,
                ])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Could not save correction")
                        return
                    }
                    let learned = resp["learned"] as? [[String: Any]] ?? []
                    if let first = learned.first,
                       let h = first["heard"] as? String,
                       let c = first["corrected"] as? String {
                        let extra = learned.count > 1 ? " (+\(learned.count - 1))" : ""
                        store.showToast("Learned \"\(h)\" → \"\(c)\"\(extra)")
                    } else {
                        store.showToast("Saved correction for voice adaptation")
                    }
                    if let idx = store.recentClips.firstIndex(where: { $0.clipId == clipId }) {
                        store.recentClips[idx] = store.recentClips[idx].withCorrected(text)
                    }
                    refreshAll()
                    done(nil)
                }
            }
        }
        store.onAddDictRule = { [self] heard, repl, done in
            work.async { [self] in
                let resp = engineClient.request("dictionary_add", ["from": heard, "to": repl])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Failed to add rule")
                        return
                    }
                    applyDictionaryResponse(resp)
                    done(nil)
                }
            }
        }
        store.onRemoveDictRule = { [self] heard, done in
            work.async { [self] in
                let resp = engineClient.request("dictionary_remove", ["from": heard])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Failed to remove rule")
                        return
                    }
                    applyDictionaryResponse(resp)
                    done(nil)
                }
            }
        }
        store.onDeleteMemory = { [self] id, done in
            work.async { [self] in
                let resp = engineClient.request("memory_delete", ["correction_id": id])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Failed to delete memory entry")
                        return
                    }
                    store.memoryEntries = (resp["entries"] as? [Any] ?? []).compactMap(MemoryEntry.init)
                    store.status.memoryCount = store.memoryEntries.count
                    done(nil)
                }
            }
        }
        store.onReviewDecide = { [self] clipId, decision, custom, done in
            work.async { [self] in
                var params: [String: Any] = ["clip_id": clipId, "decision": decision]
                if let custom { params["corrected_text"] = custom }
                let resp = engineClient.request("review_decide", params)
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Failed to save decision")
                        return
                    }
                    store.reviewItems.removeAll { $0.clipId == clipId }
                    let remaining = resp["remaining_flagged"] as? Int ?? store.reviewItems.count
                    store.status.flaggedCount = remaining
                    store.reviewTotal = remaining
                    if let memCount = resp["memory_count"] as? Int {
                        store.status.memoryCount = memCount
                    }
                    store.reviewedThisSession += 1
                    let verb: String
                    switch decision {
                    case "approve": verb = "Approved"
                    case "edit": verb = "Saved edit"
                    default: verb = "Rejected"
                    }
                    let rev = resp["reviewed_at"] as? String ?? ""
                    store.setReviewUndo(ReviewSessionUndo(clipId: clipId, reviewedAt: rev, actionLabel: verb))
                    refreshQuick()
                    done(nil)
                }
            }
        }
        store.onReviewDecideBatch = { [self] decisions, done in
            work.async { [self] in
                let resp = engineClient.request("review_decide_batch", ["decisions": decisions])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        refreshLibrary()
                        done(resp?["error"] as? String ?? "Batch decision failed", [], [])
                        return
                    }
                    let results = resp["results"] as? [[String: Any]] ?? []
                    let succeededIds = Set(results.compactMap { r -> Int? in
                        (r["ok"] as? Bool == true) ? (r["clip_id"] as? Int) : nil
                    })
                    let failedIds = Set(results.compactMap { r -> Int? in
                        (r["ok"] as? Bool == false) ? (r["clip_id"] as? Int) : nil
                    })
                    store.reviewItems.removeAll { succeededIds.contains($0.clipId) }
                    let remaining = resp["remaining_flagged"] as? Int ?? store.reviewItems.count
                    store.status.flaggedCount = remaining
                    store.reviewTotal = remaining
                    if let memCount = resp["memory_count"] as? Int {
                        store.status.memoryCount = memCount
                    }
                    store.reviewedThisSession += succeededIds.count
                    store.setReviewUndo(nil)
                    refreshLibrary()
                    done(nil, succeededIds, failedIds)
                }
            }
        }
        store.onReviewUndo = { [self] clipId, reviewedAt, done in
            work.async { [self] in
                var params: [String: Any] = ["clip_id": clipId]
                if !reviewedAt.isEmpty { params["expected_reviewed_at"] = reviewedAt }
                let resp = engineClient.request("review_undo", params)
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Could not undo review decision")
                        return
                    }
                    store.setReviewUndo(nil)
                    store.reviewedThisSession = max(0, store.reviewedThisSession - 1)
                    if let remaining = resp["remaining_flagged"] as? Int {
                        store.status.flaggedCount = remaining
                        store.reviewTotal = remaining
                    }
                    if let memCount = resp["memory_count"] as? Int {
                        store.status.memoryCount = memCount
                    }
                    refreshLibrary()
                    done(nil)
                }
            }
        }
        store.onSaveConfig = { [self] updates, restartAfter, done in
            work.async { [self] in
                let resp = engineClient.request("config_set", ["updates": updates])
                DispatchQueue.main.async { [self] in
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Failed to save config")
                        return
                    }
                    if let cfg = resp["config"] as? [String: Any] {
                        store.configLoaded = true
                        store.config = EngineConfigInfo(cfg)
                    }
                    done(nil)
                    if restartAfter {
                        engineClient.restart()
                    }
                }
            }
        }
        store.onRollbackAdapter = { [self] done in
            let gen = engineGeneration
            work.async { [self] in
                let resp = engineClient.request("adapter_rollback")
                DispatchQueue.main.async { [self] in
                    guard gen == engineGeneration else { return }
                    if let resp, resp["ok"] as? Bool == true {
                        let active = resp["active_adapter"] as? String ?? ""
                        let reloaded = resp["reloaded"] as? Bool ?? false
                        refreshQuick()
                        refreshConfig()
                        if reloaded {
                            done(active.isEmpty ? "Reverted to base voice model" : "Restored previous voice model")
                        } else {
                            done(active.isEmpty
                                 ? "Cleared saved custom voice model"
                                 : "Updated saved voice model (enable or restart to apply)")
                        }
                    } else {
                        done(resp?["error"] as? String ?? "Rollback failed")
                    }
                }
            }
        }
        store.onRunTeacherNow = { [self] done in
            guard store.engineReady else {
                done("Engine is not ready yet")
                return
            }
            let gen = engineGeneration
            work.async { [self] in
                let resp = engineClient.request("learning_run_teacher")
                DispatchQueue.main.async { [self] in
                    guard gen == engineGeneration, store.engineReady else { return }
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Could not start review pass")
                        return
                    }
                    let started = resp["started"] as? Bool ?? false
                    if let lrn = resp["learning"] as? [String: Any] {
                        applyLearningStatus(LearningStatusInfo(lrn))
                    }
                    if started || store.learning.teacherRunning {
                        ensureFastLearningPoll()
                        done(nil)
                    } else {
                        done("Review pass could not start right now")
                    }
                }
            }
        }
        store.onRunFinetuneNow = { [self] done in
            guard store.engineReady else {
                done("Engine is not ready yet")
                return
            }
            let gen = engineGeneration
            work.async { [self] in
                let resp = engineClient.request("learning_run_finetune")
                DispatchQueue.main.async { [self] in
                    guard gen == engineGeneration, store.engineReady else { return }
                    guard let resp, resp["ok"] as? Bool == true else {
                        done(resp?["error"] as? String ?? "Could not start voice adaptation")
                        return
                    }
                    let started = resp["started"] as? Bool ?? false
                    if let lrn = resp["learning"] as? [String: Any] {
                        applyLearningStatus(LearningStatusInfo(lrn))
                    }
                    if started || store.learning.finetuneRunning {
                        ensureFastLearningPoll()
                        done(nil)
                    } else {
                        done("Voice adaptation is already running or unavailable")
                    }
                }
            }
        }
        store.onRestartEngine = { [self] in
            engineClient.restart()
        }
        store.onQuit = { [self] in
            quit()
        }
    }

    // MARK: Engine data refresh (never blocks main)

    private func refreshQuick(completion: ((Bool) -> Void)? = nil) {
        guard store.engineReady else {
            completion?(false)
            return
        }
        let gen = historyQueryGen
        let engGen = engineGeneration
        refreshLearning()
        work.async { [self] in
            let st = engineClient.request("status")
            let rec = engineClient.request("recent_clips", ["limit": 5])
            let stOk = st?["ok"] as? Bool == true
            let recOk = rec?["ok"] as? Bool == true
            DispatchQueue.main.async { [self] in
                guard engGen == engineGeneration, store.engineReady else {
                    completion?(false)
                    return
                }
                if let st, stOk {
                    store.status = EngineStatusInfo(st)
                }
                if let rec, recOk {
                    let latest = (rec["clips"] as? [Any] ?? []).compactMap(RecentClipItem.init)
                    if let first = latest.first {
                        store.latestClip = first
                    }
                    // Only merge into History list when no search filter is active.
                    if historyQuery.isEmpty && gen == historyQueryGen {
                        if store.recentClips.count <= 5 {
                            store.recentClips = latest
                        } else if let first = latest.first, store.recentClips.first?.clipId != first.clipId {
                            let existing = Set(store.recentClips.map(\.clipId))
                            let fresh = latest.filter { !existing.contains($0.clipId) }
                            store.recentClips.insert(contentsOf: fresh, at: 0)
                        }
                        if let total = rec["total"] as? Int {
                            store.recentTotal = total
                        }
                    }
                }
                completion?(stOk && recOk)
            }
        }
    }

    private func refreshLibrary(completion: ((Bool) -> Void)? = nil) {
        guard store.engineReady else {
            completion?(false)
            return
        }
        let query = historyQuery
        let gen = historyQueryGen
        let engGen = engineGeneration
        work.async { [self] in
            var recParams: [String: Any] = ["limit": 100]
            if !query.isEmpty { recParams["query"] = query }
            let rec = engineClient.request("recent_clips", recParams)
            let dict = engineClient.request("dictionary")
            let mem = engineClient.request("memory_list")
            let rev = engineClient.request("review_list", ["limit": 1000])
            let allOk = (rec?["ok"] as? Bool == true)
                && (dict?["ok"] as? Bool == true)
                && (mem?["ok"] as? Bool == true)
                && (rev?["ok"] as? Bool == true)
            DispatchQueue.main.async { [self] in
                guard engGen == engineGeneration, store.engineReady else {
                    completion?(false)
                    return
                }
                if let rec, rec["ok"] as? Bool == true, gen == historyQueryGen {
                    store.recentClips = (rec["clips"] as? [Any] ?? []).compactMap(RecentClipItem.init)
                    if query.isEmpty, let first = store.recentClips.first {
                        store.latestClip = first
                    }
                    store.recentTotal = rec["total"] as? Int ?? store.recentClips.count
                    store.recentNextCursor = rec["next_cursor"] as? Int
                }
                if let dict, dict["ok"] as? Bool == true {
                    applyDictionaryResponse(dict)
                }
                if let mem, mem["ok"] as? Bool == true {
                    store.memoryEntries = (mem["entries"] as? [Any] ?? []).compactMap(MemoryEntry.init)
                    store.status.memoryCount = store.memoryEntries.count
                }
                if let rev, rev["ok"] as? Bool == true {
                    store.reviewItems = (rev["items"] as? [Any] ?? []).compactMap(ReviewItem.init)
                    let total = rev["total"] as? Int ?? store.reviewItems.count
                    store.reviewTotal = total
                    store.status.flaggedCount = total
                    store.reviewNextCursor = rev["next_cursor"] as? Int
                    store.reviewProjects = (rev["projects"] as? [Any] ?? []).compactMap(ProjectCount.init)
                }
                completion?(allOk)
            }
        }
    }

    private func refreshConfig(completion: ((Bool) -> Void)? = nil) {
        guard store.engineReady else {
            completion?(false)
            return
        }
        let engGen = engineGeneration
        work.async { [self] in
            let cfg = engineClient.request("config_get")
            let ok = cfg?["ok"] as? Bool == true
            DispatchQueue.main.async { [self] in
                guard engGen == engineGeneration, store.engineReady else {
                    completion?(false)
                    return
                }
                if let cfg, ok,
                   let inner = cfg["config"] as? [String: Any] {
                    store.configLoaded = true
                    store.config = EngineConfigInfo(inner)
                }
                completion?(ok)
            }
        }
    }

    private func drainLearningWaiters(ok: Bool) {
        let waiters = learningPollWaiters
        learningPollWaiters.removeAll()
        for w in waiters { w(ok) }
    }

    private func refreshLearning(completion: ((Bool) -> Void)? = nil) {
        guard store.engineReady else {
            completion?(false)
            return
        }
        if let completion {
            learningPollWaiters.append(completion)
        }
        guard !learningPollInFlight else { return }
        learningPollInFlight = true
        let engGen = engineGeneration
        work.async { [self] in
            let resp = engineClient.request("learning_status")
            let ok = resp?["ok"] as? Bool == true
            DispatchQueue.main.async { [self] in
                // Check generation BEFORE clearing the current generation's in-flight flag
                // so a stale reply from a retired engine can never clear an active poll.
                guard engGen == engineGeneration else { return }
                learningPollInFlight = false
                guard store.engineReady else {
                    drainLearningWaiters(ok: false)
                    return
                }
                if let resp, ok,
                   let lrn = resp["learning"] as? [String: Any] {
                    applyLearningStatus(LearningStatusInfo(lrn))
                }
                drainLearningWaiters(ok: ok)
            }
        }
    }

    private func applyLearningStatus(_ info: LearningStatusInfo) {
        let teacherFinished = hasSeenLearningSnapshot && (
            (wasTeacherRunning && !info.teacherRunning)
                || info.teacherLastRunAt != lastTeacherRunAt
        )
        let finetuneFinished = hasSeenLearningSnapshot && (
            (wasFinetuneRunning && !info.finetuneRunning)
                || info.finetuneLastRunAt != lastFinetuneRunAt
        )
        let flaggedChanged = hasSeenLearningSnapshot && info.flaggedCount != lastLearningFlaggedCount
        let swapCompleted = hasSeenLearningSnapshot && info.adapterSwapSeq != lastAdapterSwapSeq

        hasSeenLearningSnapshot = true
        wasTeacherRunning = info.teacherRunning
        wasFinetuneRunning = info.finetuneRunning
        lastTeacherRunAt = info.teacherLastRunAt
        lastFinetuneRunAt = info.finetuneLastRunAt
        lastLearningFlaggedCount = info.flaggedCount
        lastAdapterSwapSeq = info.adapterSwapSeq

        store.learning = info
        store.status.flaggedCount = max(info.flaggedCount, 0)

        if info.isBusy {
            ensureFastLearningPoll()
        } else {
            learningPollTimer?.invalidate()
            learningPollTimer = nil
        }

        // Refresh each job's dependent views independently (including deferred adapter swaps).
        if teacherFinished || flaggedChanged {
            refreshLibrary()
        }
        if finetuneFinished || swapCompleted {
            refreshConfig()
            refreshStatusOnly()
        }
    }

    private func refreshStatusOnly() {
        guard store.engineReady else { return }
        let engGen = engineGeneration
        work.async { [self] in
            let st = engineClient.request("status")
            DispatchQueue.main.async { [self] in
                guard engGen == engineGeneration, store.engineReady else { return }
                if let st, st["ok"] as? Bool == true {
                    store.status = EngineStatusInfo(st)
                }
            }
        }
    }

    private func ensureFastLearningPoll() {
        guard learningPollTimer == nil else { return }
        learningPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLearning()
            }
        }
    }

    private func startLearningIdleTimer() {
        learningIdleTimer?.invalidate()
        learningIdleTimer = Timer.scheduledTimer(withTimeInterval: 300.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLearning()
            }
        }
    }

    private func stopLearningPolling() {
        learningPollTimer?.invalidate()
        learningPollTimer = nil
        learningIdleTimer?.invalidate()
        learningIdleTimer = nil
        learningPollInFlight = false
        hasSeenLearningSnapshot = false
        wasTeacherRunning = false
        wasFinetuneRunning = false
        lastTeacherRunAt = ""
        lastFinetuneRunAt = ""
        lastLearningFlaggedCount = -1
        lastAdapterSwapSeq = -1
    }

    private func cancelManualRefresh() {
        refreshClearTask?.cancel()
        refreshClearTask = nil
        store.isRefreshing = false
    }

    private func triggerManualRefresh() {
        guard store.engineReady, !store.isRefreshing else { return }
        refreshClearTask?.cancel()
        refreshClearTask = nil
        store.isRefreshing = true
        let startedAt = Date()
        let engGen = engineGeneration
        let group = DispatchGroup()
        var quickOk = false
        var libOk = false
        var cfgOk = false
        var lrnOk = false

        group.enter()
        refreshQuick { ok in
            quickOk = ok
            group.leave()
        }
        group.enter()
        refreshLibrary { ok in
            libOk = ok
            group.leave()
        }
        group.enter()
        refreshConfig { ok in
            cfgOk = ok
            group.leave()
        }
        group.enter()
        refreshLearning { ok in
            lrnOk = ok
            group.leave()
        }

        group.notify(queue: .main) { [weak self] in
            // Ignore retired-generation completions without touching current refresh state.
            guard let self, engGen == self.engineGeneration else { return }
            guard self.store.engineReady else {
                self.cancelManualRefresh()
                return
            }
            let allSucceeded = quickOk && libOk && cfgOk && lrnOk
            let elapsed = Date().timeIntervalSince(startedAt)
            let delay = max(0, 0.45 - elapsed)
            let finish = DispatchWorkItem { [weak self] in
                guard let self, engGen == self.engineGeneration else { return }
                self.refreshClearTask = nil
                self.store.isRefreshing = false
                if allSucceeded && self.store.engineReady {
                    self.store.refreshCompletedNonce += 1
                }
            }
            self.refreshClearTask = finish
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: finish)
        }
    }

    private func refreshAll() {
        refreshQuick()
        refreshLibrary()
        refreshConfig()
    }

    private func applyDictionaryResponse(_ resp: [String: Any]) {
        store.dictRules = (resp["rules"] as? [Any] ?? []).compactMap(DictRule.init)
        if let path = resp["path"] as? String {
            store.dictPath = path
        }
    }

    // MARK: Setup & CoreAudio watchdog

    private func finishSetup() {
        if ProcessInfo.processInfo.environment["ABRA_NO_HOTKEY"] == "1" {
            slog("ABRA_NO_HOTKEY=1 — hotkey and mic off, UI only")
            return
        }
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)

        audio.onUnavailable = { [self] msg in fail(msg) }
        audio.onWedged = { [self] what in
            slog("audio: \(what) hung >\(Int(AudioCapture.wedgeTimeout))s — CoreAudio wedged")
            relaunchForAudio()
        }
        audio.start { [self] error in
            if let error {
                fail("mic unavailable: \(error.localizedDescription)")
                return
            }
            audioReady = true
            startHotkey()
            registerSleepWakeObservers()
            scheduleResumeWakeStandbyIfNeeded(delay: 0.1)
        }
    }

    private func relaunchForAudio() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", Date().timeIntervalSince(launchedAt) > 60 else {
            fail("audio stuck — quit and relaunch abra")
            return
        }
        slog("audio: relaunching \(bundle.path)")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", bundle.path]
        do { try p.run() } catch {
            slog("audio: relaunch helper failed: \(error.localizedDescription)")
            fail("audio stuck — quit and relaunch abra")
            return
        }
        engineClient.stop()
        _exit(0)
    }

    // MARK: Push-to-talk capture + streaming

    private func startHotkey() {
        guard hotkey.start() else {
            fail("event tap refused — grant Input Monitoring, then relaunch")
            return
        }
        hotkey.doubleTapEnabled = store.handsFreeEnabled
        syncHotkeyContinuousFlag()
        hotkey.onExternalKeyDown = { [self] in
            userInputGen += 1
            activePolishAbortGuard?.abort()
            lastPasteBuffer.clear()
        }
        if mouseClickMonitor == nil {
            mouseClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.userInputGen += 1
                    self?.activePolishAbortGuard?.abort()
                    self?.lastPasteBuffer.clear()
                }
            }
        }
        if appActivateObserver == nil {
            appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.activePolishAbortGuard?.abort()
                }
            }
        }
        hotkey.onHandsFreeStopTap = { [self] in
            if handsFreeActive {
                stopHandsFree(flush: true, reason: "Hands-free off")
            } else if wakeState == .engaged {
                returnToWakeStandby(flush: true, announce: true)
            }
        }
        hotkey.onPress = { [self] in
            guard !handsFreeActive, wakeState != .engaged else { return }
            let canFastDictate = store.reflexMode == .fast && activeTinyAsrLanguage() != nil
            guard store.engineReady || canFastDictate else { return }
            suspendWakeForForegroundCapture()
            stopStreamTimer()
            stopReflexTimer()
            captureId += 1
            foregroundCaptureGen += 1
            polishGen += 1
            activePolishAbortGuard?.abort()
            let id = captureId
            let startedAt = Date().timeIntervalSince1970
            captureStarted = startedAt
            currentStreamId = nil
            recording = true
            captureFailed = false
            startTonePlayed = false
            setIcon("mic.fill", help: "abra: recording")
            audio.arm { [self] live in
                guard id == captureId else { return }
                guard live else {
                    captureFailed = true
                    recording = false
                    fail("mic failed to start — see ~/Library/Logs/abra-shell.log")
                    scheduleResumeWakeStandbyIfNeeded(delay: 1.0)
                    return
                }
                guard recording else { return }
                if store.engineReady && store.streamingEnabled && store.reflexMode != .fast {
                    beginStream(id: id, started: startedAt)
                }
                if let lang = activeTinyAsrLanguage(), store.reflexMode != .accurate {
                    beginReflexStream(id: id, language: lang)
                }
                // Delay start tone & HUD past 120ms so hotkey combos stay completely silent/invisible.
                let cue = DispatchWorkItem { [self] in
                    guard id == captureId, recording else { return }
                    startTonePlayed = true
                    if store.soundsEnabled {
                        playTone("record-start.wav")
                    }
                    hud.showRecording { [audio = self.audio] in
                        audio.currentLevel()
                    }
                }
                pendingStartTone = cue
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: cue)
            }
        }
        hotkey.onCombo = { [self] in
            guard recording || captureFailed else { return }
            recording = false
            captureFailed = false
            pendingStartTone?.cancel()
            pendingStartTone = nil
            stopStreamTimer()
            stopReflexTimer()
            if let tok = activeReflexToken {
                activeReflexToken = nil
                tinyAsr.cancelSession(sessionToken: tok)
            }
            hud.hide()
            let sid = currentStreamId
            currentStreamId = nil
            audio.cancelCapture()
            if let sid {
                work.async { [self] in
                    if activeStreamId == sid {
                        activeStreamId = nil
                        _ = engineClient.streamAbort(streamId: sid)
                    }
                }
            }
            restoreRestingIcon()
            scheduleResumeWakeStandbyIfNeeded()
        }
        hotkey.onRelease = { [self] in
            let armed = recording || captureFailed
            recording = false
            guard armed else { return }
            pendingStartTone?.cancel()
            pendingStartTone = nil
            stopStreamTimer()
            stopReflexTimer()
            if startTonePlayed && store.soundsEnabled {
                playTone("record-stop.wav")
            }
            let started = captureStarted
            let ended = Date().timeIntervalSince1970
            let id = captureId
            let sid = currentStreamId
            currentStreamId = nil
            let reflexTok = activeReflexToken
            activeReflexToken = nil
            audio.disarm(minSeconds: 0.4) { [self] remaining, all, tooShort in
                if tooShort {
                    if let tok = reflexTok {
                        tinyAsr.cancelSession(sessionToken: tok)
                    }
                    if isCurrent(id) && !handsFreeActive {
                        hud.hide()
                    }
                    if let sid {
                        work.async { [self] in
                            if activeStreamId == sid {
                                activeStreamId = nil
                                _ = engineClient.streamAbort(streamId: sid)
                            }
                        }
                    }
                    if isCurrent(id), !handsFreeActive {
                        if !captureFailed {
                            restoreRestingIcon(statusNote: "abra: ready (clip too short)")
                        }
                        scheduleResumeWakeStandbyIfNeeded()
                    }
                    return
                }
                let canFastDictate = store.reflexMode == .fast && activeTinyAsrLanguage() != nil
                guard store.engineReady || canFastDictate else {
                    if let tok = reflexTok {
                        tinyAsr.cancelSession(sessionToken: tok)
                    }
                    if isCurrent(id) {
                        hud.hide()
                        scheduleResumeWakeStandbyIfNeeded()
                    }
                    return
                }
                finishCapture(streamId: sid, reflexToken: reflexTok, remaining: remaining, all: all,
                              started: started, ended: ended, id: id)
            }
        }
        hotkey.onDoubleTap = { [self] in
            guard store.handsFreeEnabled, !handsFreeActive else { return }
            suspendWakeForForegroundCapture()
            startHandsFree()
        }
    }

    private func isCurrent(_ id: Int) -> Bool { id == captureId && !recording }

    private func beginStream(id: Int, started: TimeInterval) {
        let sid = "s-\(id)-\(UUID().uuidString.prefix(8))"
        currentStreamId = sid
        work.async { [self] in
            let resp = engineClient.streamStart(streamId: sid, started: started)
            activeStreamId = (resp?["ok"] as? Bool == true) ? sid : nil
        }
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + 0.45, repeating: 0.45, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, self.activeStreamId == sid else { return }
            let chunk = self.audio.drainNewSamples()
            guard !chunk.isEmpty else { return }
            let resp = self.engineClient.streamChunk(streamId: sid, samples: chunk)
            if resp?["ok"] as? Bool != true {
                self.activeStreamId = nil
                _ = self.engineClient.streamAbort(streamId: sid)
            }
        }
        streamTimer = timer
        timer.resume()
    }

    private func stopStreamTimer() {
        streamTimer?.cancel()
        streamTimer = nil
    }

    private func initTinyAsr() {
        store.tinyAsrInstalled = tinyAsr.modelManager.isInstalled
        store.onDownloadTinyAsr = { [weak self] force in
            self?.downloadTinyAsrModels(forceRedownload: force)
        }
        store.onReflexModeChanged = { [weak self] mode in
            guard let self else { return }
            if mode == .accurate {
                if self.handsFreeActive {
                    self.stopHandsFree(flush: false, reason: "Hands-free off")
                }
                if self.wakeState != .off {
                    self.stopWakeStandby(reason: "Wake standby off")
                }
                self.tinyAsr.unload()
                self.store.tinyAsrLoaded = false
            } else {
                self.loadTinyAsrIfNeeded()
            }
        }
        store.onHandsFreePrefChanged = { [weak self] enabled in
            guard let self else { return }
            self.hotkey.doubleTapEnabled = enabled
            if !enabled && self.handsFreeActive {
                self.stopHandsFree(flush: false, reason: "Hands-free off")
            }
        }
        store.onToggleHandsFree = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            if self.handsFreeActive {
                self.stopHandsFree(flush: true, reason: "Hands-free off")
            } else {
                // Return focus to the previously active app when starting from the menu bar.
                if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
                    NSApp.hide(nil)
                }
                self.suspendWakeForForegroundCapture()
                self.startHandsFree()
            }
        }
        store.onWakeWordPrefChanged = { [weak self] enabled in
            guard let self else { return }
            self.wakeStartRetryCount = 0
            if enabled {
                self.scheduleResumeWakeStandbyIfNeeded(delay: 0.05, announce: true)
            } else {
                self.stopWakeStandby(reason: "Wake standby off")
            }
        }
        store.onWakeWordChanged = { [weak self] _ in
            guard let self, self.wakeState != .off else { return }
            self.wakeReloadDebounce?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.wakeState != .off, self.store.wakeWordEnabled else { return }
                self.suspendWakeForForegroundCapture()
                self.startWakeStandby(announce: false)
            }
            self.wakeReloadDebounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
        }
        store.onToggleWakeStandby = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            switch self.wakeState {
            case .off:
                if !self.store.wakeWordEnabled {
                    self.store.wakeWordEnabled = true
                } else {
                    self.startWakeStandby(announce: true)
                }
            case .standby:
                self.store.wakeWordEnabled = false
            case .engaged:
                self.returnToWakeStandby(flush: false, announce: true)
            }
        }
        store.onTestCommandHook = { [weak self] completion in
            guard let self else { return }
            let minimal = self.store.effectiveMinimalForRemoteHooks
            switch CommandHookParser.parseTarget(self.store.commandHookTarget, minimalMode: minimal) {
            case .failure(let err):
                completion(.failure(err))
            case .success(let target):
                let event = CommandHookEvent(
                    schemaVersion: 1,
                    transcript: "ping",
                    mode: "test",
                    source: "settings_test",
                    activeApp: "abra",
                    activeBundleId: Bundle.main.bundleIdentifier ?? "",
                    windowTitle: "Settings",
                    selectedText: "",
                    lastPaste: "",
                    timestamp: ISO8601DateFormatter().string(from: Date())
                )
                CommandHookRunner.run(target: target, event: event, timeoutSeconds: 8.0) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success(let resp):
                            if !resp.error.isEmpty {
                                completion(.failure(NSError(
                                    domain: "CommandHook",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: resp.error]
                                )))
                            } else {
                                completion(.success(resp.status))
                            }
                        case .failure(let err):
                            completion(.failure(err))
                        }
                    }
                }
            }
        }
        tinyAsr.modelManager.hardenExistingPermissions()
        if store.tinyAsrInstalled && store.reflexMode != .accurate {
            loadTinyAsrIfNeeded()
        }
    }

    private func activeTinyAsrLanguage() -> String? {
        guard tinyAsr.isLoaded else { return nil }
        let raw = store.configLoaded
            ? store.config.sttLanguage
            : (UserDefaults.standard.string(forKey: "last_stt_language") ?? store.config.sttLanguage)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lang = trimmed.isEmpty ? "en" : trimmed
        return tinyAsr.resolveLanguage(lang)
    }

    private func loadTinyAsrIfNeeded() {
        guard TinyASRRuntime.isCompiledIn, tinyAsr.modelManager.isInstalled else { return }
        tinyAsr.loadIfInstalled { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let ms):
                    self.store.tinyAsrLoaded = true
                    self.store.tinyAsrLoadMs = ms
                    self.store.tinyAsrError = nil
                    slog("tinyasr: loaded in \(Int(ms.rounded()))ms")
                    if !self.store.engineReady && self.store.reflexMode == .fast {
                        self.store.engineStateLabel = "Ready (Fast)"
                        self.restoreRestingIcon(statusNote: "abra: ready (Fast CPU)")
                    }
                    self.scheduleResumeWakeStandbyIfNeeded(delay: 0.1)
                case .failure(let err):
                    self.store.tinyAsrLoaded = false
                    self.store.tinyAsrError = err.localizedDescription
                    slog("tinyasr: load failed: \(err.localizedDescription)")
                }
            }
        }
    }

    private func downloadTinyAsrModels(forceRedownload: Bool = false) {
        guard !store.tinyAsrDownloading else { return }
        if forceRedownload {
            if handsFreeActive {
                stopHandsFree(flush: false, reason: "Hands-free off")
            }
            if wakeState != .off {
                stopWakeStandby(reason: nil)
            }
            tinyAsr.unload()
            store.tinyAsrLoaded = false
        }
        store.tinyAsrDownloading = true
        store.tinyAsrDownloadProgress = 0
        store.tinyAsrDownloadLabel = "Starting download…"
        store.tinyAsrError = nil
        tinyAsr.modelManager.downloadAll(
            forceRedownload: forceRedownload,
            progress: { [weak self] frac, label in
                DispatchQueue.main.async {
                    self?.store.tinyAsrDownloadProgress = frac
                    self?.store.tinyAsrDownloadLabel = label
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.store.tinyAsrDownloading = false
                    switch result {
                    case .success:
                        self.store.tinyAsrInstalled = true
                        self.store.tinyAsrDownloadProgress = 1
                        self.store.tinyAsrError = nil
                        if self.store.reflexMode == .accurate {
                            self.store.reflexMode = .dual
                        }
                        self.loadTinyAsrIfNeeded()
                        self.store.showToast("TinyASR installed — live captions ready")
                    case .failure(let err):
                        self.store.tinyAsrError = err.localizedDescription
                        slog("tinyasr: download failed: \(err.localizedDescription)")
                    }
                }
            }
        )
    }

    private func hotwordList() -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for r in store.dictRules {
            let term = r.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            if !term.isEmpty && seen.insert(term.lowercased()).inserted {
                out.append(term)
            }
        }
        return out
    }


    private func beginReflexStream(id: Int, language: String) {
        stopReflexTimer()
        let showLive = store.livePreviewEnabled
        let hotwords = hotwordList()
        let tok = tinyAsr.beginSession(language: language, hotwords: hotwords, beam: 4) { [weak self] snap in
            guard let self, self.recording, self.captureId == id, showLive else { return }
            let editing = self.store.voiceEditingEnabled
            let cleanCommitted = VoiceCommandParser.cleanStreamingPreview(snap.committed, voiceEditingEnabled: editing)
            let cleanPartial = VoiceCommandParser.cleanStreamingPreview(snap.partial, voiceEditingEnabled: editing)
            self.hud.updateLiveTranscript(committed: cleanCommitted, partial: cleanPartial)
        }
        activeReflexToken = tok

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.16, repeating: 0.16, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let chunk = self.audio.drainReflexSamples()
            guard !chunk.isEmpty else { return }
            self.tinyAsr.pushAudio(chunk, sessionToken: tok)
        }
        reflexTimer = timer
        timer.resume()
    }

    private func stopReflexTimer() {
        reflexTimer?.cancel()
        reflexTimer = nil
    }

    // MARK: Hands-free continuous dictation + voice editing

    private func startHandsFree() {
        guard !handsFreeActive else { return }
        guard let lang = activeTinyAsrLanguage() else {
            audio.cancelCapture()
            let msg = store.tinyAsrInstalled
                ? "Switch Voice mode to Dual or Fast in Settings → Models for hands-free"
                : "Download TinyASR in Settings → Models for hands-free mode"
            store.showToast(msg)
            hud.showError("TinyASR needed for hands-free")
            return
        }

        // Cancel any lingering short-tap capture from the double-tap gesture.
        pendingStartTone?.cancel()
        pendingStartTone = nil
        stopStreamTimer()
        stopReflexTimer()
        if let tok = activeReflexToken {
            activeReflexToken = nil
            tinyAsr.cancelSession(sessionToken: tok)
        }
        if let sid = currentStreamId {
            currentStreamId = nil
            work.async { [self] in
                if activeStreamId == sid {
                    activeStreamId = nil
                    _ = engineClient.streamAbort(streamId: sid)
                }
            }
        }
        recording = false
        captureId += 1
        foregroundCaptureGen += 1
        let id = captureId
        handsFreeSessionId = id
        flushingHandsFreeId = nil
        handsFreeActive = true
        hotkey.isHandsFreeActive = true
        hotkey.resetDoubleTap()
        store.handsFreeActive = true
        setIcon("waveform.circle.fill", help: "abra: hands-free listening (tap \(store.hotkey.shortLabel) to stop)")

        if store.soundsEnabled {
            playTone("record-start.wav")
        }

        audio.arm { [self] live in
            guard id == captureId, handsFreeActive else { return }
            guard live else {
                stopHandsFree(flush: false, reason: "Mic failed to start")
                return
            }

            let hotwords = hotwordList()
            let tok = tinyAsr.beginSession(
                language: lang,
                hotwords: hotwords,
                beam: 4,
                onCommit: { [weak self] committedText, _ in
                    guard let self else { return }
                    guard self.captureId == id || self.flushingHandsFreeId == id else { return }
                    if self.handsFreeActive {
                        self.resetHandsFreeIdleTimer()
                        self.hud.clearLiveTranscript()
                    }
                    self.handleUtterance(committedText, source: .handsFree, applyLocalDict: true, clipId: nil, latencyTag: "Hands-free")
                },
                onUpdate: { [weak self] snap in
                    guard let self, self.handsFreeActive, self.captureId == id else { return }
                    if !snap.isEmpty {
                        self.resetHandsFreeIdleTimer()
                    }
                    guard self.store.livePreviewEnabled else { return }
                    let editing = self.store.voiceEditingEnabled
                    let cleanC = VoiceCommandParser.cleanStreamingPreview(snap.committed, voiceEditingEnabled: editing)
                    let cleanP = VoiceCommandParser.cleanStreamingPreview(snap.partial, voiceEditingEnabled: editing)
                    self.hud.updateLiveTranscript(committed: cleanC, partial: cleanP)
                }
            )
            handsFreeToken = tok
            hud.showHandsFree { [audio = self.audio] in
                audio.currentLevel()
            }
            resetHandsFreeIdleTimer()

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + 0.16, repeating: 0.16, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let chunk = self.audio.drainReflexSamples(discardBuffer: true)
                guard !chunk.isEmpty else { return }
                self.tinyAsr.pushAudio(chunk, sessionToken: tok)
            }
            reflexTimer = timer
            timer.resume()
        }
    }

    private func stopHandsFree(flush: Bool, reason: String) {
        guard handsFreeActive else { return }
        polishGen += 1
        activePolishAbortGuard?.abort()
        handsFreeActive = false
        syncHotkeyContinuousFlag()
        hotkey.resetDoubleTap()
        store.handsFreeActive = false
        handsFreeIdleTimer?.cancel()
        handsFreeIdleTimer = nil
        stopReflexTimer()
        let tok = handsFreeToken
        handsFreeToken = nil

        // Drain any remaining <160ms tail audio BEFORE cancelling capture so final words are never dropped.
        let tailAudio = flush ? audio.drainReflexSamples(discardBuffer: true) : []
        audio.cancelCapture()

        let prevSessionId = handsFreeSessionId
        captureId += 1
        let stopId = captureId

        if store.soundsEnabled {
            playTone("record-stop.wav")
        }
        restoreRestingIcon()

        if flush, let tok {
            flushingHandsFreeId = prevSessionId
            tinyAsr.finishSession(sessionToken: tok, tailSamples: tailAudio) { [weak self] tail in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.flushingHandsFreeId == prevSessionId {
                        self.flushingHandsFreeId = nil
                    }
                    if !tail.isEmpty {
                        self.handleUtterance(tail, source: .handsFree, applyLocalDict: true, clipId: nil, latencyTag: "Hands-free")
                    }
                    if self.captureId == stopId && !self.recording && !self.handsFreeActive {
                        self.hud.showAction(icon: "stop.circle.fill", label: reason, returnToHandsFree: false)
                        self.scheduleResumeWakeStandbyIfNeeded()
                    }
                }
            }
        } else {
            flushingHandsFreeId = nil
            if let tok {
                tinyAsr.cancelSession(sessionToken: tok)
            }
            hud.showAction(icon: "stop.circle.fill", label: reason, returnToHandsFree: false)
            scheduleResumeWakeStandbyIfNeeded()
        }
    }

    private func resetHandsFreeIdleTimer() {
        handsFreeIdleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.handsFreeActive else { return }
            self.stopHandsFree(flush: false, reason: "Hands-free paused")
        }
        handsFreeIdleTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: item)
    }

    // MARK: Always-on wake standby & engaged follow-up window (Layer 3)

    private func syncHotkeyContinuousFlag() {
        hotkey.isHandsFreeActive = (handsFreeActive || wakeState == .engaged)
    }

    private func restoreRestingIcon(statusNote: String? = nil) {
        if handsFreeActive {
            setIcon("waveform.circle.fill", help: "abra: hands-free listening (tap \(store.hotkey.shortLabel) to stop)")
        } else if wakeState == .engaged {
            setIcon("waveform.circle.fill", help: "abra: awake — listening (say \"go to sleep\" or tap \(store.hotkey.shortLabel))")
        } else if wakeState == .standby {
            setIcon("ear", help: "abra: wake standby — say \"Hey \(store.effectiveWakeWord)\"")
        } else {
            setIcon("mic", help: statusNote ?? "abra: ready")
        }
    }

    private func wakeHotwordList() -> [String] {
        let w = store.effectiveWakeWord
        var out = [w, "Hey \(w)"]
        var seen = Set(out.map { $0.lowercased() })
        for term in hotwordList() {
            if seen.insert(term.lowercased()).inserted {
                out.append(term)
            }
        }
        return out
    }


    private func registerSleepWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        if sleepObserver == nil {
            sleepObserver = nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wakePausedBySystemSleep = true
                    self.wakeResumeWork?.cancel()
                    self.wakeResumeWork = nil
                    if self.handsFreeActive {
                        self.stopHandsFree(flush: false, reason: "Hands-free paused")
                    }
                    if self.recording || self.captureFailed {
                        self.hotkey.onCombo?()
                    }
                    if self.wakeState != .off {
                        self.suspendWakeForForegroundCapture()
                    }
                    self.audio.cancelCapture()
                    self.restoreRestingIcon()
                }
            }
        }
        if wakeObserver == nil {
            wakeObserver = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wakePausedBySystemSleep = false
                    self.wakeStartRetryCount = 0
                    self.scheduleResumeWakeStandbyIfNeeded(delay: 1.0)
                }
            }
        }
    }

    private func cancelWakeBareEngageTimer() {
        wakeBareEngageTimer?.cancel()
        wakeBareEngageTimer = nil
        wakeBareEngageIsFast = false
    }

    private func suspendWakeForForegroundCapture() {
        wakeResumeWork?.cancel()
        wakeResumeWork = nil
        wakeFollowUpTimer?.cancel()
        wakeFollowUpTimer = nil
        cancelWakeBareEngageTimer()
        wakeReloadDebounce?.cancel()
        wakeReloadDebounce = nil
        flushingWakeToken = nil
        suppressNextEngagedWakeChime = false
        guard wakeState != .off else { return }
        wakeState = .off
        store.wakeState = .off
        wakePreviewShowing = false
        slog("wake: standby stopped")
        syncHotkeyContinuousFlag()
        stopReflexTimer()
        if let tok = wakeToken {
            wakeToken = nil
            tinyAsr.cancelSession(sessionToken: tok)
        }
        if case .wakeEngaged = store.hudPhase {
            hud.hide()
        }
    }

    private func scheduleResumeWakeStandbyIfNeeded(delay: TimeInterval = 0.25, announce: Bool = false) {
        wakeResumeWork?.cancel()
        wakeResumeWork = nil
        guard store.wakeWordEnabled,
              audioReady,
              !handsFreeActive,
              !recording,
              processingCaptureId == nil,
              wakeState == .off,
              !wakePausedBySystemSleep,
              activeTinyAsrLanguage() != nil else {
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wakeResumeWork = nil
            guard self.store.wakeWordEnabled,
                  self.audioReady,
                  !self.handsFreeActive,
                  !self.recording,
                  self.processingCaptureId == nil,
                  self.wakeState == .off,
                  !self.wakePausedBySystemSleep else {
                return
            }
            self.startWakeStandby(announce: announce)
        }
        wakeResumeWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startWakeStandby(announce: Bool) {
        guard audioReady, !handsFreeActive, !recording, processingCaptureId == nil, wakeState == .off else { return }
        guard let lang = activeTinyAsrLanguage() else {
            audio.cancelCapture()
            let msg = store.tinyAsrInstalled
                ? "Switch Voice mode to Dual or Fast in Settings → Models for wake standby"
                : "Download TinyASR in Settings → Models for always-on wake word"
            store.showToast(msg)
            return
        }

        wakeResumeWork?.cancel()
        wakeResumeWork = nil
        wakeFollowUpTimer?.cancel()
        wakeFollowUpTimer = nil
        cancelWakeBareEngageTimer()
        flushingWakeToken = nil
        suppressNextEngagedWakeChime = false
        stopReflexTimer()
        if let tok = wakeToken {
            wakeToken = nil
            tinyAsr.cancelSession(sessionToken: tok)
        }

        captureId += 1
        let id = captureId
        captureFailed = false
        wakeSessionId = id
        wakeState = .standby
        store.wakeState = .standby
        wakePreviewShowing = false
        syncHotkeyContinuousFlag()
        restoreRestingIcon()
        slog("wake: standby started (lang=\(lang))")

        if announce {
            hud.showAction(icon: "ear", label: "Wake standby · \"Hey \(store.effectiveWakeWord)\"", returnToHandsFree: false)
        }

        audio.arm { [self] live in
            guard id == captureId, wakeState != .off else { return }
            guard live else {
                if store.wakeWordEnabled && !wakePausedBySystemSleep && wakeStartRetryCount < 3 {
                    wakeStartRetryCount += 1
                    let backoff = 1.5 * Double(wakeStartRetryCount)
                    slog("wake: mic start failed (attempt \(wakeStartRetryCount)/3), retrying in \(backoff)s")
                    stopWakeStandby(reason: nil)
                    scheduleResumeWakeStandbyIfNeeded(delay: backoff, announce: false)
                } else {
                    wakeStartRetryCount = 0
                    stopWakeStandby(reason: "Mic failed to start")
                }
                return
            }
            wakeStartRetryCount = 0
            startWakeTinyAsrSession(sessionId: id, language: lang)
        }
    }

    private func startWakeTinyAsrSession(sessionId id: Int, language lang: String) {
        guard captureId == id, wakeState != .off else { return }
        stopReflexTimer()
        if let prevTok = wakeToken {
            wakeToken = nil
            tinyAsr.cancelSession(sessionToken: prevTok)
        }
        final class TokenBox: @unchecked Sendable { var token: Int = 0 }
        let box = TokenBox()
        let hotwords = wakeHotwordList()
        let tok = tinyAsr.beginSession(
            language: lang,
            hotwords: hotwords,
            beam: 4,
            onCommit: { [weak self] committedText, _ in
                guard let self else { return }
                if self.flushingWakeToken == box.token {
                    self.handleEngagedUtterance(committedText, fromFlush: true)
                    return
                }
                guard self.captureId == id, self.wakeState != .off, self.wakeToken == box.token else { return }
                self.handleWakeCommit(committedText, sessionId: id)
            },
            onUpdate: { [weak self] snap in
                guard let self, self.captureId == id, self.wakeState != .off, self.wakeToken == box.token else { return }
                self.handleWakeUpdate(snap, sessionId: id)
            }
        )
        box.token = tok
        wakeToken = tok

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.16, repeating: 0.16, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let chunk = self.audio.drainReflexSamples(discardBuffer: true)
            guard !chunk.isEmpty else { return }
            self.tinyAsr.pushAudio(chunk, sessionToken: tok)
        }
        reflexTimer = timer
        timer.resume()
    }

    private func stopWakeStandby(reason: String?) {
        polishGen += 1
        activePolishAbortGuard?.abort()
        wakeResumeWork?.cancel()
        wakeResumeWork = nil
        wakeFollowUpTimer?.cancel()
        wakeFollowUpTimer = nil
        cancelWakeBareEngageTimer()
        wakeReloadDebounce?.cancel()
        wakeReloadDebounce = nil
        flushingWakeToken = nil
        suppressNextEngagedWakeChime = false
        guard wakeState != .off else {
            restoreRestingIcon()
            if let reason, !handsFreeActive {
                hud.showAction(icon: "stop.circle.fill", label: reason, returnToHandsFree: false)
            } else if let reason {
                hud.showAction(icon: "stop.circle.fill", label: reason, returnToHandsFree: true)
            } else if case .wakeEngaged = store.hudPhase {
                hud.hide()
            }
            return
        }
        wakeState = .off
        store.wakeState = .off
        wakePreviewShowing = false
        slog("wake: standby stopped")
        syncHotkeyContinuousFlag()
        stopReflexTimer()
        if let tok = wakeToken {
            wakeToken = nil
            tinyAsr.cancelSession(sessionToken: tok)
        }
        audio.cancelCapture()
        captureId += 1
        restoreRestingIcon()
        if let reason {
            hud.showAction(icon: "stop.circle.fill", label: reason, returnToHandsFree: false)
        } else if case .wakeEngaged = store.hudPhase {
            hud.hide()
        }
    }

    private func enterWakeEngaged(announce: Bool) {
        guard wakeState != .off else { return }
        cancelWakeBareEngageTimer()
        let wasStandby = (wakeState == .standby)
        wakeState = .engaged
        store.wakeState = .engaged
        wakePreviewShowing = false
        slog("wake: engaged (announce=\(announce))")
        syncHotkeyContinuousFlag()
        hotkey.resetDoubleTap()
        restoreRestingIcon()
        if announce && store.soundsEnabled {
            playTone("voice-wake.wav")
        }
        if announce || wasStandby {
            hud.showWakeEngaged { [audio = self.audio] in
                audio.currentLevel()
            }
        }
        resetWakeFollowUpTimer()
    }

    private func returnToWakeStandby(flush: Bool, announce: Bool) {
        guard wakeState == .engaged else { return }
        polishGen += 1
        activePolishAbortGuard?.abort()
        wakeFollowUpTimer?.cancel()
        wakeFollowUpTimer = nil
        cancelWakeBareEngageTimer()
        suppressNextEngagedWakeChime = false
        slog("wake: returned to standby (flush=\(flush))")

        if flush, let tok = wakeToken {
            flushingWakeToken = tok
            wakeState = .off
            store.wakeState = .off
            wakePreviewShowing = false
            syncHotkeyContinuousFlag()
            stopReflexTimer()
            wakeToken = nil
            let tailAudio = audio.drainReflexSamples(discardBuffer: true)
            audio.cancelCapture()
            let stopId = captureId + 1
            captureId = stopId
            restoreRestingIcon()

            tinyAsr.finishSession(sessionToken: tok, tailSamples: tailAudio) { [weak self] tail in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.flushingWakeToken == tok {
                        self.flushingWakeToken = nil
                    }
                    if !tail.isEmpty {
                        self.handleEngagedUtterance(tail, fromFlush: true)
                    }
                    if self.captureId == stopId && !self.recording && !self.handsFreeActive {
                        if self.store.wakeWordEnabled {
                            if announce {
                                self.hud.showAction(icon: "ear", label: "Standby", returnToHandsFree: false)
                            } else {
                                self.hud.hide()
                            }
                            self.scheduleResumeWakeStandbyIfNeeded(delay: 0.15)
                        } else if case .wakeEngaged = self.store.hudPhase {
                            self.hud.hide()
                        }
                    }
                }
            }
            return
        }

        // Seamless instant return to standby on the already-running TinyASR session.
        wakeState = .standby
        store.wakeState = .standby
        wakePreviewShowing = false
        syncHotkeyContinuousFlag()
        hotkey.resetDoubleTap()
        restoreRestingIcon()
        if announce {
            if store.soundsEnabled { playTone("record-stop.wav") }
            hud.showAction(icon: "ear", label: "Standby", returnToHandsFree: false)
        } else {
            hud.hide()
        }
    }

    private func tryEnterHandsFreeByVoice() {
        guard store.handsFreeEnabled else {
            hud.showAction(icon: "waveform.circle", label: "Hands-free is off in Settings", returnToHandsFree: wakeState == .engaged)
            return
        }
        suspendWakeForForegroundCapture()
        startHandsFree()
    }

    private func handleEngagedUtterance(_ text: String, fromFlush: Bool) {
        let suppressChime = suppressNextEngagedWakeChime
        suppressNextEngagedWakeChime = false
        let wakeWord = store.effectiveWakeWord
        if let control = WakeWordParser.parseEngagedControl(text, wakeWord: wakeWord) {
            switch control {
            case .sleepToStandby:
                if !fromFlush {
                    returnToWakeStandby(flush: false, announce: true)
                }
            case .disableWake:
                store.wakeWordEnabled = false
            case .enterHandsFree:
                tryEnterHandsFreeByVoice()
            case .wakeOnly:
                if !fromFlush && !suppressChime && store.soundsEnabled { playTone("voice-wake.wav") }
            case .addressed(let payload):
                handleUtterance(payload, source: .wake, applyLocalDict: true, clipId: nil, latencyTag: "Wake")
            case .ignored:
                break
            }
        } else {
            handleUtterance(text, source: .wake, applyLocalDict: true, clipId: nil, latencyTag: "Wake")
        }
    }

    private func resetWakeFollowUpTimer() {
        wakeFollowUpTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.wakeState == .engaged else { return }
            self.returnToWakeStandby(flush: false, announce: false)
        }
        wakeFollowUpTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wakeFollowUpSeconds, execute: item)
    }

    private func handleWakeUpdate(_ snap: TinyASRStreamSnapshot, sessionId: Int) {
        guard captureId == sessionId, wakeState != .off else { return }
        switch wakeState {
        case .engaged:
            if !snap.isEmpty {
                resetWakeFollowUpTimer()
            }
            guard store.livePreviewEnabled else { return }
            let editing = store.voiceEditingEnabled
            var displayC = snap.committed
            var displayP = snap.partial
            if suppressNextEngagedWakeChime {
                let combined = [displayC, displayP].filter { !$0.isEmpty }.joined(separator: " ")
                if let stripped = WakeWordParser.extractStandbyLivePreview(combined, wakeWord: store.effectiveWakeWord) {
                    displayC = ""
                    displayP = stripped
                }
            }
            let cleanC = VoiceCommandParser.cleanStreamingPreview(displayC, voiceEditingEnabled: editing)
            let cleanP = VoiceCommandParser.cleanStreamingPreview(displayP, voiceEditingEnabled: editing)
            hud.updateLiveTranscript(committed: cleanC, partial: cleanP)

        case .standby:
            let combined = [snap.committed, snap.partial]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if let preview = WakeWordParser.extractStandbyLivePreview(combined, wakeWord: store.effectiveWakeWord) {
                if preview.isEmpty {
                    // Bare wake ("Hey Abra" / "Okay Abra" / "Abra,"): TinyASR's EOU head treats
                    // greetings as open-ended (~2.9s silence timeout before commit). Once TinyASR's
                    // VAD/EOU signals a pause, engage after 0.30s and restart the TinyASR session
                    // while replaying any audio captured since that EOU so speakers who pause
                    // 0.25-0.5s before their command never lose the start of their sentence.
                    if snap.lastEouProbability != nil {
                        if !wakeBareEngageIsFast {
                            cancelWakeBareEngageTimer()
                            wakeBareEngageIsFast = true
                            let item = DispatchWorkItem { [weak self] in
                                guard let self, self.captureId == sessionId, self.wakeState == .standby else { return }
                                self.wakeBareEngageTimer = nil
                                self.wakeBareEngageIsFast = false
                                self.suppressNextEngagedWakeChime = true
                                slog("wake: engaged (bare fast-path)")
                                self.enterWakeEngaged(announce: true)
                                if let tok = self.wakeToken {
                                    self.tinyAsr.restartSessionFromLastEou(sessionToken: tok)
                                }
                            }
                            wakeBareEngageTimer = item
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: item)
                        }
                    } else if wakeBareEngageTimer == nil {
                        // Fallback when no EOU has arrived yet: engage WITHOUT restarting the
                        // session so an in-progress utterance is never cut off; suppress a
                        // duplicate chime if the later commit is a bare "Hey Abra."
                        wakeBareEngageIsFast = false
                        let item = DispatchWorkItem { [weak self] in
                            guard let self, self.captureId == sessionId, self.wakeState == .standby else { return }
                            self.wakeBareEngageTimer = nil
                            self.wakeBareEngageIsFast = false
                            self.suppressNextEngagedWakeChime = true
                            slog("wake: engaged (bare fallback)")
                            self.enterWakeEngaged(announce: true)
                        }
                        wakeBareEngageTimer = item
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
                    }
                } else {
                    // Speaker continued straight into an addressed utterance ("Hey Abra, fix the tests").
                    cancelWakeBareEngageTimer()
                }
                if store.livePreviewEnabled {
                    let clean = VoiceCommandParser.cleanStreamingPreview(preview, voiceEditingEnabled: store.voiceEditingEnabled)
                    wakePreviewShowing = true
                    hud.showWakePreview(partial: clean) { [audio = self.audio] in
                        audio.currentLevel()
                    }
                }
            } else {
                cancelWakeBareEngageTimer()
                if wakePreviewShowing {
                    wakePreviewShowing = false
                    hud.hide()
                }
            }

        case .off:
            break
        }
    }

    private func handleWakeCommit(_ committedText: String, sessionId: Int) {
        guard captureId == sessionId, wakeState != .off else { return }
        cancelWakeBareEngageTimer()
        let wakeWord = store.effectiveWakeWord

        switch wakeState {
        case .standby:
            if wakePreviewShowing {
                wakePreviewShowing = false
                hud.hide()
            }
            switch WakeWordParser.parseStandby(committedText, wakeWord: wakeWord) {
            case .ignored:
                return
            case .wakeOnly:
                enterWakeEngaged(announce: true)
            case .addressed(let payload):
                enterWakeEngaged(announce: false)
                handleUtterance(payload, source: .wake, applyLocalDict: true, clipId: nil, latencyTag: "Wake")
            case .enterHandsFree:
                tryEnterHandsFreeByVoice()
            case .sleepToStandby:
                return
            case .disableWake:
                store.wakeWordEnabled = false
            }

        case .engaged:
            resetWakeFollowUpTimer()
            hud.clearLiveTranscript()
            handleEngagedUtterance(committedText, fromFlush: false)

        case .off:
            break
        }
    }

    /// Execute a finalized utterance through VoiceCommandParser (voice editing,
    /// hands-free commands, app-aware undo), optional Layer 4 Command Hook,
    /// or clean paste with Last-Utterance tracking.
    private func handleUtterance(
        _ rawText: String,
        source: UtteranceSource,
        applyLocalDict: Bool,
        clipId: Int?,
        latencyTag: String
    ) {
        // Queue utterances arriving while an in-place turn polish is deleting, pasting,
        // or draining queued actions so clipboard pastes never overwrite each other.
        if polishReplacing || polishDraining {
            deferredPostPolishActions.append { [self] in
                handleUtterance(rawText, source: source, applyLocalDict: applyLocalDict, clipId: clipId, latencyTag: latencyTag)
            }
            return
        }
        let handsFree = (source == .handsFree || source == .wake)
        let action = VoiceCommandParser.parse(
            rawText,
            handsFree: handsFree,
            voiceEditingEnabled: store.voiceEditingEnabled
        )
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let abraFrontmost = (frontBundle == Bundle.main.bundleIdentifier)

        switch action {
        case .stopHandsFree:
            if handsFreeActive {
                stopHandsFree(flush: false, reason: "Hands-free off")
            } else if wakeState == .engaged {
                returnToWakeStandby(flush: false, announce: true)
            }

        case .scratchCurrent:
            polishGen += 1
            activePolishAbortGuard?.abort()
            if let clipId {
                work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
            }
            if store.soundsEnabled { playTone("voice-undo.wav") }
            if !handsFree { setIcon("mic", help: "abra: scratched") }
            hud.showAction(icon: "arrow.uturn.backward", label: "Scratched", returnToHandsFree: handsFree)

        case .undoLastPaste:
            if let clipId {
                work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
            }
            guard !abraFrontmost, let rec = lastPasteBuffer.peekUndoable(forApp: frontBundle) else {
                if !handsFree { setIcon("mic", help: "abra: nothing to undo") }
                hud.showAction(icon: "arrow.uturn.backward", label: "Nothing to undo", returnToHandsFree: handsFree)
                return
            }
            switch undoPastedUtterance(rec) {
            case .tooLongForTerminal:
                if !handsFree { setIcon("mic", help: "abra: too long to undo") }
                hud.showAction(icon: "exclamationmark.triangle", label: "Too long to undo", returnToHandsFree: handsFree)
            case .ok:
                _ = lastPasteBuffer.popUndoable(forApp: frontBundle)
                if let undoneClipId = rec.clipId {
                    work.async { [self] in _ = engineClient.pasteCancel(clipId: undoneClipId) }
                }
                if store.soundsEnabled { playTone("voice-undo.wav") }
                if !handsFree { setIcon("mic", help: "abra: undid last paste") }
                hud.showAction(icon: "arrow.uturn.backward", label: "Undid last paste", returnToHandsFree: handsFree)
            }

        case .undoAndPaste(let replacement):
            if let clipId {
                work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
            }
            let cleaned = applyLocalDict ? applyLocalDictionaryRules(replacement, rules: store.dictRules) : replacement
            guard !abraFrontmost else {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(cleaned, forType: .string)
                if !handsFree { setIcon("mic", help: "abra: copied") }
                hud.showAction(icon: "doc.on.doc", label: "Copied", returnToHandsFree: handsFree)
                return
            }
            var pasteDelayMs = 0
            if let rec = lastPasteBuffer.peekUndoable(forApp: frontBundle) {
                switch undoPastedUtterance(rec) {
                case .tooLongForTerminal:
                    if !cleaned.isEmpty {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(cleaned, forType: .string)
                    }
                    if !handsFree { setIcon("mic", help: "abra: copied (too long to undo)") }
                    hud.showAction(icon: "doc.on.doc", label: "Copied — too long to undo", returnToHandsFree: handsFree)
                    return
                case .ok(_, let estMs):
                    _ = lastPasteBuffer.popUndoable(forApp: frontBundle)
                    if let undoneClipId = rec.clipId {
                        work.async { [self] in _ = engineClient.pasteCancel(clipId: undoneClipId) }
                    }
                    pasteDelayMs = estMs
                }
            }
            let performPaste: @MainActor @Sendable () -> Void = { [self] in
                guard !cleaned.isEmpty else { return }
                let toPaste = (handsFree && lastPasteBuffer.needsLeadingSpace(forApp: frontBundle))
                    ? (" " + cleaned)
                    : cleaned
                pasteAtCursor(toPaste)
                lastPasteBuffer.record(text: toPaste, appBundleId: frontBundle, clipId: nil)
                if store.soundsEnabled { playTone("voice-commit.wav") }
                if !handsFree { setIcon("mic", help: "abra: replaced — \(cleaned)") }
                hud.showAction(icon: "arrow.uturn.backward", label: "Replaced", returnToHandsFree: handsFree)
            }
            if pasteDelayMs > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(pasteDelayMs)) {
                    performPaste()
                }
            } else {
                performPaste()
            }

        case .polishTurn(let sendAfter):
            if let clipId {
                work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
            }
            dispatchPolishTurn(sendAfter: sendAfter, source: source, frontBundle: frontBundle)

        case .keystroke(let key):
            guard !abraFrontmost else { return }
            sendVoiceKeyAction(key)
            switch key {
            case .enter:
                lastPasteBuffer.clear()
            case .newline:
                lastPasteBuffer.recordNewline(count: 1, appBundleId: frontBundle)
            case .paragraph:
                lastPasteBuffer.recordNewline(count: 2, appBundleId: frontBundle)
            }
            if store.soundsEnabled { playTone("voice-commit.wav") }
            hud.showAction(icon: "return", label: key.feedbackLabel, returnToHandsFree: handsFree)

        case .paste(let parsedText):
            let wasRewrittenByVoiceEdit = (parsedText != rawText.trimmingCharacters(in: .whitespacesAndNewlines))
            let text = applyLocalDict ? applyLocalDictionaryRules(parsedText, rules: store.dictRules) : parsedText
            guard !text.isEmpty else {
                if !handsFree {
                    restoreRestingIcon(statusNote: "abra: ready (heard nothing)")
                    hud.hide()
                }
                return
            }

            // Layer 4: route explicit voice commands (or wake-addressed utterances in Wake mode)
            // to the user-configured Command Hook instead of pasting.
            let targetTrimmed = store.commandHookTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            if let commandText = CommandHookParser.resolveCommandText(
                text,
                source: source,
                enabled: store.commandHookEnabled,
                routeMode: store.commandHookRouteMode,
                targetConfigured: !targetTrimmed.isEmpty
            ) {
                if let clipId {
                    work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
                }
                dispatchCommandHook(commandText, source: source, frontBundle: frontBundle)
                return
            }

            if abraFrontmost {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                if !handsFree {
                    setIcon("mic", help: "abra: copied (\(latencyTag))")
                    hud.showDone(summary: "Copied")
                    store.showToast("Copied transcript — switch app to paste")
                } else {
                    hud.showAction(icon: "doc.on.doc", label: "Copied", returnToHandsFree: true)
                }
                return
            }

            let toPaste = (handsFree && lastPasteBuffer.needsLeadingSpace(forApp: frontBundle))
                ? (" " + text)
                : text
            let trackedClipId = wasRewrittenByVoiceEdit ? nil : clipId
            pasteAtCursor(toPaste)
            lastPasteBuffer.record(text: toPaste, appBundleId: frontBundle, clipId: trackedClipId)
            if handsFree {
                if store.soundsEnabled { playTone("voice-commit.wav") }
            } else {
                setIcon("mic", help: "abra: ready (\(latencyTag)) — \(text)")
                hud.showDone(summary: "Done")
                if let clipId {
                    if wasRewrittenByVoiceEdit {
                        // Never arm EditWatcher on voice-edited text so LoRA training data stays aligned with audio.
                        work.async { [self] in _ = engineClient.pasteCancel(clipId: clipId) }
                    } else {
                        work.async { [self] in _ = engineClient.pasteConfirmed(clipId: clipId) }
                    }
                }
            }
        }
    }

    private func applyLocalDictionaryRules(_ text: String, rules: [DictRule]) -> String {
        guard !text.isEmpty, !rules.isEmpty else { return text }
        let sorted = rules.sorted { $0.heard.count > $1.heard.count }
        var out = text
        for rule in sorted {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: rule.heard) + "\\b"
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                let escapedRepl = NSRegularExpression.escapedTemplate(for: rule.replacement)
                out = rx.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: escapedRepl)
            }
        }
        return out
    }

    // MARK: Whole-thought turn polish ("polish that" / "polish and send")

    private func finishPolishReplacementAndDrain(settleMs: Int = 0) {
        activePolishAbortGuard = nil
        let beginDrain: @MainActor () -> Void = { [self] in
            polishReplacing = false
            drainNextDeferredPostPolishAction()
        }
        if settleMs > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(settleMs)) {
                beginDrain()
            }
        } else {
            beginDrain()
        }
    }

    /// Drain queued utterances & Command Hook actions one at a time with 150 ms
    /// pacing so consecutive `pasteAtCursor` calls never overwrite each other on
    /// the clipboard before the target app reads Cmd+V.
    private func drainNextDeferredPostPolishAction() {
        guard !polishReplacing else { return }
        guard !deferredPostPolishActions.isEmpty else {
            polishDraining = false
            return
        }
        polishDraining = true
        let next = deferredPostPolishActions.removeFirst()
        // Temporarily clear `polishDraining` only while executing `next` synchronously
        // so `next` runs instead of re-enqueueing itself; re-arm before pacing.
        polishDraining = false
        next()
        if polishReplacing {
            // `next` started another polish; it will resume draining when finished.
            return
        }
        if !deferredPostPolishActions.isEmpty {
            polishDraining = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [self] in
                drainNextDeferredPostPolishAction()
            }
        }
    }

    private func dispatchPolishTurn(sendAfter: Bool, source: UtteranceSource, frontBundle: String?) {
        let returnContinuous = (source == .handsFree || source == .wake)
        let abraFrontmost = (frontBundle == Bundle.main.bundleIdentifier)
        guard !abraFrontmost, let targetBundle = frontBundle, !targetBundle.isEmpty else {
            if !returnContinuous { restoreRestingIcon(statusNote: "abra: nothing to polish") }
            hud.showAction(icon: "sparkles", label: "Nothing to polish", returnToHandsFree: returnContinuous)
            return
        }
        let turn = lastPasteBuffer.snapshotTurn(forApp: targetBundle)
        let fullTurnText = turn.map(\.text).joined()
        let leadingSpace = String(fullTurnText.prefix(while: { $0 == " " }))
        let rawTurnText = fullTurnText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !turn.isEmpty, !rawTurnText.isEmpty else {
            if !returnContinuous { restoreRestingIcon(statusNote: "abra: nothing to polish") }
            hud.showAction(icon: "sparkles", label: "Nothing to polish", returnToHandsFree: returnContinuous)
            return
        }
        guard store.engineReady else {
            let msg = "Engine is still starting"
            if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(msg)") }
            hud.showError(msg, returnToHandsFree: returnContinuous)
            return
        }

        polishGen += 1
        let myPolishGen = polishGen
        let myForegroundGen = foregroundCaptureGen
        let turnIds = turn.map(\.id)

        if wakeState == .engaged {
            wakeFollowUpTimer?.cancel()
            wakeFollowUpTimer = nil
        }

        if !returnContinuous {
            setIcon("ellipsis.circle", help: "abra: polishing…")
        }
        hud.showProcessing(label: "Polishing…")

        work.async { [self] in
            let resp = engineClient.refineText(rawTurnText, style: "crisp")
            DispatchQueue.main.async { [self] in
                if wakeState == .engaged {
                    resetWakeFollowUpTimer()
                }
                guard myPolishGen == polishGen, myForegroundGen == foregroundCaptureGen else {
                    if case .processing(let lbl) = store.hudPhase, lbl == "Polishing…",
                       !recording, processingCaptureId == nil {
                        hud.hide()
                    }
                    if !returnContinuous && !recording && !handsFreeActive { restoreRestingIcon() }
                    return
                }

                guard let resp, resp["ok"] as? Bool == true else {
                    let err = resp?["error"] as? String ?? "Could not polish text"
                    slog("polish: failed — \(err)")
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(err)") }
                    hud.showError(err, returnToHandsFree: returnContinuous)
                    return
                }
                let polished = (resp["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !polished.isEmpty else {
                    if !returnContinuous { restoreRestingIcon() }
                    hud.showAction(icon: "sparkles", label: "No changes", returnToHandsFree: returnContinuous)
                    return
                }

                let liveFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let sameFocus = (liveFront == targetBundle && liveFront != Bundle.main.bundleIdentifier)
                let currentTurnIds = lastPasteBuffer.snapshotTurn(forApp: targetBundle).map(\.id)
                let bufferIntact = (currentTurnIds == turnIds)

                if !sameFocus || !bufferIntact {
                    copyToClipboard(polished)
                    if store.soundsEnabled { playTone("voice-commit.wav") }
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: polished (copied)") }
                    hud.showAction(icon: "doc.on.doc", label: "Polished · copied", returnToHandsFree: returnContinuous)
                    return
                }

                let toPaste = leadingSpace + polished
                let abortGuard = PolishAbortGuard()
                let undoUserInputGen = userInputGen
                polishReplacing = true
                activePolishAbortGuard = abortGuard
                var allowAutoSend = true

                let finalizeAfterReplacementReady: @MainActor (Bool) -> Void = { [self] completedCleanly in
                    let isStale = (myPolishGen != polishGen || myForegroundGen != foregroundCaptureGen)
                    let currentFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    let canPaste = completedCleanly
                        && !isStale
                        && currentFront == targetBundle
                        && currentFront != Bundle.main.bundleIdentifier
                        && userInputGen == undoUserInputGen

                    if !canPaste {
                        // Once deletion/selection began, ALWAYS preserve the polished text on
                        // the clipboard so nothing is ever lost, and never press Return.
                        copyToClipboard(polished)
                        if !isStale {
                            if !returnContinuous { restoreRestingIcon(statusNote: "abra: polished (copied)") }
                            hud.showAction(icon: "doc.on.doc", label: "Polished · copied", returnToHandsFree: returnContinuous)
                        } else if case .processing(let lbl) = store.hudPhase, lbl == "Polishing…",
                                  !recording, processingCaptureId == nil {
                            hud.hide()
                        }
                        finishPolishReplacementAndDrain(settleMs: 0)
                        return
                    }

                    pasteAtCursor(toPaste)
                    if sendAfter && allowAutoSend {
                        lastPasteBuffer.clear()
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in
                            let okToSend = (myPolishGen == polishGen
                                && myForegroundGen == foregroundCaptureGen
                                && userInputGen == undoUserInputGen
                                && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == targetBundle)
                            if okToSend {
                                if store.soundsEnabled { playTone("voice-commit.wav") }
                                if !returnContinuous { restoreRestingIcon(statusNote: "abra: polished & sent") }
                                hud.showAction(icon: "paperplane.fill", label: "Polished & sent", returnToHandsFree: returnContinuous)
                                sendVoiceKeyAction(.enter) { [self] in
                                    finishPolishReplacementAndDrain(settleMs: 0)
                                }
                            } else {
                                if !returnContinuous { restoreRestingIcon(statusNote: "abra: polished") }
                                hud.showAction(icon: "sparkles", label: "Polished", returnToHandsFree: returnContinuous)
                                finishPolishReplacementAndDrain(settleMs: 150)
                            }
                        }
                    } else {
                        lastPasteBuffer.record(text: toPaste, appBundleId: targetBundle, clipId: nil)
                        if store.soundsEnabled { playTone("voice-commit.wav") }
                        let label = sendAfter
                            ? (returnContinuous ? "Polished (say \"send it\")" : "Polished · press Return")
                            : "Polished"
                        if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(label.lowercased())") }
                        hud.showAction(icon: "sparkles", label: label, returnToHandsFree: returnContinuous)
                        // Keep `polishReplacing` active for 150 ms so any queued utterance's
                        // clipboard paste doesn't clobber `toPaste` before the app reads Cmd+V.
                        finishPolishReplacementAndDrain(settleMs: 150)
                    }
                }

                let prep = prepareTurnReplacement(turn, abortGuard: abortGuard) { completed in
                    finalizeAfterReplacementReady(completed)
                }

                switch prep {
                case .unsafeToReplace(let reason):
                    polishReplacing = false
                    activePolishAbortGuard = nil
                    copyToClipboard(polished)
                    if store.soundsEnabled { playTone("voice-commit.wav") }
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: polished (copied)") }
                    hud.showAction(icon: "doc.on.doc", label: reason, returnToHandsFree: returnContinuous)
                    drainNextDeferredPostPolishAction()

                case .selectedViaAX:
                    allowAutoSend = true
                    let popped = lastPasteBuffer.popTurn(matching: turnIds, forApp: targetBundle)
                    for item in popped {
                        if let undoneClipId = item.clipId {
                            work.async { [self] in _ = engineClient.pasteCancel(clipId: undoneClipId) }
                        }
                    }
                    finalizeAfterReplacementReady(true)

                case .deletingAsync(let verifiedForSend):
                    allowAutoSend = verifiedForSend
                    let popped = lastPasteBuffer.popTurn(matching: turnIds, forApp: targetBundle)
                    for item in popped {
                        if let undoneClipId = item.clipId {
                            work.async { [self] in _ = engineClient.pasteCancel(clipId: undoneClipId) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Layer 4 — Pluggable Command & Computer-Use Hook

    private func dispatchCommandHook(_ commandText: String, source: UtteranceSource, frontBundle: String?) {
        let returnContinuous = (source == .handsFree || source == .wake)
        let minimal = store.effectiveMinimalForRemoteHooks
        let targetResult = CommandHookParser.parseTarget(store.commandHookTarget, minimalMode: minimal)
        let target: CommandHookTarget
        switch targetResult {
        case .success(let t):
            target = t
        case .failure(let err):
            let msg = err.localizedDescription
            slog("hook: \(msg)")
            if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(msg)") }
            hud.showError(msg, returnToHandsFree: returnContinuous)
            return
        }

        hookGen += 1
        let myHookGen = hookGen
        let myForegroundGen = foregroundCaptureGen
        let targetBundleId = frontBundle
        let capturedPaste = lastPasteBuffer.peekUndoable(forApp: targetBundleId)
        let capturedPasteId = capturedPaste?.id

        let appSnap = ActiveAppContext.capture(includeSelection: store.commandHookIncludeSelection)
        let event = CommandHookEvent(
            schemaVersion: 1,
            transcript: commandText,
            mode: "command",
            source: source.rawValue,
            activeApp: appSnap.appName,
            activeBundleId: appSnap.bundleId,
            windowTitle: appSnap.windowTitle,
            selectedText: appSnap.selectedText,
            lastPaste: capturedPaste?.text ?? "",
            timestamp: ISO8601DateFormatter().string(from: Date())
        )

        slog("hook: dispatch source=\(source.rawValue) target=\(target.isRemoteNetwork ? "remote_webhook" : "local")")
        hud.showProcessing(label: "Running command…")
        if wakeState == .engaged {
            wakeFollowUpTimer?.cancel()
            wakeFollowUpTimer = nil
        }

        CommandHookRunner.run(
            target: target,
            event: event,
            onStatusUpdate: { [weak self] statusLine in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.hookGen == myHookGen,
                          self.foregroundCaptureGen == myForegroundGen,
                          !self.recording,
                          self.processingCaptureId == nil else {
                        return
                    }
                    self.hud.showProcessing(label: statusLine)
                }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.applyCommandHookResult(
                        result,
                        hookGen: myHookGen,
                        foregroundGen: myForegroundGen,
                        targetBundleId: targetBundleId,
                        capturedPasteId: capturedPasteId,
                        returnContinuous: returnContinuous
                    )
                }
            }
        )
    }

    private func applyCommandHookResult(
        _ result: Result<CommandHookResponse, Error>,
        hookGen myHookGen: Int,
        foregroundGen myForegroundGen: Int,
        targetBundleId: String?,
        capturedPasteId: UUID?,
        returnContinuous: Bool
    ) {
        if polishReplacing || polishDraining {
            deferredPostPolishActions.append { [self] in
                applyCommandHookResult(
                    result,
                    hookGen: myHookGen,
                    foregroundGen: myForegroundGen,
                    targetBundleId: targetBundleId,
                    capturedPasteId: capturedPasteId,
                    returnContinuous: returnContinuous
                )
            }
            return
        }
        let hudStillOwned = (
            self.hookGen == myHookGen
            && self.foregroundCaptureGen == myForegroundGen
            && !self.recording
            && self.processingCaptureId == nil
        )
        if wakeState == .engaged && self.hookGen == myHookGen {
            resetWakeFollowUpTimer()
        }
        switch result {
        case .failure(let err):
            let msg = err.localizedDescription
            slog("hook: failed: \(msg)")
            if hudStillOwned {
                if !returnContinuous { restoreRestingIcon(statusNote: "abra: hook error") }
                hud.showError(msg, returnToHandsFree: true)
            }
            return

        case .success(let resp):
            if !resp.error.isEmpty {
                slog("hook: error response: \(resp.error)")
                if hudStillOwned {
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(resp.error)") }
                    hud.showError(resp.error, returnToHandsFree: true)
                }
                return
            }

            let curFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let abraFrontmost = (curFront == Bundle.main.bundleIdentifier)
            let sameTargetApp = (
                targetBundleId != nil
                && curFront == targetBundleId
                && !abraFrontmost
            )

            func copyFallback(_ text: String, label: String) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                if hudStillOwned {
                    if store.soundsEnabled { playTone("voice-commit.wav") }
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(label)") }
                    hud.showAction(icon: "doc.on.doc", label: label, returnToHandsFree: true)
                }
            }

            switch resp.action {
            case .none:
                if hudStillOwned {
                    if store.soundsEnabled { playTone("voice-commit.wav") }
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(resp.status)") }
                    hud.showAction(icon: "terminal", label: resp.status, returnToHandsFree: true)
                }

            case .copy:
                if !resp.text.isEmpty {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(resp.text, forType: .string)
                }
                if hudStillOwned {
                    if store.soundsEnabled { playTone("voice-commit.wav") }
                    if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(resp.status)") }
                    hud.showAction(icon: "doc.on.doc", label: resp.status, returnToHandsFree: true)
                }

            case .paste:
                guard !resp.text.isEmpty else {
                    if hudStillOwned {
                        hud.showAction(icon: "terminal", label: resp.status, returnToHandsFree: true)
                    }
                    return
                }
                guard sameTargetApp && hudStillOwned else {
                    copyFallback(resp.text, label: sameTargetApp ? "Copied" : "Copied (app switched)")
                    return
                }
                pasteAtCursor(resp.text)
                lastPasteBuffer.record(text: resp.text, appBundleId: targetBundleId, clipId: nil)
                if store.soundsEnabled { playTone("voice-commit.wav") }
                if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(resp.status)") }
                hud.showAction(icon: "terminal", label: resp.status, returnToHandsFree: true)

            case .replaceLast:
                guard !resp.text.isEmpty else {
                    if hudStillOwned {
                        hud.showAction(icon: "terminal", label: resp.status, returnToHandsFree: true)
                    }
                    return
                }
                guard sameTargetApp,
                      hudStillOwned,
                      let expectedId = capturedPasteId,
                      let rec = lastPasteBuffer.peekUndoable(forApp: targetBundleId),
                      rec.id == expectedId else {
                    copyFallback(resp.text, label: "Copied (target changed)")
                    return
                }
                let pasteDelayMs: Int
                switch undoPastedUtterance(rec) {
                case .tooLongForTerminal:
                    copyFallback(resp.text, label: "Copied — too long to undo")
                    return
                case .ok(_, let estMs):
                    _ = lastPasteBuffer.popUndoable(forApp: targetBundleId)
                    if let undoneClipId = rec.clipId {
                        work.async { [self] in _ = engineClient.pasteCancel(clipId: undoneClipId) }
                    }
                    pasteDelayMs = estMs
                }
                let doPaste: @MainActor @Sendable () -> Void = { [self] in
                    let nowFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    guard nowFront == targetBundleId && nowFront != Bundle.main.bundleIdentifier else {
                        copyFallback(resp.text, label: "Copied (app switched)")
                        return
                    }
                    pasteAtCursor(resp.text)
                    lastPasteBuffer.record(text: resp.text, appBundleId: targetBundleId, clipId: nil)
                    if self.hookGen == myHookGen && !self.recording && self.processingCaptureId == nil {
                        if store.soundsEnabled { playTone("voice-commit.wav") }
                        if !returnContinuous { restoreRestingIcon(statusNote: "abra: \(resp.status)") }
                        hud.showAction(icon: "arrow.uturn.backward", label: resp.status, returnToHandsFree: true)
                    }
                }
                if pasteDelayMs > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(pasteDelayMs)) { doPaste() }
                } else {
                    doPaste()
                }
            }
        }
    }

    private final class SecondaryResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        private var value: String?

        func store(_ text: String?) {
            lock.lock()
            if !closed { value = text }
            lock.unlock()
        }

        func closeAndTake() -> String? {
            lock.lock()
            closed = true
            let out = value
            lock.unlock()
            return out
        }
    }

    private func finishCapture(streamId: String?, reflexToken: Int?, remaining: [Float], all: [Float],
                               started: TimeInterval, ended: TimeInterval, id: Int) {
        processingCaptureId = id
        let mode = store.reflexMode
        let tinyLang = activeTinyAsrLanguage()
        let useFastOnly = tinyLang != nil && (mode == .fast || !store.engineReady)
        let repairActive = store.status.repairProvider != "none"
        let useDual = tinyLang != nil && mode == .dual && store.engineReady && repairActive
        let hotwords = hotwordList()
        let dictSnapshot = store.dictRules

        if isCurrent(id) {
            setIcon("waveform", help: useFastOnly ? "abra: transcribing (Fast)…" : "abra: transcribing…")
            hud.showProcessing(repairActive: !useFastOnly && repairActive)
        }

        if useFastOnly, let lang = tinyLang {
            tinyAsr.finishAndDecodePTT(
                allSamples: all,
                sessionToken: reflexToken,
                language: lang,
                hotwords: hotwords,
                beam: 4
            ) { [self] res in
                DispatchQueue.main.async { [self] in
                    guard let res, !res.text.isEmpty else {
                        // Fall back to MLX if available instead of silently losing a quiet/short clip.
                        if store.engineReady {
                            finishWithEngine(
                                streamId: streamId,
                                remaining: remaining,
                                all: all,
                                started: started,
                                ended: ended,
                                id: id,
                                dualSem: nil,
                                dualBox: nil
                            )
                            return
                        }
                        if processingCaptureId == id { processingCaptureId = nil }
                        if isCurrent(id) {
                            restoreRestingIcon(statusNote: "abra: ready (heard nothing)")
                            hud.hide()
                        }
                        scheduleResumeWakeStandbyIfNeeded()
                        return
                    }
                    if processingCaptureId == id { processingCaptureId = nil }
                    let ms = Int(res.ms.rounded())
                    if !isCurrent(id) {
                        let finalText = applyLocalDictionaryRules(res.text, rules: dictSnapshot)
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(finalText, forType: .string)
                    } else {
                        handleUtterance(
                            res.text,
                            source: .pushToTalk,
                            applyLocalDict: true,
                            clipId: nil,
                            latencyTag: "Fast \(ms)ms"
                        )
                    }
                    scheduleResumeWakeStandbyIfNeeded()
                }
            }
            return
        }

        var dualSem: DispatchSemaphore? = nil
        var dualBox: SecondaryResultBox? = nil
        if useDual, let lang = tinyLang {
            // Start CPU decode immediately on release (before `work.async`) so it overlaps MLX streaming.
            let sem = DispatchSemaphore(value: 0)
            let box = SecondaryResultBox()
            dualSem = sem
            dualBox = box
            tinyAsr.finishAndDecodePTT(
                allSamples: all,
                sessionToken: reflexToken,
                language: lang,
                hotwords: hotwords,
                beam: 4
            ) { res in
                if let res, !res.text.isEmpty {
                    box.store(res.text)
                }
                sem.signal()
            }
        } else if let tok = reflexToken {
            // Tear down live streaming session without running an unused Dual PTT decode.
            tinyAsr.cancelSession(sessionToken: tok)
        }

        finishWithEngine(
            streamId: streamId,
            remaining: remaining,
            all: all,
            started: started,
            ended: ended,
            id: id,
            dualSem: dualSem,
            dualBox: dualBox
        )
    }

    private func finishWithEngine(
        streamId: String?,
        remaining: [Float],
        all: [Float],
        started: TimeInterval,
        ended: TimeInterval,
        id: Int,
        dualSem: DispatchSemaphore?,
        dualBox: SecondaryResultBox?
    ) {
        work.async { [self] in
            var cachedSecondary: String? = nil
            var dualConsumed = false
            func resolveSecondary() -> String? {
                if !dualConsumed {
                    dualConsumed = true
                    if let dualSem { _ = dualSem.wait(timeout: .now() + 0.25) }
                    cachedSecondary = dualBox?.closeAndTake()
                }
                return cachedSecondary
            }

            var resp: [String: Any]?
            if let sid = streamId, activeStreamId == sid {
                if !remaining.isEmpty {
                    let chunkResp = engineClient.streamChunk(streamId: sid, samples: remaining)
                    if chunkResp?["ok"] as? Bool != true {
                        activeStreamId = nil
                        _ = engineClient.streamAbort(streamId: sid)
                    }
                }
                if activeStreamId == sid {
                    activeStreamId = nil
                    let endResp = engineClient.streamEnd(
                        streamId: sid,
                        ended: ended,
                        confirmPaste: true,
                        secondaryTranscript: resolveSecondary()
                    )
                    if endResp?["ok"] as? Bool == true {
                        resp = endResp
                    } else {
                        _ = engineClient.streamAbort(streamId: sid)
                    }
                }
            }
            if resp == nil {
                if let wav = audio.writeWavToTemp(all, minSeconds: 0.4) {
                    resp = engineClient.transcribe(
                        wav: wav,
                        started: started,
                        ended: ended,
                        confirmPaste: true,
                        secondaryTranscript: resolveSecondary()
                    )
                    try? FileManager.default.removeItem(at: wav)
                }
            }
            DispatchQueue.main.async { [self] in
                if processingCaptureId == id { processingCaptureId = nil }
                if let resp, resp["ok"] as? Bool == true {
                    store.errorMessage = nil
                    let text = resp["text"] as? String ?? ""
                    guard !text.isEmpty else {
                        if isCurrent(id) {
                            restoreRestingIcon(statusNote: "abra: ready (heard nothing)")
                            hud.hide()
                        }
                        scheduleResumeWakeStandbyIfNeeded()
                        return
                    }
                    let sttMs = resp["stt_ms"] as? Double ?? 0
                    let repMs = resp["repair_ms"] as? Double ?? 0
                    let totalMs = Int((sttMs + repMs).rounded())
                    if !isCurrent(id) {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(text, forType: .string)
                    } else {
                        handleUtterance(
                            text,
                            source: .pushToTalk,
                            applyLocalDict: false,
                            clipId: resp["clip_id"] as? Int,
                            latencyTag: "\(totalMs)ms"
                        )
                    }
                    scheduleResumeWakeStandbyIfNeeded()
                    refreshQuick()
                } else {
                    if isCurrent(id) {
                        fail(resp?["error"] as? String ?? "no response from engine")
                    }
                    scheduleResumeWakeStandbyIfNeeded()
                }
            }
        }
    }

    private func setIcon(_ symbol: String, help: String) {
        statusItem.button?.image = NSImage(systemSymbolName: symbol,
                                           accessibilityDescription: "abra")
        tooltip.set(help)
    }

    private func fail(_ msg: String) {
        FileHandle.standardError.write(Data("abra shell: \(msg)\n".utf8))
        store.errorMessage = msg
        if handsFreeActive || wakeState != .off {
            store.showToast(msg)
            return
        }
        setIcon("mic.badge.xmark", help: "abra: \(msg)")
        hud.showError(msg)
    }

    private func quit() {
        stopWakeStandby(reason: nil)
        cancelManualRefresh()
        stopLearningPolling()
        engineClient.stop()
        exit(0)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindow.isVisible { mainWindow.show(pane: store.selectedPane) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopWakeStandby(reason: nil)
        if let obs = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        cancelManualRefresh()
        stopLearningPolling()
        engineClient.stop()
    }
}

MainActor.assumeIsolated {
    // Ignore SIGPIPE process-wide so writing stdin to fast-exiting CLI command
    // hooks or closed engine pipes can never terminate Abra with exit 141.
    signal(SIGPIPE, SIG_IGN)
    // Clear any previously saved Graphite overrides so macOS renders native
    // red/yellow/green window traffic lights while our custom AbraTheme controls
    // keep all in-app UI crisp monochrome.
    UserDefaults.standard.removeObject(forKey: "AppleAccentColor")
    UserDefaults.standard.removeObject(forKey: "AppleHighlightColor")
    UserDefaults.standard.removeObject(forKey: "AppleAquaColorVariant")
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)

    let app = NSApplication.shared
    #if DEBUG
    if SnapshotMode.runIfRequested() {
        exit(0)
    }
    #endif
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
