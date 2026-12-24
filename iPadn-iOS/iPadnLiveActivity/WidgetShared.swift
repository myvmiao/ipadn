import Darwin
import Foundation
import ImageIO
import Network
import NetworkExtension
import Security
import UIKit
#if canImport(TestFlightKit)
import TestFlightKit
#endif

// MARK: - Mirrored Snapshot Schema (matches main app WidgetSnapshotBridge.swift)

struct WidgetSharedSnapshot: Codable, Equatable {
    static let currentVersion = 1

    struct ActiveDownload: Codable, Equatable {
        var name: String
        var fraction: Double
        var paused: Bool
        var activeCount: Int
    }

    struct UpdatableItem: Codable, Equatable, Identifiable {
        var id: String { "\(isTestFlight ? "tf:" : "as:")\(appID)" }
        var appID: String
        var name: String
        var oldVersion: String
        var newVersion: String
        var country: String
        var isTestFlight: Bool
        var iconKey: String?
    }

    struct TFWatchedItem: Codable, Equatable, Identifiable {
        var id: String { code }
        var code: String
        var name: String
        var state: String
        var lastCheckedAt: Date?
        var iconKey: String?
    }

    struct TFDiscoveryItem: Codable, Equatable, Identifiable {
        var id: String { code }
        var code: String
        var name: String
        var sourceName: String
        var statusHint: String?
    }

    struct WatchItem: Codable, Equatable, Identifiable {
        var id: String { "\(appID)|\(country)" }
        var appID: String
        var name: String
        var country: String
        var version: String
        var price: Double?
        var priceText: String
        var currency: String
        var previousPrice: Double?
        var previousPriceText: String?
        var targetPrice: Double?
        var isPriceDrop: Bool
        var isFreeNow: Bool
        var isTargetHit: Bool
        var isDelisted: Bool
        var changeSummary: String?
        var historyPrices: [Double]
        var checkedAt: Date?
        var iconKey: String?
    }

    struct ChartEntry: Codable, Equatable, Identifiable {
        var id: String { "\(country)|\(rank)|\(appID)" }
        var rank: Int
        var appID: String
        var name: String
        var category: String
        var priceText: String
        var country: String
        var iconKey: String?
    }

    struct Preferences: Codable, Equatable {
        var commandSmallMode: String = "smart"
        var commandCircularMode: String = "updates"
        var visualTheme: String = "system"
        var tfCustomCodes: String = ""
    }

    var schemaVersion: Int = Self.currentVersion
    var updatedAt: Date = Date()
    var privacyMode: Bool = false
    var preferences: Preferences? = nil

    var loopbackSupported: Bool = false
    var loopbackConnected: Bool = false
    var loopbackExternal: Bool = false
    var loopbackPort: Int? = nil
    var loopbackBootTime: Int64? = nil
    var isCellularOnly: Bool = false
    var pairingReady: Bool = false
    var activeDownload: ActiveDownload?
    var completedPackageCount: Int = 0
    var updatableItems: [UpdatableItem] = []

    var tfWatches: [TFWatchedItem] = []
    var tfDiscovery: [TFDiscoveryItem] = []
    var tfDirectJoinReady: Bool? = nil

    var watchCountry: String? = nil
    var watchItems: [WatchItem]? = nil
    var freeChart: [ChartEntry]? = nil
    var paidChart: [ChartEntry]? = nil
}

// MARK: - Runtime Dynamic App Group & Capability Resolver (Zero Hardcoded Group IDs)

