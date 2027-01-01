// Core.swift — Engine stdio client, CoreAudio capture + live RMS meter,
// global hotkey tap, paste injection, and ObservableObject UI state store.
//
// All business logic and persistence stay in the Python engine; AbraShell
// stays a thin, native macOS UI + platform layer over the stdio JSON protocol.

import AppKit
import AVFoundation
import CoreAudio
import Foundation
import os.lock
import ServiceManagement
import SwiftUI

// MARK: - engine location, resolved at runtime

let repoRoot: URL = {
    let fm = FileManager.default
    if let p = ProcessInfo.processInfo.environment["ABRA_ENGINE_DIR"] {
        return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
    }
    let installed = fm.homeDirectoryForCurrentUser.appendingPathComponent(".abra/engine")
    if fm.fileExists(atPath: installed.appendingPathComponent("pyproject.toml").path) {
        return installed
    }
    return URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AbraShell
        .deletingLastPathComponent()  // Sources
        .deletingLastPathComponent()  // mac
        .deletingLastPathComponent()  // shells
        .deletingLastPathComponent()  // repo root
}()

func playTone(_ name: String) {
    let path = repoRoot.appendingPathComponent("abra/shell/assets/sounds/\(name)").path
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = [path]
    try? p.run()
}

// MARK: - shell log

let shellLog: FileHandle = {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/abra-shell.log")
    if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    guard let h = try? FileHandle(forWritingTo: url) else { return .standardError }
    _ = try? h.seekToEnd()
    return h
}()

func slog(_ msg: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    shellLog.write(Data("\(stamp) \(msg)\n".utf8))
    FileHandle.standardError.write(Data("\(msg)\n".utf8))
}

// MARK: - shared models (snake_case wire decoding)

struct DictRule: Identifiable, Equatable {
    var id: String { "\(builtin ? "b" : "u"):\(heard)" }
    let heard: String
    let replacement: String
    let builtin: Bool

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let heard = d["from"] as? String,
              let replacement = d["to"] as? String else { return nil }
        self.heard = heard
        self.replacement = replacement
        self.builtin = d["builtin"] as? Bool ?? false
    }
}

struct MemoryEntry: Identifiable, Equatable {
    let id: Int
    let heard: String
    let corrected: String
    let contextHint: String
    let source: String
    let count: Int
    let lastSeenAt: String

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let id = d["id"] as? Int,
              let heard = d["heard"] as? String,
              let corrected = d["corrected"] as? String else { return nil }
        self.id = id
        self.heard = heard
        self.corrected = corrected
        self.contextHint = d["context_hint"] as? String ?? ""
        self.source = d["source"] as? String ?? "user_edit"
        self.count = d["count"] as? Int ?? 1
        self.lastSeenAt = d["last_seen_at"] as? String ?? ""
    }
}

struct ReviewSegment: Equatable {
    let kind: String  // "same" | "delete" | "insert"
    let text: String

    init(kind: String, text: String) {
        self.kind = kind
        self.text = text
    }

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let kind = d["kind"] as? String,
              let text = d["text"] as? String else { return nil }
        self.kind = kind
        self.text = text
    }
}

struct ProjectCount: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let count: Int

    init(name: String, count: Int) {
        self.name = name
        self.count = count
    }

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let name = d["name"] as? String,
              let count = d["count"] as? Int else { return nil }
        self.name = name
        self.count = count
    }
}

struct ReviewSessionUndo: Equatable {
    let clipId: Int
    let reviewedAt: String
    let actionLabel: String
}

func formatRelativeAge(_ isoString: String) -> String {
    guard !isoString.isEmpty else { return "" }
    let f1 = ISO8601DateFormatter()
    f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let f2 = ISO8601DateFormatter()
    f2.formatOptions = [.withInternetDateTime]
    guard let date = f1.date(from: isoString) ?? f2.date(from: isoString) else {
        return String(isoString.prefix(10))
    }
    let delta = max(0, Int(Date().timeIntervalSince(date)))
    if delta < 60 { return "now" }
    if delta < 3600 { return "\(delta / 60)m" }
    if delta < 86_400 { return "\(delta / 3600)h" }
    if delta < 86_400 * 14 { return "\(delta / 86_400)d" }
    let df = DateFormatter()
    df.dateStyle = .short
    df.timeStyle = .none
    return df.string(from: date)
}

func buildDiffAttributed(
    segments: [ReviewSegment],
    fallback: String,
    highlightBackground: Bool,
    isDark: Bool
) -> AttributedString {
    let inkColor = isDark
        ? Color(red: 0.961, green: 0.961, blue: 0.949)
        : Color(red: 0.039, green: 0.039, blue: 0.039)
    let delColor = isDark
        ? Color(red: 0.565, green: 0.565, blue: 0.588)
        : Color(red: 0.388, green: 0.388, blue: 0.408)
    let insBg = isDark
        ? Color(red: 0.961, green: 0.961, blue: 0.949).opacity(0.15)
        : Color(red: 0.039, green: 0.039, blue: 0.039).opacity(0.11)

    guard !segments.isEmpty else {
        var plain = AttributedString(fallback)
        plain.foregroundColor = inkColor
        return plain
    }
    var out = AttributedString()
    for (idx, seg) in segments.enumerated() {
        if idx > 0 {
            var sp = AttributedString(" ")
            sp.foregroundColor = inkColor
            out.append(sp)
        }
        var piece = AttributedString(seg.text)
        switch seg.kind {
        case "delete":
            piece.strikethroughStyle = .single
            piece.foregroundColor = delColor
        case "insert":
            piece.foregroundColor = inkColor
            if highlightBackground {
                piece.backgroundColor = insBg
                piece.underlineStyle = .single
            }
            piece.inlinePresentationIntent = .stronglyEmphasized
        default:
            piece.foregroundColor = inkColor
        }
        out.append(piece)
    }
    return out
}

func buildSnippetSegments(segments: [ReviewSegment]) -> [ReviewSegment] {
    guard !segments.isEmpty else { return [] }
    guard let firstChangeIdx = segments.firstIndex(where: { $0.kind != "same" }) else {
        return segments
    }
    var trimmed: [ReviewSegment] = []
    if firstChangeIdx > 0 {
        let beforeText = segments[0..<firstChangeIdx].map(\.text).joined(separator: " ")
        let words = beforeText.split(separator: " ")
        if words.count > 6 {
            let tail = words.suffix(6).joined(separator: " ")
            trimmed.append(ReviewSegment(kind: "same", text: "… " + tail))
        } else if !beforeText.isEmpty {
            trimmed.append(ReviewSegment(kind: "same", text: beforeText))
        }
    }
    let lastChangeIdx = segments.lastIndex(where: { $0.kind != "same" }) ?? firstChangeIdx
    for i in firstChangeIdx...lastChangeIdx {
        trimmed.append(segments[i])
    }
    if lastChangeIdx + 1 < segments.count {
        let afterText = segments[(lastChangeIdx + 1)...].map(\.text).joined(separator: " ")
        let words = afterText.split(separator: " ")
        if words.count > 10 {
            let head = words.prefix(10).joined(separator: " ")
            trimmed.append(ReviewSegment(kind: "same", text: head + " …"))
        } else if !afterText.isEmpty {
            trimmed.append(ReviewSegment(kind: "same", text: afterText))
        }
    }
    return trimmed
}

