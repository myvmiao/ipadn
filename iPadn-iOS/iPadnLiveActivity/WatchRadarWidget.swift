import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Watch & Price Drop Radar Entry

struct WatchRadarEntry: TimelineEntry {
    let date: Date
    let items: [WidgetSharedSnapshot.WatchItem]
    let page: Int
    let darkForced: Bool
    let lastRefreshedAt: Date?

    var dropItems: [WidgetSharedSnapshot.WatchItem] {
        items.filter { $0.isPriceDrop || $0.isFreeNow || $0.isTargetHit }
    }

    var latestCheckDate: Date? {
        let itemLatest = items.compactMap(\.checkedAt).max { a, b in
            a.timeIntervalSinceReferenceDate < b.timeIntervalSinceReferenceDate
        }
        switch (itemLatest, lastRefreshedAt) {
        case let (a?, b?):
            return a.timeIntervalSinceReferenceDate >= b.timeIntervalSinceReferenceDate ? a : b
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    static func placeholder() -> WatchRadarEntry {
        let now = Date()
        return WatchRadarEntry(
            date: now,
            items: [
                .init(
                    appID: "1", name: "Goodnotes 6", country: "US", version: "6.5.2",
                    price: 5.99, priceText: "$5.99", currency: "USD",
                    previousPrice: 9.99, previousPriceText: "$9.99", targetPrice: 6.0,
                    isPriceDrop: true, isFreeNow: false, isTargetHit: true, isDelisted: false,
                    changeSummary: "-40%", historyPrices: [9.99, 9.99, 8.99, 9.99, 7.99, 5.99],
                    checkedAt: now, iconKey: nil
                ),
                .init(
                    appID: "2", name: "Things 3", country: "US", version: "3.21",
                    price: 0, priceText: String(localized: "免费"), currency: "USD",
                    previousPrice: 9.99, previousPriceText: "$9.99", targetPrice: nil,
                    isPriceDrop: true, isFreeNow: true, isTargetHit: false, isDelisted: false,
                    changeSummary: String(localized: "限免"), historyPrices: [9.99, 9.99, 9.99, 0],
                    checkedAt: now, iconKey: nil
                ),
                .init(
                    appID: "3", name: "Procreate", country: "US", version: "5.3.10",
                    price: 12.99, priceText: "$12.99", currency: "USD",
                    previousPrice: nil, previousPriceText: nil, targetPrice: 9.99,
                    isPriceDrop: false, isFreeNow: false, isTargetHit: false, isDelisted: false,
                    changeSummary: nil, historyPrices: [12.99, 12.99, 12.99],
                    checkedAt: now, iconKey: nil
                ),
            ],
            page: 0,
            darkForced: false,
            lastRefreshedAt: now
        )
    }

    static func buildLive(refreshIfStale: Bool) async -> WatchRadarEntry {
        let shared = WidgetDataStore.loadSnapshot()
        let prefs = shared?.preferences ?? WidgetSharedSnapshot.Preferences()
        let darkForced = prefs.visualTheme == "midnight"

        let localByKey = Dictionary(
            uniqueKeysWithValues: WidgetDataStore.loadLocalWatchItems().map { ($0.id, $0) }
        )

        var items: [WidgetSharedSnapshot.WatchItem]
        if let sharedItems = shared?.watchItems, !sharedItems.isEmpty {
            items = sharedItems.map { item in
                if let local = localByKey[item.id],
                   let localDate = local.checkedAt,
                   (item.checkedAt.map { localDate.timeIntervalSinceReferenceDate > $0.timeIntervalSinceReferenceDate } ?? true) {
                    return local
                }
                return item
            }
        } else {
            items = WidgetDataStore.loadLocalWatchItems()
        }

        if refreshIfStale, !items.isEmpty {
            let newest = items.compactMap(\.checkedAt).max { a, b in
                a.timeIntervalSinceReferenceDate < b.timeIntervalSinceReferenceDate
            }
            let isStale = newest.map { Date().timeIntervalSince($0) > 45 * 60 } ?? true
            let missingIcon = items.prefix(5).contains { item in
                let key = item.iconKey ?? WidgetDataStore.safeKey("as_\(item.appID)")
                return WidgetDataStore.loadIcon(key: key) == nil
            }
            if isStale || missingIcon {
                let refreshed = await WidgetPriceProber.refreshBatch(items)
                if !refreshed.isEmpty {
                    WidgetDataStore.saveLocalWatchItems(refreshed)
                    items = refreshed
                }
            }
        }

        return WatchRadarEntry(
            date: Date(),
            items: items,
            page: WidgetDataStore.watchRadarPage,
            darkForced: darkForced,
            lastRefreshedAt: WidgetDataStore.watchRefreshedAt()
        )
    }
}

// MARK: - Provider & Widget

struct WatchRadarProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchRadarEntry { .placeholder() }

    func getSnapshot(in context: Context, completion: @escaping (WatchRadarEntry) -> Void) {
        if context.isPreview { completion(.placeholder()); return }
        Task { completion(await WatchRadarEntry.buildLive(refreshIfStale: false)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchRadarEntry>) -> Void) {
        Task {
            let entry = await WatchRadarEntry.buildLive(refreshIfStale: true)
            completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(30 * 60))))
        }
    }
}