enum WidgetCapability {
    private static let embeddedEntitlements: [String: Any] = {
        guard let execURL = Bundle.main.executableURL,
              let xml = extractEmbeddedEntitlementsXML(from: execURL),
              let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil),
              let dict = plist as? [String: Any] else {
            return [:]
        }
        return dict
    }()

    private static let profileEntitlements: [String: Any] = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let start = raw.range(of: Data("<?xml".utf8)),
              let end = raw.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound,
              let plist = try? PropertyListSerialization.propertyList(
                from: raw.subdata(in: start.lowerBound..<end.upperBound),
                format: nil
              ),
              let dict = plist as? [String: Any],
              let ent = dict["Entitlements"] as? [String: Any] else {
            return [:]
        }
        return ent
    }()

    /// Dynamically resolved writable App Group directory (`<AppGroup>/WidgetSnapshot/v1`),
    /// or `nil` when the signing profile grants no shared container.
    static let sharedSnapshotDirectory: URL? = {
        var candidates: [String] = []
        if let binary = embeddedEntitlements["com.apple.security.application-groups"] as? [String] {
            candidates.append(contentsOf: binary)
        }
        if let profile = profileEntitlements["com.apple.security.application-groups"] as? [String] {
            candidates.append(contentsOf: profile)
        }
        if let alt = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            candidates.append(contentsOf: alt)
        }
        let repaired = candidates.compactMap(deduplicatedTeamIDSuffix(from:))
        candidates.append(contentsOf: repaired)

        var seen = Set<String>()
        let unique = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        let fm = FileManager.default
        for identifier in unique {
            guard let base = fm.containerURL(forSecurityApplicationGroupIdentifier: identifier) else { continue }
            let dir = base
                .appendingPathComponent("WidgetSnapshot", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                continue
            }
        }
        return nil
    }()

    static var hasSharedContainer: Bool { sharedSnapshotDirectory != nil }

    /// Whether this widget extension itself carries `packet-tunnel-provider` entitlement
    /// so interactive intents can toggle the built-in 10.7.0.1 loopback in place.
    static let supportsDirectLoopbackControl: Bool = {
        let keys = [
            embeddedEntitlements["com.apple.developer.networking.networkextension"] as? [String],
            profileEntitlements["com.apple.developer.networking.networkextension"] as? [String],
        ]
        for list in keys {
            if let values = list, values.contains("packet-tunnel-provider") {
                return true
            }
        }
        return false
    }()

    private static func deduplicatedTeamIDSuffix(from identifier: String) -> String? {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return nil }
        let last = String(parts[parts.count - 1])
        let prev = String(parts[parts.count - 2])
        guard last == prev, last.count == 10,
              last.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            return nil
        }
        return parts.dropLast().joined(separator: ".")
    }

    /// Reads `CSMAGIC_EMBEDDED_ENTITLEMENTS` (0xFADE7171) from the running Mach-O binary.
    private static func extractEmbeddedEntitlementsXML(from url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        func readBytes(at offset: UInt64, count: Int) -> Data? {
            guard count > 0, count <= 2 * 1024 * 1024 else { return nil }
            do {
                try handle.seek(toOffset: offset)
                let data = try handle.read(upToCount: count)
                guard let data, data.count == count else { return nil }
                return data
            } catch {
                return nil
            }
        }

        func readU32LE(_ d: Data, _ o: Int) -> UInt32 {
            UInt32(d[o]) | (UInt32(d[o + 1]) << 8) | (UInt32(d[o + 2]) << 16) | (UInt32(d[o + 3]) << 24)
        }
        func readU32BE(_ d: Data, _ o: Int) -> UInt32 {
            (UInt32(d[o]) << 24) | (UInt32(d[o + 1]) << 16) | (UInt32(d[o + 2]) << 8) | UInt32(d[o + 3])
        }

        guard let header = readBytes(at: 0, count: 32) else { return nil }
        let magicLE = readU32LE(header, 0)
        guard magicLE == 0xFEEDFACF else { return nil } // MH_MAGIC_64 (arm64 iOS binary)
        let ncmds = Int(readU32LE(header, 16))
        let sizeofcmds = Int(readU32LE(header, 20))
        guard ncmds > 0, ncmds < 4096, sizeofcmds > 0, sizeofcmds <= 2 * 1024 * 1024 else { return nil }
        guard let cmds = readBytes(at: 32, count: sizeofcmds) else { return nil }

        var cursor = 0
        var sigOffset: UInt64 = 0
        var sigSize = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= cmds.count else { break }
            let cmd = readU32LE(cmds, cursor)
            let size = Int(readU32LE(cmds, cursor + 4))
            guard size >= 8, cursor + size <= cmds.count else { break }
            if cmd == 0x1D, size >= 16 { // LC_CODE_SIGNATURE
                sigOffset = UInt64(readU32LE(cmds, cursor + 8))
                sigSize = Int(readU32LE(cmds, cursor + 12))
                break
            }
            cursor += size
        }
        guard sigOffset > 0, sigSize >= 12, sigSize <= 2 * 1024 * 1024,
              let sig = readBytes(at: sigOffset, count: sigSize) else { return nil }
        guard readU32BE(sig, 0) == 0xFADE0CC0 else { return nil } // CSMAGIC_EMBEDDED_SIGNATURE
        let count = Int(readU32BE(sig, 8))
        guard count > 0, count < 64, 12 + count * 8 <= sig.count else { return nil }
        for i in 0..<count {
            let entryOffset = 12 + i * 8
            let blobOffset = Int(readU32BE(sig, entryOffset + 4))
            guard blobOffset >= 0, blobOffset + 8 <= sig.count else { continue }
            let blobMagic = readU32BE(sig, blobOffset)
            let blobLength = Int(readU32BE(sig, blobOffset + 4))
            if blobMagic == 0xFADE7171, blobLength > 8, blobOffset + blobLength <= sig.count {
                return sig.subdata(in: (blobOffset + 8)..<(blobOffset + blobLength))
            }
        }
        return nil
    }
}

// MARK: - Dual-Mode Data Store (Shared Snapshot + Independent Widget Cache)

enum WidgetDataStore {
    private static let defaults = UserDefaults.standard
    private static let tfPageKey = "widget.tf.page"
    private static let tfIndependentCacheKey = "widget.tf.independentCache.v1"
    private static let loopbackOverrideKey = "widget.loopback.override.v1"
    private static let loopbackOverrideTimeKey = "widget.loopback.overrideTime.v1"
    private static let externalLoopbackKey = "widget.loopback.external.v1"
    private static let externalLoopbackTimeKey = "widget.loopback.externalTime.v1"
    private static let externalLoopbackPortKey = "widget.loopback.externalPort.v1"
    private static let externalLoopbackBootKey = "widget.loopback.externalBoot.v1"
    private static let commandRefreshedAtKey = "widget.command.refreshedAt.v1"
    private static let tfRefreshedAtKey = "widget.tf.refreshedAt.v1"
    private static let watchPageKey = "widget.watch.page"
    private static let watchRefreshedAtKey = "widget.watch.refreshedAt.v1"
    private static let watchLocalCacheKey = "widget.watch.localCache.v1"
    private static let chartKindKey = "widget.charts.kind.v1"
    private static let chartRefreshedAtKey = "widget.charts.refreshedAt.v1"
    private static let chartFreeCacheKey = "widget.charts.freeCache.v1"
    private static let chartPaidCacheKey = "widget.charts.paidCache.v1"

