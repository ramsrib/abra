// CommandHook.swift — Layer 4: Pluggable Command & Computer-Use Hook.
// Decouples voice capture from output sinks by routing explicit voice commands
// (or wake-addressed utterances) to a user-configured local CLI executable or
// HTTP(S) webhook with a structured `snake_case` JSON event/response contract.

import AppKit
import Darwin
import Foundation

// MARK: - Routing & configuration types

enum CommandHookRouteMode: String, CaseIterable, Equatable, Identifiable {
    case prefixOnly = "prefix_only"
    case wakeAddress = "wake_address"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .prefixOnly: return "Prefix"
        case .wakeAddress: return "Wake"
        }
    }
}

enum UtteranceSource: String, Equatable {
    case pushToTalk = "push_to_talk"
    case handsFree = "hands_free"
    case wake = "wake"
}

enum CommandHookTarget: Equatable {
    case executable(path: String, args: [String])
    case webhook(URL)

    var isRemoteNetwork: Bool {
        switch self {
        case .executable:
            return false
        case .webhook(let url):
            guard let host = url.host?.lowercased() else { return true }
            return !(host == "localhost" || host == "127.0.0.1" || host == "::1")
        }
    }
}

enum CommandHookTargetError: LocalizedError, Equatable {
    case empty
    case insecureRemoteHTTP
    case invalidURL
    case blockedByMinimalMode
    case executableNotFound(String)
    case executableNotRunnable(String)

    var errorDescription: String? {
        switch self {
        case .empty:
            return "No command hook target configured"
        case .insecureRemoteHTTP:
            return "Remote webhooks must use https:// (http:// is allowed only for localhost)"
        case .invalidURL:
            return "Invalid webhook URL"
        case .blockedByMinimalMode:
            return "Remote webhooks are disabled in Minimal mode"
        case .executableNotFound(let p):
            return "Hook executable not found: \(p)"
        case .executableNotRunnable(let p):
            return "Hook is not executable: \(p)"
        }
    }
}

// MARK: - Structured snake_case JSON Event & Response

struct CommandHookEvent: Equatable {
    let schemaVersion: Int
    let transcript: String
    let mode: String          // "command" | "test"
    let source: String        // "push_to_talk" | "hands_free" | "wake" | "settings_test"
    let activeApp: String
    let activeBundleId: String
    let windowTitle: String
    let selectedText: String
    let lastPaste: String
    let timestamp: String

    func toJSONObject() -> [String: Any] {
        [
            "schema_version": schemaVersion,
            "transcript": transcript,
            "mode": mode,
            "source": source,
            "active_app": activeApp,
            "active_bundle_id": activeBundleId,
            "window_title": windowTitle,
            "selected_text": selectedText,
            "last_paste": lastPaste,
            "timestamp": timestamp,
        ]
    }

    func toJSONData() throws -> Data {
        try JSONSerialization.data(withJSONObject: toJSONObject(), options: [.sortedKeys])
    }
}

enum CommandHookAction: String, Equatable {
    case none = "none"
    case paste = "paste"
    case copy = "copy"
    case replaceLast = "replace_last"
}

struct CommandHookResponse: Equatable {
    let action: CommandHookAction
    let text: String
    let status: String
    let error: String

    static func parseOutput(_ raw: String) -> CommandHookResponse {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CommandHookResponse(action: .none, text: "", status: "Command done", error: "")
        }

        // 1) Whole output is a single JSON object (compact or pretty-printed).
        if let parsed = parseJSONObject(trimmed) {
            return parsed
        }

        // 2) Trailing multi-line / pretty-printed JSON object starting at the beginning
        // of a line (ignoring inline `{...}` inside log lines like `log: finished {"ms":12}`).
        if trimmed.contains("{") {
            var searchEnd = trimmed.endIndex
            while let open = trimmed.range(of: "{", options: .backwards, range: trimmed.startIndex..<searchEnd)?.lowerBound {
                let atLineStart: Bool
                if open == trimmed.startIndex {
                    atLineStart = true
                } else {
                    let prefix = trimmed[..<open]
                    if let lastNL = prefix.lastIndex(of: "\n") {
                        atLineStart = prefix[trimmed.index(after: lastNL)...].allSatisfy { $0 == " " || $0 == "\t" }
                    } else {
                        atLineStart = prefix.allSatisfy { $0 == " " || $0 == "\t" }
                    }
                }
                if atLineStart {
                    let candidate = String(trimmed[open...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let parsed = parseJSONObject(candidate) {
                        return parsed
                    }
                }
                if open == trimmed.startIndex { break }
                searchEnd = open
            }
        }

        // 3) Single-line JSON followed by trailing non-JSON log lines: scan lines in reverse.
        let lines = trimmed
            .split(whereSeparator: { $0.isNewline })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines.reversed() {
            if let parsed = parseJSONObject(line) {
                return parsed
            }
        }

        // 4) Plain-text fallback: show the first concise line as pill status.
        let first = lines.first ?? trimmed
        let summary = first.count > 80 ? String(first.prefix(77)) + "…" : first
        return CommandHookResponse(action: .none, text: "", status: summary, error: "")
    }

    static func parseStreamingStatusLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = obj["status"] as? String else {
            return nil
        }
        let clean = status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return clean.count > 64 ? String(clean.prefix(61)) + "…" : clean
    }

