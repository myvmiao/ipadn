import Foundation
import UIKit
#if canImport(TestFlightKit)
import TestFlightKit
#endif

/// Categories for user-initiated in-app feedback.
enum FeedbackCategory: String, CaseIterable, Identifiable {
    case bug = "bug"
    case install = "install"
    case testFlight = "testflight"
    case downloadDecrypt = "download_decrypt"
    case suggestion = "suggestion"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .bug: return AppText.text("功能异常")
        case .install: return AppText.text("安装与回环")
        case .testFlight: return "TestFlight"
        case .downloadDecrypt: return AppText.text("下载与解密")
        case .suggestion: return AppText.text("建议与优化")
        }
    }

    var symbol: String {
        switch self {
        case .bug: return "exclamationmark.triangle"
        case .install: return "arrow.down.app"
        case .testFlight: return "paperplane"
        case .downloadDecrypt: return "tray.and.arrow.down"
        case .suggestion: return "lightbulb"
        }
    }

    /// Stable Chinese tag included in plain-text copy/export for the maintainer.
    var exportLabel: String {
        switch self {
        case .bug: return "功能异常"
        case .install: return "安装与回环"
        case .testFlight: return "TestFlight"
        case .downloadDecrypt: return "下载与解密"
        case .suggestion: return "建议与优化"
        }
    }
}

/// Redacted environment & log snapshot captured off the main thread for user review before sending.
struct FeedbackDiagnosticSnapshot: Equatable, Sendable {
    let appVersion: String
    let deviceModel: String
    let osVersion: String
    let environmentSummary: String
    let diagnosticLog: String
}

/// Result returned by the feedback relay after successful submission.
struct FeedbackSubmissionReceipt: Equatable, Sendable {
    let ticketID: String
    let submittedAt: TimeInterval
}

/// Handles user-initiated in-app feedback collection, redaction, HTTPS submission, and offline export.
enum FeedbackService {
    static let minMessageLength = 4
    static let maxMessageLength = 2000
    static let maxContactLength = 120
    static let maxDiagnosticBytes = 42 * 1024
    static let cooldownSeconds: TimeInterval = 60

    private static let lastSubmitKey = "ipadn.feedback.lastSubmitAt"
    private static let installIDKey = "ipadn.feedback.installID"