struct ReviewItem: Identifiable, Equatable {
    var id: Int { clipId }
    let clipId: Int
    let file: String
    let audioPath: String
    let startedAt: String
    let relativeAge: String
    let durationS: Double
    let finalText: String
    let teacherText: String
    let teacherModel: String
    let project: String
    let diff: String
    let segments: [ReviewSegment]
    let snippetSegments: [ReviewSegment]
    let changedWords: Int

    var fallbackText: String {
        diff.isEmpty ? finalText : diff
    }

    func diffAttributed(isDark: Bool) -> AttributedString {
        buildDiffAttributed(
            segments: segments,
            fallback: fallbackText,
            highlightBackground: true,
            isDark: isDark
        )
    }

    func snippetAttributed(isDark: Bool) -> AttributedString {
        buildDiffAttributed(
            segments: snippetSegments,
            fallback: fallbackText,
            highlightBackground: false,
            isDark: isDark
        )
    }

    static func == (lhs: ReviewItem, rhs: ReviewItem) -> Bool {
        lhs.clipId == rhs.clipId
            && lhs.finalText == rhs.finalText
            && lhs.teacherText == rhs.teacherText
            && lhs.changedWords == rhs.changedWords
            && lhs.audioPath == rhs.audioPath
    }

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let cid = d["clip_id"] as? Int,
              let finalText = d["final_text"] as? String else { return nil }
        self.clipId = cid
        self.file = d["file"] as? String ?? ""
        self.audioPath = d["audio_path"] as? String ?? ""
        let started = d["started_at"] as? String ?? ""
        self.startedAt = started
        self.relativeAge = formatRelativeAge(started)
        self.durationS = d["duration_s"] as? Double ?? 0
        self.finalText = finalText
        self.teacherText = d["teacher_text"] as? String ?? ""
        self.teacherModel = d["teacher_model"] as? String ?? ""
        self.project = d["project"] as? String ?? ""
        let rawDiff = d["diff"] as? String ?? ""
        self.diff = rawDiff
        let parsedSegs = (d["segments"] as? [Any] ?? []).compactMap(ReviewSegment.init)
        self.segments = parsedSegs
        self.snippetSegments = buildSnippetSegments(segments: parsedSegs)
        let cw = d["changed_words"] as? Int ?? max(1, parsedSegs.filter { $0.kind != "same" }.count)
        self.changedWords = cw
    }
}

struct RecentClipItem: Identifiable, Equatable {
    var id: Int { clipId }
    let clipId: Int
    let file: String
    let audioPath: String
    let startedAt: String
    let relativeAge: String
    let durationS: Double
    let sttMs: Double
    let repairMs: Double
    let rawText: String
    let finalText: String
    let corrected: String
    let status: String
    let repaired: Bool
    let project: String

    var displayText: String {
        corrected.isEmpty ? finalText : corrected
    }

    var totalMs: Int {
        Int((sttMs + repairMs).rounded())
    }

    func withCorrected(_ newText: String) -> RecentClipItem {
        RecentClipItem(
            clipId: clipId, file: file, audioPath: audioPath,
            startedAt: startedAt, relativeAge: relativeAge, durationS: durationS,
            sttMs: sttMs, repairMs: repairMs, rawText: rawText,
            finalText: finalText, corrected: newText, status: "user_edit",
            repaired: repaired, project: project
        )
    }

    init(
        clipId: Int, file: String, audioPath: String, startedAt: String, relativeAge: String,
        durationS: Double, sttMs: Double, repairMs: Double, rawText: String,
        finalText: String, corrected: String, status: String, repaired: Bool, project: String
    ) {
        self.clipId = clipId
        self.file = file
        self.audioPath = audioPath
        self.startedAt = startedAt
        self.relativeAge = relativeAge
        self.durationS = durationS
        self.sttMs = sttMs
        self.repairMs = repairMs
        self.rawText = rawText
        self.finalText = finalText
        self.corrected = corrected
        self.status = status
        self.repaired = repaired
        self.project = project
    }

    init?(_ obj: Any) {
        guard let d = obj as? [String: Any],
              let cid = d["clip_id"] as? Int else { return nil }
        self.clipId = cid
        self.file = d["file"] as? String ?? ""
        self.audioPath = d["audio_path"] as? String ?? ""
        let started = d["started_at"] as? String ?? ""
        self.startedAt = started
        self.relativeAge = formatRelativeAge(started)
        self.durationS = d["duration_s"] as? Double ?? 0
        self.sttMs = d["stt_ms"] as? Double ?? 0
        self.repairMs = d["repair_ms"] as? Double ?? 0
        self.rawText = d["raw_text"] as? String ?? ""
        self.finalText = d["final_text"] as? String ?? ""
        self.corrected = d["corrected"] as? String ?? ""
        self.status = d["status"] as? String ?? "pending"
        self.repaired = d["repaired"] as? Bool ?? false
        self.project = d["project"] as? String ?? ""
    }
}

struct EngineStatusInfo: Equatable {
    var minimal: Bool = false
    var sttBackend: String = ""
    var sttModel: String = ""
    var sttAdapter: String = ""
    var repairProvider: String = "none"
    var repairModel: String = ""
    var repairIsLocal: Bool = false
    var repairFallbackProvider: String = ""
    var contextEnabled: Bool = false
    var memoryEnabled: Bool = false
    var memoryCount: Int = 0
    var editWatcherEnabled: Bool = false
    var flaggedCount: Int = 0
    var clipStatusCounts: [String: Int] = [:]

    var verifiedClipCount: Int {
        (clipStatusCounts["teacher_approved"] ?? 0)
            + (clipStatusCounts["user_edit"] ?? 0)
            + (clipStatusCounts["teacher_agreed"] ?? 0)
    }

    var shortSttName: String {
        let low = sttModel.lowercased()
        if low.contains("cohere") { return "Cohere Transcribe 2.0" }
        if low.contains("parakeet") { return "Parakeet TDT v3" }
        let tail = sttModel.split(separator: "/").last.map(String.init) ?? sttModel
        return tail.isEmpty ? "Local STT" : tail
    }

    var shortRepairName: String {
        if repairProvider.isEmpty || repairProvider == "none" {
            return "Local only"
        }
        let prov: String
        switch repairProvider.lowercased() {
        case "groq": prov = "Groq"
        case "gemini": prov = "Gemini"
        case "anthropic": prov = "Claude"
        case "openai_compat": prov = "Custom"
        default: prov = repairProvider.capitalized
        }
        let shortModel = repairModel.split(separator: "/").last.map(String.init) ?? repairModel
        return shortModel.isEmpty ? prov : "\(prov) · \(shortModel)"
    }

    init() {}