    private static func parseJSONObject(_ str: String) -> CommandHookResponse? {
        guard str.hasPrefix("{"),
              let data = str.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let rawError = (obj["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAction = (obj["action"] as? String ?? "none")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let action: CommandHookAction
        if let valid = CommandHookAction(rawValue: rawAction) {
            action = valid
        } else {
            let err = rawError.isEmpty ? "Unknown hook action: \(rawAction)" : rawError
            return CommandHookResponse(action: .none, text: "", status: "", error: err)
        }
        let text = obj["text"] as? String ?? ""
        let rawStatus = (obj["status"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let status: String
        if !rawStatus.isEmpty {
            status = rawStatus.count > 80 ? String(rawStatus.prefix(77)) + "…" : rawStatus
        } else {
            switch action {
            case .none: status = "Command done"
            case .paste: status = "Pasted"
            case .copy: status = "Copied"
            case .replaceLast: status = "Replaced"
            }
        }
        return CommandHookResponse(action: action, text: text, status: status, error: rawError)
    }
}

// MARK: - Pure Command Routing & Target Parser

enum CommandHookParser {
    /// Extract an explicit voice command instruction when prefixed with:
    /// - `"run command, <text>"` / `"run command <text>"` (excluding ordinary prose like `"Run command line tools"` or `"Run command-line tests"`)
    /// - `"command, <text>"` / `"command: <text>"` / `"command. <text>"` (requires pause punctuation to avoid matching prose like `"command line tools"`)
    static func extractExplicitCommand(_ rawText: String) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Exclude common English compound "run command line ..." / "run command-line ..."
        if let excl = try? NSRegularExpression(pattern: #"(?is)^run\s+command[\s-]+line\b"#) {
            let r = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if excl.firstMatch(in: trimmed, range: r) != nil {
                return nil
            }
        }

        // 1) "run command[,:.]? <instruction>" (do NOT treat a bare hyphen as pause punctuation)
        let runCmdPattern = #"(?is)^run\s+command(?:\s*[,:;.]+\s*|\s+)(.+)$"#
        if let rest = firstCapture(pattern: runCmdPattern, in: trimmed) {
            return capitalizeLeading(rest)
        }

        // 2) "command[,:.!] <instruction>" (requires explicit punctuation pause)
        let bareCmdPattern = #"(?is)^command\s*[,:;!.]\s*(.+)$"#
        if let rest = firstCapture(pattern: bareCmdPattern, in: trimmed) {
            return capitalizeLeading(rest)
        }

        return nil
    }

    /// Decide whether a finalized utterance should route to the Command Hook instead of pasting.
    /// Returns the clean instruction text if routed, or `nil` to keep normal dictation paste.
    static func resolveCommandText(
        _ rawText: String,
        source: UtteranceSource,
        enabled: Bool,
        routeMode: CommandHookRouteMode,
        targetConfigured: Bool
    ) -> String? {
        guard enabled, targetConfigured else { return nil }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let explicit = extractExplicitCommand(trimmed) {
            return explicit
        }

        if routeMode == .wakeAddress && source == .wake {
            return trimmed
        }

        return nil
    }

    /// Parse a user-configured target string into a validated webhook URL or local executable + args.
    /// Never invokes `/bin/sh` — prevents command injection from transcript text or target strings.
    static func parseTarget(
        _ raw: String,
        minimalMode: Bool = false,
        verifyExecutableExists: Bool = true
    ) -> Result<CommandHookTarget, CommandHookTargetError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.empty) }

        let low = trimmed.lowercased()
        if low.hasPrefix("http://") || low.hasPrefix("https://") {
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  let host = url.host?.lowercased(),
                  !host.isEmpty else {
                return .failure(.invalidURL)
            }
            let isLoopback = (host == "localhost" || host == "127.0.0.1" || host == "::1")
            if scheme == "http" && !isLoopback {
                return .failure(.insecureRemoteHTTP)
            }
            if minimalMode && !isLoopback {
                return .failure(.blockedByMinimalMode)
            }
            return .success(.webhook(url))
        }

        let tokens = splitCommandTokens(trimmed)
        guard let first = tokens.first, !first.isEmpty else {
            return .failure(.empty)
        }
        let expandedPath = (first as NSString).expandingTildeInPath
        let args = Array(tokens.dropFirst()).map { ($0 as NSString).expandingTildeInPath }

        if verifyExecutableExists {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expandedPath, isDirectory: &isDir), !isDir.boolValue else {
                return .failure(.executableNotFound(first))
            }
            guard fm.isExecutableFile(atPath: expandedPath) else {
                return .failure(.executableNotRunnable(first))
            }
        }
        return .success(.executable(path: expandedPath, args: args))
    }

    /// Minimal quote-aware argument splitter (handles single/double quotes without shell expansion).
    static func splitCommandTokens(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func firstCapture(pattern: String, in text: String) -> String? {
        guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let m = rx.firstMatch(in: text, range: range),
              m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: text) else {
            return nil
        }
        let s = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func capitalizeLeading(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.isLowercase ? (first.uppercased() + s.dropFirst()) : s
    }
}