struct WatchRadarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "app.local.iPadn.watch-radar", provider: WatchRadarProvider()) { entry in
            WatchRadarWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "降价与关注雷达"))
        .description(String(localized: "以价格走势折线图追踪关注应用的降价、限免与版本更新，支持桌面原地切换与刷新。"))
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
        .compatibleContentMarginsDisabled()
    }
}

// MARK: - Routes

private enum WatchRoutes {
    static let searchTab = URL(string: "ipadn://open?tab=search")!
    static func appDetail(id: String, country: String) -> URL {
        URL(string: "ipadn://app?id=\(id)&country=\(country)") ?? searchTab
    }
}

// MARK: - Swiss-Instrument Borderless Renderer

struct WatchRadarWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let entry: WatchRadarEntry

    private var ink: Color { WidgetStudio.ink(scheme, darkForced: entry.darkForced) }
    private var secondary: Color { WidgetStudio.secondaryInk(scheme, darkForced: entry.darkForced) }
    private var tertiary: Color { WidgetStudio.tertiaryInk(scheme, darkForced: entry.darkForced) }
    private var solidInk: Color { WidgetStudio.solidInk(scheme, darkForced: entry.darkForced, mode: mode) }
    private var inactiveDot: Color { WidgetStudio.inactiveDot(scheme, darkForced: entry.darkForced) }

    var body: some View {
        switch family {
        case .accessoryCircular:
            lockCircularView.widgetStudioCanvas(padded: false) { Color.clear }
        case .accessoryRectangular:
            lockRectangularView.widgetStudioCanvas(padded: false) { Color.clear }
        case .accessoryInline:
            lockInlineView.widgetStudioCanvas(padded: false) { Color.clear }
        case .systemSmall:
            smallView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        case .systemMedium:
            mediumView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        case .systemLarge:
            largeView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        default:
            mediumView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        }
    }

    // MARK: - Small (2x2) — Single-App Price Ticker + Sparkline

    @ViewBuilder
    private var smallView: some View {
        if !entry.items.isEmpty {
            let idx = entry.page % entry.items.count
            let item = entry.items[idx]
            let isHot = item.isFreeNow || item.isPriceDrop || item.isTargetHit
            let curveColor = isHot ? WidgetStudio.emerald : ink

            VStack(alignment: .leading, spacing: 0) {
                // Header (20pt exact Swiss baseline)
                HStack(spacing: 6) {
                    WidgetAppIcon(
                        iconKey: item.iconKey ?? WidgetDataStore.safeKey("as_\(item.appID)"),
                        fallbackTitle: item.name,
                        size: 20,
                        darkForced: entry.darkForced
                    )
                    Text(item.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if entry.items.count > 1 {
                        cycleGhostButton(compact: true)
                    } else {
                        ghostRefreshButton(showTimestamp: false)
                    }
                }
                .frame(height: 20)

                Spacer(minLength: 6)

                // Hero Price + Delta
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(item.priceText)
                        .font(.system(size: 26, weight: .semibold))
                        .tracking(-1.0)
                        .monospacedDigit()
                        .foregroundStyle(isHot ? WidgetStudio.emerald : ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .widgetNumericTransition()
                    if let badge = item.changeSummary {
                        Text(badge)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(item.isDelisted ? WidgetStudio.amber : (isHot ? WidgetStudio.emerald : secondary))
                            .lineLimit(1)
                    }
                }

                // Precision Vector Sparkline
                StudioSparkline(
                    values: item.historyPrices,
                    tint: curveColor,
                    targetValue: item.targetPrice,
                    lineWidth: 2.0,
                    showEndDot: true,
                    showFill: true,
                    darkForced: entry.darkForced
                )
                .frame(height: 36)
                .padding(.top, 5)

                Spacer(minLength: 6)

                // Footer Metadata
                HStack(spacing: 4) {
                    Text(verbatim: item.country)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(secondary)
                    if let prev = item.previousPriceText, isHot {
                        Text(verbatim: prev)
                            .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                            .strikethrough()
                            .foregroundStyle(tertiary)
                            .lineLimit(1)
                    } else if !item.version.isEmpty {
                        Text(verbatim: "v\(item.version)")
                            .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if entry.items.count > 1 {
                        Text(verbatim: "\(idx + 1)/\(entry.items.count)")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(tertiary)
                    } else {
                        Text(WidgetTimeText.shortRelative(since: item.checkedAt ?? entry.latestCheckDate))
                            .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                            .foregroundStyle(tertiary)
                    }
                }
            }
            .widgetURL(WatchRoutes.appDetail(id: item.appID, country: item.country))
        } else {
            // Editorial Empty State
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: "chart.line.downtrend.xyaxis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ink)
                    Spacer()
                    ghostRefreshButton(showTimestamp: false)
                }
                .frame(height: 20)
                Spacer(minLength: 8)
                Text(String(localized: "降价雷达"))
                    .font(.system(size: 14.5, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(ink)
                Text(String(localized: "关注任意应用即可追踪降价与限免"))
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(secondary)
                    .lineLimit(2)
                    .padding(.top, 3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .widgetURL(WatchRoutes.searchTab)
        }
    }

    // MARK: - Medium (4x2) — 3-Row Watch Table with Inline Sparklines

    private var mediumView: some View {
        let pageSize = 3
        let pageCount = max(1, Int(ceil(Double(entry.items.count) / Double(pageSize))))
        let activePage = entry.page % pageCount
        let start = activePage * pageSize
        let slice = entry.items.isEmpty ? [] : Array(entry.items[start..<min(entry.items.count, start + pageSize)])

        return VStack(alignment: .leading, spacing: 0) {
            watchHeader(page: activePage, pageCount: pageCount, showTimestamp: pageCount <= 1)
                .padding(.bottom, 6)

            if slice.isEmpty {
                emptyBanner(compact: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(slice.enumerated()), id: \.element.id) { idx, item in
                        watchRow(item: item, compact: true)
                        if idx < slice.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 33)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .widgetURL(WatchRoutes.searchTab)
    }

    // MARK: - Large (4x4) — Hero Sparkline Spotlight + 4-Row Table

    private var largeView: some View {
        let hero = entry.items.first
        let rest = Array(entry.items.dropFirst())
        let pageSize = 4
        let pageCount = max(1, Int(ceil(Double(max(1, rest.count)) / Double(pageSize))))
        let activePage = entry.page % pageCount
        let start = activePage * pageSize
        let slice = rest.isEmpty ? [] : Array(rest[start..<min(rest.count, start + pageSize)])

        return VStack(alignment: .leading, spacing: 0) {
            watchHeader(page: activePage, pageCount: pageCount, showTimestamp: true)
                .padding(.bottom, 10)

            if let hero {
                let isHot = hero.isFreeNow || hero.isPriceDrop || hero.isTargetHit
                let curveColor = isHot ? WidgetStudio.emerald : ink

                // Spotlight Hero Card with Large Sparkline
                Link(destination: WatchRoutes.appDetail(id: hero.appID, country: hero.country)) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 10) {
                            WidgetAppIcon(
                                iconKey: hero.iconKey ?? WidgetDataStore.safeKey("as_\(hero.appID)"),
                                fallbackTitle: hero.name,
                                size: 34,
                                darkForced: entry.darkForced
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hero.name)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .tracking(-0.2)
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    Text(verbatim: hero.country)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(secondary)
                                    if !hero.version.isEmpty {
                                        Text(verbatim: "v\(hero.version)")
                                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                                            .foregroundStyle(tertiary)
                                    }
                                    if let badge = hero.changeSummary {
                                        Text(badge)
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isHot ? WidgetStudio.emerald : secondary)
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(hero.priceText)
                                    .font(.system(size: 18, weight: .semibold))
                                    .tracking(-0.5)
                                    .monospacedDigit()
                                    .foregroundStyle(isHot ? WidgetStudio.emerald : ink)
                                if let prev = hero.previousPriceText, isHot {
                                    Text(verbatim: prev)
                                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                                        .strikethrough()
                                        .foregroundStyle(tertiary)
                                }
                            }
                        }

                        StudioSparkline(
                            values: hero.historyPrices,
                            tint: curveColor,
                            targetValue: hero.targetPrice,
                            lineWidth: 2.0,
                            showEndDot: true,
                            showFill: true,
                            darkForced: entry.darkForced
                        )
                        .frame(height: 36)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .studioSoftCard(scheme: scheme, darkForced: entry.darkForced, mode: mode, radius: 14)
                }
                .padding(.bottom, 8)

                if !slice.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(slice.enumerated()), id: \.element.id) { idx, item in
                            watchRow(item: item, compact: false)
                            if idx < slice.count - 1 {
                                StudioWhisperRule(darkForced: entry.darkForced)
                                    .padding(.leading, 35)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    Spacer(minLength: 0)
                }

                HStack {
                    Text(String(localized: "上次检测：\(WidgetTimeText.shortRelative(since: entry.latestCheckDate))"))
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(tertiary)
                    Spacer()
                    Link(destination: WatchRoutes.searchTab) {
                        HStack(spacing: 3) {
                            Text(String(localized: "管理关注"))
                                .font(.system(size: 11, weight: .semibold))
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(secondary)
                    }
                }
            } else {
                emptyBanner(compact: false)
            }
        }
        .widgetURL(WatchRoutes.searchTab)
    }

    // MARK: - Lock Screen Accessories

    private var lockCircularView: some View {
        let drops = entry.dropItems.count
        return ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: drops > 0 ? "tag.fill" : "chart.line.downtrend.xyaxis")
                    .font(.system(size: 11, weight: .semibold))
                Text(drops > 0 ? "\(drops)" : "\(entry.items.count)")
                    .font(.system(size: 16, weight: .semibold))
                    .monospacedDigit()
                    .widgetNumericTransition()
            }
        }
        .widgetURL(entry.items.first.map { WatchRoutes.appDetail(id: $0.appID, country: $0.country) } ?? WatchRoutes.searchTab)
    }

    private var lockRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "chart.line.downtrend.xyaxis").font(.system(size: 10.5, weight: .semibold))
                Text(String(localized: "降价雷达")).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                if !entry.dropItems.isEmpty {
                    Text(String(localized: "\(entry.dropItems.count) 降价"))
                        .font(.system(size: 10, weight: .semibold))
                        .opacity(0.85)
                }
            }
            if let top = entry.items.first {
                HStack(spacing: 4) {
                    Text(top.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(top.priceText).font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                }
                .privacySensitive()
                if let prev = top.previousPriceText, top.isPriceDrop || top.isFreeNow {
                    Text(verbatim: "\(prev) → \(top.priceText) · \(top.country)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .opacity(0.8)
                        .lineLimit(1)
                } else {
                    Text(String(localized: "关注 \(entry.items.count) 款 · \(WidgetTimeText.shortRelative(since: entry.latestCheckDate))"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .opacity(0.75)
                        .lineLimit(1)
                }
            } else {
                Text(String(localized: "关注应用即可实时监控降价与限免"))
                    .font(.system(size: 11)).opacity(0.8).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.items.first.map { WatchRoutes.appDetail(id: $0.appID, country: $0.country) } ?? WatchRoutes.searchTab)
    }

    private var lockInlineView: some View {
        let drops = entry.dropItems.count
        return Group {
            if drops > 0, let top = entry.dropItems.first {
                Label(String(localized: "\(top.name) \(top.priceText)"), systemImage: "tag.fill")
            } else {
                Label(String(localized: "iPadn · 监控 \(entry.items.count) 款应用"), systemImage: "chart.line.downtrend.xyaxis")
            }
        }
        .widgetURL(entry.items.first.map { WatchRoutes.appDetail(id: $0.appID, country: $0.country) } ?? WatchRoutes.searchTab)
    }

    // MARK: - Subcomponents

    private func watchHeader(page: Int, pageCount: Int, showTimestamp: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "chart.line.downtrend.xyaxis")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(ink)
            Text(String(localized: "降价与关注"))
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(ink)
                .lineLimit(1)

            if !entry.dropItems.isEmpty {
                HStack(spacing: 4) {
                    StudioDot(color: WidgetStudio.emerald, size: 5)
                    Text(String(localized: "\(entry.dropItems.count) 降价"))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WidgetStudio.emerald)
                }
            } else if !entry.items.isEmpty {
                Text(String(localized: "\(entry.items.count) 关注"))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(secondary)
            }

            Spacer(minLength: 2)

            if pageCount > 1, #available(iOS 17.0, *) {
                Button(intent: CycleWatchRadarIntent()) {
                    Text(verbatim: "\(page + 1)/\(pageCount)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 8)
                        .frame(height: 23)
                        .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                }
                .buttonStyle(.plain)
                .compatibleInvalidatableContent()
            }

            ghostRefreshButton(showTimestamp: showTimestamp)
        }
        .frame(height: 22)
    }

    private func watchRow(item: WidgetSharedSnapshot.WatchItem, compact: Bool) -> some View {
        let isHot = item.isFreeNow || item.isPriceDrop || item.isTargetHit
        let curveColor = isHot ? WidgetStudio.emerald : secondary
        return Link(destination: WatchRoutes.appDetail(id: item.appID, country: item.country)) {
            HStack(spacing: 9) {
                WidgetAppIcon(
                    iconKey: item.iconKey ?? WidgetDataStore.safeKey("as_\(item.appID)"),
                    fallbackTitle: item.name,
                    size: compact ? 24 : 26,
                    darkForced: entry.darkForced
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.system(size: compact ? 12.5 : 13, weight: .medium))
                        .tracking(-0.15)
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(verbatim: item.country)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(tertiary)
                        if let badge = item.changeSummary {
                            Text(badge)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(item.isDelisted ? WidgetStudio.amber : (isHot ? WidgetStudio.emerald : secondary))
                                .lineLimit(1)
                        } else if !item.version.isEmpty {
                            Text(verbatim: "v\(item.version)")
                                .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 4)

                StudioSparkline(
                    values: item.historyPrices,
                    tint: curveColor,
                    lineWidth: 1.5,
                    showEndDot: true,
                    showFill: false,
                    darkForced: entry.darkForced
                )
                .frame(width: 40, height: 18)

                VStack(alignment: .trailing, spacing: 1) {
                    Text(item.priceText)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isHot ? WidgetStudio.emerald : ink)
                        .lineLimit(1)
                    if let prev = item.previousPriceText, isHot {
                        Text(verbatim: prev)
                            .font(.system(size: 9, weight: .regular, design: .monospaced))
                            .strikethrough()
                            .foregroundStyle(tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: 46, alignment: .trailing)
            }
            .padding(.vertical, compact ? 4 : 6)
        }
    }

    private func emptyBanner(compact: Bool) -> some View {
        VStack(spacing: compact ? 4 : 7) {
            Spacer(minLength: 0)
            if !compact {
                Image(systemName: "chart.line.downtrend.xyaxis")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(ink)
            }
            Text(String(localized: "尚未添加关注应用"))
                .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(ink)
            Text(String(localized: "在应用详情页点「关注」即可在桌面实时追踪降价与限免"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func cycleGhostButton(compact: Bool) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: CycleWatchRadarIntent()) {
                Image(systemName: "chevron.forward.2")
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                    .foregroundStyle(secondary)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
            .accessibilityLabel(String(localized: "切换关注应用"))
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func ghostRefreshButton(showTimestamp: Bool) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: RefreshWatchRadarIntent()) {
                HStack(spacing: 4) {
                    if showTimestamp {
                        Text(WidgetTimeText.shortRelative(since: entry.latestCheckDate))
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(tertiary)
                    }
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(secondary)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
            .accessibilityLabel(String(localized: "刷新关注价格"))
        } else {
            EmptyView()
        }
    }
}