    init(_ d: [String: Any]) {
        self.minimal = d["minimal"] as? Bool ?? false
        self.sttBackend = d["stt_backend"] as? String ?? ""
        self.sttModel = d["stt_model"] as? String ?? ""
        self.sttAdapter = d["stt_adapter"] as? String ?? ""
        self.repairProvider = d["repair_provider"] as? String ?? "none"
        self.repairModel = d["repair_model"] as? String ?? ""
        self.repairIsLocal = d["repair_is_local"] as? Bool ?? false
        self.repairFallbackProvider = d["repair_fallback_provider"] as? String ?? ""
        self.contextEnabled = d["context_enabled"] as? Bool ?? false
        self.memoryEnabled = d["memory_enabled"] as? Bool ?? false
        self.memoryCount = d["memory_count"] as? Int ?? 0
        self.editWatcherEnabled = d["edit_watcher_enabled"] as? Bool ?? false
        self.flaggedCount = d["flagged_count"] as? Int ?? 0
        if let rawCounts = d["clip_status_counts"] as? [String: Any] {
            var parsed: [String: Int] = [:]
            for (k, v) in rawCounts {
                if let n = v as? Int { parsed[k] = n }
            }
            self.clipStatusCounts = parsed
        }
    }
}

struct EngineConfigInfo: Equatable {
    var configPath: String = "~/.abra/config.toml"
    var minimal: Bool = false
    var sttBackend: String = "auto"
    var sttModel: String = "mlx-community/cohere-transcribe-2.0-8bit"
    var sttLanguage: String = "en"
    var sttAdapter: String = ""
    var sttKeepWarm: Bool = true
    var repairEnabled: Bool = false
    var repairProvider: String = "none"
    var repairModel: String = ""
    var repairBaseUrl: String = ""
    var repairStyle: String = "faithful"
    var repairFallbackProvider: String = ""
    var repairFallbackModel: String = ""
    var hasRepairApiKey: Bool = false
    var hasFallbackApiKey: Bool = false
    var hasTeacherApiKey: Bool = false
    var contextEnabled: Bool = true
    var includeScreenLines: Bool = false
    var memoryEnabled: Bool = true
    var editWatcherEnabled: Bool = true
    var autoTeacherEnabled: Bool = false
    var autoFinetuneEnabled: Bool = false
    var activeAdapterExists: Bool = false
    var activeAdapterName: String = ""
    var previousAdapterExists: Bool = false

    init() {}

    init(_ d: [String: Any]) {
        self.configPath = d["config_path"] as? String ?? "~/.abra/config.toml"
        self.minimal = d["minimal"] as? Bool ?? false
        self.sttBackend = d["stt_backend"] as? String ?? "auto"
        self.sttModel = d["stt_model"] as? String ?? "mlx-community/cohere-transcribe-2.0-8bit"
        self.sttLanguage = d["stt_language"] as? String ?? "en"
        if !self.sttLanguage.isEmpty && ProcessInfo.processInfo.environment["ABRA_SNAPSHOT_DIR"] == nil {
            UserDefaults.standard.set(self.sttLanguage, forKey: "last_stt_language")
        }
        self.sttAdapter = d["stt_adapter"] as? String ?? ""
        self.sttKeepWarm = d["stt_keep_warm"] as? Bool ?? true
        self.repairEnabled = d["repair_enabled"] as? Bool ?? false
        self.repairProvider = d["repair_provider"] as? String ?? "none"
        self.repairModel = d["repair_model"] as? String ?? ""
        self.repairBaseUrl = d["repair_base_url"] as? String ?? ""
        self.repairStyle = d["repair_style"] as? String ?? "faithful"
        self.repairFallbackProvider = d["repair_fallback_provider"] as? String ?? ""
        self.repairFallbackModel = d["repair_fallback_model"] as? String ?? ""
        self.hasRepairApiKey = d["has_repair_api_key"] as? Bool ?? false
        self.hasFallbackApiKey = d["has_fallback_api_key"] as? Bool ?? false
        self.hasTeacherApiKey = d["has_teacher_api_key"] as? Bool ?? false
        self.contextEnabled = d["context_enabled"] as? Bool ?? true
        self.includeScreenLines = d["include_screen_lines"] as? Bool ?? false
        self.memoryEnabled = d["memory_enabled"] as? Bool ?? true
        self.editWatcherEnabled = d["edit_watcher_enabled"] as? Bool ?? true
        self.autoTeacherEnabled = d["auto_teacher_enabled"] as? Bool ?? false
        self.autoFinetuneEnabled = d["auto_finetune_enabled"] as? Bool ?? false
        self.activeAdapterExists = d["active_adapter_exists"] as? Bool ?? false
        self.activeAdapterName = d["active_adapter_name"] as? String ?? ""
        self.previousAdapterExists = d["previous_adapter_exists"] as? Bool ?? false
    }
}

struct LearningStatusInfo: Equatable {
    var autoTeacherEnabled: Bool = false
    var autoFinetuneEnabled: Bool = false
    var teacherRunning: Bool = false
    var finetuneRunning: Bool = false
    var teacherPaused: Bool = false
    var teacherLastRunAt: String = ""
    var teacherLastStatus: String = "idle"
    var teacherLastError: String = ""
    var teacherLastProcessed: Int = 0
    var teacherLastAgreed: Int = 0
    var teacherLastFlagged: Int = 0
    var teacherLastNoise: Int = 0
    var finetuneLastRunAt: String = ""
    var finetuneLastStatus: String = "idle"
    var finetuneLastError: String = ""
    var finetuneLastWerBefore: Double? = nil
    var finetuneLastWerAfter: Double? = nil
    var finetunePromoted: Bool = false
    var verifiedClips: Int = 0
    var unreviewedClips: Int = 0
    var flaggedCount: Int = 0
    var minClipsForFinetune: Int = 50
    var finetuneSupported: Bool = true
    var adapterSwapSeq: Int = 0
    var adapterSwapPending: Bool = false
    var finetuneLogPath: String = "~/Library/Logs/abra-finetune.log"

    var isBusy: Bool { teacherRunning || finetuneRunning || adapterSwapPending }

    init() {}

    init(_ d: [String: Any]) {
        self.autoTeacherEnabled = d["auto_teacher_enabled"] as? Bool ?? false
        self.autoFinetuneEnabled = d["auto_finetune_enabled"] as? Bool ?? false
        self.teacherRunning = d["teacher_running"] as? Bool ?? false
        self.finetuneRunning = d["finetune_running"] as? Bool ?? false
        self.teacherPaused = d["teacher_paused"] as? Bool ?? false
        self.teacherLastRunAt = d["teacher_last_run_at"] as? String ?? ""
        self.teacherLastStatus = d["teacher_last_status"] as? String ?? "idle"
        self.teacherLastError = d["teacher_last_error"] as? String ?? ""
        self.teacherLastProcessed = d["teacher_last_processed"] as? Int ?? 0
        self.teacherLastAgreed = d["teacher_last_agreed"] as? Int ?? 0
        self.teacherLastFlagged = d["teacher_last_flagged"] as? Int ?? 0
        self.teacherLastNoise = d["teacher_last_noise"] as? Int ?? 0
        self.finetuneLastRunAt = d["finetune_last_run_at"] as? String ?? ""
        self.finetuneLastStatus = d["finetune_last_status"] as? String ?? "idle"
        self.finetuneLastError = d["finetune_last_error"] as? String ?? ""
        self.finetuneLastWerBefore = d["finetune_last_wer_before"] as? Double
        self.finetuneLastWerAfter = d["finetune_last_wer_after"] as? Double
        self.finetunePromoted = d["finetune_promoted"] as? Bool ?? false
        self.verifiedClips = d["verified_clips"] as? Int ?? 0
        self.unreviewedClips = d["unreviewed_clips"] as? Int ?? 0
        self.flaggedCount = d["flagged_count"] as? Int ?? 0
        self.minClipsForFinetune = d["min_clips_for_finetune"] as? Int ?? 50
        self.finetuneSupported = d["finetune_supported"] as? Bool ?? true
        self.adapterSwapSeq = d["adapter_swap_seq"] as? Int ?? 0
        self.adapterSwapPending = d["adapter_swap_pending"] as? Bool ?? false
        self.finetuneLogPath = d["finetune_log_path"] as? String ?? "~/Library/Logs/abra-finetune.log"
    }
}

