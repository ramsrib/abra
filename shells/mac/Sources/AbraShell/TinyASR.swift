// TinyASR.swift — Standalone, reusable Swift wrapper over the C `tinyasr` engine.
//
// Zero coupling to AbraStore or AppKit so this file + CTinyASR can be reused
// across macOS and iOS targets. Handles:
// - Verified on-demand model download (~34 MB) into ~/.abra/models/tinyasr/
// - High-QoS GCD parallel inference (dispatch_apply_f on performance cores)
// - Live streaming session (committed + partial words + EOU probability)
// - Direct push-to-talk full-context decode (no Silero VAD, no trailing "...")

import CryptoKit
import Darwin
import Foundation

#if ABRA_HAS_TINYASR
import CTinyASR
#endif

// MARK: - Operating mode

enum ReflexMode: String, CaseIterable, Identifiable {
    case dual = "dual"
    case fast = "fast"
    case accurate = "accurate"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dual: return "Dual (Live + Accurate)"
        case .fast: return "Fast (Instant CPU)"
        case .accurate: return "Accurate (MLX only)"
        }
    }

    var shortLabel: String {
        switch self {
        case .dual: return "Dual"
        case .fast: return "Fast"
        case .accurate: return "Accurate"
        }
    }

    var summary: String {
        switch self {
        case .dual:
            return "Live words stream on CPU while you speak; when transcript refinement is on, both transcripts are cross-checked on release."
        case .fast:
            return "Instant native CPU transcription (~50 ms, ~200 MB extra RAM). Pastes directly and falls back to your Python engine if empty or unsupported."
        case .accurate:
            return "Uses only your configured Python speech engine without the native streaming layer."
        }
    }
}

// MARK: - Public result models

struct TinyASRStreamSnapshot: Equatable {
    let committed: String
    let partial: String
    let lastEouProbability: Double?

    var isEmpty: Bool {
        committed.isEmpty && partial.isEmpty
    }

    var combinedText: String {
        if committed.isEmpty { return partial }
        if partial.isEmpty { return committed }
        return committed + " " + partial
    }
}

struct TinyASRPttResult: Equatable {
    let text: String
    let avgLogp: Double
    let wordCount: Int
    let ms: Double
}

// MARK: - Model download & verification

struct TinyASRModelAsset {
    let fileName: String
    let gzFileName: String
    let url: URL
    let sha256Gz: String
    let approxMB: Double
}

