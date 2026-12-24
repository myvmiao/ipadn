import Foundation

/// Public TestFlight invitation availability state.
public enum TFInviteAvailability: String, Codable, Equatable, Sendable {
    case unknown
    case open
    case full
    case closed
    case invalid
    case rateLimited
    case joined
    case alreadyJoined
}

/// Result of an unauthenticated probe against `https://testflight.apple.com/join/<code>`.
public struct TFInviteProbeResult: Equatable, Sendable {
    public let code: String
    public let availability: TFInviteAvailability
    public let appName: String?
    public let iconURL: String?
    public let statusMessage: String?
    public let checkedAt: Date

    public init(code: String,
                availability: TFInviteAvailability,
                appName: String? = nil,
                iconURL: String? = nil,
                statusMessage: String? = nil,
                checkedAt: Date = Date()) {
        self.code = code
        self.availability = availability
        self.appName = appName
        self.iconURL = iconURL
        self.statusMessage = statusMessage
        self.checkedAt = checkedAt
    }
}

/// Outcome of an authenticated TestFlight invite acceptance call.
public enum TFInviteAcceptResult: Equatable, Sendable {
    case joined(appName: String?)
    case alreadyJoined(appName: String?)
    case full(message: String?)
    case closed(message: String?)
    case invalid(message: String?)
    case sessionExpired
    case failed(status: Int?, message: String)
}

/// Parsing helpers for public TestFlight links, private email invites, and redeem codes.
public enum TFInviteLink {

    /// Exact character set enforced by Apple's `+[TFUtils redeemCodeAllowableCharacters]`
    /// in `TestFlightServices.framework` 4.4.1 (`BCDFGHJKLMNPQRSTVWXZ`).
    private static let redeemCodeAllowed = Set("BCDFGHJKLMNPQRSTVWXZ")

