import CryptoKit
import Foundation
import Security
import UIKit

/// Credential input mode for optional sponsor in-app online updates.
enum SponsorUpdateBindMode: String, CaseIterable, Identifiable, Sendable {
    case afdian
    case code

    var id: String { rawValue }
}

/// One bound device returned by the sponsor update server.
struct SponsorBoundDevice: Codable, Equatable, Identifiable, Sendable {
    let deviceID: String
    let deviceName: String
    let boundAt: TimeInterval
    let lastSeenAt: TimeInterval
    let isCurrent: Bool

    var id: String { deviceID }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case deviceName = "device_name"
        case boundAt = "bound_at"
        case lastSeenAt = "last_seen_at"
        case isCurrent = "is_current"
    }
}

/// Snapshot of the current device's sponsor online update authorization.
struct SponsorUpdateStatus: Equatable, Sendable {
    let sponsorHint: String
    let deviceCount: Int
    let deviceLimit: Int
    let devices: [SponsorBoundDevice]
    let availableVersion: String?
    let packageSize: Int64
}

/// Optional sponsor in-app online update client (official builds only).
///
/// Public GPL source builds leave `iPadnUpdateEndpoint` / `iPadnUpdateToken` absent in
/// `Info.plist`, in which case `isConfigured` is `false` and the app behaves identically
/// to the standard sponsor-group / `@ipadn_bot` delivery flow.
enum SponsorUpdateService {
    private static let keychainService = "app.local.ipadn.sponsor-update"
    private static let deviceIDAccount = "device_id"
    private static let deviceTokenAccount = "device_token"

    private static let cachedHintKey = "ipadn.sponsorUpdate.hint"
    private static let cachedBoundKey = "ipadn.sponsorUpdate.bound"
    private static let cachedLimitKey = "ipadn.sponsorUpdate.limit"
    private static let cachedCountKey = "ipadn.sponsorUpdate.count"

    private static let lock = NSLock()
    private static var cachedDeviceID: String?
    private static var cachedDeviceToken: String?
    private static var loadedKeychain = false

    /// Sponsor authorization and the online update client are disabled in this
    /// build. Returning nil / empty / false keeps every bind, status, and
    /// download path inert even if update keys are present in Info.plist.
    static var endpointBaseURL: URL? { nil }

    static var clientToken: String { "" }

    static var isConfigured: Bool { false }

    /// Lightweight non-Keychain snapshot safe to read inside SwiftUI `body`.
    static var isBoundSnapshot: Bool {
        LocalResources.defaults.bool(forKey: cachedBoundKey)
    }

