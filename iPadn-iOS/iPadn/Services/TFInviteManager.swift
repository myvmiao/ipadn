import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif
#if canImport(TestFlightKit)
import TestFlightKit

// MARK: - TF Public Source Models

struct TFSourceFeed: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var lastFetchedAt: Date?
    var itemCount: Int = 0
    var lastError: String?

    var hostDisplay: String {
        URL(string: url)?.host ?? url
    }
}

struct TFSourceItem: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var code: String?
    var detailURL: String?
    var iconURL: String?
    var summary: String?
    var tags: [String] = []
    /// Optional status hint from the source itself ("open" / "full" / nil).
    var statusHint: String?
}

struct TFSourcePreset: Identifiable {
    let id: String
    let name: String
    let url: String
    let subtitle: String
}

// MARK: - Watched Invite Model

struct TFWatchedInvite: Codable, Identifiable, Equatable {
    var id: String { code }
    var code: String
    var appName: String
    var iconURL: String?
    var sourceName: String?
    var availability: TFInviteAvailability = .unknown
    var statusMessage: String?
    var lastCheckedAt: Date?
    var autoJoin: Bool = true
    var isMonitoring: Bool = true
    var joinedAt: Date?
    var lastNotifiedOpenAt: Date?
    var lastError: String?

    var hasJoined: Bool { availability == .joined || availability == .alreadyJoined }
    var shouldCheck: Bool { isMonitoring && !hasJoined }

    var joinURL: URL { TFInviteLink.joinURL(for: code) }
    var appSchemeURL: URL { TFInviteLink.appSchemeURL(for: code) }
    var displayName: String {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "TestFlight \(code)" : trimmed
    }
}

// MARK: - Universal TF Source Parser (JSON + Departures.to + Markdown/HTML)

enum TFSourceParser {

    struct ParsedFeed {
        let title: String?
        let items: [TFSourceItem]
    }

    static func parse(data: Data, sourceURL: URL) -> ParsedFeed {
        // 1. Structured JSON feed (`{ "name": ..., "apps": [...] }` or `[...]`)
        if let jsonFeed = parseJSON(data) {
            return jsonFeed
        }

        let text = String(decoding: data, as: UTF8.self)
        let host = (sourceURL.host ?? "").lowercased()

        // 2. Departures.to directory HTML
        if host.contains("departures.to") {
            let items = parseDeparturesHTML(text)
            if !items.isEmpty {
                let title = extractHTMLTitle(text) ?? "Departures.to"
                return ParsedFeed(title: title, items: items)
            }
        }

        // 3. Generic Markdown / HTML / Plain Text with `testflight.apple.com/join/<code>` links
        let genericItems = parseGenericTestFlightLinks(text)
        let title = extractHTMLTitle(text) ?? extractMarkdownTitle(text)
        return ParsedFeed(title: title, items: genericItems)
    }

    // MARK: JSON

    private static func parseJSON(_ data: Data) -> ParsedFeed? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let title: String?
        let rawList: [[String: Any]]

        if let dict = root as? [String: Any] {
            title = (dict["name"] as? String) ?? (dict["title"] as? String)
            if let apps = dict["apps"] as? [[String: Any]] {
                rawList = apps
            } else if let items = dict["items"] as? [[String: Any]] {
                rawList = items
            } else if let betas = dict["betas"] as? [[String: Any]] {
                rawList = betas
            } else {
                return nil
            }
        } else if let array = root as? [[String: Any]] {
            title = nil
            rawList = array
        } else {
            return nil
        }