final class TinyASRModelManager {
    static let defaultDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".abra/models/tinyasr", isDirectory: true)

    static let assets: [TinyASRModelAsset] = [
        TinyASRModelAsset(
            fileName: "en-ru-uk.tzf",
            gzFileName: "en-ru-uk.tzf.gz",
            url: URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz")!,
            sha256Gz: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
            approxMB: 31.9
        ),
        TinyASRModelAsset(
            fileName: "silero_vad.onnx",
            gzFileName: "silero_vad.onnx.gz",
            url: URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/silero_vad.onnx.gz")!,
            sha256Gz: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
            approxMB: 1.8
        ),
    ]

    let directory: URL

    init(directory: URL = TinyASRModelManager.defaultDirectory) {
        self.directory = directory
    }

    var asrModelURL: URL { directory.appendingPathComponent("en-ru-uk.tzf") }
    var vadModelURL: URL { directory.appendingPathComponent("silero_vad.onnx") }

    var isInstalled: Bool {
        let fm = FileManager.default
        for asset in Self.assets {
            let p = directory.appendingPathComponent(asset.fileName).path
            guard fm.fileExists(atPath: p),
                  let attrs = try? fm.attributesOfItem(atPath: p),
                  let size = attrs[.size] as? NSNumber,
                  size.int64Value > 100_000 else {
                return false
            }
        }
        return true
    }

    var installedSizeMB: Double {
        let fm = FileManager.default
        var bytes: Int64 = 0
        for asset in Self.assets {
            let p = directory.appendingPathComponent(asset.fileName).path
            if let attrs = try? fm.attributesOfItem(atPath: p),
               let size = attrs[.size] as? NSNumber {
                bytes += size.int64Value
            }
        }
        return Double(bytes) / (1024.0 * 1024.0)
    }

    func downloadAll(
        forceRedownload: Bool = false,
        progress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let fm = FileManager.default
                try ensurePrivateDirectory(directory)
                let totalMB = Self.assets.reduce(0.0) { $0 + $1.approxMB }
                var completedMB = 0.0

                for asset in Self.assets {
                    let targetURL = directory.appendingPathComponent(asset.fileName)
                    if !forceRedownload,
                       fm.fileExists(atPath: targetURL.path),
                       let attrs = try? fm.attributesOfItem(atPath: targetURL.path),
                       let sz = attrs[.size] as? NSNumber, sz.int64Value > 100_000 {
                        enforceOwnerOnlyFile(targetURL)
                        completedMB += asset.approxMB
                        progress(min(1.0, completedMB / totalMB), "Found \(asset.fileName)")
                        continue
                    }

                    progress(completedMB / totalMB, "Downloading \(asset.gzFileName)…")
                    let gzTmp = directory.appendingPathComponent(".\(asset.gzFileName).\(UUID().uuidString).tmp")
                    let outTmp = directory.appendingPathComponent(".\(asset.fileName).\(UUID().uuidString).tmp")
                    defer {
                        try? fm.removeItem(at: gzTmp)
                        try? fm.removeItem(at: outTmp)
                    }

                    let downloadedURL = try downloadFileSync(from: asset.url) { frac in
                        let overall = (completedMB + frac * asset.approxMB) / totalMB
                        progress(min(0.98, overall), "Downloading \(asset.gzFileName)…")
                    }
                    try? fm.removeItem(at: gzTmp)
                    try fm.moveItem(at: downloadedURL, to: gzTmp)
                    enforceOwnerOnlyFile(gzTmp)

                    progress((completedMB + asset.approxMB * 0.92) / totalMB, "Verifying SHA-256…")
                    let actualSha = try sha256Hex(of: gzTmp)
                    guard actualSha.lowercased() == asset.sha256Gz.lowercased() else {
                        throw NSError(
                            domain: "TinyASR",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Checksum mismatch for \(asset.gzFileName)"]
                        )
                    }

                    progress((completedMB + asset.approxMB * 0.96) / totalMB, "Extracting \(asset.fileName)…")
                    try gunzipFile(from: gzTmp, to: outTmp)
                    enforceOwnerOnlyFile(outTmp)

                    // Atomically swap verified extraction into place without ever deleting
                    // a previously working file before verification succeeds.
                    if fm.fileExists(atPath: targetURL.path) {
                        _ = try fm.replaceItemAt(targetURL, withItemAt: outTmp)
                    } else {
                        try fm.moveItem(at: outTmp, to: targetURL)
                    }
                    enforceOwnerOnlyFile(targetURL)
                    completedMB += asset.approxMB
                    progress(min(1.0, completedMB / totalMB), "Installed \(asset.fileName)")
                }

                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func ensurePrivateDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var cursor = dir
        for _ in 0..<4 {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cursor.path)
            if cursor.lastPathComponent == ".abra" { break }
            cursor.deleteLastPathComponent()
        }
    }

    private func enforceOwnerOnlyFile(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func hardenExistingPermissions() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        try? ensurePrivateDirectory(directory)
        for asset in Self.assets {
            let url = directory.appendingPathComponent(asset.fileName)
            if fm.fileExists(atPath: url.path) {
                enforceOwnerOnlyFile(url)
            }
        }
    }

    private func downloadFileSync(
        from url: URL,
        onProgress: @escaping (Double) -> Void
    ) throws -> URL {
        final class Delegate: NSObject, URLSessionDownloadDelegate {
            let onProgress: (Double) -> Void
            let sem = DispatchSemaphore(value: 0)
            var result: Result<URL, Error>?

            init(onProgress: @escaping (Double) -> Void) {
                self.onProgress = onProgress
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                if totalBytesExpectedToWrite > 0 {
                    onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
                }
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    result = .failure(NSError(
                        domain: "TinyASR",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))"]
                    ))
                    sem.signal()
                    return
                }
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("tinyasr-\(UUID().uuidString).gz")
                do {
                    try FileManager.default.copyItem(at: location, to: copy)
                    result = .success(copy)
                } catch {
                    result = .failure(error)
                }
                sem.signal()
            }

            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                didCompleteWithError error: Error?
            ) {
                if let error, result == nil {
                    result = .failure(error)
                    sem.signal()
                }
            }
        }

        let delegate = Delegate(onProgress: onProgress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 300
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: url)
        task.resume()
        delegate.sem.wait()

        switch delegate.result {
        case .success(let fileURL):
            return fileURL
        case .failure(let err):
            throw err
        case .none:
            throw NSError(
                domain: "TinyASR",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Download ended unexpectedly"]
            )
        }
    }

    private func sha256Hex(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = fh.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func gunzipFile(from src: URL, to dst: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        proc.arguments = ["-dc", src.path]
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: dst)
        defer { try? outHandle.close() }
        let errPipe = Pipe()
        proc.standardOutput = outHandle
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "gzip error"
            throw NSError(
                domain: "TinyASR",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Decompression failed: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))"]
            )
        }
    }
}

