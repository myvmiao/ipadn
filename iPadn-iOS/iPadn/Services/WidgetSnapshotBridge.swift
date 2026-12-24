import Foundation
import ImageIO
import UIKit
import WidgetKit
#if canImport(TestFlightKit)
import TestFlightKit
#endif

/// Shared snapshot schema mirrored by `iPadnLiveActivity/WidgetShared.swift`.
/// Contains zero credentials, cookies, emails, or tokens; icons are pre-downsampled
/// to 96x96 PNG files to stay safely inside WidgetKit's ~30 MB memory budget.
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
        /// "open", "full", "closed", "joined", "invalid", "rateLimited", "unknown"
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
        /// "smart", "loopback", "updates"
        var commandSmallMode: String = "smart"
        /// "updates", "loopback", "search"
        var commandCircularMode: String = "updates"
        /// "system", "midnight"
        var visualTheme: String = "system"
        /// Optional comma-separated public TestFlight invite codes.
        var tfCustomCodes: String = ""
    }

    var schemaVersion: Int = Self.currentVersion
    var updatedAt: Date = Date()
    var privacyMode: Bool = false
    var preferences: Preferences = Preferences()

    // Command Center & Loopback status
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

    // TestFlight Radar
    var tfWatches: [TFWatchedItem] = []
    var tfDiscovery: [TFDiscoveryItem] = []
    /// `true` when an active signed TF session + App Group cookie jar are ready for zero-launch widget join.
    var tfDirectJoinReady: Bool = false

    // Watch & Price Drop Radar + Store Charts (Phase 2)
    var watchCountry: String = "CN"
    var watchItems: [WatchItem] = []
    var freeChart: [ChartEntry] = []
    var paidChart: [ChartEntry] = []
}

/// Writes lightweight atomic snapshots and pre-downsampled 96x96 icons into the
/// dynamically resolved App Group container (`SigningCapability`) when available.
/// When the signing profile grants no App Group, writes are silently skipped and
/// widgets seamlessly operate in independent direct mode.
@MainActor
final class WidgetSnapshotBridge {
    static let shared = WidgetSnapshotBridge()

    nonisolated static let commandCenterKind = "app.local.iPadn.shortcuts"
    nonisolated static let tfRadarKind = "app.local.iPadn.tf-radar"
    nonisolated static let watchRadarKind = "app.local.iPadn.watch-radar"
    nonisolated static let storeChartsKind = "app.local.iPadn.store-charts"
    nonisolated static let loopbackControlKind = "app.local.iPadn.control.loopback"

    private let ioQueue = DispatchQueue(label: "app.local.iPadn.widget-snapshot", qos: .utility)
    private var pendingTask: Task<Void, Never>?
    private var lastWrittenSnapshot: WidgetSharedSnapshot?
    private var installedUpdatables: [WidgetSharedSnapshot.UpdatableItem] = []
    private var tfUpdatables: [WidgetSharedSnapshot.UpdatableItem] = []
    private var tfDiscoveryCache: [WidgetSharedSnapshot.TFDiscoveryItem] = []
    private var freeChartCache: [WidgetSharedSnapshot.ChartEntry] = []
    private var paidChartCache: [WidgetSharedSnapshot.ChartEntry] = []
    private var activeIconDownloads: Set<String> = []
    private var didKickoffTFProductScan = false

    private init() {}

