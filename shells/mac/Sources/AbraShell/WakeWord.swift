// WakeWord.swift — Pure-Swift always-on wake-word parser and state types for
// Layer 3 (Always-On Addressable Mode: passive standby + 10s engaged window).

import Foundation

enum WakeListeningState: Equatable {
    case off
    case standby
    case engaged
}

enum WakeAction: Equatable {
    /// Utterance in passive standby did not address Abra; ignore silently.
    case ignored
    /// Bare wake address ("Abra", "Hey Abra", "Okay Abra") -> open follow-up window.
    case wakeOnly
    /// Wake address followed by an utterance or command ("Hey Abra, fix the tests").
    case addressed(String)
    /// Explicit switch into continuous hands-free mode ("Hey Abra, start hands-free").
    case enterHandsFree
    /// Return from active follow-up window back to passive standby ("go to sleep").
    case sleepToStandby
    /// Turn off always-on wake listening completely ("Abra, turn off wake mode").
    case disableWake
}

enum WakeWordParser {
    static let defaultWakeWord = "Abra"

    /// Fuzzy ASR phonetic aliases for the default "Abra" wake word.
    /// These ONLY activate when preceded by a wake greeting (never bare),
    /// and `"a bra"` additionally requires an explicit attention greeting
    /// (`"hey"`, `"yo"`, `"hello"`) so `"Okay, a bra is fine"` never wakes.
    private static let greetingOnlyAbraAliases: [String] = [
        "abrah",
        "avra",
    ]
    private static let strictAttentionGreetings: Set<String> = [
        "hey",
        "yo",
        "hello",
    ]

    private static let greetingPrefixes: [String] = [
        "hey",
        "okay",
        "ok",
        "hi",
        "yo",
        "hello",
    ]

    private static let enterHandsFreeCommands: Set<String> = [
        "hands free",
        "hands free mode",
        "start hands free",
        "go hands free",
        "continuous mode",
        "start continuous",
        "keep listening",
    ]

    private static let sleepStandbyCommands: Set<String> = [
        "go to sleep",
        "sleep",
        "standby",
        "stand by",
        "back to standby",
        "stop listening",
        "that's all",
        "thats all",
    ]

    private static let disableWakeCommands: Set<String> = [
        "turn off wake mode",
        "turn off wake word",
        "disable wake mode",
        "disable wake word",
        "stop wake listening",
        "stop wake mode",
    ]

    /// Known voice commands that may follow bare "Abra " even without a comma
    /// (e.g., "Abra send it", "Abra scratch that"). Ordinary prose like
    /// "Abra is an open source app" is intentionally NOT matched without a greeting or comma.
    private static let bareWakeAllowedCommands: Set<String> = [
        "scratch that",
        "undo that",
        "delete that",
        "erase that",
        "take that back",
        "cancel that",
        "never mind",
        "nevermind",
        "forget that",
        "polish that",
        "polish it",
        "polish and send",
        "polish that and send",
        "polish and send it",
        "tighten that",
        "tighten and send",
        "tighten that and send",
        "rewrite that",
        "rewrite and send",
        "refine that",
        "refine and send",
        "make that clearer",
        "make that concise",
        "send it",
        "press enter",
        "hit enter",
        "new line",
        "newline",
        "new paragraph",
        "stop listening",
        "go to sleep",
        "sleep",
        "standby",
        "stand by",
        "hands free",
        "hands free mode",
        "start hands free",
        "go hands free",
        "keep listening",
        "turn off wake mode",
        "turn off wake word",
        "disable wake mode",
        "disable wake word",
        "stop wake listening",
        "stop wake mode",
    ]

    /// Normalize typographic apostrophes (`’`, `‘`, `ʼ` -> `'`) for consistent matching.
    static func normalizeApostrophes(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{02BC}", with: "'")
    }

