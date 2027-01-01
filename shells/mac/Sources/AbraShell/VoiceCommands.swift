// VoiceCommands.swift — Pure-Swift voice editing, self-correction, hands-free
// command parsing, Last-Utterance Buffer, and app-aware undo/keystroke injection.

import AppKit
import Foundation

// MARK: - Parsed voice actions

enum VoiceKeyAction: Equatable {
    case enter
    case newline
    case paragraph

    var feedbackLabel: String {
        switch self {
        case .enter: return "Pressed Enter"
        case .newline: return "New line"
        case .paragraph: return "New paragraph"
        }
    }
}

enum VoiceAction: Equatable {
    case paste(String)
    case scratchCurrent
    case undoLastPaste
    case undoAndPaste(String)
    case polishTurn(sendAfter: Bool)
    case stopHandsFree
    case keystroke(VoiceKeyAction)
}

// MARK: - Pure command & self-correction parser

enum VoiceCommandParser {
    private static let undoStandalone: Set<String> = [
        "scratch that",
        "undo that",
        "delete that",
        "erase that",
        "take that back",
    ]

    /// Phrases that only trigger as a complete standalone utterance (never inside a longer sentence,
    /// avoiding false positives like "Don't forget that." or "Can you cancel that?").
    private static let abortStandalone: Set<String> = [
        "cancel that",
        "never mind",
        "nevermind",
        "forget that",
    ]

    private static let stopHandsFreeStandalone: Set<String> = [
        "stop listening",
        "exit hands free",
        "stop hands free",
        "turn off hands free",
        "abra stop",
        "abra stop listening",
    ]

    private static let keyCommands: [String: VoiceKeyAction] = [
        "press enter": .enter,
        "hit enter": .enter,
        "send it": .enter,
        "new line": .newline,
        "newline": .newline,
        "new paragraph": .paragraph,
    ]

    /// Standalone whole-thought refinement commands (refines the current buffered
    /// turn in place; never matches inside longer sentences like "Can you polish that design?").
    private static let polishStandalone: Set<String> = [
        "polish that",
        "polish it",
        "tighten that",
        "rewrite that",
        "refine that",
        "make that clearer",
        "make that concise",
    ]

    private static let polishAndSendStandalone: Set<String> = [
        "polish and send",
        "polish that and send",
        "polish and send it",
        "tighten and send",
        "tighten that and send",
        "refine and send",
        "rewrite and send",
    ]