    /// Resolved shared directory `<AppGroup>/WidgetSnapshot/v1`, or `nil` when no
    /// writable App Group is granted by the active signing profile.
    nonisolated static func sharedDirectoryURL() -> URL? {
        #if canImport(TestFlightKit)
        guard case .available(let resolution) = SigningCapability.state else { return nil }
        let dir = resolution.url
            .appendingPathComponent("WidgetSnapshot", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
        return dir
        #else
        return nil
        #endif
    }

    /// Updates cached installed-app updates discovered by `InstalledAppCatalog`.
    func updateInstalledUpdates(_ items: [WidgetSharedSnapshot.UpdatableItem], iconURLs: [String: URL] = [:]) {
        installedUpdatables = items
        cacheIconsIfNeeded(iconURLs)
        scheduleSync(reloadCommandCenter: true, reloadTFRadar: false)
    }

    /// Updates cached TestFlight installed-app updates discovered by `TFHomeModel`.
    func updateTestFlightUpdates(_ items: [WidgetSharedSnapshot.UpdatableItem], iconURLs: [String: URL] = [:]) {
        tfUpdatables = items
        cacheIconsIfNeeded(iconURLs)
        scheduleSync(reloadCommandCenter: true, reloadTFRadar: false)
    }

    /// Updates cached discovery items from subscribed public TF sources.
    func updateTestFlightDiscovery(_ items: [WidgetSharedSnapshot.TFDiscoveryItem]) {
        tfDiscoveryCache = Array(items.prefix(6))
        scheduleSync(reloadCommandCenter: false, reloadTFRadar: true)
    }

    /// Updates cached App Store top charts (free/paid) for the Store Charts widget.
    func updateStoreCharts(chart: AppChart, country: String, apps: [StoreApp]) {
        guard chart == .free || chart == .paid else { return }
        let cc = country.uppercased()
        var iconURLs: [String: URL] = [:]
        let entries: [WidgetSharedSnapshot.ChartEntry] = apps.prefix(8).enumerated().map { idx, app in
            let iconKey = Self.safeIconKey("as_\(app.id)")
            if let art = app.iconURL { iconURLs[iconKey] = art }
            return WidgetSharedSnapshot.ChartEntry(
                rank: idx + 1,
                appID: app.id,
                name: app.name,
                category: app.category,
                priceText: app.priceLabel,
                country: cc,
                iconKey: iconKey
            )
        }
        if chart == .free {
            freeChartCache = entries
        } else {
            paidChartCache = entries
        }
        cacheIconsIfNeeded(iconURLs)
        scheduleSync(reloadCommandCenter: false, reloadTFRadar: false, reloadWatchRadar: false, reloadCharts: true)
    }

    /// Debounced snapshot sync triggered by store/download/loopback/TF/watch state changes.
    func scheduleSync(
        reloadCommandCenter: Bool = true,
        reloadTFRadar: Bool = true,
        reloadWatchRadar: Bool = false,
        reloadCharts: Bool = false,
        immediate: Bool = false
    ) {
        pendingTask?.cancel()
        pendingTask = Task { @MainActor [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.flushNow(
                reloadCommandCenter: reloadCommandCenter,
                reloadTFRadar: reloadTFRadar,
                reloadWatchRadar: reloadWatchRadar,
                reloadCharts: reloadCharts
            )
        }
    }

    func flushNow(
        reloadCommandCenter: Bool = true,
        reloadTFRadar: Bool = true,
        reloadWatchRadar: Bool = true,
        reloadCharts: Bool = false
    ) {
        guard let dir = Self.sharedDirectoryURL() else { return }
        let store = AppContainer.shared
        let loopback = BuiltInLoopbackManager.shared
        let downloads = store.downloads

        // Active download summary (prefer running/processing over paused)
        let activeJobs = downloads.jobs.filter {
            $0.status == .running || $0.status == .processing || $0.status == .queued || $0.status == .paused || $0.status == .pausing
        }
        var activeDownload: WidgetSharedSnapshot.ActiveDownload?
        if let primary = activeJobs.first(where: { $0.status == .running || $0.status == .processing })
            ?? activeJobs.first(where: { $0.status == .queued })
            ?? activeJobs.first {
            let live = downloads.progress(for: primary.id).bytes
            let written = live?.written ?? primary.downloaded
            let expected = max(live?.expected ?? 0, primary.expected)
            let fraction = expected > 0 ? min(1, max(0, Double(written) / Double(expected))) : 0
            activeDownload = WidgetSharedSnapshot.ActiveDownload(
                name: primary.app.name,
                fraction: fraction,
                paused: primary.status == .paused,
                activeCount: activeJobs.count
            )
        }

        var localPackagePaths = Set<String>()
        for job in downloads.jobs where job.status == .completed {
            if let url = downloads.fileURL(job) {
                localPackagePaths.insert(url.standardizedFileURL.path)
            }
        }
        #if canImport(TestFlightKit)
        if !didKickoffTFProductScan {
            didKickoffTFProductScan = true
            TFProductIndex.shared.refresh()
        }
        for tf in TFProductIndex.shared.items where FileManager.default.fileExists(atPath: tf.fileURL.path) {
            localPackagePaths.insert(tf.fileURL.standardizedFileURL.path)
        }
        #endif
        for record in DecryptRecordStore.shared.records where record.state != .plain {
            if let out = FairPlayPresentation.shared.currentOutput(record) {
                localPackagePaths.insert(out.standardizedFileURL.path)
            }
        }
        let completedCount = max(localPackagePaths.count, downloads.jobs.filter { $0.status == .completed }.count)

        // Merge updatable items: Installed Apps -> TestFlight updates -> Downloaded IPA updates
        var seenUpdateKeys = Set<String>()
        var mergedUpdates: [WidgetSharedSnapshot.UpdatableItem] = []
        var iconHints: [String: URL] = [:]

        for item in installedUpdatables + tfUpdatables {
            if seenUpdateKeys.insert(item.id).inserted {
                mergedUpdates.append(item)
            }
        }
        for job in store.updatableJobs {
            guard let key = job.updateKey, let latest = store.availableUpdates[key] else { continue }
            let iconKey = Self.safeIconKey("as_\(job.app.id)")
            let item = WidgetSharedSnapshot.UpdatableItem(
                appID: job.app.id,
                name: job.app.name,
                oldVersion: job.app.version,
                newVersion: latest.version,
                country: store.watchCountry,
                isTestFlight: false,
                iconKey: iconKey
            )
            if seenUpdateKeys.insert(item.id).inserted {
                mergedUpdates.append(item)
                if let art = latest.iconURL ?? job.app.iconURL {
                    iconHints[iconKey] = art
                }
            }
        }
        mergedUpdates = Array(mergedUpdates.prefix(8))

        // TestFlight watches + drain any direct joins completed from the Home Screen widget
        var tfWatches: [WidgetSharedSnapshot.TFWatchedItem] = []
        var tfDirectJoinReady = false
        #if canImport(TestFlightKit)
        let inviteManager = TFInviteManager.shared
        let pendingJoined = Self.drainWidgetJoinedCodes(in: dir)
        if !pendingJoined.isEmpty {
            inviteManager.markJoinedFromWidget(codes: pendingJoined)
        }
        let activeDSID = TFHomeModel.shared.activeSession?.dsid
        tfDirectJoinReady = TFSessionStore.syncBestSessionForWidget(preferredDSID: activeDSID)

        for watch in inviteManager.watched {
            let iconKey = Self.safeIconKey("tf_\(watch.code)")
            let stateStr: String
            switch watch.availability {
            case .open: stateStr = "open"
            case .full: stateStr = "full"
            case .closed: stateStr = "closed"
            case .joined, .alreadyJoined: stateStr = "joined"
            case .invalid: stateStr = "invalid"
            case .rateLimited: stateStr = "rateLimited"
            case .unknown: stateStr = "unknown"
            }
            tfWatches.append(WidgetSharedSnapshot.TFWatchedItem(
                code: watch.code,
                name: watch.displayName,
                state: stateStr,
                lastCheckedAt: watch.lastCheckedAt,
                iconKey: iconKey
            ))
            if let raw = watch.iconURL, let url = URL(string: raw), url.scheme?.lowercased() == "https" {
                iconHints[iconKey] = url
            }
        }
        #endif

        let isExternalLoopback: Bool
        switch loopback.liveState {
        case .connectedExternal:
            isExternalLoopback = true
        case .checking:
            isExternalLoopback = !loopback.isConnected && (lastWrittenSnapshot?.loopbackExternal ?? false)
        case .connectedBuiltIn, .connectedDirect, .disconnected:
            isExternalLoopback = false
        }
        let sharedLoopbackPort: Int? = {
            switch loopback.liveState {
            case let .connectedBuiltIn(port), let .connectedExternal(port):
                return Int(port)
            case .connectedDirect:
                return Int(NativeInstaller.lockdownPort)
            case .checking, .disconnected:
                return NativeInstaller.cachedLocalPort().map(Int.init)
            }
        }()
        let sharedBootTime = NativeInstaller.currentBootTimeSeconds()

        // Watch & Price Drop Radar items
        let activeCountry = store.watchCountry.uppercased()
        var watchItems: [WidgetSharedSnapshot.WatchItem] = []
        for fav in store.favorites {
            let key = WatchRecord.key(id: fav.id, country: activeCountry)
            let rec = store.watch[key]
                ?? store.watch.values.first(where: { $0.id == fav.id })
            let country = rec?.country.uppercased() ?? activeCountry
            let iconKey = Self.safeIconKey("as_\(fav.id)")
            if let art = fav.iconURL {
                iconHints[iconKey] = art
            }
            let currentPrice = rec?.price ?? fav.priceValue
            let currency = (rec?.currency.isEmpty == false ? rec?.currency : fav.currency) ?? ""
            let historyPoints = (rec?.history ?? []).suffix(16).map(\.price)
            let recentChange = rec?.recentChange()
            var isFreeNow = false
            var isPriceDrop = false
            var previousPrice: Double? = nil
            var changeSummary: String? = nil

            if let ch = recentChange {
                switch ch {
                case .free(let from):
                    isFreeNow = true
                    isPriceDrop = true
                    previousPrice = from
                    changeSummary = AppText.text("限免")
                case .priceDrop(let from, let to):
                    isPriceDrop = true
                    previousPrice = from
                    if from > 0 {
                        let pct = Int(((from - to) / from * 100).rounded())
                        changeSummary = pct > 0 ? "-\(pct)%" : AppText.text("降价")
                    } else {
                        changeSummary = AppText.text("降价")
                    }
                case .newVersion(let ver):
                    changeSummary = "v\(ver)"
                case .delisted:
                    changeSummary = AppText.text("已下架")
                case .relisted:
                    changeSummary = AppText.text("重新上架")
                case .priceRise:
                    break
                }
            } else if let cur = currentPrice, let peak = historyPoints.max(), peak > cur + 0.005 {
                isPriceDrop = true
                previousPrice = peak
                if cur == 0 {
                    isFreeNow = true
                    changeSummary = AppText.text("限免")
                } else if peak > 0 {
                    let pct = Int(((peak - cur) / peak * 100).rounded())
                    if pct > 0 { changeSummary = "-\(pct)%" }
                }
            }

            let target = rec?.target
            let isTargetHit = (target != nil && currentPrice != nil && currentPrice! <= target! + 0.005)
            let formattedPrice: String = {
                if let p = currentPrice {
                    if p <= 0.001 { return AppText.text("免费") }
                    return Self.formatPrice(p, currency: currency)
                }
                return fav.price.isEmpty ? AppText.text("免费") : fav.price
            }()
            let formattedPrev = previousPrice.map { Self.formatPrice($0, currency: currency) }

            watchItems.append(WidgetSharedSnapshot.WatchItem(
                appID: fav.id,
                name: fav.name,
                country: country,
                version: (rec?.version.isEmpty == false ? rec?.version : fav.version) ?? fav.version,
                price: currentPrice,
                priceText: formattedPrice,
                currency: currency,
                previousPrice: previousPrice,
                previousPriceText: formattedPrev,
                targetPrice: target,
                isPriceDrop: isPriceDrop,
                isFreeNow: isFreeNow,
                isTargetHit: isTargetHit,
                isDelisted: rec?.delisted ?? false,
                changeSummary: changeSummary,
                historyPrices: historyPoints.isEmpty ? (currentPrice.map { [$0] } ?? []) : historyPoints,
                checkedAt: rec?.checked,
                iconKey: iconKey
            ))
        }
        watchItems.sort { a, b in
            let ra = (a.isFreeNow ? 5 : a.isTargetHit ? 4 : a.isPriceDrop ? 3 : a.changeSummary != nil ? 2 : 1)
            let rb = (b.isFreeNow ? 5 : b.isTargetHit ? 4 : b.isPriceDrop ? 3 : b.changeSummary != nil ? 2 : 1)
            if ra != rb { return ra > rb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        watchItems = Array(watchItems.prefix(8))

        let snapshot = WidgetSharedSnapshot(
            schemaVersion: WidgetSharedSnapshot.currentVersion,
            updatedAt: Date(),
            privacyMode: false,
            preferences: loadPreferences(),
            loopbackSupported: BuiltInLoopbackManager.isSupported,
            loopbackConnected: loopback.isConnected,
            loopbackExternal: isExternalLoopback,
            loopbackPort: sharedLoopbackPort,
            loopbackBootTime: sharedBootTime,
            isCellularOnly: loopback.isCellularOnly,
            pairingReady: NativeInstaller.hasPairingFile,
            activeDownload: activeDownload,
            completedPackageCount: completedCount,
            updatableItems: mergedUpdates,
            tfWatches: tfWatches,
            tfDiscovery: tfDiscoveryCache,
            tfDirectJoinReady: tfDirectJoinReady,
            watchCountry: activeCountry,
            watchItems: watchItems,
            freeChart: freeChartCache,
            paidChart: paidChartCache
        )

        cacheIconsIfNeeded(iconHints)

        // Compare ignoring updatedAt so we don't burn WidgetKit reload budget on no-op ticks
        var normalizedNew = snapshot
        normalizedNew.updatedAt = Date(timeIntervalSince1970: 0)
        var normalizedOld = lastWrittenSnapshot
        normalizedOld?.updatedAt = Date(timeIntervalSince1970: 0)
        let changed = (normalizedNew != normalizedOld)
        lastWrittenSnapshot = snapshot

        ioQueue.async {
            Self.writeSnapshot(snapshot, to: dir)
            if changed {
                if reloadCommandCenter {
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.commandCenterKind)
                }
                if reloadTFRadar {
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.tfRadarKind)
                }
                if reloadWatchRadar {
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.watchRadarKind)
                }
                if reloadCharts {
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.storeChartsKind)
                }
            }
        }
    }