        var seen = Set<String>()
        var items: [TFSourceItem] = []
        for entry in rawList {
            let rawCodeOrURL = (entry["code"] as? String)
                ?? (entry["joinURL"] as? String)
                ?? (entry["joinUrl"] as? String)
                ?? (entry["testflight"] as? String)
                ?? (entry["url"] as? String)
                ?? ""
            let code = TFInviteLink.extractCode(from: rawCodeOrURL)
            let detailURL = (entry["detailURL"] as? String) ?? (entry["page"] as? String)
                ?? (code == nil && rawCodeOrURL.lowercased().hasPrefix("https://") ? rawCodeOrURL : nil)
            guard let itemID = code ?? detailURL, seen.insert(itemID).inserted else { continue }
            let name = ((entry["name"] as? String) ?? (entry["title"] as? String) ?? (code ?? "TestFlight"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let icon = (entry["iconURL"] as? String) ?? (entry["icon"] as? String) ?? (entry["artwork"] as? String)
            let summary = (entry["description"] as? String) ?? (entry["summary"] as? String) ?? (entry["subtitle"] as? String)
            let status = (entry["status"] as? String)?.lowercased()
            var tags: [String] = []
            if let arr = entry["tags"] as? [String] { tags = arr }
            else if let cat = entry["category"] as? String, !cat.isEmpty { tags = [cat] }
            items.append(TFSourceItem(
                id: itemID,
                name: name.isEmpty ? (code ?? "TestFlight") : name,
                code: code,
                detailURL: detailURL,
                iconURL: icon,
                summary: summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                tags: tags,
                statusHint: status
            ))
        }
        return items.isEmpty ? nil : ParsedFeed(title: title, items: items)
    }

    // MARK: Departures.to

    private static func parseDeparturesHTML(_ html: String) -> [TFSourceItem] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a\s+href="(https://departures\.to/apps/(\d+)[^"]*)"[^>]*>(.*?)</a>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]
        ) else { return [] }

        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        var seen = Set<String>()
        var items: [TFSourceItem] = []

        for match in regex.matches(in: html, options: [], range: nsRange) {
            guard let urlRange = Range(match.range(at: 1), in: html),
                  let idRange = Range(match.range(at: 2), in: html),
                  let bodyRange = Range(match.range(at: 3), in: html) else { continue }

            let appNum = String(html[idRange])
            let cleanDetailURL = "https://departures.to/apps/\(appNum)"
            guard seen.insert("dep:\(appNum)").inserted else { continue }

            let inner = String(html[bodyRange])
            let rawName = extractDeparturesName(inner)
            guard let name = rawName, !name.isEmpty else { continue }

            let iconURL = firstCapture(in: inner, pattern: #"<img[^>]+src="(https://[^"]+)"#)
            let rawSummary = firstCapture(in: inner, pattern: #"<p[^>]*>(.*?)</p>"#)
            let summary = rawSummary.map { cleanHTMLText($0) }.flatMap { $0.isEmpty ? nil : $0 }

            let lowerInner = inner.lowercased()
            let statusHint: String?
            if lowerInner.contains("bg-error") || lowerInner.contains("beta is full") || lowerInner.contains(">full<") {
                statusHint = "full"
            } else if lowerInner.contains("bg-success") || lowerInner.contains("open seats") {
                statusHint = "open"
            } else {
                statusHint = nil
            }

            let tags = extractDeparturesTags(inner)
            _ = urlRange
            items.append(TFSourceItem(
                id: "dep:\(appNum)",
                name: name,
                code: nil,
                detailURL: cleanDetailURL,
                iconURL: iconURL,
                summary: summary,
                tags: tags,
                statusHint: statusHint
            ))
        }
        return items
    }

    private static func extractDeparturesName(_ cardHTML: String) -> String? {
        guard let h3 = firstCapture(in: cardHTML, pattern: #"<h3[^>]*>(.*?)</h3>"#) else { return nil }
        // Remove the relative time span (e.g. `<span>· 2h ago</span>`) inside <h3>.
        let withoutSpan = h3.replacingOccurrences(of: #"<span[^>]*>.*?</span>"#, with: "",
                                                  options: [.regularExpression, .caseInsensitive])
        let cleaned = cleanHTMLText(withoutSpan)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractDeparturesTags(_ cardHTML: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"bg-base-200[^>]*>(.*?)</span>\s*(?:<span|</div>)"#,
            options: [.dotMatchesLineSeparators]
        ) else { return [] }
        let range = NSRange(cardHTML.startIndex..<cardHTML.endIndex, in: cardHTML)
        var tags: [String] = []
        for match in regex.matches(in: cardHTML, options: [], range: range) {
            guard let r = Range(match.range(at: 1), in: cardHTML) else { continue }
            let text = cleanHTMLText(String(cardHTML[r]))
            if !text.isEmpty && text.count <= 28 && !tags.contains(text) {
                tags.append(text)
            }
            if tags.count >= 3 { break }
        }
        return tags
    }

    // MARK: Generic Markdown / HTML / Plain Text

    private static func parseGenericTestFlightLinks(_ raw: String) -> [TFSourceItem] {
        let text = raw.replacingOccurrences(of: "\\/", with: "/")
        var seen = Set<String>()
        var items: [TFSourceItem] = []

        // Pass 1: Markdown table rows or bullet items containing a join link.
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            guard line.localizedCaseInsensitiveContains("testflight.apple.com/join/") else { continue }
            let codes = TFInviteLink.extractAllCodes(from: line)
            for code in codes where seen.insert(code).inserted {
                let parsed = parseMarkdownOrTextLine(line, code: code)
                items.append(TFSourceItem(
                    id: code,
                    name: parsed.name,
                    code: code,
                    detailURL: nil,
                    iconURL: nil,
                    summary: parsed.summary,
                    tags: [],
                    statusHint: parsed.statusHint
                ))
            }
        }

        // Pass 2: Catch any remaining multi-line HTML anchors or stray URLs not captured line-by-line.
        for code in TFInviteLink.extractAllCodes(from: text) where seen.insert(code).inserted {
            items.append(TFSourceItem(
                id: code,
                name: "TestFlight \(code)",
                code: code,
                detailURL: nil,
                iconURL: nil,
                summary: nil,
                tags: [],
                statusHint: nil
            ))
        }
        return items
    }

    private static func parseMarkdownOrTextLine(_ line: String, code: String) -> (name: String, summary: String?, statusHint: String?) {
        let lower = line.lowercased()
        let statusHint: String?
        if line.contains("🔴") || line.contains("❌") || lower.contains("| full") || lower.contains("已满") {
            statusHint = "full"
        } else if line.contains("🟢") || line.contains("✅") || lower.contains("| open") || lower.contains("| y |") {
            statusHint = "open"
        } else {
            statusHint = nil
        }

        // Markdown table row: `| [App Name](https://testflight.apple.com/join/CODE) | ... |`
        // or `| App Name | [Join](https://testflight.apple.com/join/CODE) | Desc |`
        if line.contains("|") {
            let cells = line
                .split(separator: "|", omittingEmptySubsequences: true)
                .map { stripMarkdownFormatting(String($0)) }
                .filter { !$0.isEmpty }
            let nameCandidates = cells.filter { cell in
                let c = cell.lowercased()
                return !c.hasPrefix("http")
                    && c != "join" && c != "testflight" && c != "link"
                    && c != "y" && c != "n" && c != "yes" && c != "no"
                    && c != "full" && c != "open" && c != "closed"
                    && !c.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" })
            }
            if let first = nameCandidates.first {
                let extra = nameCandidates.dropFirst().first
                return (first, extra, statusHint)
            }
        }

        // Markdown link label: `[App Name](https://testflight.apple.com/join/CODE)`
        if let label = firstCapture(
            in: line,
            pattern: #"\[([^\]]+)\]\(https?://testflight\.apple\.com/join/\#(code)\)"#
        ) {
            let cleanLabel = stripMarkdownFormatting(label)
            if !cleanLabel.isEmpty,
               cleanLabel.lowercased() != "join",
               cleanLabel.lowercased() != "testflight",
               !cleanLabel.lowercased().hasPrefix("http") {
                return (cleanLabel, nil, statusHint)
            }
        }

        // HTML anchor text: `<a href="...join/CODE">App Name</a>`
        if let label = firstCapture(
            in: line,
            pattern: #"<a[^>]+testflight\.apple\.com/join/\#(code)[^>]*>(.*?)</a>"#
        ) {
            let cleanLabel = cleanHTMLText(label)
            if !cleanLabel.isEmpty,
               cleanLabel.lowercased() != "join",
               !cleanLabel.lowercased().hasPrefix("http") {
                return (cleanLabel, nil, statusHint)
            }
        }

        return ("TestFlight \(code)", nil, statusHint)
    }

    private static func stripMarkdownFormatting(_ text: String) -> String {
        var out = text
        // `[label](url)` -> `label`
        out = out.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // `<img ...>` or other HTML tags
        out = out.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        out = TFInviteAPI.decodeHTMLEntities(out)
        out = out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractHTMLTitle(_ html: String) -> String? {
        guard let title = firstCapture(in: html, pattern: #"<title[^>]*>(.*?)</title>"#) else { return nil }
        let cleaned = cleanHTMLText(title)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func extractMarkdownTitle(_ text: String) -> String? {
        for line in text.components(separatedBy: .newlines).prefix(20) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                let title = stripMarkdownFormatting(String(trimmed.dropFirst(2)))
                if !title.isEmpty { return title }
            }
        }
        return nil
    }

    private static func cleanHTMLText(_ raw: String) -> String {
        let noTags = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let decoded = TFInviteAPI.decodeHTMLEntities(noTags)
        return decoded
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.dotMatchesLineSeparators, .caseInsensitive]
        ) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}

