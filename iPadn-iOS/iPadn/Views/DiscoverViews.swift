import SwiftUI

/// The search page's Discover section: links to the top charts.
struct DiscoverSection: View {
    @EnvironmentObject private var store: ToolStore
    var body: some View {
        if store.settings.showDiscover, AppChart.free.feed(store.settings.store.platform) != nil {
            Section {
                ForEach(AppChart.allCases) { chart in
                    NavigationLink { ChartView(chart: chart) } label: {
                        Label(chart.title, systemImage: chart.symbol)
                    }
                    .accessibilityIdentifier("discover." + chart.rawValue)
                }
            } header: {
                HStack {
                    Text("发现").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                    Spacer()
                }
            }
        }
    }
}

/// Lightweight session memory cache for top charts to avoid repeated skeleton flashes.
@MainActor
private enum ChartSessionCache {
    static var entries: [String: [StoreApp]] = [:]
}

/// One top chart in the current storefront and platform.
struct ChartView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State var chart: AppChart
    @State private var genre = ChartGenre.all
    @State private var apps: [StoreApp] = []
    @State private var loading = true
    @State private var issue: String?
    @State private var reloadToken = 0

    private var platform: AppPlatform { store.settings.store.platform }
    /// Another storefront picked on this page; nil follows the search page.
    @State private var region: String?
    private var country: String { region ?? store.settings.store.country }
    private var regions: [String] {
        var list = [store.settings.store.country.uppercased()]
        for code in store.settings.searchRegions.map({ $0.uppercased() }) where !list.contains(code) { list.append(code) }
        return list
    }
    private var cacheKey: String {
        "\(chart.rawValue)-\(genre.rawValue)-\(country.uppercased())-\(platform.rawValue)"
    }

    var body: some View {
        List {
            Section {
                Picker("排行榜", selection: $chart) {
                    ForEach(AppChart.allCases) { Text(verbatim: $0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            } footer: {
                let parts = [
                    "\(StoreRegions.flag(country.uppercased())) \(StoreRegions.name(country.uppercased()))",
                    platform.title,
                    platform == .macOS ? nil : genre.title
                ].compactMap { $0 }
                Text(verbatim: parts.joined(separator: " · "))
            }
            if let issue, apps.isEmpty {
                Section { InlineIssue(message: issue) { UX.tapLight(); reloadToken &+= 1 } }
            } else if loading && apps.isEmpty {
                Section {
                    HStack(spacing: 10) { ProgressView(); Text("正在读取排行榜…").foregroundStyle(.secondary) }
                    AppSkeleton(); AppSkeleton(); AppSkeleton()
                }
                .transition(.opacity)
            } else if apps.isEmpty {
                Section {
                    EmptyState(
                        title: "暂无榜单内容",
                        message: genre != .all ? "当前分类暂无排行榜内容，可重置分类或刷新重试。" : "这个排行榜暂时没有内容。",
                        symbol: "chart.bar",
                        actionTitle: genre != .all ? "查看全部分类" : "重试",
                        action: {
                            UX.feedback()
                            if genre != .all {
                                genre = .all
                            } else {
                                reloadToken &+= 1
                            }
                        }
                    )
                }
            }
            if !apps.isEmpty {
                Section {
                    ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
                        NavigationLink { AppDetailView(app: app) } label: {
                            // The rank leads the category line, so the name keeps the full width.
                            AppRow(app: app, subtitle: ["\(index + 1)", app.displayCategory].filter { !$0.isEmpty }.joined(separator: " · ")) {
                                StoreDownloadActionButton(
                                    app: app,
                                    idleTitle: store.settings.store.platform.supportsIPA ? (app.isFree ? "获取" : app.priceLabel) : "获取 PKG",
                                    filled: false,
                                    insideNavigationLink: true,
                                    alignment: .center,
                                    idleAccessibilityLabel: AppText.text("获取 \(app.name)")
                                )
                            }
                            .monospacedDigit()
                        }
                        .contextMenu {
                            Button(store.isFavorite(app) ? "取消关注" : "关注", systemImage: store.isFavorite(app) ? "bell.slash" : "bell") {
                                store.toggleFavorite(app); UX.feedback()
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .compatibleOnChange(of: chart) { _ in UX.feedback() }
        .compatibleOnChange(of: genre) { _ in UX.feedback() }
        .refreshable { await load(force: true) }
        .toolPage().navigationTitle(chart.title).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                Menu {
                    ForEach(regions, id: \.self) { code in
                        Button {
                            UX.feedback()
                            region = code == store.settings.store.country.uppercased() ? nil : code
                        } label: {
                            if code == country.uppercased() { Label(StoreRegions.flag(code) + " " + StoreRegions.name(code), systemImage: "checkmark") }
                            else { Text(StoreRegions.flag(code) + " " + StoreRegions.name(code)) }
                        }
                    }
                } label: {
                    Text(verbatim: StoreRegions.flag(country.uppercased())).font(.title3)
                }
                .accessibilityLabel(AppText.text("榜单地区：\(StoreRegions.name(country.uppercased()))"))
                .accessibilityIdentifier("chart.region")
            }
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                if platform != .macOS {
                    Menu {
                        Picker("分类", selection: $genre) {
                            ForEach(ChartGenre.allCases) { Text(verbatim: $0.title).tag($0) }
                        }
                    } label: {
                        Image(systemName: genre == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel(AppText.text("分类：\(genre.title)"))
                }
            }
        }
        .task(id: "\(cacheKey)-\(reloadToken)") { await load(force: reloadToken > 0) }
    }

    private func load(force: Bool = false) async {
        let key = cacheKey
        if !force, let cached = ChartSessionCache.entries[key] {
            apps = cached
            issue = nil
            loading = false
            return
        }
        loading = true; issue = nil
        if force == false { apps = [] }
        defer { loading = false }
        do {
            let next = try await ChartService.apps(chart, platform: platform, country: country, genre: genre)
            guard !Task.isCancelled else { return }
            ChartSessionCache.entries[key] = next
            apps = next
            let chartIcons = Dictionary(next.compactMap { item in item.iconURL.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
            store.registerSharedArtwork(chartIcons)
            IconCache.prefetch(next.prefix(14).compactMap(\.iconURL), size: 64, scope: "chart")
            if platform == .iOS && genre == .all {
                WidgetSnapshotBridge.shared.updateStoreCharts(chart: chart, country: country, apps: next)
            }
        } catch {
            if !Task.isCancelled && !isCancellation(error) {
                issue = error.localizedDescription
                if apps.isEmpty { UX.warning() }
            }
        }
    }
}