    static func loadSnapshot() -> WidgetSharedSnapshot? {
        guard let dir = WidgetCapability.sharedSnapshotDirectory else { return nil }
        let file = dir.appendingPathComponent("snapshot.json")
        guard let data = try? Data(contentsOf: file), data.count <= 512 * 1024 else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSharedSnapshot.self, from: data)
    }

    static func loadIcon(key: String?) -> UIImage? {
        guard let key, !key.isEmpty else { return nil }
        let safe = safeKey(key)
        if let dir = WidgetCapability.sharedSnapshotDirectory {
            let sharedFile = dir.appendingPathComponent("icons", isDirectory: true).appendingPathComponent("\(safe).png")
            if let img = loadBoundedImage(at: sharedFile) { return img }
        }
        let localFile = localIconsDirectory().appendingPathComponent("\(safe).png")
        return loadBoundedImage(at: localFile)
    }

    static func saveLocalIcon(_ data: Data, forKey key: String) {
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              let png = UIImage(cgImage: cg).pngData() else { return }
        let dir = localIconsDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("\(safeKey(key)).png")
        try? png.write(to: target, options: .atomic)
    }

    private static func localIconsDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("WidgetIcons", isDirectory: true)
    }

    private static func loadBoundedImage(at url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url), data.count <= 256 * 1024 else { return nil }
        return UIImage(data: data)
    }

    static func safeKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "icon" : String(s.prefix(48))
    }

    // MARK: Pagination & Local Overrides

    static var tfRadarPage: Int {
        get { max(0, defaults.integer(forKey: tfPageKey)) }
        set { defaults.set(max(0, newValue), forKey: tfPageKey) }
    }

    static func loadIndependentTFWatches() -> [WidgetSharedSnapshot.TFWatchedItem] {
        guard let data = defaults.data(forKey: tfIndependentCacheKey) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WidgetSharedSnapshot.TFWatchedItem].self, from: data)) ?? []
    }

    static func saveIndependentTFWatches(_ items: [WidgetSharedSnapshot.TFWatchedItem]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            defaults.set(data, forKey: tfIndependentCacheKey)
        }
    }

    static func saveRecentLoopbackState(_ connected: Bool) {
        defaults.set(connected, forKey: loopbackOverrideKey)
        defaults.set(Date().timeIntervalSinceReferenceDate, forKey: loopbackOverrideTimeKey)
    }

    /// Returns a brief local built-in loopback override (within 6s) while the VPN handoff settles.
    static func recentLoopbackOverride() -> Bool? {
        let ts = defaults.double(forKey: loopbackOverrideTimeKey)
        guard ts > 0, Date().timeIntervalSinceReferenceDate - ts < 6 else { return nil }
        return defaults.bool(forKey: loopbackOverrideKey)
    }

    static func saveRecentExternalLoopbackState(_ reachable: Bool, verifiedPort: UInt16? = nil, bootTime: Int64? = nil) {
        defaults.set(reachable, forKey: externalLoopbackKey)
        defaults.set(Date().timeIntervalSinceReferenceDate, forKey: externalLoopbackTimeKey)
        if let verifiedPort, verifiedPort > 0, let bootTime {
            defaults.set(Int(verifiedPort), forKey: externalLoopbackPortKey)
            defaults.set(bootTime, forKey: externalLoopbackBootKey)
        }
    }

    static func clearRecentExternalLoopbackOverride() {
        defaults.removeObject(forKey: externalLoopbackTimeKey)
    }

    /// Returns a fresh external 10.7.0.1 probe result (within 10s) so back-to-back intent + timeline reloads don't double-probe.
    static func recentExternalLoopbackOverride() -> Bool? {
        let ts = defaults.double(forKey: externalLoopbackTimeKey)
        guard ts > 0, Date().timeIntervalSinceReferenceDate - ts < 10 else { return nil }
        return defaults.bool(forKey: externalLoopbackKey)
    }

    static func cachedWidgetVerifiedPort(currentBootTime: Int64?) -> UInt16? {
        let stored = defaults.integer(forKey: externalLoopbackPortKey)
        guard stored > 0, stored <= Int(UInt16.max),
              let currentBootTime,
              let savedBoot = defaults.object(forKey: externalLoopbackBootKey) as? Int64,
              abs(currentBootTime - savedBoot) <= 3 else {
            return nil
        }
        return UInt16(stored)
    }

    static func saveCommandRefreshedAt(_ date: Date) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: commandRefreshedAtKey)
    }

    static func commandRefreshedAt() -> Date? {
        let ts = defaults.double(forKey: commandRefreshedAtKey)
        return ts > 0 ? Date(timeIntervalSinceReferenceDate: ts) : nil
    }

    static func saveTFRadarRefreshedAt(_ date: Date) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: tfRefreshedAtKey)
    }

    static func tfRadarRefreshedAt() -> Date? {
        let ts = defaults.double(forKey: tfRefreshedAtKey)
        return ts > 0 ? Date(timeIntervalSinceReferenceDate: ts) : nil
    }

    // MARK: Watch Radar & Store Charts State

    static var watchRadarPage: Int {
        get { max(0, defaults.integer(forKey: watchPageKey)) }
        set { defaults.set(max(0, newValue), forKey: watchPageKey) }
    }

    static func saveWatchRefreshedAt(_ date: Date) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: watchRefreshedAtKey)
    }

    static func watchRefreshedAt() -> Date? {
        let ts = defaults.double(forKey: watchRefreshedAtKey)
        return ts > 0 ? Date(timeIntervalSinceReferenceDate: ts) : nil
    }

    static func loadLocalWatchItems() -> [WidgetSharedSnapshot.WatchItem] {
        guard let data = defaults.data(forKey: watchLocalCacheKey) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([WidgetSharedSnapshot.WatchItem].self, from: data)) ?? []
    }

    static func saveLocalWatchItems(_ items: [WidgetSharedSnapshot.WatchItem]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            defaults.set(data, forKey: watchLocalCacheKey)
        }
    }

    /// `"free"` or `"paid"`
    static var selectedChartKind: String {
        get { defaults.string(forKey: chartKindKey) == "paid" ? "paid" : "free" }
        set { defaults.set(newValue == "paid" ? "paid" : "free", forKey: chartKindKey) }
    }

    static func saveChartsRefreshedAt(_ date: Date) {
        defaults.set(date.timeIntervalSinceReferenceDate, forKey: chartRefreshedAtKey)
    }

    static func chartsRefreshedAt() -> Date? {
        let ts = defaults.double(forKey: chartRefreshedAtKey)
        return ts > 0 ? Date(timeIntervalSinceReferenceDate: ts) : nil
    }

    static func loadLocalChart(kind: String) -> [WidgetSharedSnapshot.ChartEntry] {
        let key = kind == "paid" ? chartPaidCacheKey : chartFreeCacheKey
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([WidgetSharedSnapshot.ChartEntry].self, from: data)) ?? []
    }

    static func saveLocalChart(_ entries: [WidgetSharedSnapshot.ChartEntry], kind: String) {
        let key = kind == "paid" ? chartPaidCacheKey : chartFreeCacheKey
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }

    /// Records a TestFlight invite code accepted directly from the Home Screen widget so the main app
    /// reconciles its watched list seamlessly on next launch.
    static func recordWidgetJoined(code: String) {
        guard let dir = WidgetCapability.sharedSnapshotDirectory else { return }
        let url = dir.appendingPathComponent("widget_joined.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var map: [String: Date] = (try? Data(contentsOf: url))
            .flatMap { try? decoder.decode([String: Date].self, from: $0) } ?? [:]
        map[code] = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let encoded = try? encoder.encode(map) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? encoded.write(to: url, options: .atomic)
        }
    }

    /// Updates a single watched item's state in the widget's local override cache.
    static func updateLocalTFWatchState(code: String, state: String, name: String? = nil) {
        var existing = loadIndependentTFWatches()
        if let idx = existing.firstIndex(where: { $0.code == code }) {
            existing[idx].state = state
            if let name, !name.isEmpty { existing[idx].name = name }
            existing[idx].lastCheckedAt = Date()
        } else {
            let sharedItem = loadSnapshot()?.tfWatches.first(where: { $0.code == code })
            existing.append(WidgetSharedSnapshot.TFWatchedItem(
                code: code,
                name: name ?? sharedItem?.name ?? "TestFlight \(code)",
                state: state,
                lastCheckedAt: Date(),
                iconKey: sharedItem?.iconKey ?? safeKey("tf_\(code)")
            ))
        }
        saveIndependentTFWatches(existing)
    }
}