    /// Normalize text for exact standalone command matching (lowercase, strip edge punctuation,
    /// normalize hyphens/whitespace).
    static func normalizeCommand(_ text: String) -> String {
        let lower = text
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
        let allowed = lower.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
                return Character(scalar)
            }
            return " "
        }
        return String(allowed)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Parse a finalized utterance into a paste, self-corrected paste, undo, or hands-free command.
    static func parse(_ rawText: String, handsFree: Bool, voiceEditingEnabled: Bool) -> VoiceAction {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .paste("") }

        let norm = normalizeCommand(trimmed)

        if handsFree {
            if stopHandsFreeStandalone.contains(norm) {
                return .stopHandsFree
            }
            if let key = keyCommands[norm] {
                return .keystroke(key)
            }
        }

        if voiceEditingEnabled {
            // 0) Whole-thought polish ("Polish that.", "Tighten that.", "Polish and send.")
            if polishAndSendStandalone.contains(norm) {
                return .polishTurn(sendAfter: true)
            }
            if polishStandalone.contains(norm) {
                return .polishTurn(sendAfter: false)
            }

            // 1) Standalone undo ("Scratch that.", "Undo that.", "Wait, scratch that.", "No, scratch that.")
            if undoStandalone.contains(norm) || isCuePrefixedUndo(norm) {
                return .undoLastPaste
            }

            // 2) Standalone abort ("Never mind.", "Cancel that.", "Forget that.")
            if abortStandalone.contains(norm) {
                return .scratchCurrent
            }

            // 3) Leading "Scratch that, <replacement>" -> undo last paste + paste replacement
            if let replacement = extractLeadingScratchReplacement(trimmed) {
                return .undoAndPaste(replacement)
            }

            // 4) Mid-utterance or trailing ", scratch that" (strictly punctuation- or cue-bounded)
            if let rewritten = applyInlineScratch(trimmed) {
                return rewritten.isEmpty ? .scratchCurrent : .paste(rewritten)
            }
        }

        return .paste(trimmed)
    }

    /// Apply inline "scratch that" cleaning to live streaming captions so the pill
    /// visually wipes scratched clauses in real time.
    static func cleanStreamingPreview(_ rawText: String, voiceEditingEnabled: Bool) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard voiceEditingEnabled, !trimmed.isEmpty else { return trimmed }
        let norm = normalizeCommand(trimmed)
        if undoStandalone.contains(norm)
            || abortStandalone.contains(norm)
            || polishStandalone.contains(norm)
            || polishAndSendStandalone.contains(norm) {
            return ""
        }
        if let replacement = extractLeadingScratchReplacement(trimmed) {
            return replacement
        }
        if let rewritten = applyInlineScratch(trimmed) {
            return rewritten
        }
        return trimmed
    }

    /// Matches `"Wait, scratch that."`, `"No wait, scratch that."`, `"Actually, undo that."`
    /// where only one or more cue words precede a standalone undo phrase.
    private static func isCuePrefixedUndo(_ norm: String) -> Bool {
        let cues: Set<String> = ["wait", "actually", "no", "sorry", "oops", "oh"]
        for undo in undoStandalone {
            let suffix = " " + undo
            guard norm.hasSuffix(suffix) else { continue }
            let prefixWords = norm.dropLast(suffix.count).split(separator: " ").map(String.init)
            if !prefixWords.isEmpty && prefixWords.allSatisfy({ cues.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Matches leading `"Scratch that, fix tests."` or `"Wait, scratch that. Fix tests."`
    /// where punctuation separates `"scratch that"` from the replacement text (never matching
    /// ordinary sentences like `"Scratch that off the list."` or `"No, scratch that idea."`).
    private static func extractLeadingScratchReplacement(_ text: String) -> String? {
        let pattern = #"(?i)^(?:(?:wait|actually|no|sorry|oops|oh)[\s,]+)*scratch\s+that\s*[,.;:!?…—-][\s,.;:!?…—-]*(.+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: fullRange),
              match.numberOfRanges >= 2,
              let restRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let remainder = String(text[restRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return nil }
        // Handle chained "Scratch that, A, scratch that, B" cleanly.
        let cleaned = applyInlineScratch(remainder) ?? remainder
        guard !cleaned.isEmpty else { return nil }
        return capitalizeFirstLetter(cleaned)
    }

    /// Matches mid-utterance or trailing `"scratch that"` preceded by a clause break
    /// (punctuation or correction cue) and followed by punctuation or end of string.
    /// Ordinary sentences ("Don't scratch that surface", "Can you cancel that?") never match.
    private static func applyInlineScratch(_ text: String) -> String? {
        let pattern = #"(?i)(?:[,.;:!?…—-]\s*|\b(?:wait|actually|no|sorry|oops|oh)\b[\s,]+)(?:wait[\s,]+)?scratch\s+that(?=$|[\s]*[,.;:!?…—-])[\s,.;:!?…—-]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: fullRange)
        guard let last = matches.last, let swiftRange = Range(last.range, in: text) else {
            return nil
        }
        let remainder = String(text[swiftRange.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return "" }
        return capitalizeFirstLetter(remainder)
    }

    private static func capitalizeFirstLetter(_ s: String) -> String {
        guard let first = s.first else { return s }
        if first.isLowercase {
            return first.uppercased() + s.dropFirst()
        }
        return s
    }
}

// MARK: - Last-Utterance Buffer (for post-paste undo & hands-free spacing)

struct PastedUtterance: Equatable {
    let id: UUID
    let text: String
    let charCount: Int
    let appBundleId: String
    let clipId: Int?
    let timestamp: Date
    let endedWithNewline: Bool

    init(
        id: UUID = UUID(),
        text: String,
        charCount: Int,
        appBundleId: String,
        clipId: Int?,
        timestamp: Date,
        endedWithNewline: Bool
    ) {
        self.id = id
        self.text = text
        self.charCount = charCount
        self.appBundleId = appBundleId
        self.clipId = clipId
        self.timestamp = timestamp
        self.endedWithNewline = endedWithNewline
    }
}

@MainActor
final class LastPasteBuffer {
    private var history: [PastedUtterance] = []
    private let maxItems = 12

    func record(text: String, appBundleId: String?, clipId: Int? = nil) {
        guard !text.isEmpty, let bundleId = appBundleId, !bundleId.isEmpty else { return }
        let item = PastedUtterance(
            text: text,
            charCount: text.count,
            appBundleId: bundleId,
            clipId: clipId,
            timestamp: Date(),
            endedWithNewline: text.hasSuffix("\n")
        )
        history.append(item)
        if history.count > maxItems {
            history.removeFirst(history.count - maxItems)
        }
    }

    func peekUndoable(forApp bundleId: String?, maxAge: TimeInterval = 180) -> PastedUtterance? {
        guard let bundleId, !bundleId.isEmpty, let last = history.last else { return nil }
        guard last.appBundleId == bundleId else { return nil }
        guard Date().timeIntervalSince(last.timestamp) <= maxAge else { return nil }
        return last
    }

    @discardableResult
    func popUndoable(forApp bundleId: String?, maxAge: TimeInterval = 180) -> PastedUtterance? {
        guard peekUndoable(forApp: bundleId, maxAge: maxAge) != nil else { return nil }
        return history.popLast()
    }

    /// Return all consecutive recent pastes at the tail of the buffer belonging
    /// to `bundleId` (in chronological order) for whole-thought turn refinement.
    func snapshotTurn(forApp bundleId: String?, maxAge: TimeInterval = 300) -> [PastedUtterance] {
        guard let bundleId, !bundleId.isEmpty, !history.isEmpty else { return [] }
        let now = Date()
        var turn: [PastedUtterance] = []
        for item in history.reversed() {
            guard item.appBundleId == bundleId else { break }
            guard now.timeIntervalSince(item.timestamp) <= maxAge else { break }
            turn.append(item)
        }
        return turn.reversed()
    }

    /// Pop the exact tail turn matching `ids` (in chronological order) if unchanged.
    @discardableResult
    func popTurn(matching ids: [UUID], forApp bundleId: String?) -> [PastedUtterance] {
        guard !ids.isEmpty, let bundleId, !bundleId.isEmpty, history.count >= ids.count else {
            return []
        }
        let tail = Array(history.suffix(ids.count))
        guard tail.allSatisfy({ $0.appBundleId == bundleId }), tail.map(\.id) == ids else {
            return []
        }
        history.removeLast(ids.count)
        return tail
    }

    func needsLeadingSpace(forApp bundleId: String?, maxAge: TimeInterval = 45) -> Bool {
        guard let bundleId, !bundleId.isEmpty, let last = history.last else { return false }
        guard last.appBundleId == bundleId else { return false }
        guard Date().timeIntervalSince(last.timestamp) <= maxAge else { return false }
        guard !last.endedWithNewline else { return false }
        return !(last.text.last?.isWhitespace ?? true)
    }

    func recordNewline(count: Int = 1, appBundleId: String?) {
        guard count > 0, let bundleId = appBundleId, !bundleId.isEmpty else { return }
        history.append(PastedUtterance(
            text: String(repeating: "\n", count: count),
            charCount: count,
            appBundleId: bundleId,
            clipId: nil,
            timestamp: Date(),
            endedWithNewline: true
        ))
        if history.count > maxItems {
            history.removeFirst(history.count - maxItems)
        }
    }

    func clear() {
        history.removeAll()
    }
}

// MARK: - App-aware Undo & Keystroke Injection

private let knownTerminalBundleIDs: Set<String> = [
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "com.mitchellh.ghostty",
    "dev.warp.Warp-Stable",
    "net.kovidgoyal.kitty",
    "org.alacritty",
    "com.github.wez.wezterm",
]

let maxTerminalBackspaceUndoChars = 600
let maxTerminalBackspacePolishChars = 1500

/// Locale-independent Accessibility check for whether the frontmost app has an enabled
/// native `Cmd+Z` Undo menu item. Matches by standard `AXMenuItemCmdChar == "Z"` with
/// plain Command modifier (`AXMenuItemCmdModifiers == 0`), falling back to "Undo" title.
private func frontmostAppUndoMenuEnabled(pid: pid_t) -> Bool? {
    let axApp = AXUIElementCreateApplication(pid)
    var menuBarRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
          let menuBar = menuBarRef else {
        return nil
    }
    var menusRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(menuBar as! AXUIElement, kAXChildrenAttribute as CFString, &menusRef) == .success,
          let menus = menusRef as? [AXUIElement] else {
        return nil
    }
    for menu in menus {
        var submenusRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menu, kAXChildrenAttribute as CFString, &submenusRef) == .success,
              let submenu = (submenusRef as? [AXUIElement])?.first else {
            continue
        }
        var itemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(submenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
              let items = itemsRef as? [AXUIElement] else {
            continue
        }
        for item in items {
            var cmdCharRef: CFTypeRef?
            AXUIElementCopyAttributeValue(item, "AXMenuItemCmdChar" as CFString, &cmdCharRef)
            var cmdModsRef: CFTypeRef?
            AXUIElementCopyAttributeValue(item, "AXMenuItemCmdModifiers" as CFString, &cmdModsRef)
            let isCmdZ = (cmdCharRef as? String)?.uppercased() == "Z"
                && ((cmdModsRef as? Int) ?? 0) == 0

            var isUndoTitle = false
            if !isCmdZ {
                var itemTitleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &itemTitleRef)
                if let title = itemTitleRef as? String, title.hasPrefix("Undo") {
                    isUndoTitle = true
                }
            }

            if isCmdZ || isUndoTitle {
                var enabledRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                   let enabled = enabledRef as? Bool {
                    return enabled
                }
                return nil
            }
        }
    }
    return nil
}

func isTerminalOrNonUndoableApp(bundleId: String?, pid: pid_t?) -> Bool {
    if let bundleId, knownTerminalBundleIDs.contains(bundleId) {
        return true
    }
    if let pid, frontmostAppUndoMenuEnabled(pid: pid) == false {
        return true
    }
    return false
}

enum UndoDispatchResult {
    case ok(usedBackspace: Bool, estimatedDelayMs: Int)
    case tooLongForTerminal
}

func undoPastedUtterance(_ record: PastedUtterance) -> UndoDispatchResult {
    let frontApp = NSWorkspace.shared.frontmostApplication
    let pid = (frontApp?.bundleIdentifier == record.appBundleId) ? frontApp?.processIdentifier : nil
    let useBackspace = isTerminalOrNonUndoableApp(bundleId: record.appBundleId, pid: pid)

    if useBackspace {
        if record.charCount > maxTerminalBackspaceUndoChars {
            return .tooLongForTerminal
        }
        let count = record.charCount
        let estMs = max(60, (count / 8) * 4 + 40)
        DispatchQueue.global(qos: .userInteractive).async {
            let src = CGEventSource(stateID: .privateState)
            for i in 0..<count {
                if let down = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: true),
                   let up = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                    up.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
                if i % 8 == 7 {
                    usleep(4_000)
                }
            }
        }
        return .ok(usedBackspace: true, estimatedDelayMs: estMs)
    } else {
        let src = CGEventSource(stateID: .privateState)
        if let zDown = CGEvent(keyboardEventSource: src, virtualKey: 6, keyDown: true),
           let zUp = CGEvent(keyboardEventSource: src, virtualKey: 6, keyDown: false) {
            zDown.flags = .maskCommand
            zUp.flags = .maskCommand
            zDown.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            zUp.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            zDown.post(tap: .cghidEventTap)
            zUp.post(tap: .cghidEventTap)
        }
        return .ok(usedBackspace: false, estimatedDelayMs: 60)
    }
}

/// Thread-safe abort token checked before every batch of synthetic deletion keys.
final class PolishAbortGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var aborted = false

    func abort() {
        lock.lock()
        aborted = true
        lock.unlock()
    }

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return aborted
    }
}

enum TurnReplacePreparation {
    /// Selected exact turn text via Accessibility — caller can paste immediately (1 atomic Cmd+V).
    case selectedViaAX
    /// Running async Backspace/Cmd+Z undo; `completion(true)` fires on MainActor ONLY after
    /// the final key event is posted and settled, or `completion(false)` if aborted mid-way.
    /// `verifiedForSend` is false for unverified single Cmd+Z in GUI apps without AX text access.
    case deletingAsync(verifiedForSend: Bool)
    /// Too long, multi-line/collapsed in terminal, or unreadable multi-step GUI undo —
    /// caller should copy to clipboard instead of modifying text or sending Enter.
    case unsafeToReplace(reason: String)
}

/// Inspect the focused Accessibility element in a GUI app: if `expectedText` sits
/// immediately before the caret (no non-empty selection), select that exact UTF-16 range
/// and read back `kAXSelectedTextAttribute` to confirm an exact match before returning true.
@MainActor
private func trySelectExactTurnViaAX(pid: pid_t, expectedText: String) -> Bool {
    guard !expectedText.isEmpty else { return false }
    let axApp = AXUIElementCreateApplication(pid)
    var focusedRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
          let focused = focusedRef else {
        return false
    }
    let elem = focused as! AXUIElement

    var valueRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &valueRef) == .success,
          let fullText = valueRef as? String else {
        return false
    }
    var rangeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
          let rangeVal = rangeRef,
          CFGetTypeID(rangeVal) == AXValueGetTypeID() else {
        return false
    }
    var selRange = CFRange(location: 0, length: 0)
    guard AXValueGetValue(rangeVal as! AXValue, .cfRange, &selRange), selRange.length == 0 else {
        return false
    }

    let fullNS = fullText as NSString
    let turnNS = expectedText as NSString
    let turnLen = turnNS.length
    guard selRange.location >= turnLen, selRange.location <= fullNS.length else {
        return false
    }
    let targetRange = CFRange(location: selRange.location - turnLen, length: turnLen)
    let slice = fullNS.substring(with: NSRange(location: targetRange.location, length: targetRange.length))
    guard slice == expectedText else {
        return false
    }

    var mutableTarget = targetRange
    guard let axRange = AXValueCreate(.cfRange, &mutableTarget),
          AXUIElementSetAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, axRange) == .success else {
        return false
    }
    // Read back the actual selection to guarantee the app honored the range before pasting.
    var selectedRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(elem, kAXSelectedTextAttribute as CFString, &selectedRef) == .success,
          let selectedStr = selectedRef as? String,
          selectedStr == expectedText else {
        // Restore collapsed caret so we never leave stray selection behind.
        var caret = selRange
        if let restore = AXValueCreate(.cfRange, &caret) {
            _ = AXUIElementSetAttributeValue(elem, kAXSelectedTextRangeAttribute as CFString, restore)
        }
        return false
    }
    return true
}

