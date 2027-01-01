// SnapshotMode.swift — Debug-only headless visual-inspection renderer (`ABRA_SNAPSHOT_DIR=<dir>`).
// Renders the unified sidebar window across every Pane in Light & Dark mode, plus
// the Menu Bar Popover and Floating Recording HUD.

#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum SnapshotMode {
    static func runIfRequested() -> Bool {
        if let replayDir = ProcessInfo.processInfo.environment["ABRA_TEST_WAKE_REPLAY_DIR"], !replayDir.isEmpty {
            runWakePauseReplaySelfCheck(dir: replayDir)
            exit(0)
        }
        guard let dir = ProcessInfo.processInfo.environment["ABRA_SNAPSHOT_DIR"], !dir.isEmpty else {
            return false
        }
        let outDir = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let store = makeSampleStore()
        let draft = SettingsDraft(store: store)

        // 1) Menu Bar Popover (Light & Dark)
        renderSwiftUI(
            MenuBarPopoverView(store: store).tint(AbraTheme.ink),
            size: NSSize(width: 280, height: 240),
            to: outDir.appendingPathComponent("popover-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        renderSwiftUI(
            MenuBarPopoverView(store: store).tint(AbraTheme.ink),
            size: NSSize(width: 280, height: 240),
            to: outDir.appendingPathComponent("popover-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )

        // 1b) Floating Recording HUD pill (idle Listening + live streaming captions)
        store.hudPhase = .recording
        store.hudLevels = [0.45, 0.82, 1.0, 0.72, 0.40]
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 220, height: 74),
            to: outDir.appendingPathComponent("hud-light.png"),
            autoHeight: true,
            appearance: .aqua
        )

        store.hudLiveCommitted = "Let's check the streaming latency"
        store.hudLivePartial = "in the floating pill"
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 480, height: 74),
            to: outDir.appendingPathComponent("hud-stream-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 480, height: 74),
            to: outDir.appendingPathComponent("hud-stream-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""

        // 1c) Hands-free idle & voice-edit action pill snapshots
        store.hudPhase = .handsFree
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 280, height: 74),
            to: outDir.appendingPathComponent("hud-handsfree-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 280, height: 74),
            to: outDir.appendingPathComponent("hud-handsfree-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )
        store.hudPhase = .action(icon: "arrow.uturn.backward", label: "Undid last paste")
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 240, height: 74),
            to: outDir.appendingPathComponent("hud-action-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )

        // 1d) Always-on Wake engaged HUD + Wake standby popover snapshots
        store.hudPhase = .wakeEngaged
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 290, height: 74),
            to: outDir.appendingPathComponent("hud-wake-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        store.hudLiveCommitted = "Fix the failing unit tests"
        store.hudLivePartial = "and run them"
        renderSwiftUI(
            RecordingHUDView(store: store)
                .padding(14)
                .background(AbraTheme.canvas),
            size: NSSize(width: 480, height: 74),
            to: outDir.appendingPathComponent("hud-wake-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )
        store.hudLiveCommitted = ""
        store.hudLivePartial = ""
        store.hudPhase = .hidden

        store.wakeState = .standby
        store.wakeWordEnabled = true
        renderSwiftUI(
            MenuBarPopoverView(store: store).tint(AbraTheme.ink),
            size: NSSize(width: 280, height: 280),
            to: outDir.appendingPathComponent("popover-wake-light.png"),
            autoHeight: true,
            appearance: .aqua
        )
        renderSwiftUI(
            MenuBarPopoverView(store: store).tint(AbraTheme.ink),
            size: NSSize(width: 280, height: 280),
            to: outDir.appendingPathComponent("popover-wake-dark.png"),
            autoHeight: true,
            appearance: .darkAqua
        )
        store.wakeState = .off
        store.wakeWordEnabled = false

        // 2) Unified Main Window across ALL panes (Light & Dark)
        let panesToCapture: [(Pane, String, NSAppearance.Name)] = [
            (.general, "window-general-light.png", .aqua),
            (.general, "window-general-dark.png", .darkAqua),
            (.speech, "window-speech-light.png", .aqua),
            (.speech, "window-speech-dark.png", .darkAqua),
            (.learning, "window-learning-light.png", .aqua),
            (.learning, "window-learning-dark.png", .darkAqua),
            (.review, "window-review-light.png", .aqua),
            (.review, "window-review-dark.png", .darkAqua),
            (.history, "window-history-light.png", .aqua),
            (.history, "window-history-dark.png", .darkAqua),
            (.dictionary, "window-dictionary-light.png", .aqua),
            (.dictionary, "window-dictionary-dark.png", .darkAqua),
            (.memory, "window-memory-light.png", .aqua),
            (.memory, "window-memory-dark.png", .darkAqua),
        ]
        for (pane, name, app) in panesToCapture {
            store.selectedPane = pane
            renderUnifiedWindow(
                store: store,
                draft: draft,
                size: NSSize(width: 1080, height: 720),
                to: outDir.appendingPathComponent(name),
                appearance: app
            )
        }

        // 3) Personalization dirty state (Save & Restart bar) in Light & Dark
        let dirtyDraft = SettingsDraft(store: store)
        dirtyDraft.useActiveAdapter.toggle()
        store.selectedPane = .learning
        renderUnifiedWindow(
            store: store,
            draft: dirtyDraft,
            size: NSSize(width: 1080, height: 720),
            to: outDir.appendingPathComponent("window-learning-dirty-light.png"),
            appearance: .aqua
        )
        renderUnifiedWindow(
            store: store,
            draft: dirtyDraft,
            size: NSSize(width: 1080, height: 720),
            to: outDir.appendingPathComponent("window-learning-dirty-dark.png"),
            appearance: .darkAqua
        )

        // 2b) General pane with Layer 4 Command Hook expanded (Light & Dark)
        store.selectedPane = .general
        store.commandHookEnabled = true
        store.commandHookTarget = "~/bin/abra-hook"
        store.commandHookRouteMode = .wakeAddress
        renderUnifiedWindow(
            store: store,
            draft: draft,
            size: NSSize(width: 1080, height: 780),
            to: outDir.appendingPathComponent("window-general-hook-light.png"),
            appearance: .aqua
        )
        renderUnifiedWindow(
            store: store,
            draft: draft,
            size: NSSize(width: 1080, height: 780),
            to: outDir.appendingPathComponent("window-general-hook-dark.png"),
            appearance: .darkAqua
        )
        store.commandHookEnabled = false
        store.commandHookTarget = ""
        store.commandHookRouteMode = .prefixOnly

        print("snapshots written to \(outDir.path)")
        runVoiceCommandSelfChecks()
        return true
    }

    private static func runVoiceCommandSelfChecks() {
        precondition(VoiceCommandParser.parse("Scratch that.", handsFree: false, voiceEditingEnabled: true) == .undoLastPaste)
        precondition(VoiceCommandParser.parse("undo that!", handsFree: true, voiceEditingEnabled: true) == .undoLastPaste)
        precondition(VoiceCommandParser.parse("Scratch that.", handsFree: false, voiceEditingEnabled: false) == .paste("Scratch that."))
        precondition(VoiceCommandParser.parse("Never mind.", handsFree: false, voiceEditingEnabled: true) == .scratchCurrent)
        precondition(VoiceCommandParser.parse("Cancel that.", handsFree: true, voiceEditingEnabled: true) == .scratchCurrent)
        precondition(VoiceCommandParser.parse("Let's deploy now, scratch that.", handsFree: false, voiceEditingEnabled: true) == .scratchCurrent)
        precondition(
            VoiceCommandParser.parse("Let's refactor auth, scratch that, fix tests first.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Fix tests first.")
        )
        precondition(
            VoiceCommandParser.parse("Scratch that, fix tests first.", handsFree: true, voiceEditingEnabled: true)
            == .undoAndPaste("Fix tests first.")
        )
        precondition(VoiceCommandParser.parse("Wait, scratch that.", handsFree: true, voiceEditingEnabled: true) == .undoLastPaste)
        precondition(VoiceCommandParser.parse("No, scratch that.", handsFree: true, voiceEditingEnabled: true) == .undoLastPaste)
        precondition(VoiceCommandParser.parse("Actually, scratch that.", handsFree: true, voiceEditingEnabled: true) == .undoLastPaste)
        // False-positive guards on ordinary English sentences
        precondition(
            VoiceCommandParser.parse("Scratch that off the list.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Scratch that off the list.")
        )
        precondition(
            VoiceCommandParser.parse("Scratch that itch before it gets worse.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Scratch that itch before it gets worse.")
        )
        precondition(
            VoiceCommandParser.parse("No, scratch that idea.", handsFree: false, voiceEditingEnabled: true)
            == .paste("No, scratch that idea.")
        )
        precondition(
            VoiceCommandParser.parse("Don't forget that.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Don't forget that.")
        )
        precondition(
            VoiceCommandParser.parse("I told them to never mind.", handsFree: false, voiceEditingEnabled: true)
            == .paste("I told them to never mind.")
        )
        precondition(
            VoiceCommandParser.parse("Can you cancel that?", handsFree: false, voiceEditingEnabled: true)
            == .paste("Can you cancel that?")
        )
        precondition(
            VoiceCommandParser.parse("Actually cancel that meeting with Bob.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Actually cancel that meeting with Bob.")
        )
        precondition(
            VoiceCommandParser.parse("Don't scratch that surface.", handsFree: false, voiceEditingEnabled: true)
            == .paste("Don't scratch that surface.")
        )
        precondition(VoiceCommandParser.parse("Stop listening.", handsFree: true, voiceEditingEnabled: true) == .stopHandsFree)
        precondition(VoiceCommandParser.parse("Stop listening.", handsFree: false, voiceEditingEnabled: true) == .paste("Stop listening."))
        precondition(VoiceCommandParser.parse("Press enter", handsFree: true, voiceEditingEnabled: true) == .keystroke(.enter))
        precondition(VoiceCommandParser.parse("Press enter", handsFree: false, voiceEditingEnabled: true) == .paste("Press enter"))
        precondition(VoiceCommandParser.parse("Send it.", handsFree: true, voiceEditingEnabled: true) == .keystroke(.enter))
        precondition(VoiceCommandParser.parse("Send it.", handsFree: false, voiceEditingEnabled: true) == .paste("Send it."))
        precondition(VoiceCommandParser.parse("New line.", handsFree: true, voiceEditingEnabled: true) == .keystroke(.newline))
        precondition(VoiceCommandParser.parse("Polish that.", handsFree: true, voiceEditingEnabled: true) == .polishTurn(sendAfter: false))
        precondition(VoiceCommandParser.parse("Tighten that.", handsFree: false, voiceEditingEnabled: true) == .polishTurn(sendAfter: false))
        precondition(VoiceCommandParser.parse("Polish and send.", handsFree: true, voiceEditingEnabled: true) == .polishTurn(sendAfter: true))
        precondition(VoiceCommandParser.parse("Tighten that and send.", handsFree: false, voiceEditingEnabled: true) == .polishTurn(sendAfter: true))
        precondition(VoiceCommandParser.parse("Can you polish that design?", handsFree: true, voiceEditingEnabled: true) == .paste("Can you polish that design?"))
        precondition(VoiceCommandParser.parse("Polish that.", handsFree: true, voiceEditingEnabled: false) == .paste("Polish that."))
        precondition(WakeWordParser.parseStandby("Abra polish that") == .addressed("Polish that"))
        precondition(WakeWordParser.parseStandby("Abra polish and send") == .addressed("Polish and send"))
        // LastPasteBuffer multi-utterance turn snapshot & pinned pop
        let turnBuf = LastPasteBuffer()
        turnBuf.record(text: "First thought.", appBundleId: "com.test.a")
        turnBuf.record(text: " Second thought.", appBundleId: "com.test.a")
        turnBuf.record(text: " Other app.", appBundleId: "com.test.b")
        turnBuf.record(text: "Third thought.", appBundleId: "com.test.a")
        turnBuf.record(text: " Fourth thought.", appBundleId: "com.test.a")
        let snapA = turnBuf.snapshotTurn(forApp: "com.test.a")
        precondition(snapA.count == 2 && snapA.map(\.text).joined() == "Third thought. Fourth thought.")
        precondition(turnBuf.popTurn(matching: [UUID()], forApp: "com.test.a").isEmpty)
        let poppedA = turnBuf.popTurn(matching: snapA.map(\.id), forApp: "com.test.a")
        precondition(poppedA.count == 2)
        precondition(turnBuf.snapshotTurn(forApp: "com.test.a").isEmpty)
        precondition(VoiceCommandParser.cleanStreamingPreview("Check auth, scratch that, check tests", voiceEditingEnabled: true) == "Check tests")
        precondition(VoiceCommandParser.cleanStreamingPreview("Check auth, scratch that", voiceEditingEnabled: true) == "")
        // Layer 3 wake-word self-checks
        precondition(WakeWordParser.parseStandby("Hey Abra") == .wakeOnly)
        precondition(WakeWordParser.parseStandby("Hey Abra...") == .wakeOnly)
        precondition(WakeWordParser.parseStandby("Hey Abra... fix the tests.") == .addressed("Fix the tests."))
        precondition(WakeWordParser.parseStandby("Hey Abra… fix the tests.") == .addressed("Fix the tests."))
        precondition(WakeWordParser.parseStandby("Abra.") == .wakeOnly)
        precondition(WakeWordParser.parseStandby("Hey a bra.") == .wakeOnly)
        precondition(WakeWordParser.parseStandby("Hey Abra, fix the tests.") == .addressed("Fix the tests."))
        precondition(WakeWordParser.parseStandby("Abra,fix the tests.") == .addressed("Fix the tests."))
        precondition(WakeWordParser.parseStandby("Abra send it") == .addressed("Send it"))
        precondition(WakeWordParser.parseStandby("Abra scratch that") == .addressed("Scratch that"))
        precondition(WakeWordParser.parseStandby("Hey Abra, start hands-free") == .enterHandsFree)
        precondition(WakeWordParser.parseStandby("Abra, turn off wake mode") == .disableWake)
        // False-positive protection in standby
        precondition(WakeWordParser.parseStandby("Abra is a great macOS app.") == .ignored)
        precondition(WakeWordParser.parseStandby("I use abra every day.") == .ignored)
        precondition(WakeWordParser.parseStandby("Abracadabra!") == .ignored)
        precondition(WakeWordParser.parseStandby("A bra.") == .ignored)
        precondition(WakeWordParser.parseStandby("A bra, a shirt and some socks.") == .ignored)
        precondition(WakeWordParser.parseStandby("Abra-cadabra!") == .ignored)
        precondition(WakeWordParser.parseStandby("Okay, a bra is fine") == .ignored)
        precondition(WakeWordParser.parseStandby("Abra... is a great app") == .ignored)
        precondition(WakeWordParser.parseStandby("Abra… is a great app") == .ignored)
        // Natural custom wake phrases
        precondition(WakeWordParser.sanitizeWakeWord("Hey Jarvis") == "Jarvis")
        precondition(WakeWordParser.sanitizeWakeWord("🔥✨") == "Abra")
        precondition(WakeWordParser.parseStandby("Hey Jarvis, run build", wakeWord: "Hey Jarvis") == .addressed("Run build"))
        precondition(WakeWordParser.parseStandby("Hey C-3PO, check status", wakeWord: "C-3PO") == .addressed("Check status"))
        precondition(WakeWordParser.parseStandby("Hey Mr. Robot, run tests", wakeWord: "Mr. Robot") == .addressed("Run tests"))
        precondition(WakeWordParser.parseStandby("Hey O\u{2019}Brien, send it", wakeWord: "O'Brien") == .addressed("Send it"))
        // Engaged controls & live preview
        precondition(WakeWordParser.parseEngagedControl("Go to sleep.") == .sleepToStandby)
        precondition(WakeWordParser.parseEngagedControl("Stop listening.") == .sleepToStandby)
        precondition(WakeWordParser.parseEngagedControl("Hey Abra, check logs") == .addressed("Check logs"))
        precondition(WakeWordParser.parseEngagedControl("Fix the tests") == nil)
        precondition(WakeWordParser.extractStandbyLivePreview("Hey Abra") == "")
        precondition(WakeWordParser.extractStandbyLivePreview("Hey Abra fix the") == "Fix the")
        precondition(WakeWordParser.extractStandbyLivePreview("Abra is fast") == nil)
        // Layer 4 command hook self-checks
        precondition(CommandHookParser.extractExplicitCommand("Run command open Safari") == "Open Safari")
        precondition(CommandHookParser.extractExplicitCommand("Run command, summarize selection.") == "Summarize selection.")
        precondition(CommandHookParser.extractExplicitCommand("Run command, do this:\n- a") == "Do this:\n- a")
        precondition(CommandHookParser.extractExplicitCommand("Command, run unit tests") == "Run unit tests")
        precondition(CommandHookParser.extractExplicitCommand("Command: check deploy") == "Check deploy")
        precondition(CommandHookParser.extractExplicitCommand("Command. Open Safari") == "Open Safari")
        precondition(CommandHookParser.extractExplicitCommand("Command line tools are great.") == nil)
        precondition(CommandHookParser.extractExplicitCommand("Run command line tools from the terminal.") == nil)
        precondition(CommandHookParser.extractExplicitCommand("Run command-line tests before merging") == nil)
        precondition(CommandHookParser.extractExplicitCommand("Run tests now.") == nil)
        precondition(
            CommandHookParser.resolveCommandText("Open Safari", source: .wake, enabled: true, routeMode: .wakeAddress, targetConfigured: true)
            == "Open Safari"
        )
        precondition(
            CommandHookParser.resolveCommandText("Open Safari", source: .pushToTalk, enabled: true, routeMode: .wakeAddress, targetConfigured: true)
            == nil
        )
        precondition(
            CommandHookParser.resolveCommandText("Run command, open Safari", source: .pushToTalk, enabled: true, routeMode: .prefixOnly, targetConfigured: true)
            == "Open Safari"
        )
        precondition(
            CommandHookParser.parseTarget("http://example.com/hook", minimalMode: false, verifyExecutableExists: false)
            == .failure(.insecureRemoteHTTP)
        )
        precondition(
            CommandHookParser.parseTarget("https://example.com/hook", minimalMode: true, verifyExecutableExists: false)
            == .failure(.blockedByMinimalMode)
        )
        if case .success(.webhook(let u)) = CommandHookParser.parseTarget("http://127.0.0.1:8787/hook", minimalMode: true, verifyExecutableExists: false) {
            precondition(u.host == "127.0.0.1")
        } else {
            preconditionFailure("loopback webhook should be allowed even in minimal mode")
        }
        if case .success(.executable(let p, let args)) = CommandHookParser.parseTarget("/usr/bin/env python3 \"my hook.py\"", minimalMode: true, verifyExecutableExists: false) {
            precondition(p == "/usr/bin/env" && args == ["python3", "my hook.py"])
        } else {
            preconditionFailure("quoted executable args should parse cleanly")
        }
        let parsedResp = CommandHookResponse.parseOutput("{\"status\":\"Running...\"}\n{\"action\":\"replace_last\",\"text\":\"Short version.\",\"status\":\"Shortened\"}\ndebug log line")
        precondition(parsedResp == CommandHookResponse(action: .replaceLast, text: "Short version.", status: "Shortened", error: ""))
        let prettyResp = CommandHookResponse.parseOutput("{\"status\":\"Running\"}\n{\n  \"action\": \"paste\",\n  \"text\": \"hi\"\n}")
        precondition(prettyResp == CommandHookResponse(action: .paste, text: "hi", status: "Pasted", error: ""))
        let logWithBraces = CommandHookResponse.parseOutput("{\"action\":\"paste\",\"text\":\"hi\"}\nlog: finished {\"ms\":12}")
        precondition(logWithBraces == CommandHookResponse(action: .paste, text: "hi", status: "Pasted", error: ""))
        precondition(CommandHookResponse.parseOutput("Result: {}") == CommandHookResponse(action: .none, text: "", status: "Result: {}", error: ""))
        let badActionResp = CommandHookResponse.parseOutput("{\"action\":\"replace-last\",\"text\":\"x\"}")
        precondition(!badActionResp.error.isEmpty)
        precondition(CommandHookResponse.parseOutput("Tests passed\nsecond line") == CommandHookResponse(action: .none, text: "", status: "Tests passed", error: ""))
        precondition(CommandHookResponse.parseStreamingStatusLine("{\"status\":\"Step 1\"}") == "Step 1")
        // Verify all emitted CommandHookEvent JSON keys are snake_case
        let sampleEvt = CommandHookEvent(
            schemaVersion: 1, transcript: "hi", mode: "command", source: "wake",
            activeApp: "Safari", activeBundleId: "com.apple.Safari", windowTitle: "Docs",
            selectedText: "", lastPaste: "", timestamp: "2026-12-31T23:55:00-08:00"
        )
        let snakeRx = try! NSRegularExpression(pattern: #"^[a-z][a-z0-9_]*$"#)
        for k in sampleEvt.toJSONObject().keys {
            let r = NSRange(k.startIndex..<k.endIndex, in: k)
            precondition(snakeRx.firstMatch(in: k, range: r) != nil, "non-snake_case hook key: \(k)")
        }
        print("voice command, wake-word & command-hook self-checks passed ✔")
    }

    /// Regression check exercising the real `TinyASRRuntime.restartSessionFromLastEou`
    /// on 16 kHz mono f32 PCM fixtures (`<pause_ms>_<expected_word>.pcm`) containing
    /// `"Hey Abra"` + a 0.25-0.50 s pause + a follow-up command.
    private static func runWakePauseReplaySelfCheck(dir: String) {
        let rt = TinyASRRuntime()
        let loadSem = DispatchSemaphore(value: 0)
        var loadErr: Error?
        rt.loadIfInstalled { res in
            if case .failure(let e) = res { loadErr = e }
            loadSem.signal()
        }
        loadSem.wait()
        precondition(loadErr == nil, "TinyASR load failed: \(String(describing: loadErr))")

        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { $0.hasSuffix(".pcm") }
            .sorted()
        precondition(!files.isEmpty, "No .pcm fixtures found in \(dir)")

        for file in files {
            let path = (dir as NSString).appendingPathComponent(file)
            let data = try! Data(contentsOf: URL(fileURLWithPath: path))
            let samples: [Float] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }

            var commits: [String] = []
            var engaged = false
            var eouFired = false
            var chunksAfterEou = 0
            var tok = 0

            tok = rt.beginSession(
                language: "en",
                hotwords: ["Abra", "Hey Abra"],
                beam: 4,
                onCommit: { text, _ in
                    commits.append(text)
                },
                onUpdate: { snap in
                    if !engaged {
                        let combined = [snap.committed, snap.partial].filter { !$0.isEmpty }.joined(separator: " ")
                        if let preview = WakeWordParser.extractStandbyLivePreview(combined, wakeWord: "Abra"),
                           preview.isEmpty,
                           snap.lastEouProbability != nil {
                            eouFired = true
                        }
                    }
                }
            )

            // Push 160 ms chunks; 2 chunks (320 ms, matching the 0.30 s fast timer) after
            // first EOU on bare wake, engage and invoke `restartSessionFromLastEou`.
            let step = 2560
            var off = 0
            while off < samples.count {
                let end = min(off + step, samples.count)
                rt.pushAudio(Array(samples[off..<end]), sessionToken: tok)
                RunLoop.main.run(until: Date().addingTimeInterval(0.015))
                if eouFired && !engaged {
                    chunksAfterEou += 1
                    if chunksAfterEou >= 2 {
                        engaged = true
                        rt.restartSessionFromLastEou(sessionToken: tok)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                    }
                }
                off = end
            }
            let finSem = DispatchSemaphore(value: 0)
            var tailText = ""
            rt.finishSession(sessionToken: tok) { t in
                tailText = t
                finSem.signal()
            }
            finSem.wait()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if !tailText.isEmpty { commits.append(tailText) }
            let joined = commits.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            print("replay \(file): engaged=\(engaged) out=\(joined.debugDescription)")
            precondition(engaged, "bare-wake fast path did not engage on \(file)")
            // Verify the first word of the command survived intact (no cut-off, no leaked "Hey Abra")
            let low = joined.lowercased()
            precondition(!low.contains("hey abra"), "wake prefix leaked on \(file): \(joined)")
            precondition(
                low.hasPrefix("fix") || low.hasPrefix("what"),
                "command start truncated on \(file): \(joined)"
            )
        }
        print("wake pause-replay self-checks passed (\(files.count) fixtures) ✔")
    }

    private static func makeSampleStore() -> AbraStore {
        let s = AbraStore()
        s.persistShellPrefs = false
        s.engineReady = true
        s.tinyAsrInstalled = true
        s.tinyAsrLoaded = true
        s.tinyAsrLoadMs = 64
        s.reflexMode = .dual
        s.livePreviewEnabled = true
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
            "stt_adapter": "~/.abra/adapters/20261215-233202-cohere-r4",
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
        let nowIso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600 * 2))
        let oldIso = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3600 * 18))

        s.config = EngineConfigInfo([
            "config_path": "~/.abra/config.toml",
            "minimal": false,
            "stt_backend": "cohere",
            "stt_model": "mlx-community/cohere-transcribe-2.0-8bit",
            "stt_adapter": "~/.abra/adapters/active",
            "repair_enabled": true,
            "repair_provider": "groq",
            "repair_model": "qwen/qwen3.8-27b",
            "repair_fallback_provider": "gemini",
            "repair_fallback_model": "gemini-3.5-flash-lite",
            "has_repair_api_key": true,
            "has_fallback_api_key": true,
            "has_teacher_api_key": true,
            "context_enabled": true,
            "include_screen_lines": false,
            "memory_enabled": true,
            "edit_watcher_enabled": true,
            "auto_teacher_enabled": true,
            "auto_finetune_enabled": true,
            "active_adapter_exists": true,
            "active_adapter_name": "20261215-233202-cohere-r4",
            "previous_adapter_exists": true,
        ])
        s.learning = LearningStatusInfo([
            "auto_teacher_enabled": true,
            "auto_finetune_enabled": true,
            "teacher_running": false,
            "finetune_running": false,
            "teacher_paused": false,
            "teacher_last_run_at": nowIso,
            "teacher_last_status": "ok",
            "teacher_last_processed": 30,
            "teacher_last_agreed": 24,
            "teacher_last_flagged": 4,
            "teacher_last_noise": 2,
            "finetune_last_run_at": oldIso,
            "finetune_last_status": "promoted",
            "finetune_last_wer_before": 0.1026,
            "finetune_last_wer_after": 0.0667,
            "finetune_promoted": true,
            "verified_clips": 84,
            "unreviewed_clips": 7,
            "flagged_count": 148,
            "min_clips_for_finetune": 50,
            "finetune_supported": true,
        ])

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

    private final class SnapshotSplitView: NSSplitView {
        override var dividerColor: NSColor { NSColor(AbraTheme.hairline) }
        override var dividerThickness: CGFloat { 1 }
    }

    private final class SnapshotToolbarDelegate: NSObject, NSToolbarDelegate {
        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace]
        }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [.flexibleSpace]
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
        let customSplit = SnapshotSplitView()
        customSplit.isVertical = true
        customSplit.dividerStyle = .thin
        split.splitView = customSplit

        let sideVC = NSHostingController(rootView: SidebarView(store: store, draft: draft).tint(AbraTheme.ink))
        sideVC.sizingOptions = []
        let side = NSSplitViewItem(viewController: sideVC)
        side.minimumThickness = 220
        side.maximumThickness = 220
        side.canCollapse = false

        let detailVC = NSHostingController(rootView: DetailRootView(store: store, draft: draft))
        detailVC.sizingOptions = []
        let detail = NSSplitViewItem(viewController: detailVC)
        detail.minimumThickness = 640

        split.addSplitViewItem(side)
        split.addSplitViewItem(detail)

        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: appearance)
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.toolbarStyle = .unified
        win.titlebarSeparatorStyle = .automatic
        win.title = "abra — \(store.selectedPane.title)"

        let tbDel = SnapshotToolbarDelegate()
        let tb = NSToolbar(identifier: "snapshot.\(store.selectedPane.rawValue)")
        tb.delegate = tbDel
        tb.displayMode = .iconOnly
        win.toolbar = tb
        win.contentViewController = split
        win.setFrame(NSRect(origin: .zero, size: size), display: false)
        win.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        win.layoutIfNeeded()
        win.displayIfNeeded()
        if let closeBtn = win.standardWindowButton(.closeButton),
           url.lastPathComponent == "window-review-light.png" {
            let f = closeBtn.convert(closeBtn.bounds, to: nil)
            print("snapshot geometry: closeBtn=\(f), contentLayoutRect=\(win.contentLayoutRect), frame=\(win.frame)")
        }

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