// MARK: - Lightweight Independent TestFlight Public Slot Prober (No Cookies / Zero App Group)

enum WidgetTFProber {
    private static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func parseCustomCodes(_ raw: String) -> [String] {
        let pieces = raw
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "\n", with: ",")
            .replacingOccurrences(of: " ", with: ",")
            .split(separator: ",")
        var seen = Set<String>()
        var result: [String] = []
        for piece in pieces {
            if let code = extractCode(from: String(piece)), seen.insert(code).inserted {
                result.append(code)
            }
            if result.count >= 6 { break }
        }
        return result
    }

    static func extractCode(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\/", with: "/")
        guard !trimmed.isEmpty else { return nil }
        if let regex = try? NSRegularExpression(
            pattern: #"testflight\.apple\.com/join/([A-Za-z0-9]{6,12})"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = regex.firstMatch(in: trimmed, options: [], range: range),
               let r = Range(match.range(at: 1), in: trimmed) {
                return String(trimmed[r])
            }
        }
        if trimmed.count >= 6 && trimmed.count <= 12,
           trimmed.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
           trimmed.contains(where: { $0.isASCII && $0.isLetter }) {
            return trimmed
        }
        return nil
    }

    static func isFallbackName(_ name: String, code: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed.caseInsensitiveCompare(code) == .orderedSame { return true }
        if trimmed.caseInsensitiveCompare("TestFlight \(code)") == .orderedSame { return true }
        if trimmed.lowercased() == "testflight" { return true }
        return false
    }

    static func probe(code: String, existingName: String? = nil, preserveJoinedState: Bool = false) async -> WidgetSharedSnapshot.TFWatchedItem {
        let iconKey = WidgetDataStore.safeKey("tf_\(code)")
        let fallbackName = existingName.flatMap { isFallbackName($0, code: code) ? nil : $0 } ?? "TestFlight \(code)"
        guard let url = URL(string: "https://testflight.apple.com/join/\(code)") else {
            return WidgetSharedSnapshot.TFWatchedItem(
                code: code,
                name: fallbackName,
                state: preserveJoinedState ? "joined" : "invalid",
                lastCheckedAt: Date(),
                iconKey: iconKey
            )
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 7
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(safariUA, forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue(Locale.preferredLanguages.first ?? "en-US", forHTTPHeaderField: "Accept-Language")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return WidgetSharedSnapshot.TFWatchedItem(
                    code: code, name: fallbackName, state: preserveJoinedState ? "joined" : "unknown", lastCheckedAt: Date(), iconKey: iconKey
                )
            }
            if http.statusCode == 404 {
                return WidgetSharedSnapshot.TFWatchedItem(
                    code: code, name: fallbackName, state: preserveJoinedState ? "joined" : "invalid", lastCheckedAt: Date(), iconKey: iconKey
                )
            }
            if http.statusCode == 429 {
                return WidgetSharedSnapshot.TFWatchedItem(
                    code: code, name: fallbackName, state: preserveJoinedState ? "joined" : "rateLimited", lastCheckedAt: Date(), iconKey: iconKey
                )
            }
            guard (200..<300).contains(http.statusCode), data.count <= 1024 * 1024 else {
                return WidgetSharedSnapshot.TFWatchedItem(
                    code: code, name: fallbackName, state: preserveJoinedState ? "joined" : "unknown", lastCheckedAt: Date(), iconKey: iconKey
                )
            }
            let html = String(decoding: data, as: UTF8.self)
            let state: String
            if preserveJoinedState {
                state = "joined"
            } else {
                let showStepsTrue = html.range(of: #"showSteps\s*=\s*true\b"#, options: .regularExpression) != nil
                let showStepsFalse = html.range(of: #"showSteps\s*=\s*false\b"#, options: .regularExpression) != nil
                if showStepsTrue {
                    state = "open"
                } else if showStepsFalse {
                    let lower = html.lowercased()
                    if lower.contains("no longer accepting") || lower.contains("不再接受") || lower.contains("closed") {
                        state = "closed"
                    } else {
                        state = "full"
                    }
                } else {
                    state = "unknown"
                }
            }

            let parsedName = extractAppName(from: html) ?? fallbackName
            if WidgetDataStore.loadIcon(key: iconKey) == nil,
               let iconURL = extractIconURL(from: html),
               let (imgData, imgResp) = try? await session.data(from: iconURL),
               let imgHTTP = imgResp as? HTTPURLResponse,
               (200..<300).contains(imgHTTP.statusCode),
               imgData.count <= 1024 * 1024 {
                WidgetDataStore.saveLocalIcon(imgData, forKey: iconKey)
            }
            return WidgetSharedSnapshot.TFWatchedItem(
                code: code,
                name: parsedName,
                state: state,
                lastCheckedAt: Date(),
                iconKey: iconKey
            )
        } catch {
            return WidgetSharedSnapshot.TFWatchedItem(
                code: code, name: fallbackName, state: preserveJoinedState ? "joined" : "unknown", lastCheckedAt: Date(), iconKey: iconKey
            )
        }
    }

    static func probeBatch(_ items: [WidgetSharedSnapshot.TFWatchedItem]) async -> [WidgetSharedSnapshot.TFWatchedItem] {
        let limited = Array(items.prefix(5))
        guard !limited.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, WidgetSharedSnapshot.TFWatchedItem).self) { group in
            for (idx, item) in limited.enumerated() {
                let iconKey = item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)")
                let needsMetadata = isFallbackName(item.name, code: item.code) || WidgetDataStore.loadIcon(key: iconKey) == nil
                if item.state == "joined" && !needsMetadata {
                    group.addTask { (idx, item) }
                } else {
                    group.addTask {
                        let updated = await probe(
                            code: item.code,
                            existingName: item.name,
                            preserveJoinedState: item.state == "joined"
                        )
                        return (idx, updated)
                    }
                }
            }
            var buffer = Array<WidgetSharedSnapshot.TFWatchedItem?>(repeating: nil, count: limited.count)
            for await (idx, item) in group {
                buffer[idx] = item
            }
            var merged = buffer.compactMap { $0 }
            if items.count > limited.count {
                merged.append(contentsOf: items.dropFirst(limited.count))
            }
            return merged
        }
    }

    private static func extractAppName(from html: String) -> String? {
        let rawTitle = firstCapture(
            in: html,
            pattern: #"<meta[^>]+property=['"]og:title['"][^>]+content=['"]([^'"]+)['"]"#
        ) ?? firstCapture(in: html, pattern: #"<title[^>]*>(.*?)</title>"#)
        guard let rawTitle else { return nil }
        let decoded = decodeHTMLEntities(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.isEmpty else { return nil }

        // English: "Join the <Name> beta - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^Join the (.+?) beta(?:\s*[-–—]\s*TestFlight.*)?$"#
        ) {
            return cleanExtractedName(name)
        }
        // Simplified / Traditional Chinese:
        // "加入 Beta 版 “<Name>” - TestFlight - Apple" / "加入“<Name>”Beta 版 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^加入\s*(?:Beta\s*版\s*)?[“「『"'](.+?)[”」』"'](?:\s*Beta.*|\s*[-–—]\s*TestFlight.*)?$"#
        ) {
            return cleanExtractedName(name)
        }
        // Japanese: "「<Name>」のベータ版に参加 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^[「『“"'](.+?)[」』”"']のベータ版.*"#
        ) {
            return cleanExtractedName(name)
        }
        // Korean: "<Name> 베타에 참여하기 - TestFlight - Apple"
        if let name = firstCapture(
            in: decoded,
            pattern: #"^(.+?)\s*베타에\s*참여.*"#
        ) {
            return cleanExtractedName(name)
        }

        var fallback = decoded
        for suffix in [" - TestFlight - Apple", " - TestFlight", " — TestFlight"] {
            if fallback.hasSuffix(suffix) { fallback = String(fallback.dropLast(suffix.count)) }
        }
        for prefix in ["Join the ", "加入 ", "加入「", "TestFlight - "] {
            if fallback.hasPrefix(prefix) { fallback = String(fallback.dropFirst(prefix.count)) }
        }
        return cleanExtractedName(fallback)
    }

    private static func cleanExtractedName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "testflight" else { return nil }
        return trimmed
    }

    private static func extractIconURL(from html: String) -> URL? {
        if let bg = firstCapture(
            in: html,
            pattern: #"class=['"][^'"]*app-icon[^'"]*['"][^>]*background-image:\s*url\((['"]?)(https://[^)'"]+)\1\)"#,
            group: 2
        ), let url = URL(string: bg), isAllowedIconHost(url) {
            return url
        }
        if let anyBg = firstCapture(
            in: html,
            pattern: #"background-image:\s*url\((['"]?)(https://[^)'"]+)\1\)"#,
            group: 2
        ), let url = URL(string: anyBg), isAllowedIconHost(url) {
            return url
        }
        if let og = firstCapture(
            in: html,
            pattern: #"<meta[^>]+property=['"]og:image['"][^>]+content=['"](https://[^'"]+)['"]"#
        ), let url = URL(string: og), isAllowedIconHost(url) {
            return url
        }
        return nil
    }

    private static func isAllowedIconHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host.contains("mzstatic.com") || host.contains("apple.com")
    }

    private static func firstCapture(in text: String, pattern: String, group: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              group < match.numberOfRanges,
              let r = Range(match.range(at: group), in: text) else { return nil }
        return String(text[r])
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&ldquo;", with: "“")
            .replacingOccurrences(of: "&rdquo;", with: "”")
    }
}