// MARK: - TFInviteManager

@MainActor
final class TFInviteManager: ObservableObject {
    static let shared = TFInviteManager()

    static let presets: [TFSourcePreset] = [
        TFSourcePreset(
            id: "departures",
            name: "Departures",
            url: "https://departures.to/",
            subtitle: "热门公开 TestFlight 发现站（按日更新）"
        ),
        TFSourcePreset(
            id: "awesome-tf",
            name: "Awesome TestFlight",
            url: "https://raw.githubusercontent.com/pluwen/awesome-testflight-link/main/README.md",
            subtitle: "GitHub 社区维护的公开 TestFlight 清单"
        )
    ]

    static let pollIntervals: [Int] = [30, 60, 120, 300]

    @Published private(set) var watched: [TFWatchedInvite] = []
    @Published private(set) var sources: [TFSourceFeed] = []
    @Published private(set) var sourceItems: [UUID: [TFSourceItem]] = [:]
    @Published private(set) var loadingSourceIDs: Set<UUID> = []
    @Published private(set) var checkingCodes: Set<String> = []
    @Published private(set) var joiningCodes: Set<String> = []
    @Published private(set) var isForegroundMonitoring = false
    @Published private(set) var isCheckingAll = false
    @Published private(set) var lastMonitorTick: Date?
    @Published private(set) var backoffNotice: String?

    @Published var pollIntervalSeconds: Int {
        didSet {
            let clamped = Self.pollIntervals.contains(pollIntervalSeconds) ? pollIntervalSeconds : 60
            if clamped != pollIntervalSeconds { pollIntervalSeconds = clamped; return }
            LocalResources.defaults.set(clamped, forKey: Keys.pollInterval)
        }
    }

    @Published var keepScreenAwake: Bool {
        didSet {
            LocalResources.defaults.set(keepScreenAwake, forKey: Keys.keepAwake)
            syncIdleTimer()
        }
    }
    /// Lazily resolved `inviteCode -> https iconURL` cache for Markdown/text TF sources
    /// (e.g. Awesome TestFlight) that only list raw `testflight.apple.com/join/<code>` links.
    @Published private(set) var resolvedIconURLs: [String: String] = [:]

    private enum Keys {
        static let pollInterval = "tf.invite.pollInterval"
        static let keepAwake = "tf.invite.keepScreenAwake"
    }

    private nonisolated static let watchedFilename = "tf-watched-invites.json"
    private nonisolated static let sourcesFilename = "tf-public-sources.json"
    private nonisolated static let sourceCacheDirectory = "tf-source-cache"
    private nonisolated static let resolvedIconsFilename = "tf-source-icons.json"

    private var monitorTask: Task<Void, Never>?
    private var monitorVisibleCount = 0
    private var consecutiveRateLimits = 0
    private var checkingCounts: [String: Int] = [:]
    private var watchedLoadFailed = false
    private var sourcesLoadFailed = false
    private let persistQueue = DispatchQueue(label: "iPadn.tf-invite.persist", qos: .utility)

    private var iconResolveQueue: [String] = []
    private var iconResolveQueuedSet = Set<String>()
    private var iconResolveInFlight = Set<String>()
    private var iconResolveFailedSet = Set<String>()
    private var iconRateLimitedUntil: Date?
    private var iconPersistTask: Task<Void, Never>?

    private init() {
        let savedInterval = LocalResources.defaults.integer(forKey: Keys.pollInterval)
        self.pollIntervalSeconds = Self.pollIntervals.contains(savedInterval) ? savedInterval : 60
        self.keepScreenAwake = LocalResources.defaults.bool(forKey: Keys.keepAwake)
        do {
            self.watched = try LocalResources.loadChecked([TFWatchedInvite].self, filename: Self.watchedFilename) ?? []
        } catch {
            self.watched = []
            self.watchedLoadFailed = true
        }
        do {
            self.sources = try LocalResources.loadChecked([TFSourceFeed].self, filename: Self.sourcesFilename) ?? []
        } catch {
            self.sources = []
            self.sourcesLoadFailed = true
        }
        let sourceIDs = sources.map(\.id)
        if !sourceIDs.isEmpty {
            Task { [weak self] in
                let loaded = await Task.detached(priority: .utility) { () -> [UUID: [TFSourceItem]] in
                    var map: [UUID: [TFSourceItem]] = [:]
                    for id in sourceIDs {
                        if let cached = Self.loadCachedItemsSync(for: id) {
                            map[id] = cached
                        }
                    }
                    return map
                }.value
                guard let self, !loaded.isEmpty else { return }
                var merged = self.sourceItems
                for (id, items) in loaded where merged[id] == nil {
                    merged[id] = items
                }
                self.sourceItems = merged
            }
        }
        Task { [weak self] in
            let cachedIcons = await Task.detached(priority: .utility) { () -> [String: String] in
                (try? LocalResources.loadChecked([String: String].self, filename: Self.resolvedIconsFilename)) ?? [:]
            }.value
            guard let self, !cachedIcons.isEmpty else { return }
            self.resolvedIconURLs.merge(cachedIcons) { current, _ in current }
        }
    }

    func resolvedIconURL(for code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        if let watchedURL = watched.first(where: { $0.code == code })?.iconURL, !watchedURL.isEmpty {
            return watchedURL
        }
        return resolvedIconURLs[code]
    }

    func requestIconResolution(for code: String?) {
        guard let raw = code, let clean = TFInviteLink.extractCode(from: raw) else { return }
        if resolvedIconURL(for: clean) != nil { return }
        if iconResolveFailedSet.contains(clean) || iconResolveInFlight.contains(clean) || iconResolveQueuedSet.contains(clean) {
            return
        }
        if let until = iconRateLimitedUntil, Date() < until { return }
        // Prioritize newly scrolled-into-view items at the front of the queue (LIFO)
        // so visible rows get their icons immediately even in 1,000+ item lists.
        iconResolveQueuedSet.insert(clean)
        iconResolveQueue.insert(clean, at: 0)
        if iconResolveQueue.count > 64 {
            let dropped = iconResolveQueue.removeLast()
            iconResolveQueuedSet.remove(dropped)
        }
        pumpIconResolveQueue()
    }