    struct Diagnostics: Equatable, Sendable {
        var hasAppGroup: Bool
        var lastSyncedAt: Date?
        var cachedIconCount: Int
        var tfDirectJoinReady: Bool
        var loopbackControlReady: Bool
    }

    func readDiagnostics() async -> Diagnostics {
        let dir = Self.sharedDirectoryURL()
        let loopbackReady = BuiltInLoopbackManager.isSupported
        #if canImport(TestFlightKit)
        let activeDSID = TFHomeModel.isInitialized ? TFHomeModel.shared.activeSession?.dsid : nil
        let directJoinReady = lastWrittenSnapshot?.tfDirectJoinReady ?? TFSessionStore.syncBestSessionForWidget(preferredDSID: activeDSID)
        #else
        let directJoinReady = false
        #endif
        return await Task.detached(priority: .utility) {
            guard let dir else {
                return Diagnostics(
                    hasAppGroup: false,
                    lastSyncedAt: nil,
                    cachedIconCount: 0,
                    tfDirectJoinReady: false,
                    loopbackControlReady: loopbackReady
                )
            }
            let fm = FileManager.default
            let snapURL = dir.appendingPathComponent("snapshot.json")
            let syncedAt = (try? fm.attributesOfItem(atPath: snapURL.path))?[.modificationDate] as? Date
            let iconsDir = dir.appendingPathComponent("icons", isDirectory: true)
            let iconCount = ((try? fm.contentsOfDirectory(atPath: iconsDir.path)) ?? []).count
            return Diagnostics(
                hasAppGroup: true,
                lastSyncedAt: syncedAt,
                cachedIconCount: iconCount,
                tfDirectJoinReady: directJoinReady,
                loopbackControlReady: loopbackReady
            )
        }.value
    }