// MARK: - Accessibility Context Snapshot (Security-Hardened, Fail-Closed)

struct ActiveAppSnapshot: Equatable {
    let appName: String
    let bundleId: String
    let windowTitle: String
    let selectedText: String
}

@MainActor
enum ActiveAppContext {
    private static let maxSelectedTextChars = 4000

    static func capture(includeSelection: Bool) -> ActiveAppSnapshot {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return ActiveAppSnapshot(appName: "", bundleId: "", windowTitle: "", selectedText: "")
        }
        let appName = app.localizedName ?? ""
        let bundleId = app.bundleIdentifier ?? ""
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)

        var windowTitle = ""
        var focusedWinRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .success,
           let winRef = focusedWinRef {
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(winRef as! AXUIElement, kAXTitleAttribute as CFString, &titleRef) == .success,
               let title = titleRef as? String {
                windowTitle = title
            }
        }

        var selectedText = ""
        if includeSelection {
            var focusedElemRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedElemRef) == .success,
               let elemRef = focusedElemRef {
                let elem = elemRef as! AXUIElement
                if isConfirmedNonSecureField(elem) {
                    var selRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(elem, kAXSelectedTextAttribute as CFString, &selRef) == .success,
                       let sel = selRef as? String, !sel.isEmpty {
                        selectedText = sel.count > maxSelectedTextChars
                            ? String(sel.prefix(maxSelectedTextChars))
                            : sel
                    }
                }
            }
        }

        return ActiveAppSnapshot(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            selectedText: selectedText
        )
    }

    /// Fail-closed check: only allow reading selected text when the element's Accessibility
    /// role is successfully read AND neither role nor subrole is `AXSecureTextField`.
    private static func isConfirmedNonSecureField(_ elem: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String,
              !role.isEmpty else {
            return false
        }
        if role == "AXSecureTextField" {
            return false
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(elem, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == "AXSecureTextField" {
            return false
        }
        return true
    }
}

// MARK: - Asynchronous Command Hook Runner (CLI + Webhook)

enum CommandHookRunner {
    static let defaultTimeoutSeconds: TimeInterval = 15.0
    private static let maxOutputBytes = 256 * 1024
    private static let postExitDrainSeconds: TimeInterval = 0.2

    static func run(
        target: CommandHookTarget,
        event: CommandHookEvent,
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        onStatusUpdate: (@Sendable (String) -> Void)? = nil,
        completion: @escaping @Sendable (Result<CommandHookResponse, Error>) -> Void
    ) {
        let payloadData: Data
        do {
            payloadData = try event.toJSONData()
        } catch {
            completion(.failure(error))
            return
        }

        switch target {
        case .executable(let path, let args):
            DispatchQueue.global(qos: .userInitiated).async {
                runExecutable(
                    path: path,
                    args: args,
                    payloadData: payloadData,
                    timeoutSeconds: timeoutSeconds,
                    onStatusUpdate: onStatusUpdate,
                    completion: completion
                )
            }
        case .webhook(let url):
            runWebhook(
                url: url,
                payloadData: payloadData,
                timeoutSeconds: timeoutSeconds,
                completion: completion
            )
        }
    }

    private static func runExecutable(
        path: String,
        args: [String],
        payloadData: Data,
        timeoutSeconds: TimeInterval,
        onStatusUpdate: (@Sendable (String) -> Void)?,
        completion: @escaping @Sendable (Result<CommandHookResponse, Error>) -> Void
    ) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        let stateLock = NSLock()
        var outData = Data()
        var outOverflow = false
        var lineBuffer = Data()
        var errData = Data()
        var completed = false
        let stdoutEOF = DispatchSemaphore(value: 0)
        let stderrEOF = DispatchSemaphore(value: 0)
        var stdoutClosed = false
        var stderrClosed = false

        func finishOnce(_ result: Result<CommandHookResponse, Error>) {
            stateLock.lock()
            if completed {
                stateLock.unlock()
                return
            }
            completed = true
            stateLock.unlock()

            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            completion(result)
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stateLock.lock()
                let shouldSignal = !stdoutClosed
                stdoutClosed = true
                stateLock.unlock()
                if shouldSignal { stdoutEOF.signal() }
                return
            }
            var statusUpdates: [String] = []
            stateLock.lock()
            let alreadyDone = completed
            if !alreadyDone {
                if outData.count + chunk.count > maxOutputBytes {
                    outOverflow = true
                    if outData.count < maxOutputBytes {
                        outData.append(chunk.prefix(maxOutputBytes - outData.count))
                    }
                } else {
                    outData.append(chunk)
                }
                if lineBuffer.count < 64 * 1024 {
                    lineBuffer.append(chunk.prefix(64 * 1024 - lineBuffer.count))
                }
                while let nlIdx = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer.prefix(upTo: nlIdx)
                    lineBuffer.removeSubrange(lineBuffer.startIndex...nlIdx)
                    if let lineStr = String(data: lineData, encoding: .utf8),
                       let status = CommandHookResponse.parseStreamingStatusLine(lineStr) {
                        statusUpdates.append(status)
                    }
                }
            }
            stateLock.unlock()
            if !alreadyDone {
                for s in statusUpdates {
                    onStatusUpdate?(s)
                }
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                stateLock.lock()
                let shouldSignal = !stderrClosed
                stderrClosed = true
                stateLock.unlock()
                if shouldSignal { stderrEOF.signal() }
                return
            }
            stateLock.lock()
            if !completed && errData.count < 16 * 1024 {
                errData.append(chunk.prefix(16 * 1024 - errData.count))
            }
            stateLock.unlock()
        }

        do {
            try proc.run()
        } catch {
            finishOnce(.failure(error))
            return
        }

        let pid = proc.processIdentifier
        let ownsProcessGroup = (getpgid(pid) == pid)
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        // Prevent SIGPIPE on macOS when a fast hook exits without reading stdin.
        DispatchQueue.global(qos: .userInitiated).async {
            let writeFD = stdinPipe.fileHandleForWriting.fileDescriptor
            _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
            var withNewline = payloadData
            withNewline.append(0x0A)
            withNewline.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                while offset < rawBuf.count {
                    let written = Darwin.write(writeFD, base.advanced(by: offset), rawBuf.count - offset)
                    if written <= 0 { break }
                    offset += written
                }
            }
            try? stdinPipe.fileHandleForWriting.close()
        }

        // Single hard deadline bounding BOTH process exit and stdout drain.
        let deadlineWork = DispatchWorkItem {
            if ownsProcessGroup {
                kill(-pid, SIGTERM)
            }
            if proc.isRunning {
                proc.terminate()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                // Always SIGKILL the child's process group (if it led its own group),
                // even if the direct child already exited on SIGTERM while descendants survived.
                if ownsProcessGroup {
                    kill(-pid, SIGKILL)
                }
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
            finishOnce(.failure(NSError(
                domain: "CommandHook",
                code: 124,
                userInfo: [NSLocalizedDescriptionKey: "Command hook timed out after \(Int(timeoutSeconds))s"]
            )))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: deadlineWork)

        proc.waitUntilExit()

        // Wait briefly (bounded by BOTH 200ms and the overall deadline) for stdout+stderr EOF so
        // fast output finishes cleanly without hanging if a background descendant kept a pipe open.
        let drainDeadline = min(Date().addingTimeInterval(postExitDrainSeconds), deadline)
        let wait1 = drainDeadline.timeIntervalSinceNow
        if wait1 > 0 {
            _ = stdoutEOF.wait(timeout: .now() + wait1)
        }
        let wait2 = drainDeadline.timeIntervalSinceNow
        if wait2 > 0 {
            _ = stderrEOF.wait(timeout: .now() + wait2)
        }
        deadlineWork.cancel()

        stateLock.lock()
        let finalOut = outData
        let finalErr = errData
        let didOverflow = outOverflow
        stateLock.unlock()

        if didOverflow {
            finishOnce(.failure(NSError(
                domain: "CommandHook",
                code: 122,
                userInfo: [NSLocalizedDescriptionKey: "Command hook output exceeded 256 KB limit"]
            )))
            return
        }

        let errStr = String(data: finalErr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if proc.terminationStatus != 0 {
            let outStr = String(data: finalOut, encoding: .utf8) ?? ""
            let parsed = CommandHookResponse.parseOutput(outStr)
            let msg = !parsed.error.isEmpty
                ? parsed.error
                : (!errStr.isEmpty ? String(errStr.prefix(120)) : "Command hook exited with code \(proc.terminationStatus)")
            finishOnce(.failure(NSError(
                domain: "CommandHook",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: msg]
            )))
            return
        }

        guard let outStr = String(data: finalOut, encoding: .utf8) else {
            finishOnce(.failure(NSError(
                domain: "CommandHook",
                code: 121,
                userInfo: [NSLocalizedDescriptionKey: "Command hook returned non-UTF-8 output"]
            )))
            return
        }

        finishOnce(.success(CommandHookResponse.parseOutput(outStr)))
    }

    private final class WebhookDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
        private let maxBytes: Int
        private let completion: @Sendable (Result<CommandHookResponse, Error>) -> Void
        private let lock = NSLock()
        private var body = Data()
        private var overflowed = false
        private var redirected = false
        private var statusCode: Int = 0
        private var finished = false

        init(maxBytes: Int, completion: @escaping @Sendable (Result<CommandHookResponse, Error>) -> Void) {
            self.maxBytes = maxBytes
            self.completion = completion
        }

        private func finishOnce(_ result: Result<CommandHookResponse, Error>) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            completion(result)
        }

        /// Refuse ALL HTTP redirects so a 3xx from loopback/HTTPS cannot silently forward
        /// the POST payload to a non-loopback or plaintext HTTP endpoint.
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            redirected = true
            lock.unlock()
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse {
                lock.lock()
                statusCode = http.statusCode
                lock.unlock()
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if body.count + data.count > maxBytes {
                overflowed = true
                lock.unlock()
                dataTask.cancel()
                return
            }
            body.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            defer { session.finishTasksAndInvalidate() }
            lock.lock()
            let didOverflow = overflowed
            let didRedirect = redirected
            let code = statusCode
            let data = body
            lock.unlock()

            if didOverflow {
                finishOnce(.failure(NSError(
                    domain: "CommandHook",
                    code: 413,
                    userInfo: [NSLocalizedDescriptionKey: "Webhook response exceeded 256 KB limit"]
                )))
                return
            }
            if didRedirect || (300..<400).contains(code) {
                finishOnce(.failure(NSError(
                    domain: "CommandHook",
                    code: code == 0 ? 302 : code,
                    userInfo: [NSLocalizedDescriptionKey: "Webhook redirects are not allowed"]
                )))
                return
            }
            if let error {
                finishOnce(.failure(error))
                return
            }
            guard let text = String(data: data, encoding: .utf8) else {
                finishOnce(.failure(NSError(
                    domain: "CommandHook",
                    code: 422,
                    userInfo: [NSLocalizedDescriptionKey: "Webhook returned non-UTF-8 output"]
                )))
                return
            }
            if !(200..<300).contains(code) {
                let parsed = CommandHookResponse.parseOutput(text)
                let msg = !parsed.error.isEmpty ? parsed.error : "Webhook returned HTTP \(code)"
                finishOnce(.failure(NSError(
                    domain: "CommandHook",
                    code: code,
                    userInfo: [NSLocalizedDescriptionKey: msg]
                )))
                return
            }
            finishOnce(.success(CommandHookResponse.parseOutput(text)))
        }
    }

    private static func runWebhook(
        url: URL,
        payloadData: Data,
        timeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Result<CommandHookResponse, Error>) -> Void
    ) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds
        let delegate = WebhookDelegate(maxBytes: maxOutputBytes, completion: completion)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = payloadData
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("abra-command-hook/1", forHTTPHeaderField: "User-Agent")

        let task = session.dataTask(with: req)
        task.resume()
    }
}