    static var sponsorHintSnapshot: String? {
        let value = LocalResources.defaults.string(forKey: cachedHintKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    static var deviceCountSnapshot: Int {
        LocalResources.defaults.integer(forKey: cachedCountKey)
    }

    static var deviceLimitSnapshot: Int {
        let stored = LocalResources.defaults.integer(forKey: cachedLimitKey)
        return stored > 0 ? stored : 3
    }

    // MARK: - Signing & Parsing (internal for unit tests)

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func requestSignature(
        method: String,
        path: String,
        timestamp: String,
        nonce: String,
        body: Data,
        token: String
    ) -> String {
        let canonical = "\(method)\n\(path)\n\(timestamp)\n\(nonce)\n\(sha256Hex(body))"
        let key = SymmetricKey(data: Data(token.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private struct BindReply: Decodable {
        let ok: Bool
        let error: String?
        let message: String?
        let deviceToken: String?
        let sponsorHint: String?
        let deviceCount: Int?
        let deviceLimit: Int?
        let devices: [SponsorBoundDevice]?
        let availableVersion: String?
        let packageSize: Int64?

        private enum CodingKeys: String, CodingKey {
            case ok, error, message, devices
            case deviceToken = "device_token"
            case sponsorHint = "sponsor_hint"
            case deviceCount = "device_count"
            case deviceLimit = "device_limit"
            case availableVersion = "available_version"
            case packageSize = "package_size"
        }
    }

    private struct TicketReply: Decodable {
        let ok: Bool
        let error: String?
        let message: String?
        let ticket: String?
        let version: String?
        let size: Int64?
    }

    private struct UnbindReply: Decodable {
        let ok: Bool
        let error: String?
        let message: String?
        let unboundSelf: Bool?
        let deviceCount: Int?
        let deviceLimit: Int?
        let devices: [SponsorBoundDevice]?

        private enum CodingKeys: String, CodingKey {
            case ok, error, message, devices
            case unboundSelf = "unbound_self"
            case deviceCount = "device_count"
            case deviceLimit = "device_limit"
        }
    }

    static func parseStatusReply(_ data: Data) throws -> (status: SponsorUpdateStatus, token: String?) {
        let reply = try JSONDecoder().decode(BindReply.self, from: data)
        guard reply.ok else {
            throw ToolError.message(reply.message ?? AppText.text("请求失败，请稍后重试。"))
        }
        let status = SponsorUpdateStatus(
            sponsorHint: reply.sponsorHint ?? "",
            deviceCount: reply.deviceCount ?? (reply.devices?.count ?? 0),
            deviceLimit: reply.deviceLimit ?? 3,
            devices: reply.devices ?? [],
            availableVersion: reply.availableVersion,
            packageSize: reply.packageSize ?? 0
        )
        return (status, reply.deviceToken)
    }

    // MARK: - Keychain & Cache

    private static func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    private static func writeKeychain(account: String, value: String) {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(value.utf8),
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func loadCredentialsIfNeeded() -> (deviceID: String, token: String?) {
        lock.lock()
        defer { lock.unlock() }
        if !loadedKeychain {
            cachedDeviceID = readKeychain(account: deviceIDAccount)
            cachedDeviceToken = readKeychain(account: deviceTokenAccount)
            loadedKeychain = true
        }
        let id: String
        if let existing = cachedDeviceID, !existing.isEmpty {
            id = existing
        } else {
            let fresh = UUID().uuidString.lowercased()
            cachedDeviceID = fresh
            writeKeychain(account: deviceIDAccount, value: fresh)
            id = fresh
        }
        return (id, cachedDeviceToken)
    }

    private static func storeBinding(token: String, status: SponsorUpdateStatus) {
        lock.lock()
        cachedDeviceToken = token
        loadedKeychain = true
        lock.unlock()
        writeKeychain(account: deviceTokenAccount, value: token)
        updateSnapshot(status)
    }

    private static func updateSnapshot(_ status: SponsorUpdateStatus) {
        LocalResources.defaults.set(true, forKey: cachedBoundKey)
        LocalResources.defaults.set(status.sponsorHint, forKey: cachedHintKey)
        LocalResources.defaults.set(status.deviceCount, forKey: cachedCountKey)
        LocalResources.defaults.set(status.deviceLimit, forKey: cachedLimitKey)
    }

    static func clearLocalBinding() {
        lock.lock()
        cachedDeviceToken = nil
        loadedKeychain = true
        lock.unlock()
        deleteKeychain(account: deviceTokenAccount)
        LocalResources.defaults.set(false, forKey: cachedBoundKey)
        LocalResources.defaults.removeObject(forKey: cachedHintKey)
        LocalResources.defaults.removeObject(forKey: cachedCountKey)
    }

    private static func currentDeviceLabel() async -> String {
        await MainActor.run {
            let model = UIDevice.current.model
            let ver = UIDevice.current.systemVersion
            let lc = InstallLog.insideLiveContainer ? " · LiveContainer" : ""
            return "\(model) · iOS \(ver)\(lc)"
        }
    }

    private static func makeSignedRequest(
        method: String,
        routePath: String,
        body: Data = Data(),
        includeAuth: Bool
    ) throws -> URLRequest {
        guard let base = endpointBaseURL else {
            throw ToolError.message(AppText.text("当前构建未启用应用内在线更新，请前往赞助群或 @ipadn_bot 获取安装包。"))
        }
        let token = clientToken
        guard !token.isEmpty else {
            throw ToolError.message(AppText.text("当前构建未配置在线更新凭证。"))
        }
        let cleanRoute = routePath.hasPrefix("/") ? routePath : "/\(routePath)"
        guard let url = URL(string: base.absoluteString + cleanRoute) else {
            throw ToolError.message(AppText.text("更新服务地址无效。"))
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = method
        request.setValue("iPadn/\(AppUpdateService.currentVersion) (iOS)", forHTTPHeaderField: "User-Agent")
        if !body.isEmpty {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let ts = String(Int(Date().timeIntervalSince1970))
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let sig = requestSignature(
            method: method,
            path: cleanRoute,
            timestamp: ts,
            nonce: nonce,
            body: body,
            token: token
        )
        request.setValue(token, forHTTPHeaderField: "X-iPadn-Update-Token")
        request.setValue(ts, forHTTPHeaderField: "X-iPadn-TS")
        request.setValue(nonce, forHTTPHeaderField: "X-iPadn-Nonce")
        request.setValue(sig, forHTTPHeaderField: "X-iPadn-Sig")

        if includeAuth {
            let creds = loadCredentialsIfNeeded()
            guard let deviceToken = creds.token, !deviceToken.isEmpty else {
                throw ToolError.message(AppText.text("当前设备尚未绑定赞助凭证。"))
            }
            request.setValue("Bearer \(deviceToken)", forHTTPHeaderField: "Authorization")
            request.setValue(creds.deviceID, forHTTPHeaderField: "X-iPadn-Device-ID")
        }
        return request
    }

    private static func serverErrorMessage(from data: Data, statusCode: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = obj["message"] as? String, !msg.isEmpty {
            return msg
        }
        if statusCode == 429 { return AppText.text("请求过于频繁，请稍后再试。") }
        if statusCode == 401 || statusCode == 403 { return AppText.text("授权验证未通过，请重新绑定赞助凭证。") }
        return AppText.text("在线更新服务暂时不可用（HTTP \(statusCode)），请稍后重试或前往赞助群获取。")
    }

    // MARK: - Public API

    static func bind(
        mode: SponsorUpdateBindMode,
        credential: String,
        session: URLSession = .shared
    ) async throws -> SponsorUpdateStatus {
        let trimmed = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolError.message(mode == .afdian ? AppText.text("请输入完整的爱发电订单号。") : AppText.text("请输入从 @ipadn_bot 获取的绑定码。"))
        }
        let creds = loadCredentialsIfNeeded()
        let label = await currentDeviceLabel()
        let body = try JSONSerialization.data(withJSONObject: [
            "mode": mode.rawValue,
            "credential": trimmed,
            "device_id": creds.deviceID,
            "device_name": label,
        ])
        let req = try makeSignedRequest(method: "POST", routePath: "/v1/bind", body: body, includeAuth: false)
        let (data, rawResp) = try await session.data(for: req)
        guard let http = rawResp as? HTTPURLResponse else {
            throw ToolError.message(AppText.text("无法连接在线更新服务，请检查网络后重试。"))
        }
        guard http.statusCode == 200 else {
            throw ToolError.message(serverErrorMessage(from: data, statusCode: http.statusCode))
        }
        let parsed = try parseStatusReply(data)
        guard let token = parsed.token, !token.isEmpty else {
            throw ToolError.message(AppText.text("服务器未返回设备令牌，请重试。"))
        }
        storeBinding(token: token, status: parsed.status)
        return parsed.status
    }

    static func fetchStatus(session: URLSession = .shared) async throws -> SponsorUpdateStatus {
        let req = try makeSignedRequest(method: "GET", routePath: "/v1/status", includeAuth: true)
        let (data, rawResp) = try await session.data(for: req)
        guard let http = rawResp as? HTTPURLResponse else {
            throw ToolError.message(AppText.text("无法连接在线更新服务，请检查网络后重试。"))
        }
        if http.statusCode == 401 {
            clearLocalBinding()
            throw ToolError.message(serverErrorMessage(from: data, statusCode: http.statusCode))
        }
        guard http.statusCode == 200 else {
            throw ToolError.message(serverErrorMessage(from: data, statusCode: http.statusCode))
        }
        let parsed = try parseStatusReply(data)
        updateSnapshot(parsed.status)
        return parsed.status
    }

    static func unbind(
        targetDeviceID: String? = nil,
        session: URLSession = .shared
    ) async throws -> SponsorUpdateStatus? {
        var dict: [String: Any] = [:]
        if let targetDeviceID, !targetDeviceID.isEmpty {
            dict["target_device_id"] = targetDeviceID
        }
        let body = try JSONSerialization.data(withJSONObject: dict)
        let req = try makeSignedRequest(method: "POST", routePath: "/v1/unbind", body: body, includeAuth: true)
        let (data, rawResp) = try await session.data(for: req)
        guard let http = rawResp as? HTTPURLResponse else {
            throw ToolError.message(AppText.text("无法连接在线更新服务，请检查网络后重试。"))
        }
        if http.statusCode == 401 {
            clearLocalBinding()
            return nil
        }
        guard http.statusCode == 200 else {
            throw ToolError.message(serverErrorMessage(from: data, statusCode: http.statusCode))
        }
        let reply = try JSONDecoder().decode(UnbindReply.self, from: data)
        if reply.unboundSelf == true {
            clearLocalBinding()
            return nil
        }
        let status = SponsorUpdateStatus(
            sponsorHint: sponsorHintSnapshot ?? "",
            deviceCount: reply.deviceCount ?? (reply.devices?.count ?? 0),
            deviceLimit: reply.deviceLimit ?? deviceLimitSnapshot,
            devices: reply.devices ?? [],
            availableVersion: nil,
            packageSize: 0
        )
        updateSnapshot(status)
        return status
    }

    // MARK: - Local Cache & Streaming Watermarked Download

    private static var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("AppUpdates", isDirectory: true)
    }

    static func cachedPackageURL(version: String) -> URL? {
        let safe = version.filter { $0.isNumber || $0 == "." }
        guard !safe.isEmpty else { return nil }
        let file = cacheDirectory.appendingPathComponent("iPadn-\(safe)-unsigned.ipa")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? Int64, size > 1_000_000 else {
            return nil
        }
        return file
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let onProgress: @Sendable (Double) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
        private var lastReport = Date.distantPast
        private var movedFileURL: URL?

        init(onProgress: @escaping @Sendable (Double) -> Void) {
            self.onProgress = onProgress
        }

        func attach(_ continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        private func finish(_ result: Result<(URL, HTTPURLResponse), Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard totalBytesExpectedToWrite > 0 else { return }
            let now = Date()
            lock.lock()
            let shouldReport = now.timeIntervalSince(lastReport) >= 0.08
            if shouldReport { lastReport = now }
            lock.unlock()
            if shouldReport {
                onProgress(min(0.99, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            guard let http = downloadTask.response as? HTTPURLResponse else {
                finish(.failure(ToolError.message(AppText.text("下载连接异常，请重试。"))))
                return
            }
            let dir = SponsorUpdateService.cacheDirectory
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let tmp = dir.appendingPathComponent(".dl-\(UUID().uuidString).tmp")
                try? FileManager.default.removeItem(at: tmp)
                try FileManager.default.moveItem(at: location, to: tmp)
                lock.lock()
                movedFileURL = tmp
                lock.unlock()
                finish(.success((tmp, http)))
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
            }
        }
    }

    private static func fileSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Requests a 5-minute single-use ticket and downloads the watermarked IPA natively to disk
    /// with live progress and full `X-iPadn-Package-SHA256` verification.
    static func downloadPackage(
        version: String,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        if let existing = cachedPackageURL(version: version) {
            progress(1)
            return existing
        }

        let ticketBody = try JSONSerialization.data(withJSONObject: ["version": version])
        let ticketReq = try makeSignedRequest(method: "POST", routePath: "/v1/ticket", body: ticketBody, includeAuth: true)
        let (ticketData, ticketResp) = try await session.data(for: ticketReq)
        guard let ticketHTTP = ticketResp as? HTTPURLResponse else {
            throw ToolError.message(AppText.text("无法连接在线更新服务，请检查网络后重试。"))
        }
        if ticketHTTP.statusCode == 401 {
            clearLocalBinding()
            throw ToolError.message(serverErrorMessage(from: ticketData, statusCode: ticketHTTP.statusCode))
        }
        guard ticketHTTP.statusCode == 200 else {
            throw ToolError.message(serverErrorMessage(from: ticketData, statusCode: ticketHTTP.statusCode))
        }
        let ticketReply = try JSONDecoder().decode(TicketReply.self, from: ticketData)
        guard ticketReply.ok, let ticket = ticketReply.ticket, !ticket.isEmpty else {
            throw ToolError.message(ticketReply.message ?? AppText.text("获取下载凭证失败，请重试。"))
        }

        guard let base = endpointBaseURL else {
            throw ToolError.message(AppText.text("更新服务地址无效。"))
        }
        var comps = URLComponents(string: base.absoluteString + "/v1/download")
        comps?.queryItems = [URLQueryItem(name: "ticket", value: ticket)]
        guard let dlURL = comps?.url else {
            throw ToolError.message(AppText.text("无法构建下载链接。"))
        }

        var dlReq = URLRequest(url: dlURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        dlReq.setValue("iPadn/\(AppUpdateService.currentVersion) (iOS)", forHTTPHeaderField: "User-Agent")

        let delegate = DownloadDelegate(onProgress: progress)
        let dlConfig = URLSessionConfiguration.ephemeral
        dlConfig.timeoutIntervalForRequest = 60
        dlConfig.timeoutIntervalForResource = 600
        let dlSession = URLSession(configuration: dlConfig, delegate: delegate, delegateQueue: nil)
        let task = dlSession.downloadTask(with: dlReq)

        let (tempURL, dlHTTP): (URL, HTTPURLResponse)
        do {
            (tempURL, dlHTTP) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    delegate.attach(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            dlSession.invalidateAndCancel()
            throw error
        }
        dlSession.finishTasksAndInvalidate()

        guard dlHTTP.statusCode == 200 else {
            let errData = (try? Data(contentsOf: tempURL)) ?? Data()
            try? FileManager.default.removeItem(at: tempURL)
            throw ToolError.message(serverErrorMessage(from: errData, statusCode: dlHTTP.statusCode))
        }

        let expectedSHA = (dlHTTP.value(forHTTPHeaderField: "X-iPadn-Package-SHA256") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let actualSHA = try fileSHA256Hex(at: tempURL)
        if !expectedSHA.isEmpty && actualSHA != expectedSHA {
            try? FileManager.default.removeItem(at: tempURL)
            throw ToolError.message(AppText.text("安装包完整性校验未通过，请重新下载。"))
        }

        let dir = cacheDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeVer = version.filter { $0.isNumber || $0 == "." }
        let finalURL = dir.appendingPathComponent("iPadn-\(safeVer)-unsigned.ipa")
        try? FileManager.default.removeItem(at: finalURL)
        try FileManager.default.moveItem(at: tempURL, to: finalURL)
        progress(1)
        return finalURL
    }
}
