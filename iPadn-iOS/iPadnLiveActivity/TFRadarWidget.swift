import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Unified TestFlight Radar Entry

struct TFRadarEntry: TimelineEntry {
    let date: Date
    let watches: [WidgetSharedSnapshot.TFWatchedItem]
    let discovery: [WidgetSharedSnapshot.TFDiscoveryItem]
    let page: Int
    let darkForced: Bool
    let privacyMode: Bool
    let lastRefreshedAt: Date?
    let directJoinReady: Bool

    var openItems: [WidgetSharedSnapshot.TFWatchedItem] {
        watches.filter { $0.state == "open" || $0.state == "joining" }
    }

    var joinedCount: Int {
        watches.filter { $0.state == "joined" }.count
    }

    var allJoined: Bool {
        !watches.isEmpty && watches.allSatisfy { $0.state == "joined" }
    }

    var allFullOrClosed: Bool {
        !watches.isEmpty && watches.allSatisfy {
            $0.state == "full" || $0.state == "closed" || $0.state == "invalid"
        }
    }

    var prioritizedWatches: [WidgetSharedSnapshot.TFWatchedItem] {
        watches.sorted { a, b in
            let ra = Self.rank(a.state)
            let rb = Self.rank(b.state)
            if ra != rb { return ra > rb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var latestCheckDate: Date? {
        let watchLatest = watches.compactMap(\.lastCheckedAt).max { a, b in
            a.timeIntervalSinceReferenceDate < b.timeIntervalSinceReferenceDate
        }
        switch (watchLatest, lastRefreshedAt) {
        case let (a?, b?):
            return a.timeIntervalSinceReferenceDate >= b.timeIntervalSinceReferenceDate ? a : b
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    private static func rank(_ state: String) -> Int {
        switch state {
        case "joining": return 6
        case "open": return 5
        case "full": return 4
        case "unknown": return 3
        case "rateLimited": return 2
        case "joined": return 1
        default: return 0
        }
    }

    static func placeholder() -> TFRadarEntry {
        let now = Date()
        return TFRadarEntry(
            date: now,
            watches: [
                .init(code: "3BdkA5c3", name: "Telegram Beta", state: "open", lastCheckedAt: now, iconKey: nil),
                .init(code: "K9mP2xQ1", name: "WhatsApp Beta", state: "full", lastCheckedAt: now.addingTimeInterval(-300), iconKey: nil),
                .init(code: "R7vN4wL8", name: "Discord Beta", state: "full", lastCheckedAt: now.addingTimeInterval(-420), iconKey: nil),
                .init(code: "T5bH8jC2", name: "TestApp Pro", state: "joined", lastCheckedAt: now.addingTimeInterval(-900), iconKey: nil),
            ],
            discovery: [
                .init(code: "A1bC2dE3", name: "Craft Beta", sourceName: "Departures", statusHint: "open"),
                .init(code: "F4gH5iJ6", name: "Reeder Classic", sourceName: "Departures", statusHint: nil),
            ],
            page: 0,
            darkForced: false,
            privacyMode: false,
            lastRefreshedAt: now,
            directJoinReady: true
        )
    }

    static func buildLive(liveProbeIfStale: Bool) async -> TFRadarEntry {
        let shared = WidgetDataStore.loadSnapshot()
        let prefs = shared?.preferences ?? WidgetSharedSnapshot.Preferences()
        let darkForced = prefs.visualTheme == "midnight"
        let independent = WidgetDataStore.loadIndependentTFWatches()
        let independentByCode = Dictionary(uniqueKeysWithValues: independent.map { ($0.code, $0) })

        var items: [WidgetSharedSnapshot.TFWatchedItem] = []
        let parsedCustom = WidgetTFProber.parseCustomCodes(prefs.tfCustomCodes)

        if let sharedWatches = shared?.tfWatches, !sharedWatches.isEmpty {
            items = sharedWatches.map { item in
                let iconKey = item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)")
                var merged = item
                merged.iconKey = iconKey
                if let local = independentByCode[item.code] {
                    if let localDate = local.lastCheckedAt,
                       (item.lastCheckedAt.map { localDate.timeIntervalSinceReferenceDate > $0.timeIntervalSinceReferenceDate } ?? true) {
                        if local.state == "joining", Date().timeIntervalSince(localDate) > 25 {
                            merged.state = item.state
                        } else {
                            merged.state = (item.state == "joined") ? "joined" : local.state
                        }
                        merged.lastCheckedAt = localDate
                    }
                    if WidgetTFProber.isFallbackName(merged.name, code: merged.code),
                       !WidgetTFProber.isFallbackName(local.name, code: local.code) {
                        merged.name = local.name
                    }
                }
                return merged
            }
            let existing = Set(items.map(\.code))
            for code in parsedCustom where !existing.contains(code) {
                items.append(independentByCode[code] ?? WidgetSharedSnapshot.TFWatchedItem(code: code, name: "TestFlight \(code)", state: "unknown", lastCheckedAt: nil, iconKey: WidgetDataStore.safeKey("tf_\(code)")))
            }
        } else if !parsedCustom.isEmpty {
            items = parsedCustom.map { code in
                independentByCode[code] ?? WidgetSharedSnapshot.TFWatchedItem(code: code, name: "TestFlight \(code)", state: "unknown", lastCheckedAt: nil, iconKey: WidgetDataStore.safeKey("tf_\(code)"))
            }
        } else {
            items = independent
        }

        if liveProbeIfStale, !items.isEmpty {
            let newest = items.compactMap(\.lastCheckedAt).max { a, b in
                a.timeIntervalSinceReferenceDate < b.timeIntervalSinceReferenceDate
            }
            let isStale = newest.map { Date().timeIntervalSince($0) > 12 * 60 } ?? true
            let needsEnrichment = items.prefix(5).contains { item in
                let key = item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)")
                return WidgetTFProber.isFallbackName(item.name, code: item.code) || WidgetDataStore.loadIcon(key: key) == nil
            }
            if isStale || needsEnrichment {
                let probed = await WidgetTFProber.probeBatch(items)
                WidgetDataStore.saveIndependentTFWatches(probed)
                items = probed
            }
        }

        return TFRadarEntry(
            date: Date(),
            watches: items,
            discovery: shared?.tfDiscovery ?? [],
            page: WidgetDataStore.tfRadarPage,
            darkForced: darkForced,
            privacyMode: shared?.privacyMode ?? false,
            lastRefreshedAt: WidgetDataStore.tfRadarRefreshedAt(),
            directJoinReady: (shared?.tfDirectJoinReady == true) || WidgetTFDirectJoiner.isAvailable
        )
    }
}

// MARK: - Provider & Widget

struct TFRadarProvider: TimelineProvider {
    func placeholder(in context: Context) -> TFRadarEntry { .placeholder() }

    func getSnapshot(in context: Context, completion: @escaping (TFRadarEntry) -> Void) {
        if context.isPreview { completion(.placeholder()); return }
        Task { completion(await TFRadarEntry.buildLive(liveProbeIfStale: false)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TFRadarEntry>) -> Void) {
        Task {
            let entry = await TFRadarEntry.buildLive(liveProbeIfStale: true)
            completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(15 * 60))))
        }
    }
}

struct TFRadarWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "app.local.iPadn.tf-radar", provider: TFRadarProvider()) { entry in
            TFRadarWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "TestFlight 空位雷达"))
        .description(String(localized: "实时盯守公开测试名额，放出空位立即高亮提示并支持桌面原地刷新。"))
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