    private func pumpIconResolveQueue() {
        let maxConcurrent = 4
        if let until = iconRateLimitedUntil, Date() < until { return }
        while iconResolveInFlight.count < maxConcurrent, !iconResolveQueue.isEmpty {
            let code = iconResolveQueue.removeFirst()
            iconResolveQueuedSet.remove(code)
            guard resolvedIconURL(for: code) == nil, !iconResolveFailedSet.contains(code) else { continue }
            iconResolveInFlight.insert(code)
            Task { [weak self] in
                let result = try? await TFInviteAPI.checkPublicLink(code: code)
                guard let self else { return }
                self.iconResolveInFlight.remove(code)
                if result?.availability == .rateLimited {
                    self.iconRateLimitedUntil = Date().addingTimeInterval(45)
                    self.iconResolveQueue.removeAll()
                    self.iconResolveQueuedSet.removeAll()
                    return
                }
                if let icon = result?.iconURL, !icon.isEmpty {
                    self.resolvedIconURLs[code] = icon
                    self.scheduleIconCachePersist()
                } else {
                    self.iconResolveFailedSet.insert(code)
                }
                self.pumpIconResolveQueue()
            }
        }
    }

    private func scheduleIconCachePersist() {
        iconPersistTask?.cancel()
        iconPersistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let snapshot = self.resolvedIconURLs
            self.persistQueue.async {
                try? LocalResources.save(snapshot, filename: Self.resolvedIconsFilename)
            }
        }
    }

    /// Reconciles invites accepted directly from the Home Screen widget without opening iPadn.
    func markJoinedFromWidget(codes: [String: Date]) {
        guard !codes.isEmpty else { return }
        var changed = false
        for (code, joinedDate) in codes {
            if let idx = watched.firstIndex(where: { $0.code == code }) {
                if !watched[idx].hasJoined {
                    watched[idx].availability = .joined
                    watched[idx].joinedAt = joinedDate
                    watched[idx].isMonitoring = false
                    watched[idx].lastCheckedAt = joinedDate
                    watched[idx].lastError = nil
                    changed = true
                }
            }
        }
        if changed {
            persistWatched()
        }
    }

    var hasActiveMonitors: Bool {
        watched.contains(where: \.shouldCheck)
    }

    var activeMonitorCount: Int {
        watched.filter(\.shouldCheck).count
    }

    // MARK: - Watched Invite CRUD

    @discardableResult
    func upsertWatch(
        code: String,
        appName: String? = nil,
        iconURL: String? = nil,
        sourceName: String? = nil,
        probe: TFInviteProbeResult? = nil,
        autoJoin: Bool = true,
        isMonitoring: Bool = true
    ) -> TFWatchedInvite? {
        guard let cleanCode = TFInviteLink.extractCode(from: code) else { return nil }
        if let idx = watched.firstIndex(where: { $0.code == cleanCode }) {
            if let name = appName ?? probe?.appName, !name.isEmpty { watched[idx].appName = name }
            if let icon = iconURL ?? probe?.iconURL, !icon.isEmpty { watched[idx].iconURL = icon }
            if let sourceName, !sourceName.isEmpty { watched[idx].sourceName = sourceName }
            if let probe, !watched[idx].hasJoined {
                watched[idx].availability = probe.availability
                watched[idx].statusMessage = probe.statusMessage
                watched[idx].lastCheckedAt = probe.checkedAt
                watched[idx].lastError = nil
            }
            watched[idx].autoJoin = autoJoin
            watched[idx].isMonitoring = !watched[idx].hasJoined && isMonitoring
            if !hasActiveMonitors { stopForegroundMonitor() }
            persistWatched()
            requestNotificationPermissionIfNeeded()
            return watched[idx]
        }

        let item = TFWatchedInvite(
            code: cleanCode,
            appName: (appName ?? probe?.appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            iconURL: iconURL ?? probe?.iconURL,
            sourceName: sourceName,
            availability: probe?.availability ?? .unknown,
            statusMessage: probe?.statusMessage,
            lastCheckedAt: probe?.checkedAt,
            autoJoin: autoJoin,
            isMonitoring: isMonitoring
        )
        watched.insert(item, at: 0)
        persistWatched()
        requestNotificationPermissionIfNeeded()
        return item
    }

    func removeWatch(code: String) {
        watched.removeAll { $0.code == code }
        persistWatched()
        if !hasActiveMonitors {
            stopForegroundMonitor()
        }
    }

    func removeJoinedWatches() {
        let before = watched.count
        watched.removeAll { $0.hasJoined }
        guard watched.count != before else { return }
        persistWatched()
        if !hasActiveMonitors {
            stopForegroundMonitor()
        }
    }

    func setAutoJoin(_ enabled: Bool, for code: String) {
        guard let idx = watched.firstIndex(where: { $0.code == code }) else { return }
        watched[idx].autoJoin = enabled
        persistWatched()
    }

    func setMonitoring(_ enabled: Bool, for code: String) {
        guard let idx = watched.firstIndex(where: { $0.code == code }) else { return }
        watched[idx].isMonitoring = enabled
        if enabled && (watched[idx].availability == .joined || watched[idx].availability == .alreadyJoined) {
            watched[idx].availability = .unknown
        }
        persistWatched()
        if enabled { requestNotificationPermissionIfNeeded() }
        if !hasActiveMonitors { stopForegroundMonitor() }
    }

    // MARK: - Link Resolution & Live Probe

    /// Accepts a TestFlight join URL, a bare 8-char code, OR an external page URL (e.g. `departures.to/apps/19988`).
    func resolveAndInspect(input: String) async throws -> TFInviteProbeResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolError.message(AppText.text("请输入 TestFlight 邀请链接或邀请码"))
        }

        let code: String
        if let direct = TFInviteLink.extractCode(from: trimmed) {
            code = direct
        } else if let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" {
            guard let resolved = try await TFInviteAPI.resolveJoinCode(fromPageURL: url) else {
                throw ToolError.message(AppText.text("未在该页面中找到 TestFlight 公开邀请链接"))
            }
            code = resolved
        } else {
            throw ToolError.message(AppText.text("无法识别该邀请链接或邀请码，请粘贴 testflight.apple.com/join/… 链接"))
        }

        return try await probeSingle(code: code, triggerAutoJoin: false)
    }

    func probeSingle(code: String, triggerAutoJoin: Bool = false) async throws -> TFInviteProbeResult {
        guard let cleanCode = TFInviteLink.extractCode(from: code) else {
            throw ToolError.message(AppText.text("无效的 TestFlight 邀请码"))
        }
        checkingCounts[cleanCode, default: 0] += 1
        checkingCodes.insert(cleanCode)
        defer {
            let remaining = (checkingCounts[cleanCode] ?? 1) - 1
            if remaining <= 0 {
                checkingCounts.removeValue(forKey: cleanCode)
                checkingCodes.remove(cleanCode)
            } else {
                checkingCounts[cleanCode] = remaining
            }
        }

        let result = try await TFInviteAPI.checkPublicLink(code: cleanCode) { line in
            TFLog.append(line)
        }
        try Task.checkCancellation()
        applyProbeResult(result)

        if result.availability == .rateLimited {
            consecutiveRateLimits += 1
            backoffNotice = AppText.text("Apple 暂时限制了公开页面访问频率，已自动延长检测间隔。")
        } else {
            consecutiveRateLimits = 0
            backoffNotice = nil
        }

        if triggerAutoJoin && result.availability == .open {
            await handleOpenSeatsDetected(code: cleanCode, probe: result)
        }
        return result
    }

    // MARK: - Authenticated Join

    func joinNow(code: String, appNameHint: String? = nil, saveToList: Bool = false,
                 iconURL: String? = nil) async -> TFInviteAcceptResult {
        guard let cleanCode = TFInviteLink.extractCode(from: code) else {
            return .invalid(message: AppText.text("无效的 TestFlight 邀请码"))
        }
        guard !joiningCodes.contains(cleanCode) else {
            return .failed(status: nil, message: AppText.text("正在处理加入请求，请稍候"))
        }
        joiningCodes.insert(cleanCode)
        defer { joiningCodes.remove(cleanCode) }

        let result = await TFHomeModel.shared.acceptInvite(code: cleanCode)
        // A direct join may have no watch yet. Create it before recording success,
        // never overwrite the final status with the older public probe.
        if saveToList, !watched.contains(where: { $0.code == cleanCode }) {
            switch result {
            case .joined, .alreadyJoined:
                watched.insert(TFWatchedInvite(code: cleanCode, appName: appNameHint ?? cleanCode,
                    iconURL: iconURL, autoJoin: false, isMonitoring: false), at: 0)
            default: break
            }
        }
        applyAcceptResult(result, code: cleanCode, appNameHint: appNameHint)
        return result
    }

    private func handleOpenSeatsDetected(code: String, probe: TFInviteProbeResult) async {
        guard let item = watched.first(where: { $0.code == code && $0.shouldCheck }) else { return }
        let displayName = probe.appName ?? item.displayName

        if item.autoJoin && TFHomeModel.shared.activeSession != nil {
            let outcome = await joinNow(code: code, appNameHint: displayName)
            switch outcome {
            case .joined(let name), .alreadyJoined(let name):
                let finalName = name ?? displayName
                sendNotification(
                    id: "tf-joined-\(code)",
                    title: AppText.text("已自动加入 TestFlight 测试"),
                    body: AppText.text("「\(finalName)」出现空位并已自动接受邀请，可直接在 TestFlight 列表中查看。")
                )
                return
            case .full, .closed:
                return
            case .sessionExpired:
                sendOpenNotificationIfNeeded(
                    code: code,
                    title: AppText.text("TestFlight 出现空位"),
                    body: AppText.text("「\(displayName)」目前有名额，但 TestFlight 会话已过期，请打开 iPadn 重新验证后加入。")
                )
                return
            case .invalid, .failed:
                sendOpenNotificationIfNeeded(
                    code: code,
                    title: AppText.text("TestFlight 出现空位"),
                    body: AppText.text("「\(displayName)」目前有名额，自动加入未成功，点此手动加入或在 TestFlight 中打开。")
                )
                return
            }
        } else {
            sendOpenNotificationIfNeeded(
                code: code,
                title: AppText.text("TestFlight 出现空位"),
                body: AppText.text("「\(displayName)」目前可接受测试邀请，点此前往加入。")
            )
        }
    }

    private func applyProbeResult(_ result: TFInviteProbeResult) {
        guard let idx = watched.firstIndex(where: { $0.code == result.code }) else { return }
        guard !watched[idx].hasJoined else { return }
        if let name = result.appName, !name.isEmpty { watched[idx].appName = name }
        if let icon = result.iconURL, !icon.isEmpty { watched[idx].iconURL = icon }
        watched[idx].availability = result.availability
        watched[idx].statusMessage = result.statusMessage
        watched[idx].lastCheckedAt = result.checkedAt
        watched[idx].lastError = nil
        persistWatched()
    }

    private func applyAcceptResult(_ result: TFInviteAcceptResult, code: String, appNameHint: String?) {
        guard let idx = watched.firstIndex(where: { $0.code == code }) else { return }
        let now = Date()
        watched[idx].lastCheckedAt = now
        switch result {
        case .joined(let name):
            if let name, !name.isEmpty { watched[idx].appName = name }
            else if let appNameHint, watched[idx].appName.isEmpty { watched[idx].appName = appNameHint }
            watched[idx].availability = .joined
            watched[idx].isMonitoring = false
            watched[idx].joinedAt = now
            watched[idx].lastError = nil
        case .alreadyJoined(let name):
            if let name, !name.isEmpty { watched[idx].appName = name }
            else if let appNameHint, watched[idx].appName.isEmpty { watched[idx].appName = appNameHint }
            watched[idx].availability = .alreadyJoined
            watched[idx].isMonitoring = false
            watched[idx].joinedAt = watched[idx].joinedAt ?? now
            watched[idx].lastError = nil
        case .full(let msg):
            watched[idx].availability = .full
            watched[idx].statusMessage = msg
            watched[idx].lastError = nil
        case .closed(let msg):
            watched[idx].availability = .closed
            watched[idx].statusMessage = msg
            watched[idx].lastError = nil
        case .invalid(let msg):
            watched[idx].availability = .invalid
            watched[idx].statusMessage = msg
            watched[idx].isMonitoring = false
            watched[idx].lastError = msg
        case .sessionExpired:
            watched[idx].lastError = AppText.text("TestFlight 会话已过期，请重新验证后再试")
        case .failed(_, let msg):
            watched[idx].lastError = msg
        }
        persistWatched()
        if !hasActiveMonitors { stopForegroundMonitor() }
    }

    // MARK: - Foreground & Background Polling

    func setHubVisible(_ visible: Bool) {
        monitorVisibleCount = max(0, monitorVisibleCount + (visible ? 1 : -1))
        syncIdleTimer()
    }

    func startForegroundMonitor() {
        guard hasActiveMonitors else { return }
        requestNotificationPermissionIfNeeded()
        isForegroundMonitoring = true
        syncIdleTimer()
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.isForegroundMonitoring {
                await self.checkAllActive(background: false)
                guard !Task.isCancelled, self.isForegroundMonitoring, self.hasActiveMonitors else { break }
                let base = Double(self.pollIntervalSeconds)
                let backoffMultiplier = pow(2.0, Double(min(self.consecutiveRateLimits, 4)))
                let jitter = Double.random(in: 0.90...1.15)
                let sleepSeconds = max(15.0, min(base * backoffMultiplier * jitter, 900.0))
                try? await Task.sleep(nanoseconds: UInt64(sleepSeconds * 1_000_000_000))
            }
            // A stopped task must not clear the state of a newer run.
            if let self, !Task.isCancelled {
                self.isForegroundMonitoring = false
                self.syncIdleTimer()
            }
        }
    }

    func stopForegroundMonitor() {
        isForegroundMonitoring = false
        monitorTask?.cancel()
        monitorTask = nil
        syncIdleTimer()
    }

    func checkAllActive(background: Bool) async {
        guard !isCheckingAll else { return }
        let sortedTargets = watched
            .filter(\.shouldCheck)
            .sorted {
                ($0.lastCheckedAt ?? .distantPast).timeIntervalSinceReferenceDate
                    < ($1.lastCheckedAt ?? .distantPast).timeIntervalSinceReferenceDate
            }
            .map(\.code)
        guard !sortedTargets.isEmpty else { return }

        isCheckingAll = true
        defer {
            isCheckingAll = false
            lastMonitorTick = Date()
        }

        // Background tasks have ~25s budget; cap per-pass items politely (oldest-checked first).
        let batch = background ? Array(sortedTargets.prefix(8)) : sortedTargets
        for (offset, code) in batch.enumerated() {
            if Task.isCancelled { break }
            if offset > 0 {
                // Polite spacing between links so we never burst Apple.
                try? await Task.sleep(nanoseconds: background ? 600_000_000 : 1_500_000_000)
                if Task.isCancelled { break }
            }
            do {
                guard watched.contains(where: { $0.code == code && $0.shouldCheck }) else { continue }
                let probe = try await probeSingle(code: code, triggerAutoJoin: true)
                if probe.availability == .rateLimited {
                    break
                }
            } catch {
                guard !Task.isCancelled else { break }
                if let idx = watched.firstIndex(where: { $0.code == code && $0.shouldCheck }) {
                    watched[idx].lastError = error.localizedDescription
                    watched[idx].lastCheckedAt = Date()
                    persistWatched()
                }
            }
        }
    }

    private func syncIdleTimer() {
        #if canImport(UIKit)
        if isForegroundMonitoring && keepScreenAwake && monitorVisibleCount > 0 {
            IdleTimerCoordinator.acquire(token: "tf.invite.monitor")
        } else {
            IdleTimerCoordinator.release(token: "tf.invite.monitor")
        }
        #endif
    }

    // MARK: - TF Public Sources Management

    @discardableResult
    func addSource(url rawURL: String, customName: String? = nil) async throws -> TFSourceFeed {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw ToolError.message(AppText.text("请输入有效的 https:// 公开源网址"))
        }

        if let existing = sources.first(where: { $0.url.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            try await refreshSource(existing.id)
            return sources.first(where: { $0.id == existing.id }) ?? existing
        }

        let initialName = (customName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var feed = TFSourceFeed(
            name: initialName.isEmpty ? host : initialName,
            url: trimmed
        )
        sources.insert(feed, at: 0)
        persistSources()

        do {
            try await refreshSource(feed.id)
            if let updated = sources.first(where: { $0.id == feed.id }) { feed = updated }
            return feed
        } catch {
            // Keep the source only if user wants to retry? Better remove failed brand-new bad URL so list stays clean.
            removeSource(feed.id)
            throw error
        }
    }

    func removeSource(_ id: UUID) {
        sources.removeAll { $0.id == id }
        sourceItems.removeValue(forKey: id)
        persistQueue.async {
            try? FileManager.default.removeItem(at: Self.sourceCacheURL(for: id))
        }
        persistSources()
    }

    func refreshSource(_ id: UUID) async throws {
        guard let idx = sources.firstIndex(where: { $0.id == id }),
              let url = URL(string: sources[idx].url) else { return }
        guard loadingSourceIDs.insert(id).inserted else { return }
        defer { loadingSourceIDs.remove(id) }

        let headers = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            "Accept-Language": "en-US,en;q=0.9",
        ]

        do {
            let (data, response) = try await TFInviteAPI.fetchPublicData(
                url: url,
                pinTestFlightHost: false,
                maxBytes: 4 * 1024 * 1024,
                timeout: 25,
                headers: headers
            )
            guard (200..<300).contains(response.statusCode) else {
                throw ToolError.message(AppText.text("公开源返回异常状态码（\(response.statusCode)）"))
            }
            let parsed = await Task.detached(priority: .userInitiated) {
                TFSourceParser.parse(data: data, sourceURL: url)
            }.value

            guard !parsed.items.isEmpty else {
                throw ToolError.message(AppText.text("未能从该网址解析到 TestFlight 应用链接"))
            }

            guard let currentIdx = sources.firstIndex(where: { $0.id == id }) else { return }
            if let parsedTitle = parsed.title, !parsedTitle.isEmpty,
               sources[currentIdx].name == (url.host ?? sources[currentIdx].url) {
                sources[currentIdx].name = parsedTitle
            }
            sources[currentIdx].lastFetchedAt = Date()
            sources[currentIdx].itemCount = parsed.items.count
            sources[currentIdx].lastError = nil
            sourceItems[id] = parsed.items
            saveCachedItems(parsed.items, for: id)
            persistSources()
        } catch {
            if let currentIdx = sources.firstIndex(where: { $0.id == id }) {
                sources[currentIdx].lastError = error.localizedDescription
                persistSources()
            }
            throw error
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermissionIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    private func sendOpenNotificationIfNeeded(code: String, title: String, body: String) {
        let now = Date()
        if let idx = watched.firstIndex(where: { $0.code == code }) {
            if let last = watched[idx].lastNotifiedOpenAt,
               now.timeIntervalSince(last) < 15 * 60 {
                return
            }
            watched[idx].lastNotifiedOpenAt = now
            persistWatched()
        }
        sendNotification(id: "tf-open-\(code)", title: title, body: body)
    }

    private func sendNotification(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        WebhookNotificationService.dispatch(
            event: .testFlight,
            title: title,
            body: body,
            settings: AppContainer.shared.settings
        )
    }

    // MARK: - Persistence

    private func persistWatched() {
        guard !watchedLoadFailed else { return }
        let snapshot = watched
        persistQueue.async {
            try? LocalResources.save(snapshot, filename: Self.watchedFilename)
        }
        WidgetSnapshotBridge.shared.scheduleSync(reloadCommandCenter: false, reloadTFRadar: true)
    }

    private func persistSources() {
        guard !sourcesLoadFailed else { return }
        let snapshot = sources
        persistQueue.async {
            try? LocalResources.save(snapshot, filename: Self.sourcesFilename)
        }
    }

    nonisolated private static func sourceCacheURL(for id: UUID) -> URL {
        let dir = LocalResources.support.appendingPathComponent(Self.sourceCacheDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id.uuidString).json")
    }

    nonisolated private static func loadCachedItemsSync(for id: UUID) -> [TFSourceItem]? {
        let url = sourceCacheURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([TFSourceItem].self, from: data)
    }

    private func saveCachedItems(_ items: [TFSourceItem], for id: UUID) {
        let snapshot = items
        let sourceTitle = sources.first(where: { $0.id == id })?.name ?? "TestFlight"
        let discovery = items.compactMap { item -> WidgetSharedSnapshot.TFDiscoveryItem? in
            guard let code = item.code, !code.isEmpty else { return nil }
            return WidgetSharedSnapshot.TFDiscoveryItem(
                code: code,
                name: item.name,
                sourceName: sourceTitle,
                statusHint: item.statusHint
            )
        }
        if !discovery.isEmpty {
            WidgetSnapshotBridge.shared.updateTestFlightDiscovery(discovery)
        }
        persistQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: Self.sourceCacheURL(for: id), options: .atomic)
        }
    }
}