// MARK: - Native runtime

#if ABRA_HAS_TINYASR
private func tinyAsrGcdParallelFor(
    _ user: UnsafeMutableRawPointer?,
    _ count: Int,
    _ task: tinyasr_task?,
    _ ctx: UnsafeMutableRawPointer?
) {
    guard let task, count > 0 else { return }
    DispatchQueue.concurrentPerform(iterations: count) { idx in
        task(ctx, idx)
    }
}

private func detectPerfCores() -> UInt32 {
    var cores: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0, cores > 0 {
        return UInt32(cores)
    }
    return UInt32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
}
#endif

final class TinyASRRuntime {
    static var isCompiledIn: Bool {
        #if ABRA_HAS_TINYASR
        return true
        #else
        return false
        #endif
    }

    let modelManager: TinyASRModelManager
    private let queue = DispatchQueue(label: "abra.tinyasr", qos: .userInitiated)

    #if ABRA_HAS_TINYASR
    private var models: OpaquePointer?
    private var activeSession: OpaquePointer?
    #endif

    private var committedWords: [String] = []
    private var partialWords: [String] = []
    private var lastEou: Double?
    private var postEouAudio: [[Float]] = []
    private var postEouSampleCount: Int = 0
    private let maxPostEouSamples: Int = 40_000 // ~2.5s @ 16kHz
    private var sessionLanguage: String = "en"
    private var sessionHotwords: [String] = []
    private var sessionBeam: UInt32 = 4
    private var activeSessionToken: Int = 0
    private var activeSessionGeneration: Int = 0
    private var queueActiveToken: Int = 0
    private var queueActiveGeneration: Int = 0
    private var onStreamUpdate: ((TinyASRStreamSnapshot) -> Void)?
    private var onStreamCommit: ((String, Double?) -> Void)?
    private var _isLoaded = false
    private var _loadMs: Double = 0
    private var _supportedLanguages: Set<String> = []
    private let stateLock = NSLock()