// MARK: - Optional Direct Loopback Control (Extension-Gated)

enum WidgetLoopbackController {
    private static let loopbackHost = "10.7.0.1"

    static func readCurrentConnected() async -> Bool? {
        guard WidgetCapability.supportsDirectLoopbackControl else { return nil }
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences() else { return nil }
        guard let match = managers.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress == loopbackHost }) else {
            return false
        }
        return match.connection.status == .connected || match.connection.status == .connecting
    }

    static func currentBootTimeSeconds() -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        let rc = sysctl(&mib, UInt32(mib.count), &tv, &size, nil, 0)
        guard rc == 0, tv.tv_sec > 0 else { return nil }
        return Int64(tv.tv_sec)
    }

    static func isCellularOnlyActive() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }

        var hasLAN = false
        var hasCellular = false
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = ptr.pointee.ifa_flags
            guard (flags & requiredFlags) == requiredFlags,
                  let sa = ptr.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            let isLAN = name == "en0"
            let isCell = name == "pdp_ip0"
            guard isLAN || isCell else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host).lowercased()
            if ip.hasPrefix("fe80:") || ip.hasPrefix("169.254.") { continue }
            if isLAN { hasLAN = true }
            if isCell { hasCellular = true }
            if hasLAN && hasCellular { break }
        }
        return hasCellular && !hasLAN
    }

    private static var defaultLoopbackPort: UInt16 {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.majorVersion > 17 || (v.majorVersion == 17 && v.minorVersion >= 4) {
            return 49152
        }
        return 62078
    }

    /// Lightweight, extension-safe TCP reachability probe against `10.7.0.1` so the widget
    /// detects external proxy/VPN loopbacks (Stash, Surge, Shadowrocket, Egern, Loon, LocalDevVPN)
    /// even when the main iPadn app has been terminated from the app switcher.
    static func probeExternalReachable(hintPort: Int?, hintBootTime: Int64?, timeout: TimeInterval = 0.85) async -> (reachable: Bool, port: UInt16?) {
        let nowBoot = currentBootTimeSeconds()
        var candidates: [UInt16] = []
        if let cached = WidgetDataStore.cachedWidgetVerifiedPort(currentBootTime: nowBoot) {
            candidates.append(cached)
        }
        if let hintPort, hintPort > 0, hintPort <= Int(UInt16.max) {
            let bootMatches: Bool
            if let nowBoot, let hintBootTime {
                bootMatches = abs(nowBoot - hintBootTime) <= 3
            } else {
                bootMatches = true
            }
            let p = UInt16(hintPort)
            if bootMatches && !candidates.contains(p) {
                candidates.append(p)
            }
        }
        let fallback = defaultLoopbackPort
        if !candidates.contains(fallback) {
            candidates.append(fallback)
        }

        for port in candidates {
            if await probeTCP(host: loopbackHost, port: port, timeout: timeout) {
                WidgetDataStore.saveRecentExternalLoopbackState(true, verifiedPort: port, bootTime: nowBoot)
                return (true, port)
            }
        }
        WidgetDataStore.saveRecentExternalLoopbackState(false)
        return (false, nil)
    }

    private static func probeTCP(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        final class ProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            private var connection: NWConnection?
            private var finished = false

            func attach(_ connection: NWConnection, _ continuation: CheckedContinuation<Bool, Never>) {
                lock.lock()
                if finished {
                    lock.unlock()
                    connection.cancel()
                    continuation.resume(returning: false)
                    return
                }
                self.connection = connection
                self.continuation = continuation
                lock.unlock()
            }

            func complete(_ ok: Bool) {
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                let conn = connection
                let cont = continuation
                connection = nil
                continuation = nil
                lock.unlock()
                conn?.stateUpdateHandler = nil
                conn?.cancel()
                cont?.resume(returning: ok)
            }
        }

        let box = ProbeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue = DispatchQueue(label: "app.local.iPadn.widget-loopback-probe")
                let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
                box.attach(connection, continuation)
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        box.complete(true)
                    case .failed, .cancelled:
                        box.complete(false)
                    case .waiting(let error):
                        if case .posix(let code) = error,
                           code == .ENETUNREACH || code == .EHOSTUNREACH || code == .ENETDOWN {
                            box.complete(false)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    box.complete(false)
                }
            }
        } onCancel: {
            box.complete(false)
        }
    }

    @discardableResult
    static func toggleDirectIfAuthorized() async -> Bool? {
        guard WidgetCapability.supportsDirectLoopbackControl else { return nil }
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences(),
              let manager = managers.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress == loopbackHost }) else {
            return nil
        }
        let status = manager.connection.status
        if status == .connected || status == .connecting || status == .reasserting {
            manager.connection.stopVPNTunnel()
            WidgetDataStore.saveRecentLoopbackState(false)
            return false
        } else {
            do {
                if !manager.isEnabled {
                    manager.isEnabled = true
                    try await manager.saveToPreferences()
                }
                try manager.connection.startVPNTunnel()
                WidgetDataStore.saveRecentLoopbackState(true)
                return true
            } catch {
                return nil
            }
        }
    }

    @discardableResult
    static func setConnectedIfAuthorized(_ targetOn: Bool) async -> Bool? {
        guard WidgetCapability.supportsDirectLoopbackControl else { return nil }
        guard let managers = try? await NETunnelProviderManager.loadAllFromPreferences(),
              let manager = managers.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.serverAddress == loopbackHost }) else {
            return nil
        }
        if !targetOn {
            manager.connection.stopVPNTunnel()
            WidgetDataStore.saveRecentLoopbackState(false)
            return false
        }
        do {
            if !manager.isEnabled {
                manager.isEnabled = true
                try await manager.saveToPreferences()
            }
            try manager.connection.startVPNTunnel()
            WidgetDataStore.saveRecentLoopbackState(true)
            return true
        } catch {
            return nil
        }
    }
}

