import Foundation
import Network
import Security
#if canImport(Darwin)
import Darwin
#endif

/// Serves finished packages to a computer on the same Wi-Fi and accepts
/// uploaded IPA, pairing, and backup files while the Wi-Fi Transfer page is
/// open. The address carries a random 128-bit key; anything else gets a bare
/// 404, and too many wrong guesses stop the server. Only private-network
/// clients are answered.
final class WiFiTransferServer: @unchecked Sendable {
    struct Item: Sendable {
        var id: String
        var name: String
        var version: String
        var filename: String
        var file: URL
        var size: Int64
    }
    struct Access: Sendable, Identifiable {
        enum Direction: Sendable {
            case download
            case upload
        }
        var id = UUID()
        var client: String
        var filename: String
        var date: Date
        var direction: Direction = .download
    }
    struct Upload: Sendable {
        var client: String
        var filename: String
        var file: URL
        var size: Int64
        var date: Date
    }

    private let queue = DispatchQueue(label: "iPadn.wifi-transfer")
    private let callbackLock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeClientByID: [ObjectIdentifier: String] = [:]
    private var activeCountByClient: [String: Int] = [:]
    private var headerTimeouts: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var writeTimeouts: [ObjectIdentifier: DispatchWorkItem] = [:]
    private var readTimeouts: [ObjectIdentifier: DispatchWorkItem] = [:]
    /// The random part of the address; kept by the page so a restart after
    /// iPadn was suspended answers at the same address.
    let key: String
    private var items: [Item] = []
    private var misses = 0
    private static let missLimit = 20
    private static let maxConnections = 16
    private static let maxConnectionsPerClient = 4
    private static let writeTimeoutSeconds: TimeInterval = 60
    private static let readTimeoutSeconds: TimeInterval = 60
    private static let chunk = 256 * 1024
    private static let maxPackageUploadBytes: Int64 = 4 * 1024 * 1024 * 1024
    private static let maxBackupUploadBytes: Int64 = 32 * 1024 * 1024
    private static let maxPairingUploadBytes: Int64 = 64 * 1024
    private static let rfc5987AttrChar = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$&+-.^_`|~")
    private var _onAccess: (@MainActor (Access) -> Void)?
    private var _onUpload: (@MainActor (Upload) -> Void)?
    private var _onStop: (@MainActor (String?) -> Void)?
    /// Called on the main actor: a file was requested or uploaded, or the server stopped.
    var onAccess: (@MainActor (Access) -> Void)? {
        get { callbackLock.withLock { _onAccess } }
        set { callbackLock.withLock { _onAccess = newValue } }
    }
    var onUpload: (@MainActor (Upload) -> Void)? {
        get { callbackLock.withLock { _onUpload } }
        set { callbackLock.withLock { _onUpload = newValue } }
    }
    var onStop: (@MainActor (String?) -> Void)? {
        get { callbackLock.withLock { _onStop } }
        set { callbackLock.withLock { _onStop = newValue } }
    }

    init(key: String? = nil) {
        if let key { self.key = key; return }
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255, using: &rng) }
        }
        self.key = bytes.map { String(format: "%02x", $0) }.joined()
    }

    deinit {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        for timeout in headerTimeouts.values { timeout.cancel() }
        for timeout in writeTimeouts.values { timeout.cancel() }
        for timeout in readTimeouts.values { timeout.cancel() }
        for connection in activeConnections.values { connection.cancel() }
    }

    /// Starts listening on Wi-Fi, on `port` when given (to keep an
    /// address the user already shared), and returns the port.
    func start(items: [Item], port: UInt16? = nil) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        parameters.requiredInterfaceType = .wifi
        let fixed = port.flatMap(NWEndpoint.Port.init(rawValue:))
        if fixed != nil { parameters.allowLocalEndpointReuse = true }
        let listener = try NWListener(using: parameters, on: fixed ?? .any)

        final class StartContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<UInt16, Error>?
            init(_ continuation: CheckedContinuation<UInt16, Error>) {
                self.continuation = continuation
            }
            func resume(_ result: Result<UInt16, Error>) -> Bool {
                lock.lock()
                let pending = continuation
                continuation = nil
                lock.unlock()
                pending?.resume(with: result)
                return pending != nil
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let box = StartContinuationBox(continuation)
            queue.async { [weak self, listener] in
                guard let self else {
                    _ = box.resume(.failure(CancellationError()))
                    return
                }
                self.items = items
                if let previous = self.listener {
                    previous.stateUpdateHandler = nil
                    previous.newConnectionHandler = nil
                    previous.cancel()
                }
                self.listener = listener
                listener.stateUpdateHandler = { [weak self, weak listener = listener] state in
                    guard let listener else { return }
                    switch state {
                    case .ready:
                        guard let port = listener.port?.rawValue else { return }
                        _ = box.resume(.success(port))
                    case .failed(let error):
                        if !box.resume(.failure(error)), let self, self.listener === listener {
                            self.stop(reason: error.localizedDescription)
                        }
                    case .waiting(let error):
                        // A port still held by the previous listener waits instead
                        // of failing; give up so the caller can retry or move on.
                        if box.resume(.failure(error)) {
                            listener.stateUpdateHandler = nil
                            listener.newConnectionHandler = nil
                            listener.cancel()
                            if let self, self.listener === listener { self.listener = nil }
                        }
                    case .cancelled:
                        _ = box.resume(.failure(CancellationError()))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: self.queue)
            }
        }
    }

    func update(items: [Item]) { queue.async { self.items = items } }

    func stop(reason: String? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            for timeout in self.headerTimeouts.values { timeout.cancel() }
            self.headerTimeouts.removeAll()
            for timeout in self.writeTimeouts.values { timeout.cancel() }
            self.writeTimeouts.removeAll()
            for timeout in self.readTimeouts.values { timeout.cancel() }
            self.readTimeouts.removeAll()
            let connections = Array(self.activeConnections.values)
            self.activeConnections.removeAll()
            self.activeClientByID.removeAll()
            self.activeCountByClient.removeAll()
            for connection in connections { connection.cancel() }
            guard let listener = self.listener else { return }
            self.listener = nil
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            let stop = self.onStop
            Task { @MainActor in stop?(reason) }
        }
    }

    func url(host: String, port: UInt16) -> URL? {
        URL(string: "http://\(host.contains(":") ? "[\(host)]" : host):\(port)/\(key)/")
    }

    // MARK: Connections

    private final class ClosingFileHandle: @unchecked Sendable {
        private let lock = NSLock()
        private let handle: FileHandle
        private var closed = false
        init(_ handle: FileHandle) { self.handle = handle }
        func read(upToCount count: Int) -> Data {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return Data() }
            return (try? handle.read(upToCount: count)) ?? Data()
        }
        func write(_ data: Data) throws {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { throw CocoaError(.fileWriteUnknown) }
            try handle.write(contentsOf: data)
        }
        func close() {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return }
            closed = true
            try? handle.close()
        }
    }

    private func releaseConnection(_ id: ObjectIdentifier) {
        activeConnections.removeValue(forKey: id)
        headerTimeouts.removeValue(forKey: id)?.cancel()
        writeTimeouts.removeValue(forKey: id)?.cancel()
        readTimeouts.removeValue(forKey: id)?.cancel()
        if let client = activeClientByID.removeValue(forKey: id) {
            let remaining = (activeCountByClient[client] ?? 1) - 1
            if remaining > 0 {
                activeCountByClient[client] = remaining
            } else {
                activeCountByClient.removeValue(forKey: client)
            }
        }
    }

    private func recordMiss() {
        misses += 1
        if misses >= Self.missLimit {
            stop(reason: AppText.text("收到太多错误请求，已停止传输。"))
        }
    }

    private func armWriteTimeout(for connection: NWConnection, handle: ClosingFileHandle) {
        let id = ObjectIdentifier(connection)
        writeTimeouts.removeValue(forKey: id)?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else {
                handle.close()
                return
            }
            self.writeTimeouts.removeValue(forKey: id)
            handle.close()
            connection.cancel()
        }
        writeTimeouts[id] = timeout
        queue.asyncAfter(deadline: .now() + Self.writeTimeoutSeconds, execute: timeout)
    }

    private func clearWriteTimeout(for connection: NWConnection) {
        writeTimeouts.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
    }

    private func armReadTimeout(for connection: NWConnection, handle: ClosingFileHandle, tempDir: URL) {
        let id = ObjectIdentifier(connection)
        readTimeouts.removeValue(forKey: id)?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else {
                handle.close()
                try? FileManager.default.removeItem(at: tempDir)
                return
            }
            self.readTimeouts.removeValue(forKey: id)
            handle.close()
            try? FileManager.default.removeItem(at: tempDir)
            connection.cancel()
        }
        readTimeouts[id] = timeout
        queue.asyncAfter(deadline: .now() + Self.readTimeoutSeconds, execute: timeout)
    }

    private func clearReadTimeout(for connection: NWConnection) {
        readTimeouts.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil,
              activeConnections.count < Self.maxConnections,
              let client = Self.clientAddress(connection.endpoint), Self.isPrivate(client),
              (activeCountByClient[client] ?? 0) < Self.maxConnectionsPerClient else {
            connection.cancel(); return
        }
        let id = ObjectIdentifier(connection)
        activeConnections[id] = connection
        activeClientByID[id] = client
        activeCountByClient[client, default: 0] += 1
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled:
                self?.releaseConnection(id)
            case .failed, .waiting:
                self?.releaseConnection(id)
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
        // Drop idle clients that never finish sending HTTP request headers, without
        // interrupting active multi-minute file transfers once headers are parsed.
        let headerTimeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self, let connection else { return }
            self.headerTimeouts.removeValue(forKey: id)
            if connection.state != .cancelled {
                self.recordMiss()
                connection.cancel()
            }
        }
        headerTimeouts[id] = headerTimeout
        queue.asyncAfter(deadline: .now() + 30, execute: headerTimeout)
        read(connection, client: client, buffer: Data(), headerTimeout: headerTimeout)
    }

    private func read(_ connection: NWConnection, client: String, buffer: Data, headerTimeout: DispatchWorkItem) {
        let id = ObjectIdentifier(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else {
                headerTimeout.cancel()
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.headerTimeouts.removeValue(forKey: id)?.cancel()
                headerTimeout.cancel()
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let initialBody = Data(buffer[end.upperBound...])
                self.route(connection, client: client, head: head, initialBody: initialBody)
            } else if error != nil || complete || buffer.count > 16 * 1024 {
                self.headerTimeouts.removeValue(forKey: id)?.cancel()
                headerTimeout.cancel()
                connection.cancel()
            } else {
                self.read(connection, client: client, buffer: buffer, headerTimeout: headerTimeout)
            }
        }
    }

    private static func parseHeaders(_ head: String) -> [String: String] {
        var result: [String: String] = [:]
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            result[name] = value
        }
        return result
    }

    private static func queryValue(_ key: String, in rawTarget: String) -> String? {
        guard let qIndex = rawTarget.firstIndex(of: "?") else { return nil }
        let query = rawTarget[rawTarget.index(after: qIndex)...]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0] == key else { continue }
            return String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        }
        return nil
    }

    private static func maxUploadBytes(forExtension ext: String) -> Int64? {
        switch ext.lowercased() {
        case "ipa", "zip":
            return maxPackageUploadBytes
        case "rppairing", "mobiledevicepairing", "pairing", "plist":
            return maxPairingUploadBytes
        case "ipadnbackup", "json":
            return maxBackupUploadBytes
        default:
            return nil
        }
    }

    private static func sanitizedUploadFilename(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let replaced = trimmed.replacingOccurrences(of: "\\", with: "/")
        let base = (replaced as NSString).lastPathComponent
        let cleaned = PackageService.safeName(base)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return nil }
        return cleaned
    }

    private func route(_ connection: NWConnection, client: String, head: String, initialBody: Data) {
        guard listener != nil else { connection.cancel(); return }
        let parts = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return reply(connection, status: 400) }
        let method = String(parts[0])
        let rawTarget = String(parts[1])
        let target = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let segments = target.split(separator: "/").map(String.init)
        guard segments.first == key else {
            recordMiss()
            return reply(connection, status: 404)
        }
        if method == "POST" {
            guard segments.count == 2, segments[1] == "upload" else {
                return reply(connection, status: 404)
            }
            handleUpload(connection, client: client, rawTarget: rawTarget, headers: Self.parseHeaders(head), initialBody: initialBody)
            return
        }
        guard method == "GET" || method == "HEAD" else { return reply(connection, status: 405) }
        if segments.count == 1 {
            let page = Data(html().utf8)
            return reply(connection, status: 200, body: method == "HEAD" ? Data() : page, length: page.count,
                         contentType: "text/html; charset=utf-8",
                         extra: ["Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'"])
        }
        if segments.count == 2, segments[1] == "list" {
            let payload = listJSON()
            return reply(connection, status: 200, body: method == "HEAD" ? Data() : payload, length: payload.count,
                         contentType: "application/json; charset=utf-8")
        }
        guard segments.count == 3, segments[1] == "f", let item = items.first(where: { $0.id == segments[2] }),
              let rawHandle = try? FileHandle(forReadingFrom: item.file) else { return reply(connection, status: 404) }
        let handle = ClosingFileHandle(rawHandle)
        let size = (try? FileManager.default.attributesOfItem(atPath: item.file.path)[.size] as? NSNumber)?.int64Value ?? item.size
        let encodedFilename = item.filename.addingPercentEncoding(withAllowedCharacters: Self.rfc5987AttrChar) ?? "package.ipa"
        let disposition = "attachment; filename=\"\(Self.asciiName(item.filename))\"; filename*=UTF-8''\(encodedFilename)"
        let header = responseHeader(status: 200, length: Int(size), contentType: "application/octet-stream",
                                    extra: ["Content-Disposition": disposition])
        armWriteTimeout(for: connection, handle: handle)
        connection.send(content: header, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, method == "GET" else {
                self?.clearWriteTimeout(for: connection)
                handle.close()
                connection.cancel()
                return
            }
            let access = Access(client: client, filename: item.filename, date: Date(), direction: .download)
            let report = self.onAccess
            Task { @MainActor in report?(access) }
            self.sendChunks(connection, handle: handle)
        })
    }

    private func handleUpload(
        _ connection: NWConnection,
        client: String,
        rawTarget: String,
        headers: [String: String],
        initialBody: Data
    ) {
        let rawName = Self.queryValue("name", in: rawTarget)
            ?? headers["x-file-name"]?.removingPercentEncoding
            ?? headers["x-file-name"]
            ?? ""
        guard let filename = Self.sanitizedUploadFilename(rawName) else {
            return replyJSONError(connection, status: 400, message: AppText.text("缺少有效的文件名。"))
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        guard let maxBytes = Self.maxUploadBytes(forExtension: ext) else {
            return replyJSONError(connection, status: 415, message: AppText.text("仅支持上传 .ipa、配对文件（.rppairing/.plist）或 .ipadnbackup 备份文件。"))
        }
        guard let lengthRaw = headers["content-length"], let expectedBytes = Int64(lengthRaw), expectedBytes > 0 else {
            return replyJSONError(connection, status: 400, message: AppText.text("请求缺少有效的文件大小。"))
        }
        guard expectedBytes <= maxBytes else {
            return replyJSONError(connection, status: 413, message: AppText.text("文件体积超出允许上限。"))
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WiFiUploads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let destination = tempDir.appendingPathComponent(filename)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                try? FileManager.default.removeItem(at: tempDir)
                return replyJSONError(connection, status: 500, message: AppText.text("无法创建临时文件。"))
            }
            let rawHandle = try FileHandle(forWritingTo: destination)
            let handle = ClosingFileHandle(rawHandle)
            let beginReading: () -> Void = { [weak self] in
                guard let self else {
                    handle.close()
                    try? FileManager.default.removeItem(at: tempDir)
                    connection.cancel()
                    return
                }
                if !initialBody.isEmpty {
                    let allowed = Int(min(Int64(initialBody.count), expectedBytes))
                    let slice = allowed == initialBody.count ? initialBody : initialBody.prefix(allowed)
                    do {
                        try handle.write(Data(slice))
                    } catch {
                        handle.close()
                        try? FileManager.default.removeItem(at: tempDir)
                        self.replyJSONError(connection, status: 500, message: AppText.text("写入文件失败。"))
                        return
                    }
                    let written = Int64(slice.count)
                    if written >= expectedBytes {
                        self.finishUpload(connection, client: client, filename: filename, file: destination, handle: handle, size: expectedBytes)
                        return
                    }
                    self.receiveUploadChunk(connection, client: client, filename: filename, file: destination, tempDir: tempDir, handle: handle, received: written, expected: expectedBytes)
                } else {
                    self.receiveUploadChunk(connection, client: client, filename: filename, file: destination, tempDir: tempDir, handle: handle, received: 0, expected: expectedBytes)
                }
            }
            if headers["expect"]?.lowercased() == "100-continue" {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { error in
                    if error != nil {
                        handle.close()
                        try? FileManager.default.removeItem(at: tempDir)
                        connection.cancel()
                    } else {
                        beginReading()
                    }
                })
            } else {
                beginReading()
            }
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            replyJSONError(connection, status: 500, message: AppText.text("无法保存上传的文件。"))
        }
    }

    private func receiveUploadChunk(
        _ connection: NWConnection,
        client: String,
        filename: String,
        file: URL,
        tempDir: URL,
        handle: ClosingFileHandle,
        received: Int64,
        expected: Int64
    ) {
        guard listener != nil else {
            clearReadTimeout(for: connection)
            handle.close()
            try? FileManager.default.removeItem(at: tempDir)
            connection.cancel()
            return
        }
        let remaining = expected - received
        if remaining <= 0 {
            finishUpload(connection, client: client, filename: filename, file: file, handle: handle, size: expected)
            return
        }
        armReadTimeout(for: connection, handle: handle, tempDir: tempDir)
        let toRead = Int(min(remaining, Int64(Self.chunk)))
        connection.receive(minimumIncompleteLength: 1, maximumLength: toRead) { [weak self] data, _, complete, error in
            guard let self else {
                handle.close()
                try? FileManager.default.removeItem(at: tempDir)
                connection.cancel()
                return
            }
            self.clearReadTimeout(for: connection)
            guard self.listener != nil else {
                handle.close()
                try? FileManager.default.removeItem(at: tempDir)
                connection.cancel()
                return
            }
            var nextReceived = received
            if let data, !data.isEmpty {
                let take = Int(min(Int64(data.count), expected - nextReceived))
                let slice = take == data.count ? data : data.prefix(take)
                do {
                    try handle.write(Data(slice))
                    nextReceived += Int64(slice.count)
                } catch {
                    handle.close()
                    try? FileManager.default.removeItem(at: tempDir)
                    self.replyJSONError(connection, status: 500, message: AppText.text("写入文件失败，请检查设备剩余空间。"))
                    return
                }
            }
            if nextReceived >= expected {
                self.finishUpload(connection, client: client, filename: filename, file: file, handle: handle, size: expected)
            } else if error != nil || complete {
                handle.close()
                try? FileManager.default.removeItem(at: tempDir)
                connection.cancel()
            } else {
                self.receiveUploadChunk(connection, client: client, filename: filename, file: file, tempDir: tempDir, handle: handle, received: nextReceived, expected: expected)
            }
        }
    }

    private func finishUpload(
        _ connection: NWConnection,
        client: String,
        filename: String,
        file: URL,
        handle: ClosingFileHandle,
        size: Int64
    ) {
        clearReadTimeout(for: connection)
        handle.close()
        let now = Date()
        let access = Access(client: client, filename: filename, date: now, direction: .upload)
        let upload = Upload(client: client, filename: filename, file: file, size: size, date: now)
        let reportAccess = self.onAccess
        let reportUpload = self.onUpload
        Task { @MainActor in
            reportAccess?(access)
            reportUpload?(upload)
        }
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": true, "filename": filename])) ?? Data("{\"ok\":true}".utf8)
        reply(connection, status: 200, body: body, contentType: "application/json; charset=utf-8")
    }

    private func replyJSONError(_ connection: NWConnection, status: Int, message: String) {
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": message])) ?? Data("{\"ok\":false}".utf8)
        reply(connection, status: status, body: body, contentType: "application/json; charset=utf-8")
    }

    private func listJSON() -> Data {
        let list: [[String: Any]] = items.map { item in
            [
                "id": item.id,
                "name": item.name,
                "version": item.version,
                "filename": item.filename,
                "size": item.size,
                "sizeLabel": ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: list)) ?? Data("[]".utf8)
    }

    private func sendChunks(_ connection: NWConnection, handle: ClosingFileHandle) {
        guard listener != nil else {
            clearWriteTimeout(for: connection)
            handle.close()
            connection.cancel()
            return
        }
        let data = handle.read(upToCount: Self.chunk)
        if data.isEmpty {
            handle.close()
            armWriteTimeout(for: connection, handle: handle)
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.clearWriteTimeout(for: connection)
                connection.cancel()
            })
            return
        }
        armWriteTimeout(for: connection, handle: handle)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, self.listener != nil else {
                self?.clearWriteTimeout(for: connection)
                handle.close()
                connection.cancel()
                return
            }
            self.sendChunks(connection, handle: handle)
        })
    }

    private func reply(_ connection: NWConnection, status: Int, body: Data = Data(), length: Int? = nil,
                       contentType: String = "text/plain; charset=utf-8", extra: [String: String] = [:]) {
        var data = responseHeader(status: status, length: length ?? body.count, contentType: contentType, extra: extra)
        data.append(body)
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func responseHeader(status: Int, length: Int, contentType: String, extra: [String: String]) -> Data {
        let reason = [
            200: "OK",
            400: "Bad Request",
            404: "Not Found",
            405: "Method Not Allowed",
            413: "Payload Too Large",
            415: "Unsupported Media Type",
            500: "Internal Server Error"
        ][status] ?? "Error"
        var lines = ["HTTP/1.1 \(status) \(reason)", "Content-Type: \(contentType)", "Content-Length: \(length)",
                     "Connection: close", "Cache-Control: no-store", "X-Content-Type-Options: nosniff",
                     "Referrer-Policy: no-referrer"]
        for (name, value) in extra { lines.append("\(name): \(value)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    // MARK: Page

    private func html() -> String {
        let rows = items.map { item in
            "<tr><td><a href=\"/\(key)/f/\(Self.escape(item.id))\">\(Self.escape(item.name))</a><div class=s>\(Self.escape(item.filename))</div></td>"
                + "<td>\(Self.escape(item.version))</td><td class=r>\(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))</td></tr>"
        }.joined()
        let empty = items.isEmpty ? "<p id=empty class=m>\(Self.escape(AppText.text("设备上暂时没有已完成的安装包。")))</p>" : "<p id=empty class=m style=\"display:none\">\(Self.escape(AppText.text("设备上暂时没有已完成的安装包。")))</p>"
        let intro = Self.escape(AppText.text("可拖拽文件上传到 iPadn，或点按下方名称下载安装包。关闭传输页面后此地址立即失效。"))
        let uploadTitle = Self.escape(AppText.text("上传到 iPadn"))
        let uploadHint = Self.escape(AppText.text("拖拽或选择 .ipa、配对文件（.rppairing / .plist）或 .ipadnbackup 备份"))
        let chooseBtn = Self.escape(AppText.text("选择文件"))
        let downloadTitle = Self.escape(AppText.text("设备上的安装包"))
        let sendingLabel = Self.escape(AppText.text("正在上传"))
        let doneLabel = Self.escape(AppText.text("已发送至 iPadn"))
        let failedLabel = Self.escape(AppText.text("上传失败"))
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="robots" content="noindex"><title>iPadn</title>
        <style>body{font:15px/1.5 -apple-system,system-ui,sans-serif;max-width:860px;margin:28px auto;padding:0 16px;color:#111;background:#fff}
        h1{font-size:24px;margin:0 0 6px}h2{font-size:16px;margin:24px 0 10px}.m{color:#666;margin:0 0 18px}
        .drop{border:1.5px dashed #b8c2cc;border-radius:16px;padding:24px 16px;text-align:center;transition:background .15s,border-color .15s;background:#f8f9fb}
        .drop.over{border-color:#0a66d8;background:#eef5ff}.btn{display:inline-block;margin-top:10px;padding:8px 18px;border-radius:999px;background:#0a66d8;color:#fff;font-weight:600;border:none;cursor:pointer;font-size:14px}
        .q{margin-top:12px;display:flex;flex-direction:column;gap:8px}.qi{padding:10px 12px;border-radius:12px;background:#f3f4f6;font-size:13px}
        .qtop{display:flex;justify-content:space-between;gap:8px}.bar{height:4px;border-radius:999px;background:#dde1e6;overflow:hidden;margin-top:6px}
        .fill{height:100%;background:#0a66d8;width:0;transition:width .1s}.ok{color:#15803d}.err{color:#dc2626}
        table{width:100%;border-collapse:collapse}td{padding:10px 6px;border-bottom:1px solid #e5e7eb;vertical-align:top}
        a{color:#0a66d8;text-decoration:none;font-weight:600}.s{color:#777;font-size:12px;margin-top:2px}.r{text-align:right;white-space:nowrap}
        @media(prefers-color-scheme:dark){body{background:#111;color:#eee}.m{color:#9ca3af}.drop{background:#1b1c1f;border-color:#3a3d45}.drop.over{border-color:#5aa2ff;background:#142238}.btn{background:#2563eb}.qi{background:#1d1f24}.bar{background:#30343d}td{border-color:#2c2f36}a{color:#5aa2ff}.ok{color:#4ade80}.err{color:#f87171}}</style></head>
        <body><h1>iPadn</h1><p class=m>\(intro)</p>
        <h2>\(uploadTitle)</h2>
        <div id=drop class=drop><div>\(uploadHint)</div><button id=pick class=btn type=button>\(chooseBtn)</button><input id=file type=file multiple accept=".ipa,.zip,.rppairing,.mobiledevicepairing,.pairing,.plist,.ipadnbackup,.json" style="display:none"></div>
        <div id=q class=q></div>
        <h2>\(downloadTitle)</h2>\(empty)<table id=tbl>\(rows)</table>
        <script>
        const key=\(Self.jsonString(key));
        const L={sending:\(Self.jsonString(sendingLabel)),done:\(Self.jsonString(doneLabel)),failed:\(Self.jsonString(failedLabel))};
        const drop=document.getElementById('drop'),pick=document.getElementById('pick'),inp=document.getElementById('file'),q=document.getElementById('q'),tbl=document.getElementById('tbl'),empty=document.getElementById('empty');
        pick.onclick=()=>inp.click();
        inp.onchange=()=>{if(inp.files.length)uploadAll(Array.from(inp.files));inp.value='';};
        ['dragenter','dragover'].forEach(e=>drop.addEventListener(e,ev=>{ev.preventDefault();drop.classList.add('over');}));
        ['dragleave','drop'].forEach(e=>drop.addEventListener(e,ev=>{ev.preventDefault();drop.classList.remove('over');}));
        drop.addEventListener('drop',ev=>{if(ev.dataTransfer.files.length)uploadAll(Array.from(ev.dataTransfer.files));});
        function esc(s){return String(s).replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));}
        async function refreshList(){try{const r=await fetch('/'+key+'/list',{cache:'no-store'});if(!r.ok)return;const items=await r.json();empty.style.display=items.length?'none':'block';tbl.innerHTML=items.map(i=>'<tr><td><a href="/'+key+'/f/'+encodeURIComponent(i.id)+'">'+esc(i.name)+'</a><div class=s>'+esc(i.filename)+'</div></td><td>'+esc(i.version)+'</td><td class=r>'+esc(i.sizeLabel)+'</td></tr>').join('');}catch(_){}}
        function uploadOne(file){return new Promise(res=>{
          const el=document.createElement('div');el.className='qi';
          el.innerHTML='<div class=qtop><span>'+esc(file.name)+'</span><span class=st>'+esc(L.sending)+' 0%</span></div><div class=bar><div class=fill></div></div>';
          q.prepend(el);const st=el.querySelector('.st'),fill=el.querySelector('.fill');
          const xhr=new XMLHttpRequest();xhr.open('POST','/'+key+'/upload?name='+encodeURIComponent(file.name));
          xhr.upload.onprogress=e=>{if(e.lengthComputable){const p=Math.round(e.loaded*100/e.total);st.textContent=L.sending+' '+p+'%';fill.style.width=p+'%';}};
          xhr.onload=()=>{let j={};try{j=JSON.parse(xhr.responseText);}catch(_){}
            if(xhr.status>=200&&xhr.status<300&&j.ok){fill.style.width='100%';st.textContent=L.done;st.className='st ok';setTimeout(refreshList,1500);}
            else{st.textContent=j.error||L.failed;st.className='st err';}res();};
          xhr.onerror=()=>{st.textContent=L.failed;st.className='st err';res();};
          xhr.send(file);
        });}
        async function uploadAll(files){for(const f of files){await uploadOne(f);}}
        </script></body></html>
        """
    }

    private static func jsonString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let raw = String(data: data, encoding: .utf8),
              raw.count >= 2 else { return "\"\"" }
        return String(raw.dropFirst().dropLast())
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func asciiName(_ name: String) -> String {
        let ascii = name.unicodeScalars.map { $0.isASCII && $0.value >= 32 && $0 != "\"" && $0 != "\\" ? String($0) : "_" }.joined()
        return ascii.isEmpty ? "package.ipa" : ascii
    }

    // MARK: Addresses

    static func clientAddress(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return "\(address)".split(separator: "%").first.map(String.init)
        case .ipv6(let address): return "\(address)".split(separator: "%").first.map(String.init)
        default: return nil
        }
    }

    /// Private, link-local or unique-local addresses: the same home or office network.
    static func isPrivate(_ address: String) -> Bool {
        let cleaned = address.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
        guard !cleaned.isEmpty else { return false }
        #if canImport(Darwin)
        var v4 = in_addr()
        if cleaned.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            let b0 = (ip >> 24) & 0xFF
            let b1 = (ip >> 16) & 0xFF
            return b0 == 10 || (b0 == 192 && b1 == 168) || (b0 == 169 && b1 == 254)
                || (b0 == 172 && (16...31).contains(b1))
        }
        var v6 = in6_addr()
        if cleaned.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            // IPv4-mapped IPv6 ::ffff:0:0/96
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let b0 = bytes[12], b1 = bytes[13]
                return b0 == 10 || (b0 == 192 && b1 == 168) || (b0 == 169 && b1 == 254)
                    || (b0 == 172 && (16...31).contains(b1))
            }
            // Unique-local fc00::/7 or link-local fe80::/10
            let isULA = (bytes[0] & 0xFE) == 0xFC
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            return isULA || isLinkLocal
        }
        return false
        #else
        return false
        #endif
    }

    /// The device's IPv4 address on Wi-Fi (en0), if connected.
    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard String(cString: entry.ifa_name) == "en0", let address = entry.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
}
