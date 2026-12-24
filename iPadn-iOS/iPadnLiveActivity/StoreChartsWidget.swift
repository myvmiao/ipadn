import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Store Charts Showcase Entry (Zero-Login Apple RSS + In-Place Free/Paid Toggle)

struct StoreChartsEntry: TimelineEntry {
    let date: Date
    let kind: String // "free" or "paid"
    let country: String
    let entries: [WidgetSharedSnapshot.ChartEntry]
    let darkForced: Bool
    let lastRefreshedAt: Date?

    var isPaid: Bool { kind == "paid" }

    static func placeholder() -> StoreChartsEntry {
        let now = Date()
        return StoreChartsEntry(
            date: now,
            kind: "free",
            country: "US",
            entries: [
                .init(rank: 1, appID: "6448311069", name: "ChatGPT", category: "Productivity", priceText: String(localized: "免费"), country: "US", iconKey: nil),
                .init(rank: 2, appID: "6446901002", name: "Threads", category: "Social", priceText: String(localized: "免费"), country: "US", iconKey: nil),
                .init(rank: 3, appID: "1502960284", name: "CapCut", category: "Photo & Video", priceText: String(localized: "免费"), country: "US", iconKey: nil),
                .init(rank: 4, appID: "544007664", name: "YouTube", category: "Photo & Video", priceText: String(localized: "免费"), country: "US", iconKey: nil),
                .init(rank: 5, appID: "389801252", name: "Instagram", category: "Social", priceText: String(localized: "免费"), country: "US", iconKey: nil),
                .init(rank: 6, appID: "686449807", name: "Telegram", category: "Social", priceText: String(localized: "免费"), country: "US", iconKey: nil),
            ],
            darkForced: false,
            lastRefreshedAt: now
        )
    }

    static func buildLive(fetchIfEmptyOrStale: Bool) async -> StoreChartsEntry {
        let shared = WidgetDataStore.loadSnapshot()
        let prefs = shared?.preferences ?? WidgetSharedSnapshot.Preferences()
        let darkForced = prefs.visualTheme == "midnight"
        let country = (shared?.watchCountry ?? Locale.current.region?.identifier ?? "CN").uppercased()
        let kind = WidgetDataStore.selectedChartKind

        var entries: [WidgetSharedSnapshot.ChartEntry] = WidgetDataStore.loadLocalChart(kind: kind)
        if entries.isEmpty {
            let sharedEntries = (kind == "paid" ? shared?.paidChart : shared?.freeChart) ?? []
            if !sharedEntries.isEmpty {
                entries = sharedEntries
            }
        }
        // If country changed since local cache, force refresh
        let countryMismatch = entries.first.map { $0.country.uppercased() != country } ?? false
        let lastRefreshed = WidgetDataStore.chartsRefreshedAt()
        let isStale = lastRefreshed.map { Date().timeIntervalSince($0) > 2 * 3600 } ?? true

        if fetchIfEmptyOrStale, (entries.isEmpty || countryMismatch || isStale) {
            let fetched = await WidgetChartFetcher.fetch(kind: kind, country: country, limit: 6)
            if !fetched.isEmpty {
                WidgetDataStore.saveLocalChart(fetched, kind: kind)
                WidgetDataStore.saveChartsRefreshedAt(Date())
                entries = fetched
            }
        }

        return StoreChartsEntry(
            date: Date(),
            kind: kind,
            country: country,
            entries: entries,
            darkForced: darkForced,
            lastRefreshedAt: WidgetDataStore.chartsRefreshedAt() ?? shared?.updatedAt
        )
    }
}

// MARK: - Provider & Widget

struct StoreChartsProvider: TimelineProvider {
    func placeholder(in context: Context) -> StoreChartsEntry { .placeholder() }

    func getSnapshot(in context: Context, completion: @escaping (StoreChartsEntry) -> Void) {
        if context.isPreview { completion(.placeholder()); return }
        Task { completion(await StoreChartsEntry.buildLive(fetchIfEmptyOrStale: false)) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StoreChartsEntry>) -> Void) {
        Task {
            let entry = await StoreChartsEntry.buildLive(fetchIfEmptyOrStale: true)
            completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(2 * 3600))))
        }
    }
}

struct StoreChartsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "app.local.iPadn.store-charts", provider: StoreChartsProvider()) { entry in
            StoreChartsWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "商店排行榜"))
        .description(String(localized: "免登录实时展示 App Store 免费榜与付费榜，支持桌面一键切换榜单与直达应用详情。"))
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
        ])
        .compatibleContentMarginsDisabled()
    }
}

// MARK: - Routes

private enum ChartRoutes {
    static let searchTab = URL(string: "ipadn://open?tab=search")!
    static func appDetail(id: String, country: String) -> URL {
        URL(string: "ipadn://app?id=\(id)&country=\(country)") ?? searchTab
    }
}

// MARK: - Swiss-Instrument Borderless Renderer