    private func isCurrentCallback(token: Int, generation: Int) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return token == activeSessionToken && generation == activeSessionGeneration
    }

    var isLoaded: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isLoaded
    }

    var loadMs: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _loadMs
    }

    func resolveLanguage(_ language: String) -> String? {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let base = trimmed.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? trimmed
        stateLock.lock()
        let langs = _supportedLanguages
        stateLock.unlock()
        if langs.contains(trimmed) { return trimmed }
        if langs.contains(base) { return base }
        return nil
    }

    init(modelManager: TinyASRModelManager = TinyASRModelManager()) {
        self.modelManager = modelManager
    }

    deinit {
        #if ABRA_HAS_TINYASR
        if let s = activeSession { tinyasr_session_free(s) }
        if let m = models { tinyasr_free(m) }
        #endif
    }

    func loadIfInstalled(completion: @escaping (Result<Double, Error>) -> Void) {
        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            if models != nil {
                completion(.success(loadMs))
                return
            }
            guard modelManager.isInstalled else {
                completion(.failure(NSError(
                    domain: "TinyASR",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "TinyASR models not installed"]
                )))
                return
            }
            modelManager.hardenExistingPermissions()

            let t0 = CFAbsoluteTimeGetCurrent()
            var errBuf = [CChar](repeating: 0, count: 512)
            let loaded = modelManager.asrModelURL.path.withCString { asrPtr in
                modelManager.vadModelURL.path.withCString { vadPtr in
                    tinyasr_load_file(asrPtr, vadPtr, &errBuf, errBuf.count)
                }
            }
            let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            guard let loaded else {
                let msg = String(cString: errBuf)
                completion(.failure(NSError(
                    domain: "TinyASR",
                    code: 500,
                    userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "tinyasr_load_file failed" : msg]
                )))
                return
            }
            tinyasr_set_parallel_for(loaded, tinyAsrGcdParallelFor, nil, detectPerfCores())
            var langs = Set<String>()
            let nLangs = tinyasr_lang_count(loaded)
            for i in 0..<nLangs {
                if let ptr = tinyasr_lang(loaded, i) {
                    let code = String(cString: ptr).lowercased()
                    langs.insert(code)
                    if let base = code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first {
                        langs.insert(String(base))
                    }
                }
            }
            models = loaded
            stateLock.lock()
            _isLoaded = true
            _loadMs = elapsed
            _supportedLanguages = langs
            stateLock.unlock()
            completion(.success(elapsed))
            #else
            completion(.failure(NSError(
                domain: "TinyASR",
                code: 501,
                userInfo: [NSLocalizedDescriptionKey: "TinyASR not compiled into this build"]
            )))
            #endif
        }
    }

    func unload() {
        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            if let s = activeSession {
                tinyasr_session_free(s)
                activeSession = nil
            }
            if let m = models {
                tinyasr_free(m)
                models = nil
            }
            #endif
            committedWords.removeAll()
            partialWords.removeAll()
            postEouAudio.removeAll()
            postEouSampleCount = 0
            lastEou = nil
            onStreamUpdate = nil
            onStreamCommit = nil
            stateLock.lock()
            activeSessionToken += 1
            activeSessionGeneration += 1
            _isLoaded = false
            _supportedLanguages = []
            stateLock.unlock()
        }
    }

    @discardableResult
    func beginSession(
        language: String = "en",
        hotwords: [String] = [],
        beam: UInt32 = 4,
        onCommit: ((String, Double?) -> Void)? = nil,
        onUpdate: @escaping (TinyASRStreamSnapshot) -> Void
    ) -> Int {
        stateLock.lock()
        activeSessionToken += 1
        activeSessionGeneration += 1
        let token = activeSessionToken
        let gen = activeSessionGeneration
        stateLock.unlock()

        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            if let old = activeSession {
                tinyasr_session_free(old)
                activeSession = nil
            }
            queueActiveToken = token
            queueActiveGeneration = gen
            sessionLanguage = language
            sessionHotwords = hotwords
            sessionBeam = beam
            committedWords.removeAll(keepingCapacity: true)
            partialWords.removeAll(keepingCapacity: true)
            postEouAudio.removeAll(keepingCapacity: true)
            postEouSampleCount = 0
            lastEou = nil
            onStreamUpdate = onUpdate
            onStreamCommit = onCommit

            guard let m = models else { return }
            var errBuf = [CChar](repeating: 0, count: 256)
            let sess = language.withCString { langPtr in
                tinyasr_session_new(m, langPtr, nil, beam, 0, &errBuf, errBuf.count)
            }
            guard let sess else { return }
            if !hotwords.isEmpty {
                let joined = hotwords.prefix(32).joined(separator: ", ")
                joined.withCString { titlePtr in
                    tinyasr_session_set_context(sess, titlePtr, nil, nil, 0.0)
                }
            }
            activeSession = sess
            #endif
        }
        return token
    }

    /// Restart the active TinyASR session cleanly while keeping the same `sessionToken`
    /// (so in-flight `pushAudio` calls never drop chunks) and replaying any audio captured
    /// starting at the chunk that produced the first `eou` on the current open partial.
    /// Increments the internal generation so pre-restart main-queue callbacks are dropped.
    func restartSessionFromLastEou(sessionToken: Int) {
        stateLock.lock()
        guard sessionToken == activeSessionToken else {
            stateLock.unlock()
            return
        }
        activeSessionGeneration += 1
        let newGen = activeSessionGeneration
        stateLock.unlock()

        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            guard sessionToken == queueActiveToken, let m = models else { return }
            let replayChunks = postEouAudio
            if let old = activeSession {
                tinyasr_session_free(old)
                activeSession = nil
            }
            queueActiveGeneration = newGen
            committedWords.removeAll(keepingCapacity: true)
            partialWords.removeAll(keepingCapacity: true)
            postEouAudio.removeAll(keepingCapacity: true)
            postEouSampleCount = 0
            lastEou = nil

            var errBuf = [CChar](repeating: 0, count: 256)
            let sess = sessionLanguage.withCString { langPtr in
                tinyasr_session_new(m, langPtr, nil, sessionBeam, 0, &errBuf, errBuf.count)
            }
            guard let sess else { return }
            if !sessionHotwords.isEmpty {
                let joined = sessionHotwords.prefix(32).joined(separator: ", ")
                joined.withCString { titlePtr in
                    tinyasr_session_set_context(sess, titlePtr, nil, nil, 0.0)
                }
            }
            activeSession = sess

            for chunk in replayChunks where !chunk.isEmpty {
                guard sessionToken == queueActiveToken, newGen == queueActiveGeneration else { break }
                let rawPtr = chunk.withUnsafeBufferPointer { buf -> UnsafePointer<CChar>? in
                    guard let base = buf.baseAddress else { return nil }
                    return tinyasr_session_push(sess, base, buf.count)
                }
                if let rawPtr {
                    applySessionEventsJSON(String(cString: rawPtr), pushedSamples: chunk)
                }
            }
            #endif
        }
    }

    /// Clear accumulated display text for a continuous hands-free session after a turn is pasted.
    func resetCommittedDisplay(sessionToken: Int) {
        queue.async { [self] in
            stateLock.lock()
            let valid = (sessionToken == activeSessionToken)
            stateLock.unlock()
            guard valid else { return }
            committedWords.removeAll(keepingCapacity: true)
        }
    }

    /// Drain any remaining tail audio into the session, flush open words, and tear it down.
    /// Token invalidation happens inside the serial queue block so previously queued `pushAudio`
    /// chunks are processed before finishing.
    func finishSession(
        sessionToken: Int,
        tailSamples: [Float] = [],
        completion: @escaping (String) -> Void
    ) {
        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            guard sessionToken == queueActiveToken, let sess = activeSession else {
                completion("")
                return
            }
            queueActiveToken = 0
            var parts: [String] = []
            if !tailSamples.isEmpty {
                let pushPtr = tailSamples.withUnsafeBufferPointer { buf -> UnsafePointer<CChar>? in
                    guard let base = buf.baseAddress else { return nil }
                    return tinyasr_session_push(sess, base, buf.count)
                }
                if let pushPtr {
                    let t = extractCommitText(from: String(cString: pushPtr))
                    if !t.isEmpty { parts.append(t) }
                }
            }
            if let rawPtr = tinyasr_session_finish(sess) {
                let t = extractCommitText(from: String(cString: rawPtr))
                if !t.isEmpty { parts.append(t) }
            }
            tinyasr_session_free(sess)
            activeSession = nil
            committedWords.removeAll(keepingCapacity: true)
            partialWords.removeAll(keepingCapacity: true)
            postEouAudio.removeAll(keepingCapacity: true)
            postEouSampleCount = 0
            lastEou = nil
            onStreamUpdate = nil
            onStreamCommit = nil
            completion(parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines))
            #else
            completion("")
            #endif
        }
    }

    func pushAudio(_ samples: [Float], sessionToken: Int) {
        guard !samples.isEmpty else { return }
        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            guard sessionToken == queueActiveToken, let sess = activeSession else { return }
            let rawPtr = samples.withUnsafeBufferPointer { buf -> UnsafePointer<CChar>? in
                guard let base = buf.baseAddress else { return nil }
                return tinyasr_session_push(sess, base, buf.count)
            }
            guard let rawPtr else { return }
            applySessionEventsJSON(String(cString: rawPtr), pushedSamples: samples)
            #endif
        }
    }

    func cancelSession(sessionToken: Int? = nil) {
        stateLock.lock()
        if let token = sessionToken, token != activeSessionToken {
            stateLock.unlock()
            return
        }
        activeSessionToken += 1
        activeSessionGeneration += 1
        stateLock.unlock()

        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            if let s = activeSession {
                tinyasr_session_free(s)
                activeSession = nil
            }
            #endif
            committedWords.removeAll(keepingCapacity: true)
            partialWords.removeAll(keepingCapacity: true)
            postEouAudio.removeAll(keepingCapacity: true)
            postEouSampleCount = 0
            lastEou = nil
            onStreamUpdate = nil
            onStreamCommit = nil
        }
    }

    /// Tear down the matching live session (never touching a newer clip's session)
    /// and run a direct zero-VAD full-context push-to-talk decode over `allSamples`.
    func finishAndDecodePTT(
        allSamples: [Float],
        sessionToken: Int? = nil,
        language: String = "en",
        hotwords: [String] = [],
        beam: UInt32 = 4,
        completion: @escaping (TinyASRPttResult?) -> Void
    ) {
        var shouldTeardown = false
        stateLock.lock()
        if sessionToken == nil || sessionToken == activeSessionToken {
            activeSessionToken += 1
            shouldTeardown = true
        }
        stateLock.unlock()

        queue.async { [self] in
            #if ABRA_HAS_TINYASR
            if shouldTeardown {
                if let s = activeSession {
                    tinyasr_session_free(s)
                    activeSession = nil
                }
                committedWords.removeAll(keepingCapacity: true)
                partialWords.removeAll(keepingCapacity: true)
                lastEou = nil
                onStreamUpdate = nil
                onStreamCommit = nil
            }

            guard let m = models, !allSamples.isEmpty else {
                completion(nil)
                return
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let phrasesText = hotwords.prefix(48).joined(separator: "\n")
            let rawPtr: UnsafeMutablePointer<CChar>? = language.withCString { langPtr in
                allSamples.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return nil }
                    if phrasesText.isEmpty {
                        return tinyasr_ptt_decode(m, langPtr, base, buf.count, beam, nil, 0.0)
                    }
                    return phrasesText.withCString { phPtr in
                        tinyasr_ptt_decode(m, langPtr, base, buf.count, beam, phPtr, 1.3)
                    }
                }
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            guard let rawPtr else {
                completion(nil)
                return
            }
            let jsonStr = String(cString: rawPtr)
            tinyasr_free_string(rawPtr)

            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String else {
                completion(nil)
                return
            }
            let avgLogp = obj["avg_logp"] as? Double ?? 0.0
            let wordCount = obj["word_count"] as? Int ?? 0
            completion(TinyASRPttResult(
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                avgLogp: avgLogp,
                wordCount: wordCount,
                ms: elapsedMs
            ))
            #else
            completion(nil)
            #endif
        }
    }

    // MARK: - Session JSON event parser

    private func extractCommitText(from json: String) -> String {
        guard !json.isEmpty,
              let data = json.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ""
        }
        var words: [String] = []
        for ev in events {
            guard let type = ev["type"] as? String else { continue }
            if type == "commit" || type == "replace",
               let ws = ev["words"] as? [[String: Any]] {
                words.append(contentsOf: ws.compactMap { $0["text"] as? String }.filter { !$0.isEmpty })
            }
        }
        return Self.cleanDisplay(words)
    }

    private func applySessionEventsJSON(_ json: String, pushedSamples: [Float] = []) {
        let hadPostEou = !postEouAudio.isEmpty
        if json.isEmpty || json == "[]" {
            // Even when TinyASR emits no JSON events for a chunk (e.g. start of resumed
            // speech before the next decode step), keep buffering post-EOU audio so a
            // bare-wake restart never loses the first syllable.
            if hadPostEou && !pushedSamples.isEmpty {
                appendPostEouChunk(pushedSamples)
            }
            return
        }
        guard let data = json.data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !events.isEmpty else {
            if hadPostEou && !pushedSamples.isEmpty {
                appendPostEouChunk(pushedSamples)
            }
            return
        }
        var changed = false
        var partialChanged = false
        var sawEouThisBatch = false
        var sawCommitOrReplace = false
        var newlyCommitted: [String] = []
        for ev in events {
            guard let type = ev["type"] as? String else { continue }
            switch type {
            case "commit":
                sawCommitOrReplace = true
                if let ws = ev["words"] as? [[String: Any]] {
                    let texts = ws.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }
                    if !texts.isEmpty {
                        committedWords.append(contentsOf: texts)
                        newlyCommitted.append(contentsOf: texts)
                        partialWords.removeAll(keepingCapacity: true)
                        changed = true
                    }
                }
            case "replace":
                sawCommitOrReplace = true
                if let ws = ev["words"] as? [[String: Any]] {
                    committedWords = ws.compactMap { $0["text"] as? String }.filter { !$0.isEmpty }
                    partialWords.removeAll(keepingCapacity: true)
                    lastEou = nil
                    changed = true
                }
            case "partial":
                var combined: [String] = []
                if let open = ev["open"] as? [[String: Any]] {
                    combined.append(contentsOf: open.compactMap { $0["text"] as? String }.filter { !$0.isEmpty })
                }
                if let tail = ev["tail"] as? [[String: Any]] {
                    combined.append(contentsOf: tail.compactMap { $0["text"] as? String }.filter { !$0.isEmpty })
                }
                if combined != partialWords {
                    partialWords = combined
                    partialChanged = true
                    changed = true
                }
            case "eou":
                if let p = ev["p"] as? Double {
                    lastEou = p
                    sawEouThisBatch = true
                    changed = true
                }
            default:
                break
            }
        }
        if partialChanged && !sawEouThisBatch {
            lastEou = nil
        }

        // Maintain bounded post-EOU replay buffer for lossless bare-wake session restart.
        if sawCommitOrReplace || (partialWords.isEmpty && committedWords.isEmpty) {
            postEouAudio.removeAll(keepingCapacity: true)
            postEouSampleCount = 0
        } else if !pushedSamples.isEmpty {
            if !hadPostEou && sawEouThisBatch {
                postEouAudio = [pushedSamples]
                postEouSampleCount = pushedSamples.count
            } else if hadPostEou {
                appendPostEouChunk(pushedSamples)
            }
        }

        let cbToken = queueActiveToken
        let cbGen = queueActiveGeneration
        if !newlyCommitted.isEmpty, let commitCb = onStreamCommit {
            let committedText = Self.cleanDisplay(newlyCommitted)
            let eou = lastEou
            // Clear committed display words & EOU before emitting the snapshot so pasted text never flashes back.
            committedWords.removeAll(keepingCapacity: true)
            lastEou = nil
            if !committedText.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCurrentCallback(token: cbToken, generation: cbGen) else { return }
                    commitCb(committedText, eou)
                }
            }
        }
        guard changed else { return }
        let snap = TinyASRStreamSnapshot(
            committed: Self.cleanDisplay(committedWords),
            partial: Self.cleanDisplay(partialWords),
            lastEouProbability: lastEou
        )
        let cb = onStreamUpdate
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrentCallback(token: cbToken, generation: cbGen) else { return }
            cb?(snap)
        }
    }

    private func appendPostEouChunk(_ chunk: [Float]) {
        postEouAudio.append(chunk)
        postEouSampleCount += chunk.count
        while postEouSampleCount > maxPostEouSamples && postEouAudio.count > 1 {
            postEouSampleCount -= postEouAudio.removeFirst().count
        }
    }

    private static func cleanDisplay(_ words: [String]) -> String {
        var s = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip EOU open-sentence "..." marker during live streaming preview so the pill stays clean.
        if s.hasSuffix("...") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }
}