enum HudPhase: Equatable {
    case hidden
    case recording
    case handsFree
    case wakeEngaged
    case processing(label: String)
    case done(summary: String)
    case action(icon: String, label: String)
    case error(message: String)
}

enum Pane: String, CaseIterable, Identifiable {
    case history
    case review
    case dictionary
    case memory
    case general
    case speech
    case learning

    var id: String { rawValue }

    var title: String {
        switch self {
        case .history: return "History"
        case .review: return "Review"
        case .dictionary: return "Dictionary"
        case .memory: return "Memory"
        case .general: return "General"
        case .speech: return "Models"
        case .learning: return "Personalization"
        }
    }

    var icon: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .review: return "text.badge.checkmark"
        case .dictionary: return "character.book.closed"
        case .memory: return "bookmark"
        case .general: return "gearshape"
        case .speech: return "waveform"
        case .learning: return "slider.horizontal.3"
        }
    }

    var isSettings: Bool {
        switch self {
        case .general, .speech, .learning: return true
        default: return false
        }
    }
}

// MARK: - shared clip audio player

@MainActor
final class ClipAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playingPath: String?
    @Published var isPlaying: Bool = false
    @Published var currentTime: TimeInterval = 0
    @Published var duration: TimeInterval = 0

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(path: String) {
        guard !path.isEmpty else { return }
        if playingPath == path, let p = player {
            if p.isPlaying {
                p.pause()
                isPlaying = false
                stopTimer()
            } else {
                p.play()
                isPlaying = true
                startTimer()
            }
            return
        }
        play(path: path)
    }

    func play(path: String) {
        stop()
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path),
              let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.delegate = self
        p.prepareToPlay()
        player = p
        playingPath = path
        duration = max(0.01, p.duration)
        currentTime = 0
        if p.play() {
            isPlaying = true
            startTimer()
        }
    }

    func seek(path: String, fraction: Double) {
        let clamped = min(max(fraction, 0), 1)
        if playingPath != path {
            let url = URL(fileURLWithPath: path)
            guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
            stop()
            p.delegate = self
            p.prepareToPlay()
            player = p
            playingPath = path
            duration = max(0.01, p.duration)
        }
        guard let p = player else { return }
        let target = clamped * max(0.01, p.duration)
        p.currentTime = target
        currentTime = target
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        playingPath = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                if !p.isPlaying {
                    self.isPlaying = false
                    self.stopTimer()
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = 0
        }
    }
}

// MARK: - observable shell state

@MainActor
final class AbraStore: ObservableObject {
    @Published var engineReady = false
    @Published var engineStateLabel = "Starting…"
    @Published var errorMessage: String?
    @Published var needsEngineRestart = false
    @Published var status = EngineStatusInfo()
    @Published var config = EngineConfigInfo()
    @Published var learning = LearningStatusInfo()
    @Published var configLoaded = false
    @Published var latestClip: RecentClipItem? = nil
    @Published var recentClips: [RecentClipItem] = []
    @Published var recentTotal: Int = 0
    @Published var recentNextCursor: Int? = nil
    @Published var dictRules: [DictRule] = []
    @Published var dictPath: String = "~/.abra/vocab.local.toml"
    @Published var memoryEntries: [MemoryEntry] = []
    @Published var reviewItems: [ReviewItem] = []
    @Published var reviewTotal: Int = 0
    @Published var reviewNextCursor: Int? = nil
    @Published var reviewProjects: [ProjectCount] = []
    @Published var reviewedThisSession: Int = 0
    @Published var lastReviewUndo: ReviewSessionUndo? = nil
    @Published var selectedPane: Pane = .review

    // Shared audio player for Review & History inspectors
    let audioPlayer = ClipAudioPlayer()

    // Triggers for menu shortcuts (⌘F) & toolbar refresh animation
    @Published var focusSearchNonce: Int = 0
    @Published var isRefreshing: Bool = false
    @Published var refreshCompletedNonce: Int = 0

    // Live HUD state
    @Published var hudPhase: HudPhase = .hidden
    @Published var hudLevels: [CGFloat] = [0.15, 0.15, 0.15, 0.15, 0.15]
    @Published var hudLiveCommitted: String = ""
    @Published var hudLivePartial: String = ""
    @Published var toastMessage: String?

    // Native TinyASR reflex layer state
    let tinyAsrCompiledIn: Bool = TinyASRRuntime.isCompiledIn
    @Published var tinyAsrInstalled: Bool = false
    @Published var tinyAsrLoaded: Bool = false
    @Published var tinyAsrLoadMs: Double = 0
    @Published var tinyAsrDownloading: Bool = false
    @Published var tinyAsrDownloadProgress: Double = 0
    @Published var tinyAsrDownloadLabel: String = ""
    @Published var tinyAsrError: String?
    @Published var handsFreeActive: Bool = false
    @Published var wakeState: WakeListeningState = .off

    var effectiveWakeWord: String {
        WakeWordParser.sanitizeWakeWord(wakeWord)
    }

    /// Fail-closed check for remote network hooks: treat Minimal mode as active
    /// until config has loaded or whenever either live status or saved config enables it.
    var effectiveMinimalForRemoteHooks: Bool {
        !configLoaded || status.minimal || config.minimal
    }

    /// Set to `false` in headless snapshot tests so UI fixtures never mutate real UserDefaults.
    var persistShellPrefs: Bool = true