/// Prepare in-place replacement of a multi-utterance turn:
/// - GUI apps: prefers exact Accessibility selection (zero Cmd+Z guesswork); if AX is
///   unreadable, allows single Cmd+Z only for a single non-newline paste, otherwise refuses.
/// - Terminals: requires total <= 1500 chars, every individual record <= 600 chars, and
///   no newlines (preventing over-deletion if an agent collapsed a large/multi-line paste
///   into a single chip), and runs an abortable Backspace loop invoking `completion` ONLY
///   after the final key event is posted and settled.
@MainActor
func prepareTurnReplacement(
    _ records: [PastedUtterance],
    abortGuard: PolishAbortGuard,
    completion: @escaping @MainActor (Bool) -> Void
) -> TurnReplacePreparation {
    guard let first = records.first else {
        return .unsafeToReplace(reason: "Nothing to replace")
    }
    let bundleId = first.appBundleId
    guard let frontApp = NSWorkspace.shared.frontmostApplication,
          frontApp.bundleIdentifier == bundleId else {
        return .unsafeToReplace(reason: "App focus changed")
    }
    let expectedPid = frontApp.processIdentifier
    let useBackspace = isTerminalOrNonUndoableApp(bundleId: bundleId, pid: expectedPid)

    if !useBackspace {
        let exactTurnText = records.map(\.text).joined()
        if trySelectExactTurnViaAX(pid: expectedPid, expectedText: exactTurnText) {
            return .selectedViaAX
        }
        // Without AX verification, only allow a single atomic non-newline Cmd+Z.
        guard records.count == 1, !first.endedWithNewline, !first.text.contains("\n") else {
            return .unsafeToReplace(reason: "Copied — multi-step undo unavailable here")
        }
        DispatchQueue.global(qos: .userInteractive).async {
            if abortGuard.isAborted || NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPid {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let src = CGEventSource(stateID: .privateState)
            if let zDown = CGEvent(keyboardEventSource: src, virtualKey: 6, keyDown: true),
               let zUp = CGEvent(keyboardEventSource: src, virtualKey: 6, keyDown: false) {
                zDown.flags = .maskCommand
                zUp.flags = .maskCommand
                zDown.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                zUp.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                zDown.post(tap: .cghidEventTap)
                zUp.post(tap: .cghidEventTap)
            }
            usleep(60_000)
            let ok = !abortGuard.isAborted && NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPid
            DispatchQueue.main.async { completion(ok) }
        }
        return .deletingAsync(verifiedForSend: false)
    }

    // Terminal path: guard against large/multi-line pastes that terminal agents collapse
    // into a single `[Pasted text #N]` token (where one Backspace removes the entire chip).
    let totalChars = records.reduce(0) { $0 + $1.charCount }
    if totalChars > maxTerminalBackspacePolishChars
        || records.contains(where: { $0.charCount > maxTerminalBackspaceUndoChars || $0.text.contains("\n") }) {
        return .unsafeToReplace(reason: "Polished · copied (too long to replace)")
    }

    DispatchQueue.global(qos: .userInteractive).async {
        let src = CGEventSource(stateID: .privateState)
        for i in 0..<totalChars {
            if i % 12 == 0 {
                if abortGuard.isAborted || NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPid {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
            }
            if let down = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: true),
               let up = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: false) {
                down.flags = []
                up.flags = []
                down.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                up.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            if i % 12 == 11 {
                usleep(3_000)
            }
        }
        usleep(45_000)
        let ok = !abortGuard.isAborted && NSWorkspace.shared.frontmostApplication?.processIdentifier == expectedPid
        DispatchQueue.main.async { completion(ok) }
    }
    return .deletingAsync(verifiedForSend: true)
}

@MainActor
func sendVoiceKeyAction(_ action: VoiceKeyAction, completion: (@MainActor () -> Void)? = nil) {
    let frontApp = NSWorkspace.shared.frontmostApplication
    let frontBundle = frontApp?.bundleIdentifier
    slog("voice: sendKey=\(action) front=\(frontBundle ?? "nil")")

    // In terminals without extended keyboard protocols (e.g. Terminal.app), Shift+Return
    // acts as plain Return and submits half-dictated commands. Paste newline via bracketed paste instead.
    if (action == .newline || action == .paragraph),
       isTerminalOrNonUndoableApp(bundleId: frontBundle, pid: frontApp?.processIdentifier) {
        pasteAtCursor(action == .paragraph ? "\n\n" : "\n")
        if let completion {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
                completion()
            }
        }
        return
    }

    DispatchQueue.global(qos: .userInteractive).async {
        let src = CGEventSource(stateID: .privateState)
        var cr: UniChar = 0x000D

        func postReturn(flags: CGEventFlags) {
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false) else {
                return
            }
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: abraSyntheticEventTag)
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &cr)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &cr)
            down.post(tap: .cghidEventTap)
            usleep(20_000)
            up.post(tap: .cghidEventTap)
        }

        switch action {
        case .enter:
            postReturn(flags: [])
        case .newline:
            postReturn(flags: .maskShift)
        case .paragraph:
            postReturn(flags: .maskShift)
            usleep(20_000)
            postReturn(flags: .maskShift)
        }
        if let completion {
            usleep(40_000)
            DispatchQueue.main.async {
                completion()
            }
        }
    }
}