    /// Extracts a private TestFlight email invitation token from
    /// `https://testflight.apple.com/v1/invite/<token>` or `itms-beta://.../v1/invite/<token>`.
    public static func extractPrivateInviteToken(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let regex = try? NSRegularExpression(
            pattern: #"testflight\.apple\.com/v1/invite/([A-Za-z0-9_-]{16,128})"#,
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        guard let match = regex.firstMatch(in: normalized, options: [], range: range),
              let tokenRange = Range(match.range(at: 1), in: normalized) else {
            return nil
        }
        return String(normalized[tokenRange])
    }

    /// Normalizes and validates an Apple TestFlight private redeem code
    /// (typically 8 uppercase consonant characters from `BCDFGHJKLMNPQRSTVWXZ`).
    public static func extractRedeemCode(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        if let regex = try? NSRegularExpression(
            pattern: #"testflight\.apple\.com/v1/redeem/([A-Za-z]{8,16})"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            if let match = regex.firstMatch(in: normalized, options: [], range: range),
               let codeRange = Range(match.range(at: 1), in: normalized) {
                let candidate = String(normalized[codeRange]).uppercased()
                if isWellFormedRedeemCode(candidate) { return candidate }
            }
        }
        // Bare input: strip optional spaces/dashes, uppercase, check exact Apple charset.
        guard !normalized.contains("/"), !normalized.contains(".") else { return nil }
        let compact = normalized
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        return isWellFormedRedeemCode(compact) ? compact : nil
    }

    public static func isWellFormedRedeemCode(_ code: String) -> Bool {
        let upper = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard upper.count == 8 else { return false }
        return upper.allSatisfy { redeemCodeAllowed.contains($0) }
    }

    /// Extracts an 8-char (or 6-12 char) TestFlight public invite code from a full URL,
    /// `itms-beta://` URL, partial link, or bare code.
    public static func extractCode(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Handle escaped URLs (e.g. `https:\/\/testflight.apple.com\/join\/3BdkA5c3`)
        let normalized = trimmed
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")

        if let regex = try? NSRegularExpression(
            pattern: #"testflight\.apple\.com/join/([A-Za-z0-9]{6,12})"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
            if let match = regex.firstMatch(in: normalized, options: [], range: range),
               let codeRange = Range(match.range(at: 1), in: normalized) {
                return String(normalized[codeRange])
            }
        }

        // Bare code input (no slashes or spaces): 6..12 ASCII alphanumeric chars,
        // requiring at least one letter so plain numeric App Store IDs are not misread.
        if normalized.count >= 6 && normalized.count <= 12,
           normalized.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
           normalized.contains(where: { $0.isASCII && $0.isLetter }) {
            return normalized
        }

        return nil
    }

    private static func sanitizedPathCode(_ code: String) -> String {
        if let clean = extractCode(from: code) { return clean }
        let encoded = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        return encoded.isEmpty ? "invalid" : encoded
    }

    public static func joinURL(for code: String) -> URL {
        let safe = sanitizedPathCode(code)
        return URL(string: "https://testflight.apple.com/join/\(safe)")
            ?? URL(string: "https://testflight.apple.com/")!
    }

    public static func appSchemeURL(for code: String) -> URL {
        let safe = sanitizedPathCode(code)
        return URL(string: "itms-beta://testflight.apple.com/join/\(safe)")
            ?? URL(string: "itms-beta://testflight.apple.com/")!
    }

    /// Extracts all unique TestFlight public join codes from arbitrary text/HTML/Markdown.
    public static func extractAllCodes(from text: String) -> [String] {
        let normalized = text.replacingOccurrences(of: "\\/", with: "/")
        guard let regex = try? NSRegularExpression(
            pattern: #"testflight\.apple\.com/join/([A-Za-z0-9]{6,12})"#,
            options: [.caseInsensitive]
        ) else { return [] }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        var seen = Set<String>()
        var ordered: [String] = []
        for match in regex.matches(in: normalized, options: [], range: range) {
            guard let r = Range(match.range(at: 1), in: normalized) else { continue }
            let code = String(normalized[r])
            if seen.insert(code).inserted { ordered.append(code) }
        }
        return ordered
    }
}

/// Two-stage TestFlight public invite API:
/// - Stage 1 (`checkPublicLink`): unauthenticated `GET https://testflight.apple.com/join/<code>`
///   with zero Apple ID cookies/session — safe for periodic slot detection.
/// - Stage 2 (`acceptInvite`): authenticated signed `TFSession` call against Apple's
///   `/v3/accounts/{account}/ru/{code}` + `/accept` endpoints, invoked ONLY when a user clicks
///   Join or Stage 1 confirms open seats.
public enum TFInviteAPI {

    private static let safariUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private static let forbiddenWildcardDomains: [String] = [
        "nip.io", "sslip.io", "xip.io", "localtest.me", "lvh.me", "vcap.me", "localdomain"
    ]

