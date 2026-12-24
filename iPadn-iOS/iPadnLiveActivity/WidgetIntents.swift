import AppIntents
import Foundation
import WidgetKit

// MARK: - Interactive In-Place Widget Intents (Zero App Launch, iOS 17+)
//
// Paired with `scripts/xtool_postbuild.py` generating `Metadata.appintents/extract.actionsdata`
// so `Button(intent:)` executes directly inside `iPadnLiveActivity.appex` without opening iPadn
// on both xtool and Xcode builds.

@available(iOS 17.0, *)
struct RefreshCommandCenterIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新控制台状态"
    static var description = IntentDescription("立即重新读取回环连接与待更新快照。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        WidgetDataStore.clearRecentExternalLoopbackOverride()
        var builtInConnected = false
        if let connected = await WidgetLoopbackController.readCurrentConnected() {
            WidgetDataStore.saveRecentLoopbackState(connected)
            builtInConnected = connected
        }
        if !builtInConnected {
            let snap = WidgetDataStore.loadSnapshot()
            _ = await WidgetLoopbackController.probeExternalReachable(
                hintPort: snap?.loopbackPort,
                hintBootTime: snap?.loopbackBootTime
            )
        }
        WidgetDataStore.saveCommandRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.shortcuts")
        return .result()
    }
}

@available(iOS 17.0, *)
struct ToggleWidgetLoopbackIntent: AppIntent {
    static var title: LocalizedStringResource = "切换内置回环"
    static var description = IntentDescription("在桌面直接开启或关闭 iPadn 内置 10.7.0.1 回环。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        WidgetDataStore.clearRecentExternalLoopbackOverride()
        _ = await WidgetLoopbackController.toggleDirectIfAuthorized()
        WidgetDataStore.saveCommandRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.shortcuts")
        return .result()
    }
}

@available(iOS 17.0, *)
struct RefreshTFRadarIntent: AppIntent {
    static var title: LocalizedStringResource = "立即刷新 TestFlight 空位"
    static var description = IntentDescription("无需打开应用，直接无登录态检测公开测试名额。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        var targets: [WidgetSharedSnapshot.TFWatchedItem] = []
        if let shared = WidgetDataStore.loadSnapshot() {
            let parsedCustom = WidgetTFProber.parseCustomCodes(shared.preferences?.tfCustomCodes ?? "")
            let independent = Dictionary(uniqueKeysWithValues: WidgetDataStore.loadIndependentTFWatches().map { ($0.code, $0) })
            targets = shared.tfWatches
            let existing = Set(targets.map(\.code))
            for code in parsedCustom where !existing.contains(code) {
                targets.append(independent[code] ?? WidgetSharedSnapshot.TFWatchedItem(code: code, name: "TestFlight \(code)", state: "unknown", lastCheckedAt: nil, iconKey: nil))
            }
        }
        if targets.isEmpty {
            targets = WidgetDataStore.loadIndependentTFWatches()
        }
        if !targets.isEmpty {
            let refreshed = await WidgetTFProber.probeBatch(targets)
            WidgetDataStore.saveIndependentTFWatches(refreshed)
        }
        WidgetDataStore.saveTFRadarRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.tf-radar")
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.shortcuts")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CycleTFRadarPageIntent: AppIntent {
    static var title: LocalizedStringResource = "翻看更多 TestFlight 监测项"
    static var description = IntentDescription("在小组件内切换下一组监测中的测试版。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        WidgetDataStore.tfRadarPage = WidgetDataStore.tfRadarPage + 1
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.tf-radar")
        return .result()
    }
}

@available(iOS 17.0, *)
struct JoinTestFlightSlotIntent: AppIntent {
    static var title: LocalizedStringResource = "直接加入 TestFlight 测试"
    static var description = IntentDescription("无需打开应用，在桌面直接接受公开测试邀请。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    @Parameter(title: "邀请码")
    var code: String

    init() {
        self.code = ""
    }

    init(code: String) {
        self.code = code
    }

    func perform() async throws -> some IntentResult {
        let clean = WidgetTFProber.extractCode(from: code) ?? code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .result() }

        // Phase 1: Instant optimistic visual feedback ("加入中…") before network round-trip.
        WidgetDataStore.updateLocalTFWatchState(code: clean, state: "joining")
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.tf-radar")
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.shortcuts")
        try? await Task.sleep(nanoseconds: 180_000_000)

        // Phase 2: Execute signed TestFlight invite acceptance directly in extension.
        let outcome = await WidgetTFDirectJoiner.join(code: clean)
        switch outcome {
        case .joined(let name), .alreadyJoined(let name):
            WidgetDataStore.updateLocalTFWatchState(code: clean, state: "joined", name: name)
            WidgetDataStore.recordWidgetJoined(code: clean)
        case .full:
            WidgetDataStore.updateLocalTFWatchState(code: clean, state: "full")
        case .closed:
            WidgetDataStore.updateLocalTFWatchState(code: clean, state: "closed")
        case .invalid:
            WidgetDataStore.updateLocalTFWatchState(code: clean, state: "invalid")
        case .unavailable, .failed:
            let fresh = await WidgetTFProber.probe(code: clean)
            WidgetDataStore.updateLocalTFWatchState(code: clean, state: fresh.state, name: fresh.name)
        }
        WidgetDataStore.saveTFRadarRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.tf-radar")
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.shortcuts")
        return .result()
    }
}

@available(iOS 17.0, *)
struct RefreshWatchRadarIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新关注与降价雷达"
    static var description = IntentDescription("在桌面原地查询关注应用的最新商店价格与版本。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        var items = WidgetDataStore.loadSnapshot()?.watchItems ?? []
        if items.isEmpty { items = WidgetDataStore.loadLocalWatchItems() }
        if !items.isEmpty {
            let refreshed = await WidgetPriceProber.refreshBatch(items)
            WidgetDataStore.saveLocalWatchItems(refreshed)
        }
        WidgetDataStore.saveWatchRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.watch-radar")
        return .result()
    }
}