/// Bridge called by `UpdateCheckScheduler` & `iPadnApp` without exposing `TestFlightKit` types.
enum TFInviteBackgroundRunner {
    @MainActor static var hasActiveMonitors: Bool {
        TFInviteManager.shared.hasActiveMonitors
    }

    @MainActor static func runBackgroundCheck() async {
        await TFInviteManager.shared.checkAllActive(background: true)
    }

    @MainActor static func handleSceneBackground() {
        TFInviteManager.shared.stopForegroundMonitor()
    }
}

/// Persisted TestFlight app update subscription (keyed by TestFlight appID).
struct TFWatchedAppUpdate: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var accountDsid: String
    var appName: String
    var lastSeenBuildID: String
    var lastSeenShortVersion: String
    var lastSeenBuildVersion: String
    var lastNotifiedBuildID: String?
    var platformBuildIDs: [String: String]? = nil
    var addedAt: Date
    var lastCheckedAt: Date?

    var effectiveBuildToken: String {
        if !lastSeenBuildID.isEmpty { return lastSeenBuildID }
        if !lastSeenBuildVersion.isEmpty { return "\(lastSeenShortVersion)#\(lastSeenBuildVersion)" }
        return lastSeenShortVersion
    }
}

/// Watches user-selected TestFlight apps for newer builds using ONLY locally cached
/// `TFSession` credentials. Expired sessions are skipped silently and never trigger 2FA.
@MainActor
final class TFAppUpdateMonitor: ObservableObject {
    static let shared = TFAppUpdateMonitor()