struct StoreChartsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let entry: StoreChartsEntry

    private var ink: Color { WidgetStudio.ink(scheme, darkForced: entry.darkForced) }
    private var secondary: Color { WidgetStudio.secondaryInk(scheme, darkForced: entry.darkForced) }
    private var tertiary: Color { WidgetStudio.tertiaryInk(scheme, darkForced: entry.darkForced) }

    var body: some View {
        switch family {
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

    // MARK: - Small (2x2) — Top 3 Compact Podium

    private var smallView: some View {
        let top3 = Array(entry.entries.prefix(3))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                toggleKindPill(compact: true)
                Text(verbatim: entry.country)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(tertiary)
                Spacer(minLength: 2)
                ghostRefreshButton(showTimestamp: false)
            }
            .frame(height: 22)
            .padding(.bottom, 6)

            if top3.isEmpty {
                emptyState(compact: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(top3.enumerated()), id: \.element.id) { idx, item in
                        Link(destination: ChartRoutes.appDetail(id: item.appID, country: item.country)) {
                            HStack(spacing: 7) {
                                Text(verbatim: "\(item.rank)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(item.rank == 1 ? ink : tertiary)
                                    .frame(width: 11, alignment: .leading)
                                WidgetAppIcon(
                                    iconKey: item.iconKey ?? WidgetDataStore.safeKey("as_\(item.appID)"),
                                    fallbackTitle: item.name,
                                    size: 22,
                                    darkForced: entry.darkForced
                                )
                                Text(item.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .tracking(-0.15)
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                if entry.isPaid {
                                    Text(item.priceText)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(secondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.vertical, 4.5)
                        }
                        if idx < top3.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 40)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .widgetURL(ChartRoutes.searchTab)
    }

    // MARK: - Medium (4x2) — Top 3 Editorial Chart

    private var mediumView: some View {
        let top3 = Array(entry.entries.prefix(3))
        return VStack(alignment: .leading, spacing: 0) {
            chartsHeader(showTimestamp: false)
                .padding(.bottom, 6)

            if top3.isEmpty {
                emptyState(compact: true)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(top3.enumerated()), id: \.element.id) { idx, item in
                        chartRow(item: item, compact: true)
                        if idx < top3.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 52)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .widgetURL(ChartRoutes.searchTab)
    }

    // MARK: - Large (4x4) — Top 6 Editorial Chart

    private var largeView: some View {
        let top6 = Array(entry.entries.prefix(6))
        return VStack(alignment: .leading, spacing: 0) {
            chartsHeader(showTimestamp: true)
                .padding(.bottom, 10)

            if top6.isEmpty {
                emptyState(compact: false)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(top6.enumerated()), id: \.element.id) { idx, item in
                        chartRow(item: item, compact: false)
                        if idx < top6.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 56)
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)

                HStack {
                    Text(String(localized: "App Store \(entry.country) · \(WidgetTimeText.shortRelative(since: entry.lastRefreshedAt))"))
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(tertiary)
                    Spacer()
                    Link(destination: ChartRoutes.searchTab) {
                        HStack(spacing: 3) {
                            Text(String(localized: "查看全部榜单"))
                                .font(.system(size: 11, weight: .semibold))
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(secondary)
                    }
                }
            }
        }
        .widgetURL(ChartRoutes.searchTab)
    }

    // MARK: - Subcomponents

    private func chartsHeader(showTimestamp: Bool) -> some View {
        HStack(spacing: 6) {
            WidgetBrandBadge(size: 17, darkForced: entry.darkForced)
            Text(String(localized: "商店排行"))
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(ink)
                .lineLimit(1)
            Text(verbatim: entry.country)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(tertiary)
            Spacer(minLength: 2)
            toggleKindPill(compact: false)
            ghostRefreshButton(showTimestamp: showTimestamp)
        }
        .frame(height: 22)
    }

    private func chartRow(item: WidgetSharedSnapshot.ChartEntry, compact: Bool) -> some View {
        Link(destination: ChartRoutes.appDetail(id: item.appID, country: item.country)) {
            HStack(spacing: 9) {
                Text(verbatim: String(format: "%02d", item.rank))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(item.rank <= 3 ? ink : tertiary)
                    .frame(width: 18, alignment: .leading)
                WidgetAppIcon(
                    iconKey: item.iconKey ?? WidgetDataStore.safeKey("as_\(item.appID)"),
                    fallbackTitle: item.name,
                    size: compact ? 24 : 28,
                    darkForced: entry.darkForced
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.system(size: compact ? 12.5 : 13, weight: .medium))
                        .tracking(-0.15)
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    if !item.category.isEmpty {
                        Text(item.category)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if entry.isPaid {
                    Text(item.priceText)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                } else {
                    StudioActionPill(title: String(localized: "查看"), solid: false, darkForced: entry.darkForced)
                }
            }
            .padding(.vertical, compact ? 4 : 6.5)
        }
    }

    private func emptyState(compact: Bool) -> some View {
        VStack(spacing: 5) {
            Spacer(minLength: 0)
            Text(String(localized: "暂无榜单数据"))
                .font(.system(size: compact ? 12 : 13.5, weight: .semibold))
                .foregroundStyle(ink)
            Text(String(localized: "点击右上角刷新拉取实时排行榜"))
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func toggleKindPill(compact: Bool) -> some View {
        let label = entry.isPaid ? String(localized: "付费榜") : String(localized: "免费榜")
        if #available(iOS 17.0, *) {
            Button(intent: ToggleChartKindIntent()) {
                HStack(spacing: 3.5) {
                    Text(label)
                        .font(.system(size: compact ? 10.5 : 11, weight: .semibold))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(tertiary)
                }
                .padding(.horizontal, compact ? 7.5 : 9)
                .frame(height: 22)
                .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
            .accessibilityLabel(String(localized: "切换免费榜与付费榜"))
        } else {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ink)
        }
    }

    @ViewBuilder
    private func ghostRefreshButton(showTimestamp: Bool) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: RefreshStoreChartsIntent()) {
                HStack(spacing: 4) {
                    if showTimestamp {
                        Text(WidgetTimeText.shortRelative(since: entry.lastRefreshedAt))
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
            .accessibilityLabel(String(localized: "刷新排行榜"))
        } else {
            EmptyView()
        }
    }
}