// MARK: - Zero-Launch Direct TestFlight Joiner (Extension-Safe, Obeys TFInvariants + AccountScope)

enum WidgetTFDirectJoiner {
    enum Outcome {
        case joined(appName: String?)
        case alreadyJoined(appName: String?)
        case full
        case closed
        case invalid
        case unavailable
        case failed
    }

    private struct WidgetStoredSession: Codable {
        let dsid: String
        let email: String
        let sessionID: String
        let accountID: String
        let baseHeaders: [String: String]
        let storeFront: String
        let updatedAt: Date
    }

    private static let widgetSessionService = "app.local.iPadn.widget-tf-session"
    private static let widgetSessionAccount = "active-tf-session-v1"

    static var isAvailable: Bool {
        #if canImport(TestFlightKit)
        guard let stored = loadStoredSession() else { return false }
        return AccountScope.cookies(for: stored.dsid) != nil
        #else
        return false
        #endif
    }

    private static func loadStoredSession() -> WidgetStoredSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: widgetSessionService,
            kSecAttrAccount as String: widgetSessionAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(WidgetStoredSession.self, from: data)
    }

    static func join(code: String) async -> Outcome {
        #if canImport(TestFlightKit)
        guard let stored = loadStoredSession(),
              let cookies = AccountScope.cookies(for: stored.dsid),
              !cookies.isEmpty else {
            return .unavailable
        }
        // Activate the account's isolated cookie jar snapshot via AccountScope (sole read point).
        AccountScope.activate(dsid: stored.dsid, log: { _ in })
        let session = TFSession(
            id: stored.sessionID,
            dsid: stored.dsid,
            account: stored.accountID,
            baseHeaders: stored.baseHeaders
        )
        let outcome = await TFInviteAPI.acceptInvite(code: code, session: session)
        switch outcome {
        case .joined(let name):
            return .joined(appName: name)
        case .alreadyJoined(let name):
            return .alreadyJoined(appName: name)
        case .full:
            return .full
        case .closed:
            return .closed
        case .invalid:
            return .invalid
        case .sessionExpired:
            return .unavailable
        case .failed:
            return .failed
        }
        #else
        return .unavailable
        #endif
    }
}