    /// Clean a user-configured wake phrase: normalize apostrophes, strip any leading
    /// greeting (`"Hey Jarvis"` -> `"Jarvis"`), collapse whitespace, and fall back to
    /// `"Abra"` if no letters or digits remain.
    static func sanitizeWakeWord(_ raw: String) -> String {
        var cleaned = normalizeApostrophes(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let greetPattern = #"(?i)^(?:"# + greetingPrefixes.joined(separator: "|") + #")[\s,]+"#
        if let rx = try? NSRegularExpression(pattern: greetPattern) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = rx.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        cleaned = cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        let hasAlphaNum = cleaned.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        return hasAlphaNum ? cleaned : defaultWakeWord
    }

    /// Parse a committed utterance while in passive standby (waiting for wake address).
    static func parseStandby(_ rawText: String, wakeWord: String = defaultWakeWord) -> WakeAction {
        let trimmed = normalizeApostrophes(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignored }

        guard let match = matchLeadingWake(trimmed, wakeWord: wakeWord) else {
            return .ignored
        }

        let payload = match.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty {
            return .wakeOnly
        }

        let payloadNorm = VoiceCommandParser.normalizeCommand(payload)
        if disableWakeCommands.contains(payloadNorm) {
            return .disableWake
        }
        if enterHandsFreeCommands.contains(payloadNorm) {
            return .enterHandsFree
        }
        if sleepStandbyCommands.contains(payloadNorm) {
            return .sleepToStandby
        }

        // Guard against accidental wake when someone speaks prose starting with bare "Abra"
        // (e.g., "Abra is a macOS app"): require either a greeting ("Hey Abra ..."),
        // an explicit pause/punctuation ("Abra, ..."), or a recognized bare command ("Abra send it").
        if !match.hasGreeting && !match.hasPausePunctuation {
            if !bareWakeAllowedCommands.contains(payloadNorm) {
                return .ignored
            }
        }

        return .addressed(capitalizeLeading(payload))
    }

    /// Parse a committed utterance while already in the active engaged follow-up window.
    /// Returns a WakeAction if it's a wake-lifecycle control (sleep/disable/hands-free/re-addressed),
    /// or `nil` if the utterance should be handed straight to `VoiceCommandParser.parse(...)`.
    static func parseEngagedControl(_ rawText: String, wakeWord: String = defaultWakeWord) -> WakeAction? {
        let trimmed = normalizeApostrophes(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let norm = VoiceCommandParser.normalizeCommand(trimmed)

        if disableWakeCommands.contains(norm) {
            return .disableWake
        }
        if sleepStandbyCommands.contains(norm) {
            return .sleepToStandby
        }
        if enterHandsFreeCommands.contains(norm) {
            return .enterHandsFree
        }

        // If user repeats "Hey Abra, <payload>" while already engaged, strip the redundant wake prefix.
        if let match = matchLeadingWake(trimmed, wakeWord: wakeWord) {
            let payload = match.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.isEmpty {
                return .wakeOnly
            }
            let pNorm = VoiceCommandParser.normalizeCommand(payload)
            if disableWakeCommands.contains(pNorm) { return .disableWake }
            if enterHandsFreeCommands.contains(pNorm) { return .enterHandsFree }
            if sleepStandbyCommands.contains(pNorm) { return .sleepToStandby }
            if match.hasGreeting || match.hasPausePunctuation || bareWakeAllowedCommands.contains(pNorm) {
                return .addressed(capitalizeLeading(payload))
            }
        }

        return nil
    }

    /// While in passive standby, detect if live streaming partial text starts with an
    /// unambiguous wake address so the floating pill can light up immediately as the user speaks.
    /// Returns `nil` when not addressed, `""` for bare wake-only so far, or the stripped live payload.
    static func extractStandbyLivePreview(_ rawText: String, wakeWord: String = defaultWakeWord) -> String? {
        let trimmed = normalizeApostrophes(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let match = matchLeadingWake(trimmed, wakeWord: wakeWord) else { return nil }
        let payload = match.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty {
            // Only pop the live pill early on a greeting ("Hey Abra") or punctuated bare wake ("Abra,")
            // to avoid flickering if someone starts a sentence with "Abra is..."
            return (match.hasGreeting || match.hasPausePunctuation) ? "" : nil
        }
        if !match.hasGreeting && !match.hasPausePunctuation {
            let pNorm = VoiceCommandParser.normalizeCommand(payload)
            if !bareWakeAllowedCommands.contains(pNorm) {
                return nil
            }
        }
        return capitalizeLeading(payload)
    }

    // MARK: - Internal regex matching

    private struct WakeMatch {
        let hasGreeting: Bool
        let hasPausePunctuation: Bool
        let remainder: String
    }

    /// Build a regex snippet matching a wake phrase naturally even when it contains
    /// hyphens, periods, spaces, or apostrophes (e.g. "C-3PO", "Mr. Robot", "O'Brien").
    private static func phrasePattern(_ phrase: String) -> String {
        let parts = phrase
            .components(separatedBy: CharacterSet(charactersIn: " \t.-"))
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return NSRegularExpression.escapedPattern(for: phrase) }
        return parts
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: #"[\s.\-]+"#)
    }

    private static func matchLeadingWake(_ text: String, wakeWord: String) -> WakeMatch? {
        let sanitized = sanitizeWakeWord(wakeWord)
        let isDefaultAbra = sanitized.lowercased() == "abra"

        var candidatePatterns: [String] = [phrasePattern(sanitized)]
        if isDefaultAbra {
            candidatePatterns.append(contentsOf: greetingOnlyAbraAliases.map(phrasePattern))
            candidatePatterns.append(phrasePattern("a bra"))
        }
        let aliasPattern = candidatePatterns.joined(separator: "|")
        let greetPattern = greetingPrefixes.joined(separator: "|")

        // Group 1: optional greeting ("Hey", "Okay", "OK", "Hi", "Yo", "Hello")
        // Group 2: matched wake phrase
        // Group 3: valid pause punctuation immediately after wake phrase:
        //   - single comma, colon, semicolon, question/exclamation, or single period (NOT ellipses `...`/`…`)
        //   - em-dash `—` or whitespace-surrounded hyphen `\s+-\s+` (NOT compound hyphen like `Abra-cadabra`)
        // Group 4: remainder after pause punctuation
        // Group 5: remainder after whitespace without pause punctuation
        let pausePunct = #"(?:\s*[,;:!?]+|\s*\.(?!\.)|\s*—|\s+-(?=\s|$))"#
        let pattern = #"(?i)^(?:("# + greetPattern + #")[\s,]+)?("# + aliasPattern + #")(?![A-Za-z0-9_'])(?:("# + pausePunct + #")\s*(.*)|\s*(\.{2,}|…)\s*(.*)|\s+(.*)|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = regex.firstMatch(in: text, range: fullRange) else { return nil }

        let greeting: String?
        if m.range(at: 1).location != NSNotFound, let r = Range(m.range(at: 1), in: text) {
            greeting = String(text[r]).lowercased()
        } else {
            greeting = nil
        }
        let matchedAlias: String
        if m.range(at: 2).location != NSNotFound, let r = Range(m.range(at: 2), in: text) {
            matchedAlias = VoiceCommandParser.normalizeCommand(String(text[r]))
        } else {
            return nil
        }

        // Reject fuzzy aliases unless accompanied by an appropriate greeting:
        // - "a bra" requires strict attention greeting ("hey"/"yo"/"hello"), never bare or "okay, a bra..."
        // - "abrah"/"avra" require any greeting ("hey"/"okay"/"hi"/etc.), never bare
        if isDefaultAbra && matchedAlias != "abra" {
            if matchedAlias == "a bra" {
                guard let g = greeting, strictAttentionGreetings.contains(g) else { return nil }
            } else {
                guard greeting != nil else { return nil }
            }
        }

        let hasEllipsis = m.range(at: 5).location != NSNotFound
        // Bare "Abra... is a great app" is hesitation prose, NOT a wake address;
        // greeted "Hey Abra... fix the tests" IS an explicit wake address.
        if hasEllipsis && greeting == nil {
            return nil
        }

        let hasPause = m.range(at: 3).location != NSNotFound || (hasEllipsis && greeting != nil)
        let remainder: String
        if m.range(at: 4).location != NSNotFound, let r = Range(m.range(at: 4), in: text) {
            remainder = String(text[r])
        } else if m.range(at: 6).location != NSNotFound, let r = Range(m.range(at: 6), in: text) {
            remainder = String(text[r])
        } else if m.range(at: 7).location != NSNotFound, let r = Range(m.range(at: 7), in: text) {
            remainder = String(text[r])
        } else {
            remainder = ""
        }

        return WakeMatch(
            hasGreeting: greeting != nil,
            hasPausePunctuation: hasPause,
            remainder: remainder
        )
    }

    private static func capitalizeLeading(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.isLowercase ? (first.uppercased() + s.dropFirst()) : s
    }
}