    @Published private(set) var watched: [TFWatchedAppUpdate] = []
    private static let filename = "tf-watched-updates.json"
    private var checking = false
    private var loadFailed = false

    private init() {
        do {
            if let saved = try LocalResources.loadChecked([TFWatchedAppUpdate].self, filename: Self.filename) {
                watched = saved
            }
        } catch {
            watched = []
            loadFailed = true
        }
    }

    var hasWatchedApps: Bool { !watched.isEmpty }

    func isWatched(_ appID: String) -> Bool {
        watched.contains { $0.id == appID }
    }

    @discardableResult
    func toggleWatch(
        appID: String,
        appName: String,
        accountDsid: String,
        shortVersion: String,
        buildVersion: String,
        buildID: String
    ) -> Bool {
        if let idx = watched.firstIndex(where: { $0.id == appID }) {
            watched.remove(at: idx)
            persist()
            return false
        }
        let item = TFWatchedAppUpdate(
            id: appID,
            accountDsid: accountDsid,
            appName: appName,
            lastSeenBuildID: buildID,
            lastSeenShortVersion: shortVersion,
            lastSeenBuildVersion: buildVersion,
            lastNotifiedBuildID: nil,
            addedAt: Date(),
            lastCheckedAt: Date()
        )
        watched.insert(item, at: 0)
        persist()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        return true
    }