// MARK: - Unauthenticated App Store Price Prober (Watch Radar In-Place Refresh)

enum WidgetPriceProber {
    static func refreshBatch(_ items: [WidgetSharedSnapshot.WatchItem]) async -> [WidgetSharedSnapshot.WatchItem] {
        guard !items.isEmpty else { return [] }
        let grouped = Dictionary(grouping: items, by: { $0.country.uppercased() })
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        var byKey: [String: WidgetSharedSnapshot.WatchItem] = Dictionary(
            uniqueKeysWithValues: items.map { ($0.id, $0) }
        )

        for (country, group) in grouped {
            let ids = group.map(\.appID).filter { UInt64($0) != nil }
            guard !ids.isEmpty else { continue }
            guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(ids.joined(separator: ","))&country=\(country.lowercased())") else {
                continue
            }
            guard let (data, resp) = try? await session.data(from: url),
                  let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]] else {
                continue
            }
            for row in results {
                let idVal: String
                if let num = row["trackId"] as? Int64 { idVal = String(num) }
                else if let num = row["trackId"] as? Int { idVal = String(num) }
                else if let str = row["trackId"] as? String { idVal = str }
                else { continue }
                let key = "\(idVal)|\(country)"
                guard var item = byKey[key] else { continue }

                if let name = row["trackName"] as? String, !name.isEmpty { item.name = name }
                if let version = row["version"] as? String, !version.isEmpty { item.version = version }
                let currency = (row["currency"] as? String) ?? item.currency
                if let price = row["price"] as? Double {
                    let oldPrice = item.price
                    item.price = price
                    item.currency = currency
                    item.priceText = formatPrice(price, currency: currency, formattedFallback: row["formattedPrice"] as? String)
                    if item.historyPrices.last.map({ abs($0 - price) > 0.005 }) ?? true {
                        item.historyPrices.append(price)
                        if item.historyPrices.count > 16 {
                            item.historyPrices = Array(item.historyPrices.suffix(16))
                        }
                    }
                    let peak = max(item.historyPrices.max() ?? price, oldPrice ?? price)
                    if peak > price + 0.005 {
                        item.isPriceDrop = true
                        item.previousPrice = peak
                        item.previousPriceText = formatPrice(peak, currency: currency, formattedFallback: nil)
                        if price <= 0.001 {
                            item.isFreeNow = true
                            item.changeSummary = String(localized: "限免")
                        } else if peak > 0 {
                            let pct = Int(((peak - price) / peak * 100).rounded())
                            item.changeSummary = pct > 0 ? "-\(pct)%" : String(localized: "降价")
                        }
                    }
                    if let target = item.targetPrice {
                        item.isTargetHit = price <= target + 0.005
                    }
                }
                item.checkedAt = Date()
                item.isDelisted = false

                let iconKey = item.iconKey ?? WidgetDataStore.safeKey("as_\(idVal)")
                item.iconKey = iconKey
                if WidgetDataStore.loadIcon(key: iconKey) == nil,
                   let artStr = (row["artworkUrl100"] as? String) ?? (row["artworkUrl60"] as? String),
                   let artURL = URL(string: artStr),
                   let (imgData, imgResp) = try? await session.data(from: artURL),
                   let imgHTTP = imgResp as? HTTPURLResponse, (200..<300).contains(imgHTTP.statusCode),
                   imgData.count <= 1024 * 1024 {
                    WidgetDataStore.saveLocalIcon(imgData, forKey: iconKey)
                }
                byKey[key] = item
            }
        }

        return items.compactMap { byKey[$0.id] }
    }

    static func formatPrice(_ value: Double, currency: String, formattedFallback: String?) -> String {
        if value <= 0.001 { return String(localized: "免费") }
        if let formattedFallback, !formattedFallback.isEmpty, formattedFallback.lowercased() != "free" {
            return formattedFallback
        }
        let nf = NumberFormatter()
        nf.numberStyle = .currency
        if !currency.isEmpty { nf.currencyCode = currency }
        nf.maximumFractionDigits = (value.truncatingRemainder(dividingBy: 1) == 0) ? 0 : 2
        return nf.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }
}