    // Shell preferences (UserDefaults)
    @Published var reflexMode: ReflexMode = {
        let raw = UserDefaults.standard.string(forKey: "reflex_mode") ?? ReflexMode.dual.rawValue
        return ReflexMode(rawValue: raw) ?? .dual
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(reflexMode.rawValue, forKey: "reflex_mode") }
            onReflexModeChanged?(reflexMode)
        }
    }
    @Published var livePreviewEnabled: Bool = {
        UserDefaults.standard.object(forKey: "live_preview_enabled") as? Bool ?? true
    }() {
        didSet { if persistShellPrefs { UserDefaults.standard.set(livePreviewEnabled, forKey: "live_preview_enabled") } }
    }
    @Published var handsFreeEnabled: Bool = {
        UserDefaults.standard.object(forKey: "hands_free_enabled") as? Bool ?? true
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(handsFreeEnabled, forKey: "hands_free_enabled") }
            onHandsFreePrefChanged?(handsFreeEnabled)
        }
    }
    @Published var voiceEditingEnabled: Bool = {
        UserDefaults.standard.object(forKey: "voice_editing_enabled") as? Bool ?? true
    }() {
        didSet { if persistShellPrefs { UserDefaults.standard.set(voiceEditingEnabled, forKey: "voice_editing_enabled") } }
    }
    @Published var wakeWordEnabled: Bool = {
        UserDefaults.standard.object(forKey: "wake_word_enabled") as? Bool ?? false
    }() {
        didSet {
            if persistShellPrefs {
                UserDefaults.standard.set(wakeWordEnabled, forKey: "wake_word_enabled")
            }
            onWakeWordPrefChanged?(wakeWordEnabled)
        }
    }
    @Published var wakeWord: String = {
        let saved = UserDefaults.standard.string(forKey: "wake_word") ?? WakeWordParser.defaultWakeWord
        return WakeWordParser.sanitizeWakeWord(saved)
    }() {
        didSet {
            let sanitized = WakeWordParser.sanitizeWakeWord(wakeWord)
            if persistShellPrefs {
                UserDefaults.standard.set(sanitized, forKey: "wake_word")
            }
            onWakeWordChanged?(sanitized)
        }
    }
    @Published var commandHookEnabled: Bool = {
        UserDefaults.standard.object(forKey: "command_hook_enabled") as? Bool ?? false
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(commandHookEnabled, forKey: "command_hook_enabled") }
        }
    }
    @Published var commandHookTarget: String = {
        UserDefaults.standard.string(forKey: "command_hook_target") ?? ""
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(commandHookTarget, forKey: "command_hook_target") }
        }
    }
    @Published var commandHookRouteMode: CommandHookRouteMode = {
        let raw = UserDefaults.standard.string(forKey: "command_hook_route_mode") ?? CommandHookRouteMode.prefixOnly.rawValue
        return CommandHookRouteMode(rawValue: raw) ?? .prefixOnly
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(commandHookRouteMode.rawValue, forKey: "command_hook_route_mode") }
        }
    }
    @Published var commandHookIncludeSelection: Bool = {
        UserDefaults.standard.object(forKey: "command_hook_include_selection") as? Bool ?? false
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(commandHookIncludeSelection, forKey: "command_hook_include_selection") }
        }
    }
    @Published var hotkey: Hotkey = .saved {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(hotkey.rawValue, forKey: "hotkey") }
            onHotkeyChanged?(hotkey)
        }
    }
    @Published var hudEnabled: Bool = {
        UserDefaults.standard.object(forKey: "hud_enabled") as? Bool ?? true
    }() {
        didSet {
            if persistShellPrefs { UserDefaults.standard.set(hudEnabled, forKey: "hud_enabled") }
            if !hudEnabled { onHudDisabled?() }
        }
    }
    @Published var soundsEnabled: Bool = {
        UserDefaults.standard.object(forKey: "sounds_enabled") as? Bool ?? true
    }() {
        didSet { if persistShellPrefs { UserDefaults.standard.set(soundsEnabled, forKey: "sounds_enabled") } }
    }
    @Published var streamingEnabled: Bool = {
        if ProcessInfo.processInfo.environment["ABRA_STREAMING"] == "0" { return false }
        return UserDefaults.standard.object(forKey: "streaming_enabled") as? Bool ?? true
    }() {
        didSet { if persistShellPrefs { UserDefaults.standard.set(streamingEnabled, forKey: "streaming_enabled") } }
    }
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    let appVersion: String = {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }()
    let isDevBuild: Bool = {
        ProcessInfo.processInfo.environment["ABRA_ENGINE_DIR"] != nil
            || Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") == nil
    }()

    // Callbacks wired by AppDelegate
    var onHotkeyChanged: ((Hotkey) -> Void)?
    var onHudDisabled: (() -> Void)?
    var onRefreshAll: (() -> Void)?
    var onOpenPane: ((Pane) -> Void)?
    var onLoadMoreReview: (() -> Void)?
    var onLoadMoreHistory: (() -> Void)?
    var onSearchHistory: ((String) -> Void)?
    var onToggleLoginItem: ((Bool) -> Void)?
    var onCorrectClip: ((Int, String, @escaping (String?) -> Void) -> Void)?
    var onAddDictRule: ((String, String, @escaping (String?) -> Void) -> Void)?
    var onRemoveDictRule: ((String, @escaping (String?) -> Void) -> Void)?
    var onDeleteMemory: ((Int, @escaping (String?) -> Void) -> Void)?
    var onReviewDecide: ((Int, String, String?, @escaping (String?) -> Void) -> Void)?
    var onReviewDecideBatch: (([[String: Any]], @escaping (String?, Set<Int>, Set<Int>) -> Void) -> Void)?
    var onReviewUndo: ((Int, String, @escaping (String?) -> Void) -> Void)?
    var onSaveConfig: (([String: Any], Bool, @escaping (String?) -> Void) -> Void)?
    var onRollbackAdapter: ((@escaping (String?) -> Void) -> Void)?
    var onRunTeacherNow: ((@escaping (String?) -> Void) -> Void)?
    var onRunFinetuneNow: ((@escaping (String?) -> Void) -> Void)?
    var onRestartEngine: (() -> Void)?
    var onDownloadTinyAsr: ((Bool) -> Void)?
    var onReflexModeChanged: ((ReflexMode) -> Void)?
    var onHandsFreePrefChanged: ((Bool) -> Void)?
    var onToggleHandsFree: (() -> Void)?
    var onWakeWordPrefChanged: ((Bool) -> Void)?
    var onWakeWordChanged: ((String) -> Void)?
    var onToggleWakeStandby: (() -> Void)?
    var onTestCommandHook: ((@escaping (Result<String, Error>) -> Void) -> Void)?
    var onQuit: (() -> Void)?

    private var toastClearTask: DispatchWorkItem?
    private var undoClearTask: DispatchWorkItem?

    func setReviewUndo(_ undo: ReviewSessionUndo?) {
        undoClearTask?.cancel()
        lastReviewUndo = undo
        guard undo != nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.lastReviewUndo = nil }
        undoClearTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: item)
    }

    func showToast(_ msg: String) {
        toastClearTask?.cancel()
        toastMessage = msg
        let item = DispatchWorkItem { [weak self] in self?.toastMessage = nil }
        toastClearTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: item)
    }

    func pushLevel(_ rms: Float) {
        // Map mic RMS (~0.004 quiet .. ~0.12 loud) onto [0.16, 1.0]
        let clamped = min(max((Double(rms) - 0.003) / 0.085, 0.0), 1.0)
        let norm = CGFloat(pow(clamped, 0.65))
        let base = max(0.16, norm)
        // Symmetrical 5-bar organic wave centered on bar index 2
        let weights: [CGFloat] = [0.55, 0.85, 1.0, 0.82, 0.52]
        let prev = hudLevels
        hudLevels = (0..<5).map { i in
            let jitter = CGFloat.random(in: -0.06...0.06) * max(0.15, norm)
            let target = min(1.0, max(0.14, base * weights[i] + jitter))
            return prev[i] * 0.35 + target * 0.65
        }
    }
}

