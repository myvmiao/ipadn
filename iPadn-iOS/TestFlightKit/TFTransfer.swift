import Foundation

/// Cancellation and pause/resume handle shared between the UI and the transfer in flight.
public final class TFTransferHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var pausedTask: URLSessionDownloadTask?
    private var cancelled = false
    private var paused = false
    private var pauseContinuation: CheckedContinuation<Void, Error>?
    private var pausedResumeData: Data?

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused && !cancelled
    }

    public func pause() {
        lock.lock()
        guard !cancelled, !paused else {
            lock.unlock()
            return
        }
        paused = true
        let task = self.task
        pausedTask = task
        lock.unlock()
        task?.cancel(byProducingResumeData: { [weak self] data in
            guard let self, let data, !data.isEmpty else { return }
            self.storePausedResumeData(data)
        })
    }

    func consumePauseInitiated(for task: URLSessionDownloadTask?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if paused && !cancelled { return true }
        if let task, let pausedTask, pausedTask === task, !cancelled {
            self.pausedTask = nil
            return true
        }
        return false
    }

    public func resume() {
        lock.lock()
        guard !cancelled, paused else {
            lock.unlock()
            return
        }
        paused = false
        let continuation = pauseContinuation
        pauseContinuation = nil
        lock.unlock()
        continuation?.resume()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        paused = false
        pausedTask = nil
        pausedResumeData = nil
        let task = self.task
        let continuation = pauseContinuation
        pauseContinuation = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(throwing: TFError.cancelled)
    }

    func attach(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        let cancelled = self.cancelled
        let paused = self.paused
        if paused && !cancelled {
            pausedTask = task
        }
        lock.unlock()
        if cancelled {
            task.cancel()
        } else if paused {
            task.cancel(byProducingResumeData: { [weak self] data in
                guard let self, let data, !data.isEmpty else { return }
                self.storePausedResumeData(data)
            })
        }
    }

    func storePausedResumeData(_ data: Data) {
        lock.lock()
        if !cancelled {
            pausedResumeData = data
        }
        lock.unlock()
    }

    func takePausedResumeData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let data = pausedResumeData
        pausedResumeData = nil
        return data
    }

    public func waitWhilePaused() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: TFError.cancelled)
                    return
                }
                if !paused {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if let previous = pauseContinuation {
                    previous.resume(throwing: TFError.cancelled)
                }
                pauseContinuation = continuation
                lock.unlock()
            }
        } onCancel: {
            self.cancel()
        }
    }
}

private struct TFTransferPausedError: Error {
    let resumeData: Data?
}

private struct TFBackgroundFallbackError: Error {}