    private static func isNewerBuildToken(_ incoming: String, than previous: String) -> Bool {
        guard !previous.isEmpty, incoming != previous else { return false }
        if let newNum = Int64(incoming), let oldNum = Int64(previous) {
            return newNum > oldNum
        }
        return true
    }

    func recordObservedDetail(_ detail: TFAppDetail, notifyIfNewer: Bool) {
        guard let idx = watched.firstIndex(where: { $0.id == detail.appID }) else { return }
        let builds = detail.downloadablePlatformBuilds
        let primary = builds.first
        let buildID = primary?.buildID ?? detail.buildID
        let shortVersion = primary?.shortVersion ?? detail.shortVersion
        let buildVersion = primary?.buildVersion ?? detail.buildVersion
        let incomingToken = !buildID.isEmpty ? buildID : (!buildVersion.isEmpty ? "\(shortVersion)#\(buildVersion)" : shortVersion)
        let previousToken = watched[idx].effectiveBuildToken
        let name = detail.name.isEmpty ? watched[idx].appName : detail.name

        watched[idx].appName = name
        watched[idx].lastCheckedAt = Date()

        var perPlatform = watched[idx].platformBuildIDs ?? [:]
        var anyPlatformUpgraded = false
        var notifyShort = shortVersion
        var notifyBuild = buildVersion
        var notifyToken = incomingToken
        for pb in builds where !pb.buildID.isEmpty {
            let pKey = pb.platform.lowercased()
            if let old = perPlatform[pKey] {
                if Self.isNewerBuildToken(pb.buildID, than: old) {
                    perPlatform[pKey] = pb.buildID
                    anyPlatformUpgraded = true
                    notifyShort = pb.shortVersion
                    notifyBuild = pb.buildVersion
                    notifyToken = pb.buildID
                }
            } else {
                perPlatform[pKey] = pb.buildID
            }
        }
        if !perPlatform.isEmpty {
            watched[idx].platformBuildIDs = perPlatform
        }

        guard !incomingToken.isEmpty else {
            persist()
            return
        }

        let primaryUpgraded = Self.isNewerBuildToken(incomingToken, than: previousToken)
        let upgraded = anyPlatformUpgraded || (watched[idx].platformBuildIDs == nil && primaryUpgraded)
        let alreadyNotified = watched[idx].lastNotifiedBuildID == notifyToken

        if primaryUpgraded || previousToken.isEmpty {
            watched[idx].lastSeenBuildID = buildID
            watched[idx].lastSeenShortVersion = shortVersion
            watched[idx].lastSeenBuildVersion = buildVersion
        }

        if notifyIfNewer && upgraded && !alreadyNotified {
            watched[idx].lastNotifiedBuildID = notifyToken
            persist()
            sendUpdateNotification(appID: detail.appID, appName: name, shortVersion: notifyShort, buildVersion: notifyBuild, token: notifyToken)
        } else {
            persist()
        }
        checkBuildExpiryAlert(detail: detail, appName: name, buildToken: incomingToken)
    }