// MARK: - engine client (stdio JSON protocol)

private final class EngineTransport {
    let generation: Int
    let process: Process
    let toEngine: Pipe
    let fromEngine: Pipe
    var buffer = Data()

    init(generation: Int, process: Process, toEngine: Pipe, fromEngine: Pipe) {
        self.generation = generation
        self.process = process
        self.toEngine = toEngine
        self.fromEngine = fromEngine
    }

    func readLine() -> String? {
        while true {
            if let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            let chunk = fromEngine.fileHandleForReading.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
        }
    }

    func shutdown() {
        try? toEngine.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
    }
}

final class EngineClient {
    private let stateLock = NSLock()
    private var transport: EngineTransport?
    private var generation = 0
    private var nextId = 0
    private let queue = DispatchQueue(label: "abra.engine.io")
    private var intentionalStop = false
    private var restartAttempts = 0
    private static let maxRestarts = 5

    var onReady: ((String) -> Void)?
    var onRestarting: (() -> Void)?
    var onGaveUp: (() -> Void)?
    var onEvent: (([String: Any]) -> Void)?

    private func findUv() -> (String, [String]) {
        for c in ["/opt/homebrew/bin/uv", "/usr/local/bin/uv",
                  NSHomeDirectory() + "/.local/bin/uv"]
        where FileManager.default.isExecutableFile(atPath: c) {
            return (c, [])
        }
        return ("/usr/bin/env", ["uv"])
    }

    func start() {
        let old: EngineTransport?
        let gen: Int
        stateLock.lock()
        intentionalStop = false
        generation += 1
        gen = generation
        old = transport
        transport = nil
        stateLock.unlock()

        old?.shutdown()

        let toPipe = Pipe()
        let fromPipe = Pipe()
        let p = Process()
        let (uv, prefix) = findUv()
        p.currentDirectoryURL = repoRoot
        p.executableURL = URL(fileURLWithPath: uv)
        p.arguments = prefix + ["run", "abra-engine"]
        p.standardInput = toPipe
        p.standardOutput = fromPipe
        p.standardError = shellLog

        let fresh = EngineTransport(generation: gen, process: p, toEngine: toPipe, fromEngine: fromPipe)
        p.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrent = self.generation == gen
            let stopped = self.intentionalStop
            if isCurrent {
                self.transport = nil
            }
            guard isCurrent, !stopped else {
                self.stateLock.unlock()
                return
            }
            self.restartAttempts += 1
            let attempts = self.restartAttempts
            self.stateLock.unlock()

            guard attempts <= Self.maxRestarts else {
                slog("engine exited (status \(proc.terminationStatus)) — "
                     + "giving up after \(Self.maxRestarts) consecutive failures")
                DispatchQueue.main.async { self.onGaveUp?() }
                return
            }
            let delay = min(pow(2.0, Double(attempts - 1)), 30)
            slog("engine exited (status \(proc.terminationStatus)) — "
                 + "restart \(attempts)/\(Self.maxRestarts) in \(Int(delay))s")
            DispatchQueue.main.async { self.onRestarting?() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let stillGen = self.generation == gen && !self.intentionalStop
                self.stateLock.unlock()
                if stillGen { self.start() }
            }
        }

        do { try p.run() } catch {
            slog("engine failed to launch: \(error.localizedDescription)")
            DispatchQueue.main.async { self.onRestarting?() }
            return
        }

        stateLock.lock()
        guard generation == gen else {
            stateLock.unlock()
            fresh.shutdown()
            return
        }
        transport = fresh
        stateLock.unlock()

        slog("engine started (pid \(p.processIdentifier))")
        queue.async { [weak self] in
            guard let self else { return }
            if let line = fresh.readLine() {
                let model = (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
                    .flatMap { $0?["model"] as? String } ?? "?"
                self.stateLock.lock()
                let stillCurrent = self.generation == gen
                if stillCurrent { self.restartAttempts = 0 }
                self.stateLock.unlock()
                if stillCurrent {
                    DispatchQueue.main.async { self.onReady?(model) }
                }
            }
        }
    }

    func restart() {
        slog("engine: intentional restart requested")
        let old: EngineTransport?
        let gen: Int
        stateLock.lock()
        intentionalStop = true
        restartAttempts = 0
        generation += 1
        gen = generation
        old = transport
        transport = nil
        stateLock.unlock()

        old?.shutdown()
        DispatchQueue.main.async { self.onRestarting?() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillPending = self.generation == gen
            self.stateLock.unlock()
            if stillPending { self.start() }
        }
    }

    func request(_ cmd: String, _ params: [String: Any] = [:]) -> [String: Any]? {
        queue.sync { [self] in
            stateLock.lock()
            let active = transport
            nextId += 1
            let reqId = nextId
            stateLock.unlock()

            guard let active, active.process.isRunning else {
                slog("\(cmd) skipped: engine not running")
                return nil
            }
            // Keep correlation "id" and "cmd" immutable even if params has colliding keys.
            var req: [String: Any] = params
            req["id"] = reqId
            req["cmd"] = cmd
            let data = try! JSONSerialization.data(withJSONObject: req)
            do {
                try active.toEngine.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
            } catch {
                slog("\(cmd): write to engine stdin failed: \(error.localizedDescription)")
                return nil
            }
            while let line = active.readLine() {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                else {
                    slog("\(cmd): unparseable engine line: \(line.prefix(300))")
                    return nil
                }
                if obj["id"] == nil {
                    if obj["event"] as? String != nil {
                        let handler = self.onEvent
                        DispatchQueue.main.async { handler?(obj) }
                    }
                    continue
                }
                guard let respId = obj["id"] as? Int, respId == reqId else {
                    continue
                }
                return obj
            }
            slog("\(cmd): EOF from engine stdout")
            return nil
        }
    }

    func transcribe(
        wav: URL,
        started: Double,
        ended: Double,
        confirmPaste: Bool = true,
        secondaryTranscript: String? = nil
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "wav": wav.path,
            "started": started,
            "ended": ended,
            "confirm_paste": confirmPaste,
        ]
        if let sec = secondaryTranscript, !sec.isEmpty {
            params["secondary_transcript"] = sec
        }
        return request("transcribe", params)
    }

    func pasteConfirmed(clipId: Int) -> [String: Any]? {
        request("paste_confirmed", ["clip_id": clipId])
    }

    func pasteCancel(clipId: Int) -> [String: Any]? {
        request("paste_cancel", ["clip_id": clipId])
    }

    func refineText(_ text: String, style: String = "crisp") -> [String: Any]? {
        request("refine_text", ["text": text, "style": style])
    }

    func streamStart(streamId: String, started: Double) -> [String: Any]? {
        request("stream_start", ["stream_id": streamId, "started": started])
    }

    func streamChunk(streamId: String, samples: [Float]) -> [String: Any]? {
        let b64 = samples.withUnsafeBytes { Data($0).base64EncodedString() }
        return request("stream_chunk", [
            "stream_id": streamId,
            "pcm_b64": b64,
            "format": "f32",
        ])
    }

    func streamEnd(
        streamId: String,
        ended: Double,
        confirmPaste: Bool = true,
        secondaryTranscript: String? = nil
    ) -> [String: Any]? {
        var params: [String: Any] = [
            "stream_id": streamId,
            "ended": ended,
            "confirm_paste": confirmPaste,
        ]
        if let sec = secondaryTranscript, !sec.isEmpty {
            params["secondary_transcript"] = sec
        }
        return request("stream_end", params)
    }

    func streamAbort(streamId: String) -> [String: Any]? {
        request("stream_abort", ["stream_id": streamId])
    }

    func stop() {
        let old: EngineTransport?
        stateLock.lock()
        intentionalStop = true
        generation += 1
        old = transport
        transport = nil
        stateLock.unlock()
        old?.shutdown()
    }
}