/// Process-wide background `URLSession` hub for TestFlight CDN downloads so transfers
/// keep running in `nsurlsessiond` when iPadn moves to the background or the screen locks.
/// Falls back cleanly to foreground `TFNet.configuration()` on `-3000` / permission errors
/// or when direct proxy-bypass mode is requested.
final class TFBackgroundSessionHub: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = TFBackgroundSessionHub()

    private let lock = NSLock()
    private var attempts: [String: TFTransferAttempt] = [:]
    private var _preferForeground = false
    private var _backgroundUnavailable = false
    private var backgroundCompletion: (@Sendable () -> Void)?
    private var pendingSessionEvents = false
    private var activePostProcessing = 0

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: TFTransfer.backgroundSessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    var preferForeground: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _preferForeground }
        set { lock.lock(); _preferForeground = newValue; lock.unlock() }
    }

    private static let insideLiveContainer: Bool = {
        ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil
    }()

    var shouldUseForeground: Bool {
        lock.lock(); defer { lock.unlock() }
        return Self.insideLiveContainer || _preferForeground || _backgroundUnavailable
    }

    func markBackgroundUnavailable() {
        lock.lock()
        _backgroundUnavailable = true
        lock.unlock()
    }

    func setBackgroundCompletion(_ handler: @escaping @Sendable () -> Void) {
        guard !Self.insideLiveContainer else {
            DispatchQueue.main.async { handler() }
            return
        }
        lock.lock()
        let previous = backgroundCompletion
        backgroundCompletion = {
            previous?()
            handler()
        }
        pendingSessionEvents = true
        lock.unlock()
        // Touch the lazy session so iOS delivers pending delegate events for this identifier.
        _ = session
    }

    func beginPostProcessing() {
        lock.lock()
        activePostProcessing += 1
        lock.unlock()
    }

    func endPostProcessing() {
        lock.lock()
        activePostProcessing = max(0, activePostProcessing - 1)
        let completion = (!pendingSessionEvents && activePostProcessing == 0) ? backgroundCompletion : nil
        if completion != nil { backgroundCompletion = nil }
        lock.unlock()
        if let completion {
            DispatchQueue.main.async { completion() }
        }
    }

    private func preserveOrphanedDownload(_ location: URL, taskDescription: String?) {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            try? fm.removeItem(at: location)
            return
        }
        let dir = appSupport.appendingPathComponent("tf-bg-staging", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let rawName = (taskDescription ?? UUID().uuidString)
            .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        let safeName = rawName.isEmpty ? UUID().uuidString : String(rawName.prefix(64))
        let dest = dir.appendingPathComponent(safeName + ".bin")
        try? fm.removeItem(at: dest)
        do {
            try fm.moveItem(at: location, to: dest)
        } catch {
            try? fm.copyItem(at: location, to: dest)
            try? fm.removeItem(at: location)
        }
    }

    func register(taskID: String, attempt: TFTransferAttempt) -> URLSession {
        lock.lock()
        attempts[taskID] = attempt
        lock.unlock()
        return session
    }

    func unregister(taskID: String) {
        lock.lock()
        attempts.removeValue(forKey: taskID)
        lock.unlock()
    }

    func pollActiveProgress() {
        lock.lock()
        let hasAttempts = !attempts.isEmpty
        lock.unlock()
        guard hasAttempts else { return }
        session.getTasksWithCompletionHandler { [weak self] _, _, downloadTasks in
            guard let self else { return }
            for task in downloadTasks where task.state == .running {
                let received = task.countOfBytesReceived
                let expected = max(0, task.countOfBytesExpectedToReceive)
                guard received > 0 || expected > 0 else { continue }
                self.attempt(for: task)?.handlePolledProgress(
                    totalBytesWritten: received,
                    totalBytesExpectedToWrite: expected
                )
            }
        }
    }

    private func attempt(for task: URLSessionTask) -> TFTransferAttempt? {
        guard let key = task.taskDescription else { return nil }
        lock.lock(); defer { lock.unlock() }
        return attempts[key]
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        attempt(for: downloadTask)?.handleDidWriteData(
            totalBytesWritten: totalBytesWritten,
            totalBytesExpectedToWrite: totalBytesExpectedToWrite
        )
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let target = attempt(for: downloadTask) else {
            preserveOrphanedDownload(location, taskDescription: downloadTask.taskDescription)
            return
        }
        target.handleDidFinishDownloading(downloadTask: downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = task.taskDescription
        let target: TFTransferAttempt? = {
            guard let key else { return nil }
            lock.lock(); defer { lock.unlock() }
            return attempts.removeValue(forKey: key)
        }()
        target?.handleDidComplete(error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        pendingSessionEvents = false
        let completion = (activePostProcessing == 0) ? backgroundCompletion : nil
        if completion != nil { backgroundCompletion = nil }
        lock.unlock()
        guard let completion else { return }
        DispatchQueue.main.async {
            completion()
        }
    }
}

/// CDN transfer with progress, pause/resume, cancellation and a bounded retry policy.
///
/// Attempt 1 is fresh. On failure the caller re-reads the install metadata: a changed URL
/// means the `accessKey` rotated, so the file is fetched again from scratch; an unchanged
/// URL falls back to `resumeData`. One more full retry is allowed, then the failure is final.
/// User-initiated pauses suspend using `resumeData` without consuming retry attempts.
public enum TFTransfer {

    public static var backgroundSessionIdentifier: String {
        (Bundle.main.bundleIdentifier ?? "app.local.iPadn") + ".background.tf.downloads"
    }

    public static var preferForegroundSession: Bool {
        get { TFBackgroundSessionHub.shared.preferForeground }
        set { TFBackgroundSessionHub.shared.preferForeground = newValue }
    }

    public static func handleBackgroundEvents(completionHandler: @escaping @Sendable () -> Void) {
        TFBackgroundSessionHub.shared.setBackgroundCompletion(completionHandler)
    }

    public static func pollActiveProgress() {
        TFBackgroundSessionHub.shared.pollActiveProgress()
    }

    public struct Outcome {
        public var bytes: Int
        public var attempts: [String]
    }

    static func isResumeDataCompatible(_ data: Data?, usingBackground: Bool) -> Bool {
        guard let data, !data.isEmpty else { return false }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let bgID = plist["NSURLSessionResumeInfoBackgroundIdentifier"] as? String, !bgID.isEmpty {
            return usingBackground
        }
        return !usingBackground
    }

    static func isBackgroundFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotCreateFile,
                 NSURLErrorCannotWriteToFile,
                 NSURLErrorUnknown,
                 NSURLErrorBackgroundSessionRequiresSharedContainer,
                 NSURLErrorBackgroundSessionInUseByAnotherProcess,
                 NSURLErrorBackgroundSessionWasDisconnected:
                return true
            default:
                break
            }
        }
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileReadNoPermissionError || ns.code == NSFileWriteNoPermissionError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain,
           ns.code == Int(EACCES) || ns.code == Int(EPERM) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isBackgroundFileError(underlying)
        }
        return false
    }

    public static func download(url: URL, to destination: URL,
                                handle: TFTransferHandle,
                                progress: @escaping @Sendable (Int64, Int64) -> Void,
                                onResume: (@Sendable () -> Void)? = nil,
                                onForegroundFallback: (@Sendable () -> Void)? = nil,
                                refresh: () async throws -> URL?,
                                log: @escaping @Sendable (String) -> Void) async throws -> Outcome {
        var attempts: [String] = []
        var resumeData: Data?
        var current = url
        var failureCount = 0

        while failureCount < 3 {
            if handle.isCancelled { throw TFError.cancelled }
            if handle.isPaused {
                try await handle.waitWhilePaused()
                if handle.isCancelled { throw TFError.cancelled }
                onResume?()
            }
            let useBackground = !TFBackgroundSessionHub.shared.shouldUseForeground && TFNet.mode != .direct
            if !useBackground {
                onForegroundFallback?()
            }
            let effectiveResume = isResumeDataCompatible(resumeData, usingBackground: useBackground) ? resumeData : nil
            let attemptIndex = failureCount + 1
            do {
                let attempt = TFTransferAttempt(handle: handle, progress: progress, useBackground: useBackground)
                let (temporary, response) = try await attempt.run(url: current, resume: effectiveResume)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                defer { try? FileManager.default.removeItem(at: temporary) }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporary, to: destination)
                let bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int) ?? -1
                attempts.append("#\(attemptIndex) ok " + String(bytes) + " B (HTTP " + String(status)
                                + (effectiveResume == nil ? ", fresh" : ", resumed")
                                + (useBackground ? ", bg" : ", fg") + ")")
                log("cdn: " + attempts.joined(separator: "; "))
                return Outcome(bytes: bytes, attempts: attempts)
            } catch is TFBackgroundFallbackError {
                if handle.isCancelled { throw TFError.cancelled }
                TFBackgroundSessionHub.shared.markBackgroundUnavailable()
                resumeData = nil
                onForegroundFallback?()
                log("cdn: background session unavailable, falling back to foreground session")
                continue
            } catch let paused as TFTransferPausedError {
                if handle.isCancelled { throw TFError.cancelled }
                let captured = paused.resumeData ?? handle.takePausedResumeData()
                if let captured, !captured.isEmpty {
                    resumeData = captured
                }
                log("cdn: paused (" + (resumeData == nil ? "no resume data" : "resume data \(resumeData!.count) B") + ")")
                try await handle.waitWhilePaused()
                if handle.isCancelled { throw TFError.cancelled }
                if let late = handle.takePausedResumeData(), !late.isEmpty {
                    resumeData = late
                }
                onResume?()
                continue
            } catch {
                if handle.isCancelled { throw TFError.cancelled }
                if case TFError.cancelled = error { throw TFError.cancelled }
                if useBackground && isBackgroundFileError(error) {
                    TFBackgroundSessionHub.shared.markBackgroundUnavailable()
                    resumeData = nil
                    onForegroundFallback?()
                    log("cdn: background file error (\((error as NSError).code)), retrying in foreground")
                    continue
                }
                failureCount += 1
                let failure = error as NSError
                resumeData = failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                attempts.append("#\(failureCount) failed " + String(failure.code)
                                + (resumeData == nil ? ", no resume data" : ", resume data ok"))
                log("cdn: attempt " + String(failureCount) + " failed (" + String(failure.code) + ")"
                    + (resumeData == nil ? "" : ", have resume data"))
                if failureCount >= 3 { break }

                var renewed: URL?
                do { renewed = try await refresh() } catch { renewed = nil }
                if let renewed, renewed != current {
                    log("cdn: install refreshed, URL changed (accessKey rotated)")
                    current = renewed
                    resumeData = nil
                }
            }
        }
        throw TFError.networkLost
    }
}