@available(iOS 17.0, *)
struct CycleWatchRadarIntent: AppIntent {
    static var title: LocalizedStringResource = "切换关注应用"
    static var description = IntentDescription("在降价雷达小组件内原地翻看下一款或下一页关注应用。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        WidgetDataStore.watchRadarPage = WidgetDataStore.watchRadarPage + 1
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.watch-radar")
        return .result()
    }
}

@available(iOS 17.0, *)
struct ToggleChartKindIntent: AppIntent {
    static var title: LocalizedStringResource = "切换免费榜与付费榜"
    static var description = IntentDescription("在商店排行榜小组件内原地切换免费榜或付费榜。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        let next = WidgetDataStore.selectedChartKind == "paid" ? "free" : "paid"
        WidgetDataStore.selectedChartKind = next
        let country = WidgetDataStore.loadSnapshot()?.watchCountry ?? "CN"
        if WidgetDataStore.loadLocalChart(kind: next).isEmpty {
            let fetched = await WidgetChartFetcher.fetch(kind: next, country: country, limit: 6)
            if !fetched.isEmpty {
                WidgetDataStore.saveLocalChart(fetched, kind: next)
            }
        }
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.store-charts")
        return .result()
    }
}

@available(iOS 17.0, *)
struct RefreshStoreChartsIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新商店排行榜"
    static var description = IntentDescription("在桌面直接拉取最新 App Store 排行榜。")
    static var openAppWhenRun = false
    static var isDiscoverable = false

    func perform() async throws -> some IntentResult {
        let kind = WidgetDataStore.selectedChartKind
        let country = WidgetDataStore.loadSnapshot()?.watchCountry ?? "CN"
        let fetched = await WidgetChartFetcher.fetch(kind: kind, country: country, limit: 6)
        if !fetched.isEmpty {
            WidgetDataStore.saveLocalChart(fetched, kind: kind)
        }
        WidgetDataStore.saveChartsRefreshedAt(Date())
        WidgetCenter.shared.reloadTimelines(ofKind: "app.local.iPadn.store-charts")
        return .result()
    }
}