    /// Optional private HTTPS endpoint injected at official build time via `Info.plist`.
    /// Public source builds leave this absent and fall back to copy / export / `@ipadn_bot`.
    static var endpointURL: URL? {
        guard let raw = (Bundle.main.object(forInfoDictionaryKey: "iPadnFeedbackEndpoint") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }

    static var clientToken: String {
        (Bundle.main.object(forInfoDictionaryKey: "iPadnFeedbackToken") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static var isDirectSubmitConfigured: Bool {
        endpointURL != nil
    }

    /// Random per-install opaque identifier used solely for anti-spam rate limiting.
    private static var installID: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: installIDKey), existing.count >= 16 {
            return existing
        }
        let fresh = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(fresh, forKey: installIDKey)
        return fresh
    }

    /// Remaining seconds before the user can submit again, or `0` if ready.
    static func remainingCooldownSeconds(now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> Int {
        let last = UserDefaults.standard.double(forKey: lastSubmitKey)
        guard last > 0 else { return 0 }
        let elapsed = now - last
        if elapsed < 0 || elapsed >= cooldownSeconds { return 0 }
        return Int(ceil(cooldownSeconds - elapsed))
    }

    /// Hardware identifier such as `iPhone16,1` or `iPad14,3`.
    static func hardwareModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }

    /// Captures a fully redacted environment summary and recent diagnostic log off the main thread.
    @MainActor
    static func collectSnapshot(store: ToolStore) async -> FeedbackDiagnosticSnapshot {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let appVersion = "\(shortVersion) (\(buildNumber))"
        let deviceModel = hardwareModelIdentifier()
        let osVersion = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"

        let installMode: String
        if store.settings.nativeInstallation {
            installMode = "native"
        } else if store.settings.automaticInstallation {
            installMode = "one-tap"
        } else if store.settings.localInstallation {
            installMode = "local-cert"
        } else {
            installMode = "proxy"
        }

        let loopbackState: String
        switch BuiltInLoopbackManager.shared.liveState {
        case .connectedDirect(let viaHotspot): loopbackState = viaHotspot ? "hotspot-direct(:62078)" : "wifi-direct(:62078)"
        case .connectedBuiltIn(let port): loopbackState = "built-in(:\(port))"
        case .connectedExternal(let port): loopbackState = "external(:\(port))"
        case .checking: loopbackState = BuiltInLoopbackManager.isSupported ? "checking" : "unsupported"
        case .disconnected: loopbackState = BuiltInLoopbackManager.isSupported ? "disconnected" : "unsupported"
        }

        let platform = store.settings.store.platform.title
        let country = store.settings.store.country
        let jobCount = store.downloads.jobs.count
        let jobStates = store.downloads.jobs.prefix(12).map { "\($0.id.uuidString.prefix(8)):\($0.status.rawValue)" }.joined(separator: ", ")
        let enabledSources = store.settings.versionSources.filter(\.enabled).count
        let concurrentLimit = store.settings.maxConcurrentDownloads
        let nativeLinked = NativeInstaller.isAvailable
        let hasPairing = NativeInstaller.hasPairingFile
        let hasRemotePairing = NativeInstaller.hasRemotePairingFile
        let hasClassicPairing = NativeInstaller.hasClassicPairingFile
        let insideLiveContainer = InstallLog.insideLiveContainer
        let proMode = store.settings.proMode
        let proxyActive = LocalHostRecord.proxyOrVPNActive

        await DecryptRecordStore.shared.loadAsync()
        let hasFairPlayGroup = FairPlayEnvironment.groupContainer() != nil
        let fairPlayDoubleTeamID = SigningCapability.diagnostic.detectedDoubleTeamIDSuffix
        let recentDecryptRecords = Array(DecryptRecordStore.shared.records.prefix(8))
        let fairPlayLogTail = FairPlayHub.shared.service.lines.suffix(32).map(\.rendered)

        let secrets = store.redactionSecrets
        let rawLoginDiag = store.apple.loginDiagnostic
        let rawUpdateDiag = store.appUpdateDiagnostic
        let rawRequestFailures = RequestFailureLog.text
        let rawInstallLog = InstallLog.shared.text
        #if canImport(TestFlightKit)
        let tfLogURL: URL? = TFLog.fileURL
        #else
        let tfLogURL: URL? = nil
        #endif

        return await Task.detached(priority: .userInitiated) {
            let summaryLines = [
                "App: iPadn \(appVersion)",
                "Device: \(deviceModel)",
                "OS: \(osVersion)",
                "Platform / Region: \(platform) / \(country)",
                "Install mode: \(installMode)",
                "Native installer: \(nativeLinked ? "linked" : "not linked"), pairing: \(hasPairing ? "yes" : "no") (remote=\(hasRemotePairing ? "yes" : "no"), classic=\(hasClassicPairing ? "yes" : "no"))",
                "Loopback: \(loopbackState)",
                "LiveContainer: \(insideLiveContainer ? "yes" : "no"), ProMode: \(proMode ? "on" : "off")",
                "FairPlay staging: \(hasFairPlayGroup ? "app-group" : (fairPlayDoubleTeamID ? "unavailable(double-team-id)" : "unavailable"))",
                "Proxy/VPN: \(proxyActive ? "yes" : "no"), Version sources: \(enabledSources)",
                "Jobs: \(jobCount), Concurrent limit: \(concurrentLimit)",
            ]
            let environmentSummary = summaryLines.joined(separator: "\n")

            func clean(_ raw: String) -> String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return "(empty)" }
                return DiagnosticRedactor.sanitize(trimmed, secrets: secrets)
            }

            var logSections: [String] = [
                environmentSummary,
                "Task states: \(jobStates.isEmpty ? "(none)" : jobStates)",
                "",
                "[Last login (metadata only)]",
                clean(rawLoginDiag),
                "",
                "[Last update check (metadata only)]",
                clean(rawUpdateDiag),
                "",
                "[Recent request failures (metadata only)]",
                clean(rawRequestFailures),
                "",
                "[Installation log]",
                clean(rawInstallLog),
            ]

            if let tfLogURL,
               let tfTail = readTailUTF8(url: tfLogURL, maxBytes: 18 * 1024),
               !tfTail.isEmpty {
                logSections.append("")
                logSections.append("[TestFlight log (tail)]")
                logSections.append(clean(tfTail))
            }

            if !recentDecryptRecords.isEmpty {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                df.dateFormat = "MM-dd HH:mm"
                var fpLines: [String] = []
                for rec in recentDecryptRecords {
                    let stamp = df.string(from: rec.startedAt)
                    let ver = (rec.version?.isEmpty == false) ? " \(rec.version!)" : ""
                    let bid = rec.bundleID ?? "-"
                    let sizeMB = String(format: "%.1f MB", Double(rec.sourceBytes) / 1_048_576.0)
                    let counts = "\(rec.counts.decrypted)d/\(rec.counts.plain)p/\(rec.counts.failed)f/\(rec.counts.machO)m"
                    fpLines.append("[\(stamp)] \(rec.appName)\(ver) (\(bid), \(sizeMB)) state=\(rec.state.rawValue) counts=\(counts) verify=\(rec.verification.rawValue) origin=\(rec.origin.rawValue)")
                    if let failure = rec.failure {
                        let errnoText = failure.errno.map(String.init) ?? "-"
                        fpLines.append("  failure: kind=\(failure.kind.rawValue) errno=\(errnoText) title=\(failure.title)")
                        if let detail = failure.details?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                            for line in detail.components(separatedBy: .newlines).prefix(8) {
                                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { fpLines.append("  detail: \(trimmed)") }
                            }
                        }
                    } else if let vs = rec.verificationSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !vs.isEmpty {
                        fpLines.append("  verify: \(vs)")
                    }
                }
                logSections.append("")
                logSections.append("[FairPlay decrypt history (recent)]")
                logSections.append(clean(fpLines.joined(separator: "\n")))
            }