/// One download attempt with `didWriteData` progress, throttled to 4 Hz.
final class TFTransferAttempt: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let handle: TFTransferHandle
    private let progress: @Sendable (Int64, Int64) -> Void
    private let useBackground: Bool
    private let taskID = UUID().uuidString
    private var continuation: CheckedContinuation<(URL, URLResponse?), Error>?
    private var foregroundSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var saved: URL?
    private var response: URLResponse?
    private var failure: Error?
    private var finished = false
    private var lastEmit: CFAbsoluteTime = 0
    private var lastReportedBytes: Int64 = 0

    init(handle: TFTransferHandle, progress: @escaping @Sendable (Int64, Int64) -> Void, useBackground: Bool = false) {
        self.handle = handle
        self.progress = progress
        self.useBackground = useBackground
    }

    deinit {
        if useBackground {
            TFBackgroundSessionHub.shared.unregister(taskID: taskID)
        } else {
            lock.lock()
            let fg = foregroundSession
            foregroundSession = nil
            lock.unlock()
            fg?.invalidateAndCancel()
        }
    }

    func run(url: URL, resume: Data?) async throws -> (URL, URLResponse?) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: url)
                request.timeoutInterval = 300
                let session: URLSession
                if useBackground {
                    session = TFBackgroundSessionHub.shared.register(taskID: taskID, attempt: self)
                } else {
                    let fg = URLSession(configuration: TFNet.configuration(), delegate: self, delegateQueue: nil)
                    lock.lock()
                    self.foregroundSession = fg
                    lock.unlock()
                    session = fg
                }
                let task: URLSessionDownloadTask
                if let resume, !resume.isEmpty {
                    task = session.downloadTask(withResumeData: resume)
                } else {
                    task = session.downloadTask(with: request)
                }
                if useBackground {
                    task.taskDescription = taskID
                }
                lock.lock()
                if finished {
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: TFError.cancelled)
                    return
                }
                self.continuation = continuation
                self.downloadTask = task
                lock.unlock()
                handle.attach(task)
                task.resume()
            }
        } onCancel: { [weak self] in
            self?.handle.cancel()
            self?.finish(.failure(TFError.cancelled))
        }
    }

    // MARK: URLSessionDownloadDelegate (foreground session)

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        handleDidWriteData(totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        handleDidFinishDownloading(downloadTask: downloadTask, location: location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handleDidComplete(error: error)
    }

    // MARK: Shared delegate handlers

    func handleDidWriteData(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldEmit = (now - lastEmit >= 0.25) || (totalBytesWritten == totalBytesExpectedToWrite)
        if shouldEmit {
            lastEmit = now
            lastReportedBytes = max(lastReportedBytes, totalBytesWritten)
        }
        lock.unlock()
        guard shouldEmit else { return }
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func handlePolledProgress(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldEmit = !finished && (now - lastEmit >= 0.8) && (totalBytesWritten > lastReportedBytes)
        if shouldEmit {
            lastEmit = now
            lastReportedBytes = totalBytesWritten
        }
        lock.unlock()
        guard shouldEmit else { return }
        progress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func handleDidFinishDownloading(downloadTask: URLSessionDownloadTask, location: URL) {
        let resp = downloadTask.response
        if let http = resp as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            lock.lock()
            self.response = resp
            self.saved = nil
            self.failure = TFError.http(status: http.statusCode,
                                        path: downloadTask.currentRequest?.url?.path ?? "/cdn",
                                        body: "")
            lock.unlock()
            return
        }
        let copy = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString + ".part")
        do {
            try? FileManager.default.removeItem(at: copy)
            do {
                try FileManager.default.moveItem(at: location, to: copy)
            } catch {
                try FileManager.default.copyItem(at: location, to: copy)
                try? FileManager.default.removeItem(at: location)
            }
            lock.lock()
            self.response = resp
            self.saved = copy
            lock.unlock()
        } catch {
            try? FileManager.default.removeItem(at: copy)
            let mapped: Error = (useBackground && TFTransfer.isBackgroundFileError(error))
                ? TFBackgroundFallbackError()
                : error
            lock.lock()
            self.response = resp
            self.saved = nil
            self.failure = mapped
            lock.unlock()
        }
    }

    func handleDidComplete(error: Error?) {
        lock.lock()
        let currentSaved = self.saved
        let currentResponse = self.response
        let currentFailure = self.failure
        let currentTask = self.downloadTask
        if error != nil {
            self.saved = nil
        }
        lock.unlock()

        if let error {
            if let currentSaved {
                try? FileManager.default.removeItem(at: currentSaved)
            }
            if handle.consumePauseInitiated(for: currentTask) && !handle.isCancelled {
                let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                finish(.failure(TFTransferPausedError(resumeData: data)))
            } else if (error as NSError).code == NSURLErrorCancelled || handle.isCancelled {
                finish(.failure(TFError.cancelled))
            } else if useBackground && TFTransfer.isBackgroundFileError(error) {
                finish(.failure(TFBackgroundFallbackError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        guard let currentSaved else {
            finish(.failure(currentFailure ?? TFError.networkLost))
            return
        }
        finish(.success((currentSaved, currentResponse)))
    }

    private func finish(_ result: Result<(URL, URLResponse?), Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        let fg = foregroundSession
        foregroundSession = nil
        let leftover = saved
        if case .failure = result { saved = nil }
        lock.unlock()

        if case .failure = result, let leftover {
            try? FileManager.default.removeItem(at: leftover)
        }
        if useBackground {
            TFBackgroundSessionHub.shared.unregister(taskID: taskID)
        } else {
            fg?.invalidateAndCancel()
        }
        switch result {
        case let .success(value): pending?.resume(returning: value)
        case let .failure(error): pending?.resume(throwing: error)
        }
    }
}