// MARK: - mic capture (one engine, session-long; armed flag gates it)

final class AudioCapture {
    static let sampleRate: Double = 16_000
    static let wedgeTimeout: TimeInterval = 6

    var onWedged: ((String) -> Void)?
    var onUnavailable: ((String) -> Void)?

    private let queue = DispatchQueue(label: "abra.audio")
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var rebuildPending = false
    private var rebuildFailures = 0
    private var wedged = false
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: sampleRate, channels: 1,
                                          interleaved: false)!
    private var samples: [Float] = []
    private var streamedCount = 0
    private var reflexStreamedCount = 0
    private var armed = false
    private let lock = NSLock()

    // Non-blocking RMS meter lock: the real-time audio tap uses trylock so it never
    // blocks on the UI timer.
    private var levelLock = os_unfair_lock_s()
    private var latestRMS: Float = 0

    func currentLevel() -> Float {
        os_unfair_lock_lock(&levelLock)
        let val = latestRMS
        os_unfair_lock_unlock(&levelLock)
        return val
    }

    private func trySetLevel(_ val: Float) {
        if os_unfair_lock_trylock(&levelLock) {
            latestRMS = val
            os_unfair_lock_unlock(&levelLock)
        }
    }

    private func clearLevel() {
        os_unfair_lock_lock(&levelLock)
        latestRMS = 0
        os_unfair_lock_unlock(&levelLock)
    }

    func start(completion: @escaping (Error?) -> Void) {
        run("startup") { [self] in
            do {
                try build()
                try engine?.start()
                engine?.pause()
                watchDefaultInput()
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    func arm(started: @escaping (Bool) -> Void) {
        clearLevel()
        run("start") { [self] in
            lock.lock(); samples = []; streamedCount = 0; reflexStreamedCount = 0; armed = true; lock.unlock()
            let ok = (try? engine?.start()) != nil
            if !ok { slog("audio: engine failed to start for capture") }
            DispatchQueue.main.async { started(ok) }
        }
    }

    func drainNewSamples() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard armed, samples.count > streamedCount else { return [] }
        let chunk = Array(samples[streamedCount..<samples.count])
        streamedCount = samples.count
        return chunk
    }

    func drainReflexSamples(discardBuffer: Bool = false) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        guard armed, samples.count > reflexStreamedCount else { return [] }
        let chunk = Array(samples[reflexStreamedCount..<samples.count])
        if discardBuffer {
            samples.removeAll(keepingCapacity: true)
            streamedCount = 0
            reflexStreamedCount = 0
        } else {
            reflexStreamedCount = samples.count
        }
        return chunk
    }

    func cancelCapture() {
        clearLevel()
        run("pause") { [self] in
            engine?.pause()
            lock.lock(); armed = false; samples = []; streamedCount = 0; reflexStreamedCount = 0; lock.unlock()
        }
    }

    func disarm(minSeconds: Double, completion: @escaping ([Float], [Float], Bool) -> Void) {
        clearLevel()
        run("pause") { [self] in
            engine?.pause()
            lock.lock()
            armed = false
            let all = samples
            let rem = streamedCount < samples.count ? Array(samples[streamedCount..<samples.count]) : []
            samples = []
            streamedCount = 0
            reflexStreamedCount = 0
            lock.unlock()
            let tooShort = Double(all.count) / AudioCapture.sampleRate < minSeconds
            DispatchQueue.main.async { completion(rem, all, tooShort) }
        }
    }

    func writeWavToTemp(_ captured: [Float], minSeconds: Double) -> URL? {
        writeWav(captured, minSeconds: minSeconds)
    }

    private func build() throws {
        let fresh = AVAudioEngine()
        let input = fresh.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "abra", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "no usable input device"])
        }
        let outFormat = outFormat
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [self] buf, _ in
            lock.lock(); let isArmed = armed; lock.unlock()
            guard isArmed else { return }
            let ratio = AudioCapture.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buf.frameLength) * ratio + 32)
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity)
            else { return }
            var fed = false
            var err: NSError?
            converter.convert(to: out, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buf
            }
            guard let data = out.floatChannelData, out.frameLength > 0 else { return }
            let count = Int(out.frameLength)
            let ptr = UnsafeBufferPointer(start: data[0], count: count)
            var sumSq: Float = 0
            for v in ptr { sumSq += v * v }
            trySetLevel(sqrt(sumSq / Float(count)))

            lock.lock()
            if armed {
                samples.append(contentsOf: ptr)
            }
            lock.unlock()
        }
        fresh.prepare()

        if let old = engine {
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            old.inputNode.removeTap(onBus: 0)
            old.stop()
        }
        engine = fresh
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: fresh, queue: nil
        ) { [weak self, weak fresh] _ in
            self?.queue.async {
                guard let self, let fresh, self.engine === fresh else { return }
                self.scheduleRebuild("engine configuration changed")
            }
        }
    }

    private func watchDefaultInput() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &addr, queue
        ) { [weak self] _, _ in
            self?.scheduleRebuild("default input device changed")
        }
    }

    private func scheduleRebuild(_ reason: String, delay: TimeInterval = 0.3) {
        guard !rebuildPending else { return }
        rebuildPending = true
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            rebuildPending = false
            run("rebuild") { [self] in
                slog("audio: \(reason) — rebuilding capture engine")
                do {
                    try build()
                    lock.lock(); let recording = armed; lock.unlock()
                    if recording { try engine?.start() }
                    rebuildFailures = 0
                } catch {
                    rebuildFailures += 1
                    guard rebuildFailures <= 5 else {
                        slog("audio: rebuild failed: \(error.localizedDescription) — "
                             + "giving up until the next device change")
                        rebuildFailures = 0
                        DispatchQueue.main.async { [self] in
                            onUnavailable?("mic unavailable after device change — see ~/Library/Logs/abra-shell.log")
                        }
                        return
                    }
                    let retry = pow(2.0, Double(rebuildFailures - 1))
                    slog("audio: rebuild failed: \(error.localizedDescription) — "
                         + "retry \(rebuildFailures)/5 in \(Int(retry))s")
                    scheduleRebuild("retry after failed rebuild", delay: retry)
                }
            }
        }
    }

    private func run(_ what: String, _ op: @escaping () -> Void) {
        queue.async { [self] in
            let group = DispatchGroup()
            group.enter()
            let began = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.wedgeTimeout) { [self] in
                guard group.wait(timeout: .now()) == .timedOut, !wedged else { return }
                wedged = true
                onWedged?(what)
            }
            op()
            group.leave()
            let took = Date().timeIntervalSince(began)
            if took >= Self.wedgeTimeout {
                DispatchQueue.main.async { [self] in
                    slog("audio: \(what) returned after \(Int(took))s")
                    wedged = false
                }
            }
        }
    }

    private func writeWav(_ captured: [Float], minSeconds: Double) -> URL? {
        guard Double(captured.count) / AudioCapture.sampleRate >= minSeconds else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("abra-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: AudioCapture.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
        ]
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buf = AVAudioPCMBuffer(pcmFormat: outFormat,
                                         frameCapacity: AVAudioFrameCount(captured.count))
        else { return nil }
        buf.frameLength = AVAudioFrameCount(captured.count)
        captured.withUnsafeBufferPointer { src in
            buf.floatChannelData![0].update(from: src.baseAddress!, count: captured.count)
        }
        try? file.write(from: buf)
        return url
    }
}