            if !fairPlayLogTail.isEmpty {
                logSections.append("")
                logSections.append("[FairPlay last run log (tail)]")
                logSections.append(clean(fairPlayLogTail.joined(separator: "\n")))
            }

            logSections.append("")
            logSections.append("Contains no Apple account credentials, cookies, tokens or download URLs.")

            let fullLog = trimTailUTF8(logSections.joined(separator: "\n"), maxBytes: maxDiagnosticBytes)
            return FeedbackDiagnosticSnapshot(
                appVersion: appVersion,
                deviceModel: deviceModel,
                osVersion: osVersion,
                environmentSummary: environmentSummary,
                diagnosticLog: fullLog
            )
        }.value
    }

    /// Formats a clean plain-text version suitable for clipboard copy or file export.
    static func formattedPlainText(
        category: FeedbackCategory,
        message: String,
        contact: String,
        includeSummary: Bool,
        includeDiagnostics: Bool,
        snapshot: FeedbackDiagnosticSnapshot?
    ) -> String {
        var blocks: [String] = [
            "【iPadn 问题反馈】",
            "分类：\(category.exportLabel)",
        ]
        if let snapshot {
            blocks.append("环境：iPadn \(snapshot.appVersion) · \(snapshot.deviceModel) · \(snapshot.osVersion)")
        }
        let cleanContact = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanContact.isEmpty {
            blocks.append("联系方式：\(cleanContact)")
        }
        let cleanMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanMessage.isEmpty {
            blocks.append("")
            blocks.append("问题描述：")
            blocks.append(cleanMessage)
        }
        if includeSummary, let snapshot {
            blocks.append("")
            blocks.append("--- 脱敏环境摘要 ---")
            blocks.append(snapshot.environmentSummary)
        }
        if includeDiagnostics, let snapshot {
            blocks.append("")
            blocks.append("--- 最近脱敏运行日志 ---")
            blocks.append(snapshot.diagnosticLog)
        }
        return blocks.joined(separator: "\n")
    }

    /// Writes the formatted feedback text to a temporary `.txt` file for system ShareSheet export.
    static func exportTextFile(content: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("iPadn-Feedback-\(Int(Date().timeIntervalSince1970)).txt")
        try Data(content.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
    }

    /// Submits feedback directly to the configured Cloudflare Worker HTTPS relay.
    static func submit(
        category: FeedbackCategory,
        message: String,
        contact: String,
        includeSummary: Bool,
        includeDiagnostics: Bool,
        snapshot: FeedbackDiagnosticSnapshot?
    ) async throws -> FeedbackSubmissionReceipt {
        guard let endpoint = endpointURL else {
            throw ToolError.message(AppText.text("当前构建未启用应用内直连提交，请复制或导出后发送给 @ipadnbug_bot。"))
        }

        let trimmedMessage = String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxMessageLength))
        guard trimmedMessage.count >= minMessageLength else {
            throw ToolError.message(AppText.text("请至少输入 4 个字的问题描述"))
        }

        let cooldown = remainingCooldownSeconds()
        if cooldown > 0 {
            throw ToolError.message(AppText.text("提交过于频繁，请 \(cooldown) 秒后再试"))
        }

        let trimmedContact = String(contact.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxContactLength))
        let resolvedOSVersion: String
        if let existingOS = snapshot?.osVersion, !existingOS.isEmpty {
            resolvedOSVersion = existingOS
        } else {
            resolvedOSVersion = await MainActor.run {
                "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
            }
        }
        let payload = SubmitRequestBody(
            category: category.rawValue,
            message: trimmedMessage,
            contact: trimmedContact,
            appVersion: snapshot?.appVersion ?? "",
            device: snapshot?.deviceModel ?? hardwareModelIdentifier(),
            osVersion: resolvedOSVersion,
            installID: installID,
            summary: includeSummary ? (snapshot?.environmentSummary ?? "") : "",
            diagnostics: includeDiagnostics ? (snapshot?.diagnosticLog ?? "") : ""
        )

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let shortVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2"
        request.setValue("iPadn/\(shortVer) (iOS)", forHTTPHeaderField: "User-Agent")
        let token = clientToken
        if !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-iPadn-Feedback-Token")
        }
        request.httpBody = try JSONEncoder().encode(payload)

        // Isolated ephemeral session: no cookies, no disk cache, no credential leakage.
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ToolError.message(AppText.text("网络连接失败，请检查网络或使用下方方式提交"))
        }

        guard let http = response as? HTTPURLResponse else {
            throw ToolError.message(AppText.text("反馈服务响应异常，请稍后重试"))
        }

        let decoded = try? JSONDecoder().decode(SubmitResponseBody.self, from: data)
        switch http.statusCode {
        case 200...299:
            let ticket = decoded?.ticket?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTicket = (ticket?.isEmpty == false ? ticket! : "FB-\(Int(Date().timeIntervalSince1970))")
            let now = Date().timeIntervalSinceReferenceDate
            UserDefaults.standard.set(now, forKey: lastSubmitKey)
            return FeedbackSubmissionReceipt(ticketID: finalTicket, submittedAt: now)
        case 429:
            if decoded?.error == "duplicate_recent" {
                throw ToolError.message(AppText.text("相同内容刚刚已提交，请勿重复发送"))
            }
            if let retryAfter = decoded?.retryAfter, retryAfter > 0 {
                let mins = max(1, Int(ceil(Double(retryAfter) / 60.0)))
                throw ToolError.message(AppText.text("提交次数已达上限，请约 \(mins) 分钟后再试"))
            }
            throw ToolError.message(AppText.text("提交过于频繁，请稍后再试"))
        case 401, 403:
            throw ToolError.message(AppText.text("当前版本反馈通道鉴权失败，请更新至最新版或通过 @ipadnbug_bot 留言"))
        case 413:
            throw ToolError.message(AppText.text("附加日志体积超出上限，请关闭「附带最近脱敏运行日志」后重试"))
        default:
            throw ToolError.message(AppText.text("提交失败（\(http.statusCode)），请稍后重试或改用下方方式"))
        }
    }

    private struct SubmitRequestBody: Encodable {
        let category: String
        let message: String
        let contact: String
        let appVersion: String
        let device: String
        let osVersion: String
        let installID: String
        let summary: String
        let diagnostics: String

        enum CodingKeys: String, CodingKey {
            case category, message, contact, device, summary, diagnostics
            case appVersion = "app_version"
            case osVersion = "os_version"
            case installID = "install_id"
        }
    }

    private struct SubmitResponseBody: Decodable {
        let ok: Bool?
        let ticket: String?
        let error: String?
        let retryAfter: Int?

        enum CodingKeys: String, CodingKey {
            case ok, ticket, error
            case retryAfter = "retry_after"
        }
    }

    private static func readTailUTF8(url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return nil }
        let startOffset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: startOffset)
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        if startOffset > 0, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimTailUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        let tail = Data(text.utf8.suffix(maxBytes))
        var result = String(decoding: tail, as: UTF8.self)
        if let firstNewline = result.firstIndex(of: "\n") {
            result = String(result[result.index(after: firstNewline)...])
        }
        return "[truncated]\n" + result
    }
}