private enum TFRoutes {
    static let invitesHub = URL(string: "ipadn://open?route=tf-invites")!
    static func join(code: String) -> URL {
        URL(string: "ipadn://tf-join?code=\(code)") ?? invitesHub
    }
}

// MARK: - Swiss-Instrument Borderless Renderer

struct TFRadarWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let entry: TFRadarEntry

    private var ink: Color { WidgetStudio.ink(scheme, darkForced: entry.darkForced) }
    private var secondary: Color { WidgetStudio.secondaryInk(scheme, darkForced: entry.darkForced) }
    private var tertiary: Color { WidgetStudio.tertiaryInk(scheme, darkForced: entry.darkForced) }
    private var solidInk: Color { WidgetStudio.solidInk(scheme, darkForced: entry.darkForced, mode: mode) }
    private var skyColor: Color { WidgetStudio.sky(scheme, darkForced: entry.darkForced) }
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

    // MARK: - Small (2x2) — Sculpted Radar Instrument

    @ViewBuilder
    private var smallView: some View {
        if let open = entry.openItems.first {
            // HIGH-CONTRAST OPEN CARD (exact Swiss alignment + direct zero-launch join!)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5.5) {
                    StudioDot(color: WidgetStudio.emerald, size: 6)
                    Text(String(localized: "有空位"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WidgetStudio.emerald)
                    Spacer(minLength: 2)
                    ghostRefreshButton(showTimestamp: false)
                }
                .frame(height: 20)

                Spacer(minLength: 8)

                HStack(alignment: .center, spacing: 10) {
                    WidgetAppIcon(iconKey: open.iconKey ?? WidgetDataStore.safeKey("tf_\(open.code)"), fallbackTitle: open.name, size: 38, isTestFlight: true, darkForced: entry.darkForced)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(open.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(ink)
                            .lineLimit(1)
                        Text(verbatim: open.code)
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                    }
                    .frame(height: 38, alignment: .center)
                }

                Spacer(minLength: 10)

                if open.state == "joining" {
                    HStack(spacing: 5) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                        Text(String(localized: "加入中…"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                    .compatibleInvalidatableContent()
                } else {
                    directJoinAction(code: open.code) {
                        HStack(spacing: 5) {
                            WidgetTestFlightGlyph(size: 11, tint: solidInk)
                            Text(String(localized: "立即加入"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(solidInk)
                        .frame(maxWidth: .infinity)
                        .frame(height: 29)
                        .studioSolidCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                    }
                }
            }
            .widgetURL(TFRoutes.join(code: open.code))
        } else if !entry.watches.isEmpty {
            // SWISS PRECISION RADAR INSTRUMENT
            let total = entry.watches.count
            let joined = entry.joinedCount
            let ringFraction = total > 0 ? Double(joined) / Double(total) : 0

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5.5) {
                    WidgetTestFlightGlyph(size: 14, tint: ink)
                    Text(String(localized: "空位雷达"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .tracking(-0.15)
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    ghostRefreshButton(showTimestamp: false)
                }
                .frame(height: 20)

                Spacer(minLength: 6)

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "开放空位"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondary)
                    HStack(alignment: .center, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text("0")
                                .font(.system(size: 36, weight: .semibold))
                                .tracking(-1.5)
                                .monospacedDigit()
                                .foregroundStyle(ink)
                                .widgetNumericTransition()
                            Text(verbatim: "/\(total)")
                                .font(.system(size: 13.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(tertiary)
                        }

                        Spacer(minLength: 4)

                        StudioMicroRing(
                            progress: ringFraction,
                            tint: joined > 0 ? WidgetStudio.emerald : WidgetStudio.ringTrack(scheme, darkForced: entry.darkForced, mode: mode),
                            size: 36,
                            lineWidth: 2.8,
                            darkForced: entry.darkForced
                        ) {
                            Text(verbatim: "\(joined)/\(total)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(joined > 0 ? ink : secondary)
                        }
                    }
                }

                // Real app icon strip + per-app color status bar
                HStack(spacing: 6) {
                    ForEach(Array(entry.prioritizedWatches.prefix(4).enumerated()), id: \.element.id) { _, item in
                        VStack(spacing: 3.5) {
                            WidgetAppIcon(
                                iconKey: item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)"),
                                fallbackTitle: item.name,
                                size: 22,
                                isTestFlight: true,
                                darkForced: entry.darkForced
                            )
                            Capsule(style: .continuous)
                                .fill(slotBarColor(for: item.state))
                                .frame(height: 3)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.top, 6)

                Spacer(minLength: 8)

                // Split status / timestamp footer
                HStack(spacing: 4) {
                    StudioDot(
                        color: entry.allJoined ? WidgetStudio.emerald : inactiveDot,
                        size: 5
                    )
                    Text(smallShortStatusLabel)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(WidgetTimeText.shortRelative(since: entry.latestCheckDate))
                        .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(tertiary)
                        .lineLimit(1)
                }
            }
            .widgetURL(TFRoutes.invitesHub)
        } else {
            // CLEAN EDITORIAL EMPTY STATE
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    WidgetTestFlightGlyph(size: 18, tint: ink)
                    Spacer()
                    ghostRefreshButton(showTimestamp: false)
                }
                Spacer(minLength: 10)
                Text(String(localized: "空位雷达"))
                    .font(.system(size: 14.5, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(ink)
                Text(String(localized: "添加公开测试链接即可自动盯守名额"))
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(secondary)
                    .lineLimit(2)
                    .padding(.top, 3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .widgetURL(TFRoutes.invitesHub)
        }
    }

    private var smallShortStatusLabel: String {
        if entry.allJoined {
            return String(localized: "全部已加入")
        } else if entry.allFullOrClosed {
            return String(localized: "全部已满")
        } else {
            return String(localized: "暂无空位")
        }
    }

    // MARK: - Medium (4x2) — Borderless Editorial Rows

    private var mediumView: some View {
        let sorted = entry.prioritizedWatches
        let pageSize = 3
        let pageCount = max(1, Int(ceil(Double(sorted.count) / Double(pageSize))))
        let activePage = entry.page % pageCount
        let start = activePage * pageSize
        let slice = sorted.isEmpty ? [] : Array(sorted[start..<min(sorted.count, start + pageSize)])

        return VStack(alignment: .leading, spacing: 0) {
            radarHeader(page: activePage, pageCount: pageCount, showTimestamp: pageCount <= 1)
                .padding(.bottom, 8)

            if slice.isEmpty {
                emptyBanner(compact: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(slice.enumerated()), id: \.element.id) { idx, item in
                        radarRow(item: item, compact: true)
                        if idx < slice.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 35)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .widgetURL(TFRoutes.invitesHub)
    }

    // MARK: - Large (4x4) — Dual-Section Borderless Radar

    private var largeView: some View {
        let sorted = entry.prioritizedWatches
        let showDiscovery = !entry.discovery.isEmpty
        let pageSize = showDiscovery ? 4 : 6
        let pageCount = max(1, Int(ceil(Double(sorted.count) / Double(pageSize))))
        let activePage = entry.page % pageCount
        let start = activePage * pageSize
        let slice = sorted.isEmpty ? [] : Array(sorted[start..<min(sorted.count, start + pageSize)])

        return VStack(alignment: .leading, spacing: 0) {
            radarHeader(page: activePage, pageCount: pageCount, showTimestamp: true)
                .padding(.bottom, 9)

            if slice.isEmpty {
                emptyBanner(compact: false)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(slice.enumerated()), id: \.element.id) { idx, item in
                        radarRow(item: item, compact: false)
                        if idx < slice.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 40)
                        }
                    }
                }
            }

            if showDiscovery {
                HStack {
                    Text(String(localized: "公开源精选"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(secondary)
                    Spacer()
                    Text(entry.discovery.first?.sourceName ?? "TestFlight")
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(tertiary)
                }
                .padding(.top, 12)
                .padding(.bottom, 4)

                VStack(spacing: 0) {
                    let disc = Array(entry.discovery.prefix(2))
                    ForEach(Array(disc.enumerated()), id: \.element.id) { idx, item in
                        Link(destination: TFRoutes.join(code: item.code)) {
                            HStack(spacing: 8) {
                                WidgetTestFlightGlyph(size: 12.5, tint: secondary)
                                Text(item.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if item.statusHint == "open" {
                                    HStack(spacing: 4) {
                                        StudioDot(color: WidgetStudio.emerald, size: 5)
                                        Text(String(localized: "开放"))
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(WidgetStudio.emerald)
                                    }
                                } else {
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(tertiary)
                                }
                            }
                            .padding(.vertical, 6.5)
                        }
                        if idx < disc.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 20)
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            HStack {
                Text(String(localized: "上次检测：\(WidgetTimeText.shortRelative(since: entry.latestCheckDate))"))
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(tertiary)
                Spacer()
                Link(destination: TFRoutes.invitesHub) {
                    HStack(spacing: 3) {
                        Text(String(localized: "管理监测"))
                            .font(.system(size: 11, weight: .semibold))
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(secondary)
                }
            }
        }
        .widgetURL(TFRoutes.invitesHub)
    }

    // MARK: - Lock Screen Accessories

    private var lockCircularView: some View {
        let openCount = entry.openItems.count
        return ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                WidgetTestFlightGlyph(size: 13, tint: .primary)
                Text(openCount > 0 ? "\(openCount)" : "\(entry.watches.count)")
                    .font(.system(size: 16, weight: .semibold))
                    .monospacedDigit()
                    .widgetNumericTransition()
            }
        }
        .widgetURL(entry.openItems.first.map { TFRoutes.join(code: $0.code) } ?? TFRoutes.invitesHub)
    }

    private var lockRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                WidgetTestFlightGlyph(size: 11, tint: .primary)
                Text(String(localized: "TestFlight 雷达"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text(verbatim: "\(entry.openItems.count)/\(entry.watches.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .opacity(0.8)
            }
            if let open = entry.openItems.first {
                Text(open.name).font(.system(size: 12, weight: .medium)).lineLimit(1).privacySensitive()
                Text(String(localized: "有空位开放 · 点击立即加入")).font(.system(size: 11)).opacity(0.85).lineLimit(1)
            } else if !entry.watches.isEmpty {
                Text(String(localized: "监测 \(entry.watches.count) 项 · 暂无空位")).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Text(String(localized: "更新于 \(WidgetTimeText.shortRelative(since: entry.latestCheckDate))")).font(.system(size: 10.5, design: .monospaced)).opacity(0.75).lineLimit(1)
            } else {
                Text(String(localized: "点击添加公开测试邀请码")).font(.system(size: 11.5)).opacity(0.8).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.openItems.first.map { TFRoutes.join(code: $0.code) } ?? TFRoutes.invitesHub)
    }

    private var lockInlineView: some View {
        let openCount = entry.openItems.count
        return Group {
            if openCount > 0 {
                Label(String(localized: "TestFlight · \(openCount) 个空位开放"), systemImage: "sparkles")
            } else {
                Label(String(localized: "TestFlight · 监测 \(entry.watches.count) 项"), systemImage: "dot.radiowaves.left.and.right")
            }
        }
        .widgetURL(entry.openItems.first.map { TFRoutes.join(code: $0.code) } ?? TFRoutes.invitesHub)
    }

    // MARK: - Subcomponents

    private func radarHeader(page: Int, pageCount: Int, showTimestamp: Bool) -> some View {
        HStack(spacing: 6) {
            WidgetTestFlightGlyph(size: 14.5, tint: ink)
            Text(String(localized: "TestFlight 雷达"))
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(ink)
                .lineLimit(1)

            if !entry.openItems.isEmpty {
                HStack(spacing: 4) {
                    StudioDot(color: WidgetStudio.emerald, size: 5)
                    Text(String(localized: "\(entry.openItems.count) 开放"))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(WidgetStudio.emerald)
                }
            } else if !entry.watches.isEmpty {
                Text(String(localized: "\(entry.watches.count) 监测"))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(secondary)
            }

            Spacer(minLength: 2)

            if pageCount > 1, #available(iOS 17.0, *) {
                Button(intent: CycleTFRadarPageIntent()) {
                    Text(verbatim: "\(page + 1)/\(pageCount)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(secondary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                }
                .buttonStyle(.plain)
            }

            ghostRefreshButton(showTimestamp: showTimestamp)
        }
    }

    private func radarRow(item: WidgetSharedSnapshot.TFWatchedItem, compact: Bool) -> some View {
        let isOpen = item.state == "open"
        let isJoining = item.state == "joining"
        let isJoined = item.state == "joined"
        let dotColor: Color = (isOpen || isJoined)
            ? WidgetStudio.emerald
            : item.state == "rateLimited" ? WidgetStudio.amber
            : inactiveDot

        return HStack(spacing: 9) {
            Link(destination: TFRoutes.join(code: item.code)) {
                HStack(spacing: 9) {
                    WidgetAppIcon(
                        iconKey: item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)"),
                        fallbackTitle: item.name,
                        size: compact ? 26 : 28,
                        isTestFlight: true,
                        darkForced: entry.darkForced
                    )
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(item.name)
                            .font(.system(size: 13, weight: .medium))
                            .tracking(-0.15)
                            .foregroundStyle(ink)
                            .lineLimit(1)
                        if !compact {
                            Text(verbatim: "\(item.code) · \(WidgetTimeText.shortRelative(since: item.lastCheckedAt))")
                                .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                                .foregroundStyle(tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
            }

            if isOpen {
                directJoinAction(code: item.code) {
                    StudioActionPill(title: String(localized: "加入"), solid: true, darkForced: entry.darkForced)
                }
            } else if isJoining {
                StudioActionPill(title: String(localized: "加入中…"), solid: false, darkForced: entry.darkForced)
                    .compatibleInvalidatableContent()
            } else {
                Link(destination: TFRoutes.join(code: item.code)) {
                    HStack(spacing: 4.5) {
                        StudioDot(color: dotColor, size: 4.5)
                        statusControl(for: item.state)
                    }
                    .compatibleInvalidatableContent()
                }
            }
        }
        .padding(.vertical, compact ? 6 : 7)
    }

    @ViewBuilder
    private func directJoinAction<Content: View>(code: String, @ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 17.0, *), entry.directJoinReady {
            Button(intent: JoinTestFlightSlotIntent(code: code)) {
                content()
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
        } else {
            Link(destination: TFRoutes.join(code: code)) {
                content()
            }
        }
    }

    @ViewBuilder
    private func statusControl(for state: String) -> some View {
        switch state {
        case "open":
            StudioActionPill(title: String(localized: "加入"), solid: true, darkForced: entry.darkForced)
        case "joining":
            StudioActionPill(title: String(localized: "加入中…"), solid: false, darkForced: entry.darkForced)
        case "joined":
            Text(String(localized: "已加入"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetStudio.emerald)
        case "rateLimited":
            Text(String(localized: "限流"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetStudio.amber)
        case "closed":
            Text(String(localized: "已关闭"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(tertiary)
        case "invalid":
            Text(String(localized: "已失效"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(tertiary)
        case "full":
            Text(String(localized: "已满"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(secondary)
        default:
            Text(String(localized: "待检测"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(tertiary)
        }
    }

    private func emptyBanner(compact: Bool) -> some View {
        VStack(spacing: compact ? 4 : 7) {
            Spacer(minLength: 0)
            if !compact {
                WidgetTestFlightGlyph(size: 22, tint: ink)
            }
            Text(String(localized: "尚未添加监测中的测试版"))
                .font(.system(size: compact ? 12.5 : 14, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(ink)
            Text(String(localized: "在应用内添加公开邀请链接即可开始自动盯守"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func slotBarColor(for state: String) -> Color {
        switch state {
        case "open", "joined": return WidgetStudio.emerald
        case "rateLimited": return WidgetStudio.amber
        default: return WidgetStudio.ringTrack(scheme, darkForced: entry.darkForced, mode: mode)
        }
    }

    /// Dieter Rams borderless ghost refresh glyph with generous tap target.
    @ViewBuilder
    private func ghostRefreshButton(showTimestamp: Bool) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: RefreshTFRadarIntent()) {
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
            .accessibilityLabel(String(localized: "刷新空位"))
        } else {
            EmptyView()
        }
    }
}