    private static func isForbiddenIPv4(_ ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0000_0000 { return true } // 0.0.0.0/8
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true } // 10.0.0.0/8
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return true } // 100.64.0.0/10 (CGNAT)
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return true } // 127.0.0.0/8 (loopback)
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return true } // 169.254.0.0/16 (link-local)
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true } // 172.16.0.0/12 (private)
        if (ip & 0xFFFF_FF00) == 0xC000_0000 { return true } // 192.0.0.0/24
        if (ip & 0xFFFF_FF00) == 0xC000_0200 { return true } // 192.0.2.0/24
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true } // 192.168.0.0/16 (private)
        if (ip & 0xFFFE_0000) == 0xC612_0000 { return true } // 198.18.0.0/15
        if (ip & 0xE000_0000) == 0xE000_0000 { return true } // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return false
    }

    private static func isForbiddenHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { return true }
        if host.contains("%") { return true }

        // Check IPv4 literal
        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            return isForbiddenIPv4(UInt32(bigEndian: addr4.s_addr))
        }

        // Check IPv6 literal (including IPv4-mapped / IPv4-compatible / NAT64 / ULA / link-local / loopback)
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: &addr6) { Array($0) }
            guard bytes.count == 16 else { return true }
            let allZero = bytes.allSatisfy { $0 == 0 }
            if allZero { return true } // ::
            let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            if isLoopback { return true } // ::1
            if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7 ULA
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10 link-local
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true } // fec0::/10 site-local
            if bytes[0] == 0xFF { return true } // ff00::/8 multicast
            // IPv4-mapped ::ffff:0:0/96 or IPv4-compatible ::/96 or NAT64 64:ff9b::/96
            let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            let isV4Compat = bytes[0..<12].allSatisfy { $0 == 0 }
            let isNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
                && bytes[4..<12].allSatisfy { $0 == 0 }
            if isV4Mapped || isV4Compat || isNAT64 {
                let embedded = (UInt32(bytes[12]) << 24)
                    | (UInt32(bytes[13]) << 16)
                    | (UInt32(bytes[14]) << 8)
                    | UInt32(bytes[15])
                return isForbiddenIPv4(embedded)
            }
            return false
        }

        // Reject single-label / local / internal hostnames and wildcard loopback domains
        if host == "localhost" || host == "local" || !host.contains(".") { return true }
        if host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".internal") || host.hasSuffix(".home.arpa") {
            return true
        }
        for domain in forbiddenWildcardDomains {
            if host == domain || host.hasSuffix("." + domain) { return true }
        }
        // Reject shorthand numeric/octal/hex IPv4 encodings (e.g., 0177.0.0.1, 2130706433, 0x7f000001)
        let labels = host.split(separator: ".")
        if !labels.isEmpty, labels.allSatisfy({ label in
            let s = String(label)
            if s.hasPrefix("0x") {
                return s.count > 2 && s.dropFirst(2).allSatisfy(\.isHexDigit)
            }
            return s.allSatisfy({ $0.isASCII && $0.isNumber })
        }) {
            return true
        }
        return false
    }

    /// Validates that a public URL is strictly HTTPS, carries no user/password credentials,
    /// points to a public non-private host, and (when requested) is pinned to `testflight.apple.com`.
    public static func validatePublicURL(_ url: URL, pinTestFlightHost: Bool = false) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" else {
            throw TFError.malformed("仅支持 https:// 公开链接")
        }
        guard url.user == nil && url.password == nil else {
            throw TFError.malformed("链接不能包含账号凭据")
        }
        guard let rawHost = url.host, !rawHost.isEmpty else {
            throw TFError.malformed("链接缺少主机名")
        }
        var normalizedHost = rawHost.lowercased()
        while normalizedHost.hasSuffix(".") { normalizedHost.removeLast() }
        if pinTestFlightHost {
            guard normalizedHost == "testflight.apple.com" else {
                throw TFError.malformed("仅允许访问 testflight.apple.com")
            }
            return
        }
        if isForbiddenHost(normalizedHost) {
            throw TFError.malformed("禁止访问内网或回环地址")
        }
    }

    private final class PublicRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let pinTestFlightHost: Bool
        let maxRedirects: Int
        private let lock = NSLock()
        private var redirectCount = 0

        init(pinTestFlightHost: Bool, maxRedirects: Int = 5) {
            self.pinTestFlightHost = pinTestFlightHost
            self.maxRedirects = maxRedirects
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            redirectCount += 1
            let exceeded = redirectCount > maxRedirects
            lock.unlock()
            guard !exceeded, let url = request.url else {
                completionHandler(nil)
                return
            }
            do {
                try TFInviteAPI.validatePublicURL(url, pinTestFlightHost: pinTestFlightHost)
            } catch {
                completionHandler(nil)
                return
            }
            var sanitized = request
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            completionHandler(sanitized)
        }
    }

    /// Cookie-free, SSRF-hardened, byte-capped public HTTPS fetcher.
    /// Never routes through `TFNet.data(for:)`, so third-party errors never mutate `TFNet.didBypassProxy`.
    public static func fetchPublicData(
        url: URL,
        pinTestFlightHost: Bool = false,
        maxBytes: Int,
        timeout: TimeInterval = 20,
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        try validatePublicURL(url, pinTestFlightHost: pinTestFlightHost)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout * 2, 30)
        if pinTestFlightHost && (TFNet.mode == .direct || (TFNet.mode == .auto && TFNet.didBypassProxy)) {
            cfg.connectionProxyDictionary = [:]
        } else if !pinTestFlightHost && TFNet.mode == .direct {
            cfg.connectionProxyDictionary = [:]
        }
        let delegate = PublicRedirectDelegate(pinTestFlightHost: pinTestFlightHost)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TFError.malformed("没有 HTTP 响应")
        }
        if let finalURL = http.url {
            try validatePublicURL(finalURL, pinTestFlightHost: pinTestFlightHost)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            throw TFError.malformed("响应体超出大小限制")
        }
        var buffer: [UInt8] = []
        if http.expectedContentLength > 0 {
            buffer.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
        }
        for try await byte in bytes {
            if buffer.count >= maxBytes {
                throw TFError.malformed("响应体超出大小限制")
            }
            buffer.append(byte)
        }
        return (Data(buffer), http)
    }

    // MARK: - Stage 1: Unauthenticated slot detection

    public static func checkPublicLink(
        code: String,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> TFInviteProbeResult {
        guard let cleanCode = TFInviteLink.extractCode(from: code) else {
            return TFInviteProbeResult(code: code, availability: .invalid, statusMessage: "无效的邀请码")
        }
        let url = TFInviteLink.joinURL(for: cleanCode)
        let (data, response) = try await fetchPublicData(
            url: url,
            pinTestFlightHost: true,
            maxBytes: 1 << 20,
            timeout: 20,
            headers: [
                "User-Agent": safariUA,
                "Cache-Control": "no-cache",
                "Accept-Language": Locale.preferredLanguages.first ?? "en-US",
            ]
        )
        let status = response.statusCode
        log("invite-probe \(cleanCode): HTTP \(status) (\(data.count) B)")

        if status == 404 {
            return TFInviteProbeResult(code: cleanCode, availability: .invalid, statusMessage: "链接不存在或已失效")
        }
        if status == 429 {
            return TFInviteProbeResult(code: cleanCode, availability: .rateLimited, statusMessage: "请求过于频繁，请稍后重试")
        }
        guard (200..<300).contains(status) else {
            throw TFError.http(status: status, path: "/join/\(cleanCode)",
                               body: TFRedaction.clean(String(decoding: data.prefix(200), as: UTF8.self)))
        }

        let html = String(decoding: data, as: UTF8.self)
        return parseJoinHTML(html, code: cleanCode)
    }

    /// Parses Apple's server-rendered `/join/<code>` HTML.
    ///
    /// Apple embeds a language-independent boolean in the inline script:
    /// `var showSteps = true && (isIOS || false);` when seats are open, vs
    /// `var showSteps = false && (isIOS || false);` when full or closed.
    public static func parseJoinHTML(_ html: String, code: String) -> TFInviteProbeResult {
        let iconURL = extractIconURL(from: html)
        let appName = extractAppName(from: html)
        let statusText = extractBetaStatusText(from: html)

        let showStepsTrue = html.range(of: #"showSteps\s*=\s*true\b"#, options: .regularExpression) != nil
        let showStepsFalse = html.range(of: #"showSteps\s*=\s*false\b"#, options: .regularExpression) != nil

        let availability: TFInviteAvailability
        if showStepsTrue {
            availability = .open
        } else if showStepsFalse {
            availability = classifyClosedStatus(statusText)
        } else {
            // Fallback heuristic if Apple changes the inline script name.
            let lower = (statusText ?? "").lowercased()
            if lower.contains("to join the") || lower.contains("open the link") || lower.contains("加入") {
                availability = .open
            } else if statusText != nil {
                availability = classifyClosedStatus(statusText)
            } else {
                availability = .unknown
            }
        }

        return TFInviteProbeResult(
            code: code,
            availability: availability,
            appName: appName,
            iconURL: iconURL,
            statusMessage: statusText,
            checkedAt: Date()
        )
    }

    /// Resolves a public `testflight.apple.com/join/<code>` link from an external directory page
    /// (such as `https://departures.to/apps/19988`). Uses no cookies or Apple credentials.
    public static func resolveJoinCode(fromPageURL url: URL) async throws -> String? {
        if let direct = TFInviteLink.extractCode(from: url.absoluteString) {
            return direct
        }
        let (data, response) = try await fetchPublicData(
            url: url,
            pinTestFlightHost: false,
            maxBytes: 1 << 20,
            timeout: 20,
            headers: [
                "User-Agent": safariUA,
                "Accept-Language": "en-US,en;q=0.9",
            ]
        )
        guard (200..<300).contains(response.statusCode) else { return nil }
        let html = String(decoding: data, as: UTF8.self)
        return TFInviteLink.extractCode(from: html)
    }

    // MARK: - Stage 2: Authenticated accept via TFSession

    /// Inspects and accepts a public TestFlight invite link using the active signed `TFSession`.
    /// Follows Apple's client flow: `GET /v3/accounts/{account}/ru/{code}` -> `POST .../accept`.
    public static func acceptInvite(
        code: String,
        session: TFSession,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> TFInviteAcceptResult {
        guard let cleanCode = TFInviteLink.extractCode(from: code) else {
            return .invalid(message: "无效的邀请码")
        }
        let account = session.account.isEmpty ? session.dsid : session.account
        let basePath = "/v3/accounts/\(account)/ru/\(cleanCode)"

        // Step 1: Query invite metadata & state (mirrors TestFlight client pre-accept GET).
        var discoveredName: String?
        do {
            let (data, response) = try await signedRequest(method: "GET", path: basePath, body: nil, session: session, log: log)
            let status = response.statusCode
            log("invite-lookup \(cleanCode): HTTP \(status) (\(data.count) B)")
            if status == 401 { return .sessionExpired }
            if status == 404 { return .invalid(message: "邀请链接不存在或已失效") }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let payload = (json["data"] as? [String: Any]) ?? json
                discoveredName = extractAppNameFromJSON(payload)
                let stateToken = (payload["status"] as? String ?? "").uppercased()
                let message = extractMessageFromJSON(json)
                log("invite-lookup \(cleanCode): status=\(stateToken.isEmpty ? "-" : stateToken)")

                if stateToken.contains("ALREADY") || stateToken == "ACCEPTED" || stateToken == "INSTALLED" {
                    return .alreadyJoined(appName: discoveredName)
                }
                if stateToken.contains("FULL") {
                    return .full(message: message ?? "此 Beta 版本的测试员已满")
                }
                if stateToken.contains("CLOSED") || stateToken.contains("DISABLED") || stateToken.contains("EXPIRED") {
                    return .closed(message: message ?? "此 Beta 版本目前不接受新测试员")
                }
            }
            if !(200..<300).contains(status) {
                let msg = extractErrorText(from: data) ?? "HTTP \(status)"
                if let mapped = mapRejectMessage(msg, status: status, appName: discoveredName) {
                    return mapped
                }
                // Continue to POST only if GET was 405; otherwise fail early on 4xx/5xx.
                if status != 405 {
                    return .failed(status: status, message: msg)
                }
            }
        } catch {
            log("invite-lookup \(cleanCode): error \(TFRedaction.clean(error.localizedDescription))")
            return .failed(status: nil, message: error.localizedDescription)
        }

        // Step 2: Accept invitation (`POST /v3/accounts/{account}/ru/{code}/accept`).
        do {
            let acceptPath = basePath + "/accept"
            let (data, response) = try await signedRequest(
                method: "POST",
                path: acceptPath,
                body: Data("{}".utf8),
                session: session,
                log: log
            )
            let status = response.statusCode
            log("invite-accept \(cleanCode): HTTP \(status) (\(data.count) B)")
            if status == 401 { return .sessionExpired }
            if status == 404 { return .invalid(message: "邀请链接不存在或已失效") }

            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let payload = (json["data"] as? [String: Any]) ?? json
                if discoveredName == nil { discoveredName = extractAppNameFromJSON(payload) }
                if (200..<300).contains(status) {
                    let stateToken = (payload["status"] as? String ?? "").uppercased()
                    if stateToken.contains("ALREADY") {
                        return .alreadyJoined(appName: discoveredName)
                    }
                    if stateToken.contains("FULL") {
                        return .full(message: extractMessageFromJSON(json) ?? "此 Beta 版本的测试员已满")
                    }
                    return .joined(appName: discoveredName)
                }
                let msg = extractMessageFromJSON(json) ?? extractErrorText(from: data) ?? "HTTP \(status)"
                if let mapped = mapRejectMessage(msg, status: status, appName: discoveredName) {
                    return mapped
                }
                return .failed(status: status, message: msg)
            }

            if (200..<300).contains(status) {
                return .joined(appName: discoveredName)
            }
            let msg = extractErrorText(from: data) ?? "HTTP \(status)"
            if let mapped = mapRejectMessage(msg, status: status, appName: discoveredName) {
                return mapped
            }
            return .failed(status: status, message: msg)
        } catch {
            log("invite-accept \(cleanCode): error \(TFRedaction.clean(error.localizedDescription))")
            return .failed(status: nil, message: error.localizedDescription)
        }
    }

    /// Redeems a private TestFlight invitation code (`POST /v1/invites/code/{code}/redeem`,
    /// verified against `TestFlightServices.framework` `postInvitationRedemptionWithCode:`).
    public static func redeemCode(
        _ rawCode: String,
        session: TFSession,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> TFInviteAcceptResult {
        let cleaned = rawCode
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        guard !cleaned.isEmpty,
              cleaned.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
              cleaned.count >= 6 && cleaned.count <= 24 else {
            return .invalid(message: "兑换码格式无效")
        }
        let path = "/v1/invites/code/\(cleaned)/redeem"
        do {
            let (data, response) = try await signedRequest(
                method: "POST",
                path: path,
                body: nil,
                session: session,
                log: log
            )
            let status = response.statusCode
            log("invite-redeem: HTTP \(status) (\(data.count) B)")
            if status == 401 { return .sessionExpired }

            var appName: String?
            var serverMsg: String?
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let payload = (json["data"] as? [String: Any]) ?? json
                appName = extractAppNameFromJSON(payload)
                serverMsg = extractMessageFromJSON(json)
            }
            if (200..<300).contains(status) {
                return .joined(appName: appName)
            }
            let msg = serverMsg ?? (status == 404 ? "兑换码无效或已被使用" : "HTTP \(status)")
            if let mapped = mapRejectMessage(msg, status: status, appName: appName) {
                return mapped
            }
            if status == 404 || status == 400 {
                return .invalid(message: msg)
            }
            return .failed(status: status, message: msg)
        } catch {
            log("invite-redeem: error \(TFRedaction.clean(error.localizedDescription))")
            return .failed(status: nil, message: error.localizedDescription)
        }
    }

    /// Accepts a private email TestFlight invitation token (`GET /v1/invites/{token}/app` ->
    /// `POST /v1/invites/{token}/accept`, verified against `TestFlightServices.framework`).
    public static func acceptPrivateInvite(
        token: String,
        session: TFSession,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> TFInviteAcceptResult {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty,
              cleanToken.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return .invalid(message: "无效的邮件邀请链接")
        }
        var discoveredName: String?
        if let (metaData, metaResp) = try? await signedRequest(
            method: "GET",
            path: "/v1/invites/\(cleanToken)/app",
            body: nil,
            session: session,
            log: log
        ) {
            log("private-invite-meta: HTTP \(metaResp.statusCode) (\(metaData.count) B)")
            if metaResp.statusCode == 401 { return .sessionExpired }
            if let json = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any] {
                let payload = (json["data"] as? [String: Any]) ?? json
                discoveredName = extractAppNameFromJSON(payload)
            }
        }
        do {
            let (data, response) = try await signedRequest(
                method: "POST",
                path: "/v1/invites/\(cleanToken)/accept",
                body: nil,
                session: session,
                log: log
            )
            let status = response.statusCode
            log("private-invite-accept: HTTP \(status) (\(data.count) B)")
            if status == 401 { return .sessionExpired }
            var serverMsg: String?
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let payload = (json["data"] as? [String: Any]) ?? json
                if discoveredName == nil { discoveredName = extractAppNameFromJSON(payload) }
                serverMsg = extractMessageFromJSON(json)
            }
            if (200..<300).contains(status) {
                return .joined(appName: discoveredName)
            }
            let msg = serverMsg ?? (status == 404 ? "邀请链接无效或已过期" : "HTTP \(status)")
            if let mapped = mapRejectMessage(msg, status: status, appName: discoveredName) {
                return mapped
            }
            if status == 404 || status == 400 {
                return .invalid(message: msg)
            }
            return .failed(status: status, message: msg)
        } catch {
            log("private-invite-accept: error \(TFRedaction.clean(error.localizedDescription))")
            return .failed(status: nil, message: error.localizedDescription)
        }
    }

    // MARK: - Signed request helper

    private static func signedRequest(
        method: String,
        path: String,
        body: Data?,
        session: TFSession,
        log: @escaping @Sendable (String) -> Void
    ) async throws -> (Data, HTTPURLResponse) {
        try TFInvariants.check()
        let requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var request = URLRequest(url: URL(string: TFConstants.host + path)!)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        request.setValue(TFConstants.agent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Locale.preferredLanguages.first ?? "en-US", forHTTPHeaderField: "Accept-Language")
        request.setValue(session.id, forHTTPHeaderField: "X-Session-Id")
        request.setValue(requestID, forHTTPHeaderField: "X-Request-Id")
        request.setValue(TFAPI.digest(sessionID: session.id, requestID: requestID, dsid: session.dsid),
                         forHTTPHeaderField: "X-Session-Digest")
        for key in ["X-Apple-AMD-M", "X-Apple-Store-Front", "X-Apple-Device-Model", "X-Apple-TA-Device"] {
            if let value = session.baseHeaders[key] { request.setValue(value, forHTTPHeaderField: key) }
        }
        log("\(method) \(path) · digest ok")
        return try await TFNet.data(for: request, cookieStorage: .shared, acceptCookies: true)
    }

    // MARK: - Parsing helpers

    private static func classifyClosedStatus(_ text: String?) -> TFInviteAvailability {
        guard let text, !text.isEmpty else { return .closed }
        let lower = text.lowercased()
        let fullTokens = [
            "full", "已满", "已滿", "満員", "가득", "voll", "complet",
            "lleno", "pieno", "переполнена", "lotado", "dolu"
        ]
        if fullTokens.contains(where: { lower.contains($0) }) {
            return .full
        }
        let closedTokens = [
            "not accepting", "isn't accepting", "no longer accepting",
            "不接受", "不再接受", "受け付けていません", "수락하지",
            "nicht", "n'accepte", "no acepta"
        ]
        if closedTokens.contains(where: { lower.contains($0) }) {
            return .closed
        }
        return .closed
    }

    private static func extractBetaStatusText(from html: String) -> String? {
        guard let block = firstCapture(
            in: html,
            pattern: #"class="beta-status"[^>]*>(.*?)</div>\s*<div"#
        ) else { return nil }
        guard let span = firstCapture(in: block, pattern: #"<span[^>]*>(.*?)</span>"#) else {
            return nil
        }
        let stripped = stripHTMLTags(span).trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : decodeHTMLEntities(stripped)
    }

    private static func extractIconURL(from html: String) -> String? {
        if let bg = firstCapture(
            in: html,
            pattern: #"class=['"][^'"]*app-icon[^'"]*['"][^>]*background-image:\s*url\((['"]?)(https://[^)'"]+)\1\)"#,
            group: 2
        ) {
            return bg
        }
        if let og = firstCapture(
            in: html,
            pattern: #"<meta[^>]+property=['"]og:image['"][^>]+content=['"](https://[^'"]+)['"]"#
        ) {
            return og
        }
        return nil
    }

    private static func extractAppName(from html: String) -> String? {
        let rawTitle = firstCapture(
            in: html,
            pattern: #"<meta[^>]+property=['"]og:title['"][^>]+content=['"]([^'"]+)['"]"#
        ) ?? firstCapture(in: html, pattern: #"<title[^>]*>(.*?)</title>"#)

        guard let rawTitle else { return nil }
        let decoded = decodeHTMLEntities(stripHTMLTags(rawTitle)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.isEmpty else { return nil }

        // English: "Join the <Name> beta - TestFlight - Apple" or "Join the <Name> beta"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^Join the (.+?) beta(?:\s*[-–—]\s*TestFlight.*)?$"#,
            caseInsensitive: true
        ) {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Simplified / Traditional Chinese:
        // "加入 Beta 版 “<Name>” - TestFlight - Apple" / "加入“<Name>”Beta 版 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^加入\s*(?:Beta\s*版\s*)?[“「『"'](.+?)[”」』"'](?:\s*Beta.*|\s*[-–—]\s*TestFlight.*)?$"#,
            caseInsensitive: true
        ) {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Japanese: "「<Name>」のベータ版に参加 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^[「『“"'](.+?)[」』”"']のベータ版.*"#,
            caseInsensitive: true
        ) {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Korean: "<Name> 베타에 참여하기 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^(.+?)\s*베타에\s*참여.*"#,
            caseInsensitive: true
        ) {
            return name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Fallback: strip trailing "- TestFlight - Apple"
        let cleaned = decoded.replacingOccurrences(
            of: #"\s*[-–—]\s*TestFlight(?:\s*[-–—]\s*Apple)?$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractAppNameFromJSON(_ payload: [String: Any]) -> String? {
        if let app = payload["app"] as? [String: Any],
           let name = app["name"] as? String, !name.isEmpty {
            return name
        }
        for key in ["appName", "name", "bundleName"] {
            if let value = payload[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    private static func extractMessageFromJSON(_ root: [String: Any]) -> String? {
        if let messages = root["messages"] as? [[String: Any]] {
            let texts = messages.compactMap { $0["message"] as? String ?? $0["description"] as? String }
            if !texts.isEmpty { return texts.joined(separator: " ") }
        }
        if let error = root["error"] as? [String: Any] {
            if let msg = error["message"] as? String, !msg.isEmpty { return msg }
            if let desc = error["description"] as? String, !desc.isEmpty { return desc }
        }
        if let msg = root["message"] as? String, !msg.isEmpty { return msg }
        return nil
    }

    private static func extractErrorText(from data: Data) -> String? {
        let text = String(decoding: data.prefix(300), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : TFRedaction.clean(text)
    }

    private static func mapRejectMessage(_ message: String, status: Int, appName: String?) -> TFInviteAcceptResult? {
        let lower = message.lowercased()
        if status == 409 || lower.contains("already") || lower.contains("已加入") {
            return .alreadyJoined(appName: appName)
        }
        if lower.contains("full") || lower.contains("limit") || lower.contains("已满") {
            return .full(message: message)
        }
        if lower.contains("closed") || lower.contains("not accepting") || lower.contains("expired") || lower.contains("不接受") {
            return .closed(message: message)
        }
        return nil
    }

    private static func firstCapture(
        in text: String,
        pattern: String,
        group: Int = 1,
        caseInsensitive: Bool = false
    ) -> String? {
        var options: NSRegularExpression.Options = [.dotMatchesLineSeparators]
        if caseInsensitive { options.insert(.caseInsensitive) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              group < match.numberOfRanges,
              let capture = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[capture])
    }

    private static func stripHTMLTags(_ html: String) -> String {
        html.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    public static func decodeHTMLEntities(_ text: String) -> String {
        var out = text
        let replacements: [(String, String)] = [
            ("&amp;", "&"), ("&quot;", "\""), ("&#039;", "'"), ("&#39;", "'"),
            ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"), ("&bull;", "•")
        ]
        for (entity, value) in replacements {
            out = out.replacingOccurrences(of: entity, with: value)
        }
        return out
    }
}