    private func checkBuildExpiryAlert(detail: TFAppDetail, appName: String, buildToken: String) {
        let settings = AppContainer.shared.settings
        guard settings.tfExpiryNotifications else { return }
        guard let days = detail.daysRemaining(), days > 0, days <= 7 else { return }
        let bucket = days <= 3 ? "3d" : "7d"
        let key = "storage_tfExpiryNotified"
        let dedupKey = "\(detail.appID)|\(buildToken)|\(bucket)"
        var notified = LocalResources.defaults.array(forKey: key) as? [String] ?? []
        guard !notified.contains(dedupKey) else { return }
        notified.append(dedupKey)
        if notified.count > 120 { notified.removeFirst(notified.count - 120) }
        LocalResources.defaults.set(notified, forKey: key)

        let title = AppText.text("TestFlight 测试版即将过期")
        let body = AppText.text("\(appName) 当前测试版本仅剩 \(days) 天到期，请及时更新或备份数据。")
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "tf-expiry-\(detail.appID)-\(bucket)", content: content, trigger: nil)
        )
        WebhookNotificationService.dispatch(
            event: .testFlight,
            title: title,
            body: body,
            settings: settings
        )
    }

    /// Background/foreground silent update check. Uses ONLY local cached `TFSession`;
    /// expired or missing sessions are skipped silently without ever triggering 2FA.
    func checkWatchedAppsInBackground() async {
        guard !checking, !watched.isEmpty else { return }
        checking = true
        defer { checking = false }

        let targets = Array(watched.sorted {
            ($0.lastCheckedAt ?? .distantPast).timeIntervalSinceReferenceDate
                < ($1.lastCheckedAt ?? .distantPast).timeIntervalSinceReferenceDate
        }.prefix(8))
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        let silentLog: @Sendable (String) -> Void = { line in TFLog.append("[tf-update] " + line) }

        for item in targets {
            if Task.isCancelled { break }
            let session: TFSession?
            if let live = TFHomeModel.shared.activeSession,
               item.accountDsid.isEmpty || live.dsid == item.accountDsid {
                session = live
            } else if !item.accountDsid.isEmpty,
                      let stored = TFSessionStore.load(dsid: item.accountDsid) {
                session = stored.tfSession
            } else {
                session = nil
            }
            guard let session else { continue }
            // Never reuse HTTPCookieStorage.shared across accounts in background multi-account loops.
            let isolatedCookies: HTTPCookieStorage
            if let isolated = AccountScope.isolatedCookieStorage(for: session.dsid) {
                isolatedCookies = isolated
            } else if TFHomeModel.shared.activeSession?.dsid == session.dsid {
                isolatedCookies = .shared
            } else {
                continue
            }
            if let fresh = await TFAPI.appDetailV3(
                appID: item.id,
                fallbackName: item.appName,
                fallbackDeveloper: nil,
                isPhone: isPhone,
                session: session,
                cookieStorage: isolatedCookies,
                log: silentLog
            ) {
                TFSessionStore.saveDetail(fresh)
                recordObservedDetail(fresh, notifyIfNewer: true)
            }
        }
    }

    private func sendUpdateNotification(appID: String, appName: String, shortVersion: String, buildVersion: String, token: String) {
        let content = UNMutableNotificationContent()
        content.title = AppText.text("TestFlight 有新版本")
        let versionLabel: String
        if !shortVersion.isEmpty && !buildVersion.isEmpty {
            versionLabel = "v\(shortVersion) (\(buildVersion))"
        } else if !shortVersion.isEmpty {
            versionLabel = "v\(shortVersion)"
        } else if !buildVersion.isEmpty {
            versionLabel = "Build \(buildVersion)"
        } else {
            versionLabel = AppText.text("新测试版本")
        }
        content.body = AppText.text("\(appName) 已更新至 \(versionLabel)")
        content.sound = .default
        let request = UNNotificationRequest(identifier: "tf-app-update-\(appID)-\(token)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
        WebhookNotificationService.dispatch(
            event: .testFlight,
            title: content.title,
            body: content.body,
            settings: AppContainer.shared.settings
        )
    }

    private func persist() {
        guard !loadFailed else { return }
        try? LocalResources.save(watched, filename: Self.filename)
    }
}

/// Bridge called by `UpdateCheckScheduler` & `iPadnApp` without exposing `TestFlightKit` types.
enum TFUpdateBackgroundRunner {
    @MainActor static var hasWatchedApps: Bool {
        TFAppUpdateMonitor.shared.hasWatchedApps
    }

    @MainActor static func runBackgroundCheck() async {
        await TFAppUpdateMonitor.shared.checkWatchedAppsInBackground()
    }
}

#else

enum TFInviteBackgroundRunner {
    @MainActor static var hasActiveMonitors: Bool { false }
    @MainActor static func runBackgroundCheck() async {}
    @MainActor static func handleSceneBackground() {}
}

enum TFUpdateBackgroundRunner {
    @MainActor static var hasWatchedApps: Bool { false }
    @MainActor static func runBackgroundCheck() async {}
}

#endif