// MARK: - Unauthenticated Apple RSS Top Charts Fetcher (Works Without Login or App Group)

enum WidgetChartFetcher {
    static func fetch(kind: String, country: String, limit: Int = 6) async -> [WidgetSharedSnapshot.ChartEntry] {
        let cc = country.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let region = cc.count == 2 ? cc : "cn"
        let feedName = kind == "paid" ? "toppaidapplications" : "topfreeapplications"
        guard let url = URL(string: "https://itunes.apple.com/\(region)/rss/\(feedName)/limit=\(max(6, limit))/json") else {
            return []
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        guard let (data, resp) = try? await session.data(from: url),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let feed = root["feed"] as? [String: Any] else {
            return []
        }

        let rawEntries: [[String: Any]]
        if let arr = feed["entry"] as? [[String: Any]] { rawEntries = arr }
        else if let single = feed["entry"] as? [String: Any] { rawEntries = [single] }
        else { return [] }

        var entries: [WidgetSharedSnapshot.ChartEntry] = []
        var iconPairs: [(String, URL)] = []
        let upperRegion = region.uppercased()

        for (idx, raw) in rawEntries.prefix(limit).enumerated() {
            guard let appID = ((raw["id"] as? [String: Any])?["attributes"] as? [String: Any])?["im:id"] as? String,
                  UInt64(appID) != nil else { continue }
            let name = ((raw["im:name"] as? [String: Any])?["label"] as? String)
                ?? ((raw["title"] as? [String: Any])?["label"] as? String)
                ?? appID
            let category = ((raw["category"] as? [String: Any])?["attributes"] as? [String: Any])?["label"] as? String ?? ""
            let rawPrice = ((raw["im:price"] as? [String: Any])?["label"] as? String) ?? ""
            let amountStr = ((raw["im:price"] as? [String: Any])?["attributes"] as? [String: Any])?["amount"] as? String ?? "0"
            let amount = Double(amountStr) ?? 0
            let priceText = amount <= 0.001 ? String(localized: "免费") : (rawPrice.isEmpty ? String(format: "%.2f", amount) : rawPrice)

            let iconKey = WidgetDataStore.safeKey("as_\(appID)")
            if WidgetDataStore.loadIcon(key: iconKey) == nil,
               let images = raw["im:image"] as? [[String: Any]],
               let bestStr = (images.last?["label"] as? String) ?? (images.first?["label"] as? String),
               let bestURL = URL(string: bestStr) {
                iconPairs.append((iconKey, bestURL))
            }

            entries.append(WidgetSharedSnapshot.ChartEntry(
                rank: idx + 1,
                appID: appID,
                name: name,
                category: category,
                priceText: priceText,
                country: upperRegion,
                iconKey: iconKey
            ))
        }

        if !iconPairs.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for (key, imgURL) in iconPairs.prefix(6) {
                    group.addTask {
                        if let (imgData, imgResp) = try? await session.data(from: imgURL),
                           let imgHTTP = imgResp as? HTTPURLResponse, (200..<300).contains(imgHTTP.statusCode),
                           imgData.count <= 1024 * 1024 {
                            WidgetDataStore.saveLocalIcon(imgData, forKey: key)
                        }
                    }
                }
            }
        }
        return entries
    }
}