    func refreshAllWidgetsNow() {
        flushNow(reloadCommandCenter: true, reloadTFRadar: true, reloadWatchRadar: true, reloadCharts: true)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private static func formatPrice(_ value: Double, currency: String) -> String {
        if value <= 0.001 { return AppText.text("免费") }
        let nf = NumberFormatter()
        nf.numberStyle = .currency
        if !currency.isEmpty { nf.currencyCode = currency }
        nf.maximumFractionDigits = (value.truncatingRemainder(dividingBy: 1) == 0) ? 0 : 2
        return nf.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    static func safeIconKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "icon" : String(result.prefix(48))
    }

    func loadPreferences() -> WidgetSharedSnapshot.Preferences {
        let d = LocalResources.defaults
        return WidgetSharedSnapshot.Preferences(
            commandSmallMode: d.string(forKey: "widget.pref.smallMode") ?? "smart",
            commandCircularMode: d.string(forKey: "widget.pref.circularMode") ?? "updates",
            visualTheme: d.string(forKey: "widget.pref.theme") ?? "system",
            tfCustomCodes: d.string(forKey: "widget.pref.tfCustomCodes") ?? ""
        )
    }

    func savePreferences(_ prefs: WidgetSharedSnapshot.Preferences) {
        let d = LocalResources.defaults
        d.set(prefs.commandSmallMode, forKey: "widget.pref.smallMode")
        d.set(prefs.commandCircularMode, forKey: "widget.pref.circularMode")
        d.set(prefs.visualTheme, forKey: "widget.pref.theme")
        d.set(prefs.tfCustomCodes, forKey: "widget.pref.tfCustomCodes")
        flushNow(reloadCommandCenter: true, reloadTFRadar: true, reloadWatchRadar: true, reloadCharts: true)
    }

    private func cacheIconsIfNeeded(_ iconURLs: [String: URL]) {
        guard !iconURLs.isEmpty, let dir = Self.sharedDirectoryURL() else { return }
        let iconsDir = dir.appendingPathComponent("icons", isDirectory: true)
        for (key, url) in iconURLs {
            guard url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty,
                  !DownloadManager.isLoopbackHost(host) else { continue }
            let safeKey = Self.safeIconKey(key)
            guard activeIconDownloads.insert(safeKey).inserted else { continue }
            let target = iconsDir.appendingPathComponent("\(safeKey).png")
            ioQueue.async { [weak self] in
                let fm = FileManager.default
                if let attrs = try? fm.attributesOfItem(atPath: target.path),
                   let mod = attrs[.modificationDate] as? Date,
                   Date().timeIntervalSince(mod) < 7 * 86400 {
                    Task { @MainActor [weak self] in self?.activeIconDownloads.remove(safeKey) }
                    return
                }
                Task.detached(priority: .utility) {
                    defer {
                        Task { @MainActor [weak self] in self?.activeIconDownloads.remove(safeKey) }
                    }
                    var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 8)
                    req.httpMethod = "GET"
                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                          data.count <= 2 * 1024 * 1024,
                          let png = Self.downsampleIconToPNG(data, maxPixel: 96) else { return }
                    try? fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)
                    try? png.write(to: target, options: .atomic)
                    Self.pruneIconCache(in: iconsDir, limit: 64)
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.commandCenterKind)
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.tfRadarKind)
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.watchRadarKind)
                    WidgetCenter.shared.reloadTimelines(ofKind: Self.storeChartsKind)
                }
            }
        }
    }

    nonisolated private static func drainWidgetJoinedCodes(in dir: URL) -> [String: Date] {
        let url = dir.appendingPathComponent("widget_joined.json")
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([String: Date].self, from: data)) ?? [:]
        try? FileManager.default.removeItem(at: url)
        return decoded
    }

    nonisolated private static func writeSnapshot(_ snapshot: WidgetSharedSnapshot, to dir: URL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            let fileURL = dir.appendingPathComponent("snapshot.json")
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Silent best-effort: never block or surface widget sync failures to users.
        }
    }

    nonisolated private static func downsampleIconToPNG(_ data: Data, maxPixel: Int) -> Data? {
        let opts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg).pngData()
    }

    nonisolated private static func pruneIconCache(in dir: URL, limit: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > limit else { return }
        let sorted = urls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da.timeIntervalSinceReferenceDate > db.timeIntervalSinceReferenceDate
        }
        for stale in sorted.dropFirst(limit) {
            try? fm.removeItem(at: stale)
        }
    }
}
