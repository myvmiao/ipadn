import Foundation

/// Dispatches sanitized notifications to user-configured external push endpoints
/// (Bark, Discord webhooks, ntfy, custom JSON webhooks, or GET URL templates).
enum WebhookNotificationService {
    enum Event: String, Sendable {
        case watch
        case updates
        case testFlight = "testflight"
        case appUpdate = "app_update"
        case test
    }

    enum DeliveryError: LocalizedError {
        case invalidURL
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return AppText.text("推送地址格式无效，请输入完整的 http:// 或 https:// 地址。")
            case .httpStatus(let code):
                return AppText.text("推送服务器返回错误状态码（HTTP \(code)）。")
            }
        }
    }

    /// Validates a user-entered webhook / Bark URL (including placeholder templates).
    static func normalizedTemplate(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://") else { return nil }
        let probeString = trimmed
            .replacingOccurrences(of: "{title}", with: "t")
            .replacingOccurrences(of: "{body}", with: "b")
            .replacingOccurrences(of: "{url}", with: "u")
            .replacingOccurrences(of: "{event}", with: "e")
        guard let url = URL(string: probeString),
              let host = url.host, !host.isEmpty else { return nil }
        return trimmed
    }

    /// Non-blocking fire-and-forget dispatch respecting settings toggles.
    static func dispatch(
        event: Event,
        title: String,
        body: String,
        linkURL: String? = nil,
        settings: ToolSettings
    ) {
        guard settings.webhookEnabled else { return }
        switch event {
        case .watch: guard settings.webhookNotifyWatch else { return }
        case .updates: guard settings.webhookNotifyUpdates else { return }
        case .testFlight: guard settings.webhookNotifyTestFlight else { return }
        case .appUpdate: guard settings.webhookNotifyAppUpdate else { return }
        case .test: break
        }
        guard let template = normalizedTemplate(settings.webhookURL) else { return }
        let cleanTitle = DiagnosticRedactor.sanitize(title)
        let cleanBody = DiagnosticRedactor.sanitize(body)
        Task.detached(priority: .utility) {
            _ = try? await send(
                template: template,
                event: event,
                title: cleanTitle,
                body: cleanBody,
                linkURL: linkURL
            )
        }
    }

    /// Sends one interactive test notification and returns the HTTP status code on success.
    static func sendTest(rawURL: String) async throws -> Int {
        guard let template = normalizedTemplate(rawURL) else {
            throw DeliveryError.invalidURL
        }
        return try await send(
            template: template,
            event: .test,
            title: AppText.text("iPadn 推送测试"),
            body: AppText.text("外部推送通道已连通，后续将同步发送关注、更新与 TestFlight 提醒。"),
            linkURL: nil
        )
    }

    static func buildRequest(
        template: String,
        event: Event,
        title: String,
        body: String,
        linkURL: String?
    ) throws -> URLRequest {
        let hasPlaceholders = template.contains("{title}")
            || template.contains("{body}")
            || template.contains("{url}")
            || template.contains("{event}")

        if hasPlaceholders {
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=/?#"))
            let encTitle = title.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let encBody = body.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let encURL = (linkURL ?? "").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let encEvent = event.rawValue.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let expanded = template
                .replacingOccurrences(of: "{title}", with: encTitle)
                .replacingOccurrences(of: "{body}", with: encBody)
                .replacingOccurrences(of: "{url}", with: encURL)
                .replacingOccurrences(of: "{event}", with: encEvent)
            guard let finalURL = URL(string: expanded) else { throw DeliveryError.invalidURL }
            var req = URLRequest(url: finalURL, timeoutInterval: 8)
            req.httpMethod = "GET"
            req.setValue("iPadn-Webhook/1.0", forHTTPHeaderField: "User-Agent")
            return req
        }

        guard let url = URL(string: template) else { throw DeliveryError.invalidURL }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("iPadn-Webhook/1.0", forHTTPHeaderField: "User-Agent")

        let payload: [String: Any]
        if host == "discord.com" || host == "discordapp.com", path.contains("/api/webhooks/") {
            payload = ["content": "**\(title)**\n\(body)"]
        } else if host == "api.day.app" || path.hasSuffix("/push") || isLikelyBarkKeyURL(url) {
            var bark: [String: Any] = [
                "title": title,
                "body": body,
                "group": "iPadn"
            ]
            if let linkURL, !linkURL.isEmpty { bark["url"] = linkURL }
            payload = bark
        } else {
            var generic: [String: Any] = [
                "source": "iPadn",
                "event": event.rawValue,
                "title": title,
                "body": body,
                "text": "\(title)\n\(body)",
                "timestamp": ISO8601DateFormatter().string(from: Date())
            ]
            if let linkURL, !linkURL.isEmpty { generic["url"] = linkURL }
            payload = generic
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return req
    }

    private static func isLikelyBarkKeyURL(_ url: URL) -> Bool {
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 1, url.query == nil else { return false }
        let key = components[0]
        return key.count >= 16 && key.count <= 48 && key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func send(
        template: String,
        event: Event,
        title: String,
        body: String,
        linkURL: String?
    ) async throws -> Int {
        let req = try buildRequest(template: template, event: event, title: title, body: body, linkURL: linkURL)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw DeliveryError.httpStatus(0)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DeliveryError.httpStatus(http.statusCode)
        }
        return http.statusCode
    }
}
