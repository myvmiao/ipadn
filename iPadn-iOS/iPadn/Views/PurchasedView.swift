import SwiftUI

struct PurchasedView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var ownedState: OwnedState
    @EnvironmentObject private var apple: AppleService
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var term = ""
    /// `term` after typing pauses: large purchase lists filter once, not per key.
    @State private var query = ""
    @State private var months = 0
    @State private var showLogin = false
    @State private var headerAway = false
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var batchProgress: (done: Int, total: Int)?
    @State private var pendingBatchDownload: [StoreApp]?
    @State private var isNarrowWidth = false
    private static let pageSize = 80
    @MainActor
    private static let purchaseDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        return formatter
    }()

    private enum AvailabilityFilter: Equatable {
        case all
        case delisted
        case otherRegion
    }

    /// Filter purchases by storefront availability (all / globally delisted / only listed in another region).
    @State private var availabilityFilter: AvailabilityFilter = .all
    @State private var share: SharedFile?
    @State private var cachedFiltered: [OwnedApp] = []
    @State private var cachedCrossAccountMatches: [ToolStore.CrossAccountOwnedMatch] = []
    @State private var hasComputedFilter = false
    @State private var displayLimit = PurchasedView.pageSize
    @State private var lastFilterCriteria: FilterCriteria?

    private struct FilterCriteria: Equatable {
        let accountID: String?
        let query: String
        let months: Int
        let availabilityFilter: AvailabilityFilter
    }

    private struct FilterTaskKey: Equatable {
        let criteria: FilterCriteria
        let structureVersion: Int
        let listedVersion: Int
    }

    private var currentFilterCriteria: FilterCriteria {
        FilterCriteria(
            accountID: apple.activeID,
            query: query,
            months: months,
            availabilityFilter: availabilityFilter
        )
    }

    private var filterTaskKey: FilterTaskKey {
        FilterTaskKey(
            criteria: currentFilterCriteria,
            structureVersion: store.ownedStructureVersion,
            listedVersion: store.ownedListedVersion
        )
    }

    nonisolated private static func applyFilter(
        owned: [OwnedApp],
        listed: [String: Bool],
        otherRegionIDs: Set<String>,
        query: String,
        months: Int,
        availabilityFilter: AvailabilityFilter,
        cutoffTime: TimeInterval
    ) throws -> [OwnedApp] {
        let term = query.trimmingCharacters(in: .whitespaces)
        if term.isEmpty && months == 0 && availabilityFilter == .all { return owned }
        var result: [OwnedApp] = []
        result.reserveCapacity(min(owned.count, 256))
        for (index, item) in owned.enumerated() {
            if index & 0xFF == 0 { try Task.checkCancellation() }
            switch availabilityFilter {
            case .all:
                break
            case .delisted:
                if listed[item.id] != false { continue }
            case .otherRegion:
                if !otherRegionIDs.contains(item.id) { continue }
            }
            if months != 0 && (item.purchaseDate ?? .distantPast).timeIntervalSinceReferenceDate < cutoffTime { continue }
            if !term.isEmpty && !item.id.contains(term)
                && !item.name.localizedCaseInsensitiveContains(term)
                && !item.bundleID.localizedCaseInsensitiveContains(term) { continue }
            result.append(item)
        }
        return result
    }

    nonisolated private static func searchOtherAccounts(
        buckets: [ToolStore.CrossAccountOwnedBucket],
        query: String,
        limit: Int = 40
    ) throws -> [ToolStore.CrossAccountOwnedMatch] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, !buckets.isEmpty else { return [] }
        var out: [ToolStore.CrossAccountOwnedMatch] = []
        var scanned = 0
        for bucket in buckets {
            for item in bucket.items {
                scanned += 1
                if scanned & 0xFF == 0 { try Task.checkCancellation() }
                if item.id.contains(term)
                    || item.name.localizedCaseInsensitiveContains(term)
                    || item.bundleID.localizedCaseInsensitiveContains(term) {
                    out.append(ToolStore.CrossAccountOwnedMatch(
                        accountID: bucket.accountID,
                        accountName: bucket.accountName,
                        accountCountry: bucket.accountCountry,
                        app: item
                    ))
                    if out.count >= limit { return out }
                }
            }
        }
        return out
    }

    private func runFilterUpdate(for key: FilterTaskKey) async {
        let resetPagination = lastFilterCriteria != key.criteria
        guard apple.active != nil else {
            cachedFiltered = []
            cachedCrossAccountMatches = []
            hasComputedFilter = true
            lastFilterCriteria = key.criteria
            displayLimit = Self.pageSize
            pruneSelection()
            return
        }
        let owned = store.owned
        let listed = store.ownedListed
        let otherRegionIDs = Set(store.ownedOtherRegionCountries.keys)
        let term = key.criteria.query.trimmingCharacters(in: .whitespaces)
        let hasActiveFilter = !term.isEmpty || key.criteria.months != 0 || key.criteria.availabilityFilter != .all
        let cutoff = Calendar.current.date(byAdding: .month, value: -key.criteria.months, to: Date()) ?? .distantPast
        let cutoffTime = cutoff.timeIntervalSinceReferenceDate
        let otherBuckets = term.isEmpty ? [] : store.otherAccountOwnedBuckets(excluding: apple.activeID)
        let filtered: [OwnedApp]
        let crossMatches: [ToolStore.CrossAccountOwnedMatch]
        if !hasActiveFilter {
            filtered = owned
            crossMatches = []
        } else if owned.count > 1000 || !otherBuckets.isEmpty {
            do {
                let computed = try await Task.detached(priority: .userInitiated) {
                    let primary = try Self.applyFilter(
                        owned: owned,
                        listed: listed,
                        otherRegionIDs: otherRegionIDs,
                        query: key.criteria.query,
                        months: key.criteria.months,
                        availabilityFilter: key.criteria.availabilityFilter,
                        cutoffTime: cutoffTime
                    )
                    let cross = try Self.searchOtherAccounts(buckets: otherBuckets, query: term)
                    return (primary, cross)
                }.value
                filtered = computed.0
                crossMatches = computed.1
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        } else {
            filtered = (try? Self.applyFilter(
                owned: owned,
                listed: listed,
                otherRegionIDs: otherRegionIDs,
                query: key.criteria.query,
                months: key.criteria.months,
                availabilityFilter: key.criteria.availabilityFilter,
                cutoffTime: cutoffTime
            )) ?? owned
            crossMatches = []
        }
        cachedFiltered = filtered
        cachedCrossAccountMatches = crossMatches
        hasComputedFilter = true
        lastFilterCriteria = key.criteria
        if resetPagination {
            displayLimit = Self.pageSize
        } else {
            let clamped = max(Self.pageSize, min(displayLimit, max(Self.pageSize, filtered.count)))
            if displayLimit != clamped { displayLimit = clamped }
        }
        pruneSelection()
    }

    /// Patches newly fetched icon URLs into `cachedFiltered` without re-running text filters.
    private func patchCachedArtwork() {
        guard hasComputedFilter, !cachedFiltered.isEmpty else { return }
        var iconByID: [String: URL] = [:]
        iconByID.reserveCapacity(store.owned.count)
        for item in store.owned {
            if let url = item.iconURL { iconByID[item.id] = url }
        }
        var updated = cachedFiltered
        var changed = false
        for index in updated.indices {
            if updated[index].iconURL == nil, let url = iconByID[updated[index].id] {
                updated[index].iconURL = url
                changed = true
            }
        }
        if changed { cachedFiltered = updated }
    }

    private func loadNextPageIfNeeded(expectedLimit: Int? = nil) {
        if let expectedLimit, displayLimit != expectedLimit { return }
        guard displayLimit < cachedFiltered.count else { return }
        displayLimit = min(cachedFiltered.count, displayLimit + Self.pageSize)
    }
    /// Download state per App ID: a newer store version first, then downloaded.
    private var downloadBadges: [String: (text: LocalizedStringKey, tint: Color)] {
        var badges: [String: (text: LocalizedStringKey, tint: Color)] = [:]
        // Purchases are iPhone and iPad apps; a Mac or Apple TV download under
        // a shared App ID is a different package.
        for job in manager.jobs where job.status == .completed && (job.updatePlatform == .iOS || job.updatePlatform == .iPadOS) {
            if let key = job.updateKey, let latest = store.availableUpdates[key] {
                badges[job.app.id] = ("有新版本 \(latest.version)", UX.tint)
            } else if badges[job.app.id] == nil {
                badges[job.app.id] = (job.app.version.isEmpty ? "已下载" : "已下载 \(job.app.version)", .green)
            }
        }
        return badges
    }
    private func toggle(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        UX.feedback()
    }
    private func storeApp(_ app: OwnedApp, artworkMap: [String: URL]) -> StoreApp {
        var listing = app.storeApp
        if listing.iconURL == nil {
            listing.iconURL = artworkMap[app.id] ?? store.bundleLocalArtwork(app.bundleID)
        }
        if store.ownedListed[app.id] == false { listing.delisted = true }
        return listing
    }
    @State private var listingScanTask: Task<Void, Never>?
    private func findDelisted() {
        UX.feedback()
        listingScanTask?.cancel()
        listingScanTask = Task {
            defer { listingScanTask = nil }
            guard let summary = await store.checkOwnedListings() else {
                if !Task.isCancelled && !store.checkingListings { store.errorMessage = AppText.text("暂时无法检查商店状态，请稍后重试。") }
                return
            }
            guard !Task.isCancelled else { return }
            if summary.delistedCount == 0 {
                if summary.otherRegionCount > 0 {
                    UX.feedback()
                    withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .otherRegion; term = ""; query = ""; months = 0 }
                    store.infoMessage = AppText.text("所有已购应用均未下架，但有 \(summary.otherRegionCount) 个在其他地区在售")
                } else {
                    UX.success()
                    withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .all }
                    store.infoMessage = AppText.text("所有已购应用都还在售")
                }
                return
            }
            UX.feedback()
            withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .delisted; term = ""; query = ""; months = 0 }
        }
    }
    private func findOtherRegionApps() {
        UX.feedback()
        if !store.ownedListed.isEmpty {
            if store.ownedOtherRegionCountries.isEmpty {
                withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .all }
                store.infoMessage = AppText.text("未发现其他地区的应用")
            } else {
                withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .otherRegion; term = ""; query = ""; months = 0 }
            }
            return
        }
        listingScanTask?.cancel()
        listingScanTask = Task {
            defer { listingScanTask = nil }
            guard let summary = await store.checkOwnedListings() else {
                if !Task.isCancelled && !store.checkingListings { store.errorMessage = AppText.text("暂时无法检查商店状态，请稍后重试。") }
                return
            }
            guard !Task.isCancelled else { return }
            if summary.otherRegionCount == 0 {
                UX.success()
                withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .all }
                store.infoMessage = AppText.text("未发现其他地区的应用")
                return
            }
            UX.feedback()
            withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .otherRegion; term = ""; query = ""; months = 0 }
        }
    }
    private func export() {
        do { share = SharedFile(url: try store.exportOwned()) }
        catch { store.errorMessage = AppText.text("导出失败：\(error.localizedDescription)") }
    }
    /// Adds the selected apps one after another; the list order is kept.
    private func requestBatchDownload(_ apps: [StoreApp]) {
        guard !apps.isEmpty, batchProgress == nil else { return }
        if apps.count > 10 {
            pendingBatchDownload = apps
        } else {
            download(apps)
        }
    }
    private func downloadSelected() {
        requestBatchDownload(store.owned.filter { selection.contains($0.id) }.map(\.storeApp))
    }
    private func pruneSelection() {
        guard !selection.isEmpty else { return }
        let visibleIDs = Set(cachedFiltered.map(\.id))
        selection.formIntersection(visibleIDs)
    }
    private func download(_ apps: [StoreApp]) {
        guard !apps.isEmpty, batchProgress == nil else { return }
        batchProgress = (0, apps.count)
        let targetPlatform: AppPlatform = store.settings.store.platform == .iPadOS ? .iPadOS : .iOS
        Task {
            let result = await SAPSigner.$userInitiated.withValue(true) {
                await store.startDownloads(apps, platformOverride: targetPlatform) { done in batchProgress = (done, apps.count) }
            }
            batchProgress = nil
            if result.added > 0 {
                UX.success()
                selection.removeAll(); selecting = false
                store.infoMessage = AppText.text("已添加 \(result.added) 个下载任务")
            }
            if !result.failures.isEmpty { store.errorMessage = result.failures.joined(separator: "\n") }
        }
    }
    var body: some View {
        let visible: [OwnedApp] = {
            guard apple.active != nil else { return [] }
            if hasComputedFilter { return cachedFiltered }
            if query.trimmingCharacters(in: .whitespaces).isEmpty && months == 0 && availabilityFilter == .all {
                return store.owned
            }
            return []
        }()
        let displayed = visible.prefix(displayLimit)
        let hasMore = displayed.count < visible.count
        List {
            Section {
                PageHeader(title: "已购项目")
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
            if let account = apple.active {
                Section {
                    SearchInput(text: $term, placeholder: "搜索已购项目或 App ID", capsule: true)
                    if dynamicTypeSize.isAccessibilitySize || isNarrowWidth {
                        Picker("购买时间", selection: $months) {
                            Text("全部").tag(0); Text("1 个月").tag(1); Text("6 个月").tag(6); Text("1 年").tag(12)
                        }
                        .pickerStyle(.menu)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous))
                    } else {
                        Picker("购买时间", selection: $months) {
                            Text("全部").tag(0); Text("1 个月").tag(1); Text("6 个月").tag(6); Text("1 年").tag(12)
                        }.pickerStyle(.segmented)
                    }
                } footer: {
                    Text("账号：\(PrivacyMask.email(account.id, enabled: store.settings.privacyMode))")
                }
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                if let error = store.ownedError { Section { InlineIssue(message: error) { Task { await store.refreshOwned() } } } }
                if let progress = store.ownedHistoryProgress, !store.owned.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在补全历史购买记录（\(progress.done)/\(progress.total)）…")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button("取消") { UX.feedback(); store.cancelOwnedRefresh() }
                                .font(.footnote.weight(.medium))
                                .buttonStyle(.borderless)
                        }
                    }
                    .transition(.opacity)
                }
                if store.checkingListings {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在核验应用商店上架状态…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button("取消") {
                                UX.feedback()
                                listingScanTask?.cancel()
                                listingScanTask = nil
                            }
                            .font(.footnote.weight(.medium))
                            .buttonStyle(.borderless)
                        }
                    }
                    .transition(.opacity)
                }
                if availabilityFilter != .all {
                    let delistedCount = store.ownedListed.values.filter { !$0 }.count
                    let otherRegionCount = store.ownedOtherRegionCountries.count
                    Section {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: availabilityFilter == .delisted ? "archivebox.fill" : "globe")
                                .foregroundStyle(availabilityFilter == .delisted ? .orange : UX.tint)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(availabilityFilter == .delisted ? "已下架但仍可下载" : "其他地区应用")
                                    .font(.subheadline.weight(.semibold))
                                Text(availabilityFilter == .delisted
                                     ? "这些应用已不在商店出售，你的账号仍可下载，建议尽快备份。"
                                     : "这些应用已不在当前账号地区出售，但在其他地区仍可查到；已购账号仍可直接下载。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("显示全部") { UX.feedback(); withAnimation(UX.Motion.layout(reduceMotion)) { availabilityFilter = .all } }
                                .font(.subheadline.weight(.medium))
                                .buttonStyle(.borderless)
                                .fixedSize()
                        }
                        if delistedCount > 0 && otherRegionCount > 0 {
                            if dynamicTypeSize.isAccessibilitySize {
                                Picker("商店状态", selection: $availabilityFilter) {
                                    Text("已下架（\(delistedCount)）").monospacedDigit().tag(AvailabilityFilter.delisted)
                                    Text("其他地区（\(otherRegionCount)）").monospacedDigit().tag(AvailabilityFilter.otherRegion)
                                }
                                .pickerStyle(.menu)
                            } else {
                                Picker("商店状态", selection: $availabilityFilter) {
                                    Text("已下架（\(delistedCount)）").monospacedDigit().tag(AvailabilityFilter.delisted)
                                    Text("其他地区（\(otherRegionCount)）").monospacedDigit().tag(AvailabilityFilter.otherRegion)
                                }
                                .pickerStyle(.segmented)
                            }
                        }
                        if !visible.isEmpty {
                            Button {
                                requestBatchDownload(visible.map(\.storeApp))
                            } label: {
                                Label(batchProgress.map { AppText.text("正在添加 \($0.done)/\($0.total)") }
                                        ?? AppText.text("全部备份（\(visible.count) 个）"),
                                      systemImage: "square.and.arrow.down.on.square")
                                    .font(.body.weight(.semibold).monospacedDigit())
                            }
                            .disabled(batchProgress != nil)
                            .accessibilityIdentifier("purchased.backup-all")
                        }
                    }
                }
                if (store.ownedLoading || store.cacheLoading) && store.owned.isEmpty {
                    Section {
                        HStack { ProgressView(); Text("正在同步购买记录…").font(.subheadline).foregroundStyle(.secondary) }
                        AppSkeleton(); AppSkeleton(); AppSkeleton()
                    }
                }
                let badges = downloadBadges
                let artworkMap = store.localArtworkMap()
                if !visible.isEmpty {
                    Section {
                        ForEach(displayed) { app in
                            let listing = storeApp(app, artworkMap: artworkMap)
                            let otherCountry = store.ownedOtherRegionCountries[app.id]
                            let dateText = app.purchaseDate.map {
                                AppText.text("购于 \(Self.purchaseDateFormatter.string(from: $0))")
                            }
                            let regionBadge: (text: String, tint: Color)? = otherCountry.map {
                                (text: AppText.text("其他地区（\(StoreRegions.name($0))）"), tint: UX.tint)
                            }
                            Group {
                                if selecting {
                                    Button { toggle(app.id) } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: selection.contains(app.id) ? "checkmark.circle.fill" : "circle")
                                                .font(.title2)
                                                .foregroundStyle(selection.contains(app.id) ? Color.accentColor : Color.secondary)
                                                .compatibleSymbolReplacement()
                                            AppRow(app: listing, subtitle: dateText, badge: badges[app.id], extraBadge: regionBadge)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(selection.contains(app.id) ? AppText.text("取消选择 \(app.name)") : AppText.text("选择 \(app.name)"))
                                    .accessibilityAddTraits(selection.contains(app.id) ? .isSelected : [])
                                } else {
                                    NavigationLink { AppDetailView(app: listing) } label: {
                                        AppRow(app: listing, subtitle: dateText, badge: badges[app.id], extraBadge: regionBadge) {
                                            // The App Store's re-download glyph leaves room for the
                                            // purchase date in longer languages.
                                            StoreDownloadActionButton(
                                                app: listing,
                                                platformOverride: store.settings.store.platform == .iPadOS ? .iPadOS : .iOS,
                                                cloudWhenIdle: true,
                                                insideNavigationLink: true,
                                                alignment: .center,
                                                idleAccessibilityLabel: AppText.text("下载 \(app.name)")
                                            )
                                        }
                                    }
                                }
                            }
                            .onAppear {
                                if listing.iconURL == nil {
                                    store.noteVisibleMissingOwnedArtwork(app.id)
                                }
                            }
                        }
                        if hasMore {
                            let currentLimit = displayLimit
                            Button {
                                loadNextPageIfNeeded(expectedLimit: currentLimit)
                            } label: {
                                HStack(spacing: 8) {
                                    Spacer()
                                    ProgressView().controlSize(.small)
                                    Text("加载更多（已显示 \(displayed.count) / \(visible.count)）")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("purchased.load-more")
                            .task(id: displayed.count) {
                                await Task.yield()
                                guard !Task.isCancelled else { return }
                                loadNextPageIfNeeded(expectedLimit: currentLimit)
                            }
                        }
                    } header: {
                        Text("\(visible.count) 个项目").monospacedDigit()
                    }
                }
                if !selecting && !cachedCrossAccountMatches.isEmpty {
                    Section {
                        ForEach(cachedCrossAccountMatches) { hit in
                            let listing = storeApp(hit.app, artworkMap: artworkMap)
                            let regionPart = hit.accountCountry.map { "\(StoreRegions.flag($0)) \(StoreRegions.name($0))" }
                            let subtitleText = [hit.accountName, regionPart].compactMap { $0 }.joined(separator: " · ")
                            Button {
                                UX.feedback()
                                apple.select(hit.accountID)
                            } label: {
                                HStack(spacing: 12) {
                                    AppRow(app: listing, subtitle: subtitleText)
                                    Text("切换查看")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(UX.tint)
                                        .fixedSize()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("其他账号中的已购")
                    }
                }
                if visible.isEmpty && cachedCrossAccountMatches.isEmpty && !store.ownedLoading && !store.cacheLoading && store.ownedError == nil {
                    Section {
                        if availabilityFilter == .delisted && term.isEmpty && months == 0 {
                            EmptyState(title: "没有已下架的应用", message: "你获取过的应用都还在商店出售。", symbol: "checkmark.seal", actionTitle: "显示全部", action: { availabilityFilter = .all })
                        } else if availabilityFilter == .otherRegion && term.isEmpty && months == 0 {
                            EmptyState(title: "没有其他地区的应用", message: "你获取过的应用均在当前地区在售或已下架。", symbol: "globe", actionTitle: "显示全部", action: { UX.feedback(); availabilityFilter = .all })
                        } else if term.isEmpty && months == 0 {
                            EmptyState(title: "暂无已购记录", message: "同步后可在这里查找并下载你获取过的应用。", symbol: "clock.arrow.circlepath", actionTitle: "立即同步", action: { Task { await store.refreshOwned() } })
                        } else {
                            EmptyState(title: "没有匹配的应用", message: "换个关键词，或调整时间范围。", symbol: "line.3.horizontal.decrease.circle", actionTitle: "清除筛选", action: { term = ""; query = ""; months = 0; availabilityFilter = .all })
                        }
                    }
                }
            } else if apple.accounts.contains(where: \.needsReauthentication) {
                Section {
                    EmptyState(title: "需要重新登录",
                               message: "已导入的账号仅包含配置信息，点按下方按钮或前往「账号」页完成登录后即可同步已购项目。",
                               symbol: "person.crop.circle.badge.exclamationmark",
                               actionTitle: "前往账号",
                               action: { store.selectTab(.accounts) })
                }
            } else {
                Section { EmptyState(title: "尚未登录", message: "登录后即可查看你获取过的应用。", symbol: "person.crop.circle.badge.checkmark", actionTitle: "登录账号", action: { showLogin = true }) }
            }
        }
        .compatNavigationDestination(isPresented: $showLogin) { LoginView() }
        .sheet(item: $share) { file in ShareSheet(items: [file.url]) }
        .task { await store.ensureOwnedLoaded() }
        .dismissKeyboardOnBackgroundTap()
        .onDisappear { UX.dismissKeyboard() }
        .compatibleOnChange(of: months) { _ in UX.dismissKeyboard() }
        .toolPage()
        .compatibleOnGeometryChange(for: Bool.self) { $0.size.width > 1 && $0.size.width < 360 } action: { narrow in
            if isNarrowWidth != narrow { isNarrowWidth = narrow }
        }
        .rootTabBar("已购项目", headerScrolledAway: headerAway)
        .toolbar {
            ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
                if apple.active != nil && (!visible.isEmpty || selecting) {
                    Button(selecting ? "完成" : "选择") {
                        withAnimation(UX.Motion.layout(reduceMotion)) {
                            selecting.toggle()
                            selection.removeAll()
                        }
                        UX.feedback()
                    }
                    .compatFontWeight(selecting ? .semibold : .regular)
                    .disabled(batchProgress != nil)
                    .accessibilityIdentifier("purchased.select")
                }
                if apple.active != nil && !selecting {
                    Menu {
                        Button("同步完整购买历史", systemImage: "clock.arrow.circlepath") {
                            Task { await store.refreshOwned(fullHistory: true) }
                        }
                        .disabled(store.ownedLoading)
                        Button("找出已下架的应用", systemImage: "archivebox") { findDelisted() }
                            .disabled(store.owned.isEmpty || store.checkingListings)
                        Button("查看其他地区应用", systemImage: "globe") { findOtherRegionApps() }
                            .disabled(store.owned.isEmpty || store.checkingListings)
                        Button("导出 CSV 表格", systemImage: "tablecells") { UX.feedback(); export() }
                            .disabled(store.owned.isEmpty)
                    } label: {
                        if store.checkingListings {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: UX.toolbarMoreSymbol)
                        }
                    }
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("purchased.more")
                }
            }
        }
        .task(id: "\(apple.activeID ?? "")|\(store.ownedRevision)") { await store.loadOwnedArtwork() }
        .refreshable { if apple.active != nil { await store.refreshOwned() } }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnRefreshActivePage)) { _ in
            guard store.tabs.id == .purchased, apple.active != nil else { return }
            Task { await store.refreshOwned() }
        }
        .task(id: term) {
            // Clearing is instant; typing waits for a short pause.
            if !term.isEmpty { try? await compatSleep(milliseconds: Double(250)) }
            guard !Task.isCancelled else { return }
            query = term
        }
        .task { await store.checkForUpdates() }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                BatchSelectionBar {
                    let allSelected = !visible.isEmpty
                        && selection.count >= visible.count
                        && visible.allSatisfy { selection.contains($0.id) }
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected { selection.subtract(visible.lazy.map(\.id)) }
                        else { selection.formUnion(visible.lazy.map(\.id)) }
                        UX.feedback()
                    }
                    .disabled(visible.isEmpty || batchProgress != nil)
                    Spacer()
                    if let batchProgress {
                        ProgressView().controlSize(.small)
                        Text("正在添加 \(batchProgress.done)/\(batchProgress.total)").font(.subheadline.monospacedDigit())
                    } else {
                        Button { downloadSelected() } label: {
                            Text(selection.isEmpty ? "下载所选" : "下载所选（\(selection.count)）")
                                .font(.body.weight(.semibold).monospacedDigit())
                        }
                        .disabled(selection.isEmpty)
                        .accessibilityIdentifier("purchased.download-selected")
                    }
                }
            }
        }
        .task(id: filterTaskKey) {
            await runFilterUpdate(for: filterTaskKey)
        }
        .compatibleOnChange(of: store.ownedArtworkVersion) { _ in
            patchCachedArtwork()
        }
        .animation(UX.Motion.layout(reduceMotion), value: store.checkingListings)
        .compatibleOnChange(of: months) { _ in UX.feedback() }
        .compatibleOnChange(of: availabilityFilter) { _ in UX.feedback() }
        .compatibleOnChange(of: apple.activeID) { _ in
            listingScanTask?.cancel()
            listingScanTask = nil
            selecting = false
            selection.removeAll()
            availabilityFilter = .all
            term = ""
            query = ""
            months = 0
        }
        .onDisappear {
            listingScanTask?.cancel()
            listingScanTask = nil
        }
        .actionConfirmation(
            isPresented: Binding(get: { pendingBatchDownload != nil }, set: { if !$0 { pendingBatchDownload = nil } }),
            title: "批量加入 \(pendingBatchDownload?.count ?? 0) 个下载任务？",
            message: "将按顺序请求并添加这些应用到下载队列，请确认设备有足够存储空间。",
            confirmTitle: "开始下载",
            destructive: false
        ) {
            if let apps = pendingBatchDownload {
                pendingBatchDownload = nil
                download(apps)
            }
        }
    }
}