// MARK: - paste injection (with coalesced clipboard save/restore)

let abraSyntheticEventTag: Int64 = 0x4142_5241  // "ABRA"

@MainActor
private final class PasteClipboardCoordinator {
    static let shared = PasteClipboardCoordinator()
    private var savedOriginal: String?
    private var hasSavedOriginal = false
    private var restoreWork: DispatchWorkItem?

    func paste(_ text: String) {
        let pb = NSPasteboard.general
        restoreWork?.cancel()
        if !hasSavedOriginal {
            savedOriginal = pb.string(forType: .string)
            hasSavedOriginal = true
        }
        pb.clearContents()
        pb.setString(text, forType: .string)

        let src = CGEventSource(stateID: .privateState)
        if let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
           let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false) {
            vDown.flags = .maskCommand
            vUp.flags = .maskCommand
            vDown.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            vUp.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            vDown.post(tap: .cghidEventTap)
            vUp.post(tap: .cghidEventTap)
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let old = self.savedOriginal {
                pb.clearContents()
                pb.setString(old, forType: .string)
            }
            self.savedOriginal = nil
            self.hasSavedOriginal = false
            self.restoreWork = nil
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: work)
    }

    /// Write `text` to the system clipboard and cancel any pending pasteboard restore
    /// so an earlier `pasteAtCursor` can never overwrite an explicit copy.
    func copy(_ text: String) {
        restoreWork?.cancel()
        restoreWork = nil
        savedOriginal = nil
        hasSavedOriginal = false
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

@MainActor
func pasteAtCursor(_ text: String) {
    PasteClipboardCoordinator.shared.paste(text)
}

@MainActor
func copyToClipboard(_ text: String) {
    PasteClipboardCoordinator.shared.copy(text)
}

// MARK: - global hotkey via CGEventTap

enum Hotkey: String, CaseIterable, Identifiable {
    case fn = "Fn"
    case rightOption = "Right Option (⌥)"
    case rightCommand = "Right Command (⌘)"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .fn: return "Fn"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        }
    }

    var keyCode: Int64 {
        switch self {
        case .fn: return 63
        case .rightOption: return 61
        case .rightCommand: return 54
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .fn: return .maskSecondaryFn
        case .rightOption: return .maskAlternate
        case .rightCommand: return .maskCommand
        }
    }

    static var saved: Hotkey {
        Hotkey(rawValue: UserDefaults.standard.string(forKey: "hotkey") ?? "") ?? .fn
    }
}

final class HotkeyTap {
    var hotkey: Hotkey = .saved
    var doubleTapEnabled: Bool = true
    var isHandsFreeActive: Bool = false
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onCombo: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var onHandsFreeStopTap: (() -> Void)?
    var onExternalKeyDown: (() -> Void)?
    private var tap: CFMachPort?
    private var holding = false
    private var didCombo = false
    private var pressStartedInHandsFree = false
    private var pressTime: CFTimeInterval = 0
    private var lastShortTapReleaseTime: CFTimeInterval = 0

    func resetDoubleTap() {
        lastShortTapReleaseTime = 0
    }

    func start() -> Bool {
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let me = Unmanaged<HotkeyTap>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if type == .keyDown {
                // Ignore Abra's own synthetic Cmd+V / Backspace / Return events.
                if event.getIntegerValueField(.eventSourceUserData) == abraSyntheticEventTag {
                    return Unmanaged.passUnretained(event)
                }
                if me.holding {
                    me.holding = false
                    me.didCombo = true
                    me.lastShortTapReleaseTime = 0
                    if !me.pressStartedInHandsFree {
                        DispatchQueue.main.async { me.onCombo?() }
                    }
                }
                DispatchQueue.main.async { me.onExternalKeyDown?() }
                return Unmanaged.passUnretained(event)
            }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == me.hotkey.keyCode {
                let pressed = event.flags.contains(me.hotkey.flag)
                let now = CFAbsoluteTimeGetCurrent()
                if pressed && !me.holding {
                    me.holding = true
                    me.didCombo = false
                    me.pressTime = now
                    me.pressStartedInHandsFree = me.isHandsFreeActive
                    if !me.pressStartedInHandsFree {
                        DispatchQueue.main.async { me.onPress?() }
                    }
                } else if !pressed && me.holding {
                    me.holding = false
                    let held = now - me.pressTime
                    let isShortTap = !me.didCombo && held < 0.28
                    if me.pressStartedInHandsFree {
                        me.pressStartedInHandsFree = false
                        // Only a clean short tap stops hands-free; combos (e.g. Fn+arrow) pass through.
                        // Always reset double-tap timer so double-tapping to stop never re-starts hands-free.
                        if isShortTap {
                            me.lastShortTapReleaseTime = 0
                            DispatchQueue.main.async { me.onHandsFreeStopTap?() }
                        }
                    } else if isShortTap && me.doubleTapEnabled
                        && me.lastShortTapReleaseTime > 0
                        && (me.pressTime - me.lastShortTapReleaseTime) <= 0.35 {
                        me.lastShortTapReleaseTime = 0
                        DispatchQueue.main.async {
                            me.onRelease?()
                            me.onDoubleTap?()
                        }
                    } else {
                        me.lastShortTapReleaseTime = isShortTap ? now : 0
                        DispatchQueue.main.async { me.onRelease?() }
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap,
                                place: .headInsertEventTap,
                                options: .listenOnly,
                                eventsOfInterest: mask,
                                callback: callback,
                                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return false }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }
}

// MARK: - status tooltip

final class StatusTooltip: NSObject {
    private weak var button: NSStatusBarButton?
    private var latest = ""

    init(_ button: NSStatusBarButton) {
        self.button = button
        super.init()
        button.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    func set(_ text: String) {
        latest = text
        apply()
    }

    @objc(mouseEntered:) func mouseEntered(_ event: NSEvent) { apply() }
    @objc(mouseExited:) func mouseExited(_ event: NSEvent) {}

    private var pointerInside: Bool {
        guard let button, let window = button.window, window.isVisible else { return false }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        return button.visibleRect.contains(button.convert(inWindow, from: nil))
    }

    private func apply() {
        guard let button else { return }
        let want: String? = pointerInside ? latest : nil
        if button.toolTip != want { button.toolTip = want }
    }
}
