import SwiftUI
#if canImport(TestFlightKit)
import TestFlightKit
#endif

/// Apps installed on this device, read through the native installation
/// connection: which have a newer store version, which the App Store doesn't
/// recognise (installed from a link, shown with a cloud) and where the rest
/// came from.
@MainActor
struct InstalledAppsView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var loopback = BuiltInLoopbackManager.shared
    @State private var apps: [NativeInstaller.InstalledApp] = InstalledAppsCache.shared.apps
    @StateObject private var catalog = InstalledAppCatalog(
        initialListings: InstalledAppsCache.shared.listings,
        initialCountries: InstalledAppsCache.shared.resolvedCountries,
        initialCountry: InstalledAppsCache.shared.country,
        initialBundleIcons: InstalledAppsCache.shared.bundleIcons,
        initialDeviceIcons: InstalledAppsCache.shared.deviceIcons
    )
    @State private var selected: Selection?

    /// Snapshot the selected destination, independent of later regrouping.
    private struct Selection: Hashable {
        let app: NativeInstaller.InstalledApp
        let listing: StoreApp?
        func hash(into hasher: inout Hasher) {
            hasher.combine(app.bundleID)
            hasher.combine(app.storeItemID)
            hasher.combine(listing)
        }
    }
    @State private var loading = false
    @State private var loaded = false
    @State private var statusChecked = false
    @State private var refreshedLive = false
    @State private var issue: String?
    @State private var term = ""
    @State private var query = ""
    @State private var updating = false
    @State private var updatingAppIDs: Set<String> = []
    @State private var sortOrder: SortOrder = .name
    @State private var editing = false
    @State private var selectedBundleIDs = Set<String>()
    @State private var pendingUninstallApps: [NativeInstaller.InstalledApp] = []
    @State private var uninstalling = false
    @State private var showProfiles = false
    @State private var skippedVersions: [String: String] = (
        LocalResources.defaults.dictionary(forKey: "storage_skippedInstalledUpdates") as? [String: String] ?? [:]
    )

    enum SortOrder: String, CaseIterable {
        case name
        case diskUsage
    }

    private func isSelfApp(_ app: NativeInstaller.InstalledApp) -> Bool {
        guard let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !bid.isEmpty else { return false }
        let selfID = Bundle.main.bundleIdentifier?.lowercased()
        return bid == selfID || bid == "app.local.ipadn"
    }

    private var selectableUninstallBundleIDs: Set<String> {
        Set(visible.compactMap { app in
            guard !isSelfApp(app),
                  let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bid.isEmpty else { return nil }
            return bid
        })
    }

    private var selectedUninstallTargets: [NativeInstaller.InstalledApp] {
        apps.filter { app in
            guard let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return selectedBundleIDs.contains(bid) && !isSelfApp(app)
        }
    }

    /// The system can list apps via RSD (iOS 17.4+) or classic lockdown (Wi-Fi direct / iOS 16.0–17.3 loopback).
    nonisolated static var isSupported: Bool {
        NativeInstaller.listingIsAvailable
            && (NativeInstaller.isSystemVersionSupported || NativeInstaller.hasClassicPairingFile)
    }

    enum Group: CaseIterable {
        case update, link, store, other
    }

    /// Previews show sample data without a pairing file.
    private var paired: Bool { NativeInstaller.hasPairingFile || LocalResources.isPreview }

    private func listing(_ app: NativeInstaller.InstalledApp) -> StoreApp? { catalog.listing(for: app) }

    func group(of app: NativeInstaller.InstalledApp) -> Group {
        if app.manifestInstall == true { return .link }
        // Blocked on purpose: the App Store offers nothing, so neither does this list.
        if !app.updatesBlocked, let latest = listing(app), let installed = app.version,
           Self.isUpdate(latest, installed: installed, versionID: app.storeVersionID) {
            if let storeID = InstalledAppCatalog.storeID(app), skippedVersions[storeID] == latest.version {
                return .store
            }
            return .update
        }
        return app.storeItemID != nil ? .store : .other
    }

    private func skipUpdate(storeID: String, version: String) {
        skippedVersions[storeID] = version
        LocalResources.defaults.set(skippedVersions, forKey: "storage_skippedInstalledUpdates")
        UX.feedback()
    }

    private func unskipUpdate(storeID: String) {
        skippedVersions.removeValue(forKey: storeID)
        LocalResources.defaults.set(skippedVersions, forKey: "storage_skippedInstalledUpdates")
        UX.feedback()
    }

    private func restoreAllSkippedUpdates() {
        skippedVersions.removeAll()
        LocalResources.defaults.removeObject(forKey: "storage_skippedInstalledUpdates")
        UX.feedback()
    }

    private var skippedMatchingCount: Int {
        apps.filter { app in
            guard !app.updatesBlocked,
                  let storeID = InstalledAppCatalog.storeID(app),
                  let latest = listing(app),
                  let installed = app.version,
                  Self.isUpdate(latest, installed: installed, versionID: app.storeVersionID) else { return false }
            return skippedVersions[storeID] == latest.version
        }.count
    }

    /// Whether the store has a newer version than the installed one. The same
    /// store version ID, or a store version that only adds a build number to
    /// the installed one ("10.0.10" against "10.0.10.105"), is the same release.
    nonisolated static func isUpdate(_ latest: StoreApp, installed: String, versionID: String?) -> Bool {
        if let versionID, let current = latest.externalVersionID, versionID == current { return false }
        if latest.version.hasPrefix(installed + ".") { return false }
        return VersionOrder.isNewer(latest.version, than: installed)
    }

    private var visible: [NativeInstaller.InstalledApp] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return apps.filter { app in
            needle.isEmpty || (app.name ?? "").localizedCaseInsensitiveContains(needle)
                || (app.bundleID ?? "").localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        let shown = visible
        let grouped = Dictionary(grouping: shown, by: group(of:))
        let lastGroup = Group.allCases.last { !(grouped[$0] ?? []).isEmpty }
        List {
            if !paired {
                requirement(title: "需要先完成原生安装配对",
                            message: "本机应用借助原生安装读取手机上已装的应用。在安装设置中完成一次配对后即可使用。",
                            retry: false)
            } else if let issue, apps.isEmpty {
                requirement(title: "需要开启本机回环",
                            message: "本机应用需要通过本机回环读取设备上已装的应用。开启内置回环或连接 LocalDevVPN 等回环工具后，会自动读取。",
                            retry: true, detail: issue)
            } else if loading && apps.isEmpty {
                Section {
                    HStack(spacing: 10) { ProgressView(); Text("正在读取本机应用…").foregroundStyle(.secondary) }
                }
            } else {
                if !apps.isEmpty {
                    Section {
                        SearchInput(text: $term, placeholder: "搜索已装应用", capsule: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                    if issue != nil || (statusChecked && !loading && !refreshedLive && !loopback.isConnected) {
                        cachedLoopbackBanner
                    }
                }
                section(.update, grouped[.update] ?? [], includePrivacyFooter: loaded && lastGroup == .update)
                section(.link, grouped[.link] ?? [], includePrivacyFooter: loaded && lastGroup == .link)
                section(.store, grouped[.store] ?? [], includePrivacyFooter: loaded && lastGroup == .store)
                section(.other, grouped[.other] ?? [], includePrivacyFooter: loaded && lastGroup == .other)
                if loaded && shown.isEmpty {
                    Section {
                        Text(apps.isEmpty ? "没有可显示的应用" : "没有匹配的应用").foregroundStyle(.secondary)
                    } footer: {
                        Text("已装应用列表只在本机读取。检查更新时会向 Apple 查询这些应用的商店版本。")
                    }
                }
            }
        }
        .toolPage().navigationTitle("本机应用").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                if editing {
                    Button("完成") {
                        UX.feedback()
                        withAnimation(UX.Motion.interactive(false)) {
                            editing = false
                            selectedBundleIDs.removeAll()
                        }
                    }
                    .accessibilityIdentifier("installed.edit.done")
                } else if paired {
                    Menu {
                        Picker("排序方式", selection: $sortOrder) {
                            Text("按名称排序").tag(SortOrder.name)
                            Text("按占用空间排序").tag(SortOrder.diskUsage)
                        }
                        if NativeInstaller.profilesIsAvailable {
                            Button {
                                UX.feedback()
                                showProfiles = true
                            } label: {
                                Label("描述文件管理", systemImage: "doc.badge.gearshape")
                            }
                        }
                        if NativeInstaller.uninstallIsAvailable && !apps.isEmpty {
                            Button {
                                UX.feedback()
                                withAnimation(UX.Motion.interactive(false)) {
                                    editing = true
                                    selectedBundleIDs.removeAll()
                                }
                            } label: {
                                Label("选择卸载", systemImage: "checkmark.circle")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多操作")
                    .accessibilityIdentifier("installed.more-menu")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if editing {
                BatchSelectionBar {
                    let allIDs = selectableUninstallBundleIDs
                    let allSelected = !allIDs.isEmpty && allIDs.isSubset(of: selectedBundleIDs)
                    Button(allSelected ? "取消全选" : "全选") {
                        if allSelected { selectedBundleIDs.subtract(allIDs) }
                        else { selectedBundleIDs.formUnion(allIDs) }
                        UX.feedback()
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .disabled(allIDs.isEmpty)

                    Text("已选 \(selectedBundleIDs.count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    Spacer(minLength: 4)

                    Button(role: .destructive) {
                        UX.feedback()
                        pendingUninstallApps = selectedUninstallTargets
                    } label: {
                        Label("卸载所选", systemImage: "trash")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(selectedUninstallTargets.isEmpty || uninstalling)
                    .accessibilityIdentifier("installed.batch.uninstall")
                }
            }
        }
        .refreshable { await load() }
        .compatNavigationDestination(isPresented: $showProfiles) {
            DeviceProfilesView()
        }
        .actionConfirmation(
            isPresented: Binding(
                get: { !pendingUninstallApps.isEmpty },
                set: { if !$0 { pendingUninstallApps = [] } }
            ),
            title: pendingUninstallApps.count > 1 ? "确认卸载所选应用？" : "确认卸载此应用？",
            detail: uninstallConfirmationMessage,
            confirmTitle: "卸载",
            destructive: true
        ) {
            let targets = pendingUninstallApps
            pendingUninstallApps = []
            executeUninstall(targets)
        }
        .task {
            await InstalledAppsCache.shared.hydrateFromDiskIfNeeded()
            if apps.isEmpty && !InstalledAppsCache.shared.apps.isEmpty {
                apps = InstalledAppsCache.shared.apps
            }
            catalog.hydrateFromCacheIfEmpty(
                listings: InstalledAppsCache.shared.listings,
                resolvedCountries: InstalledAppsCache.shared.resolvedCountries,
                country: InstalledAppsCache.shared.country,
                bundleIcons: InstalledAppsCache.shared.bundleIcons,
                deviceIcons: InstalledAppsCache.shared.deviceIcons
            )
            await loopback.refreshStatus()
            statusChecked = true
            if !loaded { await load() }
            if !apps.isEmpty && catalog.bundleIcons.isEmpty {
                await resolveFallbackBundleIcons()
            }
        }
        .compatibleNavigationDestination(item: $selected) { selection in
            if let listing = selection.listing { AppDetailView(app: listing) }
            else {
                InstalledAppInfoView(
                    app: selection.app,
                    catalog: catalog,
                    canUninstall: NativeInstaller.uninstallIsAvailable && !isSelfApp(selection.app),
                    retry: { await refreshListings() },
                    onUninstall: { target in
                        selected = nil
                        pendingUninstallApps = [target]
                    }
                )
            }
        }
        .compatibleOnChange(of: store.watchCountry) { _ in
            Task { await refreshListings() }
        }
        // Back from LocalDevVPN: try again without asking.
        .compatibleOnChange(of: scenePhase) { phase in
            if phase == .active, (issue != nil || !refreshedLive) { Task { await load() } }
        }
        .task(id: term) {
            if !term.isEmpty { try? await compatSleep(milliseconds: 200) }
            guard !Task.isCancelled else { return }
            query = term
        }
        .overlay { if updating || uninstalling { BlockingHUD() } }
    }

    /// Compact top banner shown when displaying cached installed apps while loopback is disconnected.
    private var cachedLoopbackBanner: some View {
        Section {
            HStack(spacing: 10) {
                Image(systemName: "network.slash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 28, height: 28)
                    .background(Color.orange.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要开启本机回环")
                        .font(.subheadline.weight(.semibold))
                    Text("开启本机回环以刷新最新已装应用")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if BuiltInLoopbackManager.isSupported && !loopback.isConnected {
                    Button {
                        UX.tapLight()
                        Task {
                            if await loopback.startAndWait() {
                                UX.success()
                                await load()
                            } else {
                                UX.warning()
                                if let err = loopback.lastError, !err.isEmpty { issue = err }
                            }
                        }
                    } label: {
                        if loopback.busy || loopback.isTransitioning {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("开启回环")
                        }
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: true))
                    .disabled(loopback.busy || loopback.isTransitioning || loading)
                } else {
                    Button {
                        UX.tapLight()
                        Task { await load() }
                    } label: {
                        if loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("重试")
                        }
                    }
                    .buttonStyle(CapsuleButtonStyle())
                    .disabled(loading)
                }
            }
            .padding(.vertical, 2)
        }
    }

    /// What this page needs, shown like a feature that waits for its setup
    /// rather than an error.
    @ViewBuilder private func requirement(title: LocalizedStringKey, message: LocalizedStringKey, retry: Bool, detail: String? = nil) -> some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.system(size: 40, weight: .regular)).foregroundStyle(.secondary)
                    .padding(.bottom, 2).accessibilityHidden(true)
                Text(title).font(.headline).multilineTextAlignment(.center)
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if retry {
                    if BuiltInLoopbackManager.isSupported && !loopback.isConnected {
                        Button {
                            UX.tapLight()
                            Task {
                                if await loopback.startAndWait() {
                                    UX.success()
                                    await load()
                                } else {
                                    UX.warning()
                                    if let err = loopback.lastError, !err.isEmpty { issue = err }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if loopback.busy || loopback.isTransitioning {
                                    ProgressView().controlSize(.small)
                                }
                                Text(loopback.busy || loopback.isTransitioning ? "正在开启内置回环…" : "开启内置回环")
                            }
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: true))
                        .disabled(loopback.busy || loopback.isTransitioning || loading)
                        .padding(.top, 4)
                        .accessibilityIdentifier("installed.enable-loopback")
                    }
                    Button { UX.tapLight(); Task { await load() } } label: {
                        if loading { ProgressView() } else { Text("重新读取") }
                    }
                    .buttonStyle(CapsuleButtonStyle()).disabled(loading || loopback.busy || loopback.isTransitioning).padding(.top, 4)
                    .accessibilityIdentifier("installed.retry")
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 14)
            NavigationLink { InstallationSettingsView() } label: { Label("前往安装设置", systemImage: "arrow.down.app") }
        } footer: {
            if let detail { Text(detail) }
        }
    }

    private var uninstallConfirmationMessage: String {
        if pendingUninstallApps.count == 1, let first = pendingUninstallApps.first {
            let name = listing(first)?.name ?? first.name ?? first.bundleID ?? ""
            return AppText.text("将从本机卸载「\(name)」并清除其本地应用数据，此操作不可撤销。")
        }
        return AppText.text("将从本机卸载所选的 \(pendingUninstallApps.count) 个应用并清除其本地应用数据，此操作不可撤销。")
    }

    private func sortedRows(_ rows: [NativeInstaller.InstalledApp]) -> [NativeInstaller.InstalledApp] {
        rows.sorted { lhs, rhs in
            if sortOrder == .diskUsage {
                let lSize = lhs.totalDiskUsage ?? -1
                let rSize = rhs.totalDiskUsage ?? -1
                if lSize != rSize { return lSize > rSize }
            }
            return (lhs.name ?? "").localizedStandardCompare(rhs.name ?? "") == .orderedAscending
        }
    }

    @ViewBuilder private func section(_ kind: Group, _ rows: [NativeInstaller.InstalledApp], includePrivacyFooter: Bool) -> some View {
        if !rows.isEmpty {
            Section {
                ForEach(sortedRows(rows), id: \.identity) { app in row(app, kind: kind) }
            } header: {
                HStack(alignment: .firstTextBaseline) {
                    (Text(title(kind)) + Text(verbatim: " · \(rows.count)")).monospacedDigit()
                    Spacer()
                    if kind == .update && rows.count > 1 {
                        Button("全部更新") { updateAll(rows) }
                            .font(.body.weight(.semibold)).textCase(nil).buttonStyle(.borderless)
                            .disabled(updating)
                            .accessibilityIdentifier("installed.update-all")
                    } else if kind == .store && skippedMatchingCount > 0 {
                        Button("恢复已忽略（\(skippedMatchingCount)）") { restoreAllSkippedUpdates() }
                            .font(.caption.weight(.medium)).textCase(nil).buttonStyle(.borderless)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    switch kind {
                    case .link: Text("这些应用是通过网页安装的，App Store 显示云朵、无法更新。用原生安装重新安装一次即可恢复，数据会保留。")
                    case .other: Text("用其他签名工具安装的应用，App Store 无法更新。")
                    default: EmptyView()
                    }
                    if includePrivacyFooter {
                        Text("已装应用列表只在本机读取。检查更新时会向 Apple 查询这些应用的商店版本。")
                    }
                }
            }
        }
    }

    private func title(_ kind: Group) -> LocalizedStringKey {
        switch kind {
        case .update: return "可更新"
        case .link: return "App Store 未识别的应用"
        case .store: return "来自 App Store"
        case .other: return "其他来源"
        }
    }

    @ViewBuilder private func row(_ app: NativeInstaller.InstalledApp, kind: Group) -> some View {
        let latest = listing(app)
        let storeID = InstalledAppCatalog.storeID(app)
        let resolvedCountry = storeID.flatMap { catalog.resolvedCountries[$0] }
        let matchedOwner = storeID.flatMap { store.preferredOwnerAccount(for: $0, preferredCountry: resolvedCountry) }
        let installed = app.version ?? ""
        let sizePart: String? = app.totalDiskUsage.map { $0.byteLabel }
        let ownerNote: String? = {
            var parts: [String] = []
            if kind == .update {
                if let sizePart, !sizePart.isEmpty {
                    parts.append(sizePart)
                }
                if let code = resolvedCountry, code.uppercased() != store.watchCountry.uppercased() {
                    parts.append("\(StoreRegions.flag(code)) \(StoreRegions.name(code))")
                }
                if let owner = matchedOwner, owner.id != store.apple.activeID {
                    parts.append(owner.displayName(order: store.settings.accountNameOrder))
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()
        let baseSubtitle: String = {
            if kind == .update {
                return AppText.text("已装 \(installed) → \(latest?.version ?? "")")
            }
            if app.updatesBlocked { return AppText.text("已装 \(installed) · 已阻止更新") }
            if let storeID, let latest, skippedVersions[storeID] == latest.version {
                return AppText.text("已装 \(installed) · 已忽略 \(latest.version)")
            }
            return installed.isEmpty ? (app.bundleID ?? "") : AppText.text("已装 \(installed)")
        }()
        let subtitle: String = {
            guard kind != .update, let sizePart, !sizePart.isEmpty else { return baseSubtitle }
            return baseSubtitle.isEmpty ? sizePart : "\(baseSubtitle) · \(sizePart)"
        }()
        let fallbackIconURL: URL? = {
            if let url = latest?.iconURL { return url }
            guard let bid = app.bundleID, !bid.isEmpty else { return nil }
            let lowerBid = bid.lowercased()
            if let url = catalog.deviceIcons[lowerBid] { return url }
            if let url = catalog.bundleIcons[lowerBid] { return url }
            if let job = store.downloads.jobs.first(where: { $0.app.bundleID.caseInsensitiveCompare(bid) == .orderedSame }) {
                if let local = store.downloads.packageIconURL(job) { return local }
                if let url = job.app.iconURL { return url }
            }
            if let fav = store.favorites.first(where: { $0.bundleID.caseInsensitiveCompare(bid) == .orderedSame }),
               let url = fav.iconURL {
                return url
            }
            #if canImport(TestFlightKit)
            if let product = TFProductIndex.shared.items.first(where: { $0.bundleID.caseInsensitiveCompare(bid) == .orderedSame }),
               let url = product.iconURL {
                return url
            }
            if TFHomeModel.isInitialized {
                if let detail = TFHomeModel.shared.details.values.first(where: { $0.bundleID.caseInsensitiveCompare(bid) == .orderedSame }),
                   let url = TFHomeModel.shared.iconFiles[detail.appID] {
                    return url
                }
                if let tfApp = TFHomeModel.shared.apps.first(where: { $0.bundleID.caseInsensitiveCompare(bid) == .orderedSame }),
                   let url = TFHomeModel.shared.iconFiles[tfApp.id] {
                    return url
                }
            }
            if let appName = app.name, !appName.isEmpty,
               let watched = TFInviteManager.shared.watched.first(where: {
                   $0.appName.caseInsensitiveCompare(appName) == .orderedSame
               }),
               let raw = watched.iconURL, let url = URL(string: raw) {
                return url
            }
            #endif
            return nil
        }()
        let shown = StoreApp(id: app.storeItemID ?? app.bundleID ?? "", name: latest?.name ?? app.name ?? app.bundleID ?? "",
                             bundleID: app.bundleID ?? "", version: installed, iconURL: fallbackIconURL)
        let missingNote = (latest == nil && storeID != nil) ? catalog.missingTitleText : nil
        let effectiveFooterNote = ownerNote ?? missingNote
        let notesText = (kind == .update ? latest?.releaseNotes : nil)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRowUpdating = storeID.map { updatingAppIDs.contains($0) } ?? false
        let isSelf = isSelfApp(app)
        let bundleKey = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isRowSelected = !bundleKey.isEmpty && selectedBundleIDs.contains(bundleKey)
        SwiftUI.Group {
            if editing {
                Button {
                    guard !isSelf, !bundleKey.isEmpty else { return }
                    UX.tapLight()
                    if isRowSelected { selectedBundleIDs.remove(bundleKey) }
                    else { selectedBundleIDs.insert(bundleKey) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSelf ? "minus.circle" : (isRowSelected ? "checkmark.circle.fill" : "circle"))
                            .font(.title3)
                            .foregroundStyle(isSelf ? Color.secondary.opacity(0.4) : (isRowSelected ? UX.tint : Color.secondary))
                        AppRow(app: shown, subtitle: subtitle, footerNote: effectiveFooterNote)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSelf)
            } else if kind == .update, let latest, let storeID {
                InstalledUpdateRow(
                    app: shown,
                    subtitle: subtitle,
                    footerNote: effectiveFooterNote,
                    notesText: notesText,
                    isRowUpdating: isRowUpdating,
                    isUpdateDisabled: isRowUpdating || updating,
                    updateAccessibilityID: "installed.update." + app.identity,
                    onSelect: { selected = Selection(app: app, listing: latest) },
                    onUpdate: { updateSingle(latest, storeID: storeID, ownerID: matchedOwner?.id, country: resolvedCountry) }
                )
            } else {
                HStack(spacing: 8) {
                    Button { selected = Selection(app: app, listing: latest) } label: {
                        AppRow(app: shown, subtitle: subtitle, footerNote: effectiveFooterNote)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RevealRowButtonStyle())
                    DisclosureChevron()
                }
            }
        }
        .contextMenu {
            if kind == .update, let storeID, let latest {
                Button("忽略此版本（\(latest.version)）", systemImage: "eye.slash") {
                    skipUpdate(storeID: storeID, version: latest.version)
                }
            } else if let storeID, skippedVersions[storeID] != nil {
                Button("恢复此应用更新提醒", systemImage: "eye") {
                    unskipUpdate(storeID: storeID)
                }
            }
            if NativeInstaller.uninstallIsAvailable && !isSelf && !bundleKey.isEmpty {
                Button("卸载应用", systemImage: "trash", role: .destructive) {
                    UX.feedback()
                    pendingUninstallApps = [app]
                }
            }
        }
        .accessibilityIdentifier("installed.app." + app.identity)
    }

    private func executeUninstall(_ targets: [NativeInstaller.InstalledApp]) {
        let bundleIDs = targets.compactMap { $0.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !bundleIDs.isEmpty, !uninstalling else { return }
        uninstalling = true
        Task {
            defer { uninstalling = false }
            do {
                let outcome = try await NativeInstaller.uninstallApps(bundleIDs: bundleIDs)
                let removedSet = Set(outcome.removed.map { $0.lowercased() })
                if !removedSet.isEmpty {
                    apps.removeAll { app in
                        guard let bid = app.bundleID?.lowercased() else { return false }
                        return removedSet.contains(bid)
                    }
                    selectedBundleIDs.subtract(outcome.removed)
                    InstalledAppsCache.shared.saveAppsOnly(apps)
                    InstalledAppSnapshotStore.shared.update(from: apps)
                }
                if editing && selectedUninstallTargets.isEmpty {
                    editing = false
                    selectedBundleIDs.removeAll()
                }
                if outcome.failed.isEmpty {
                    UX.success()
                    store.infoMessage = outcome.removed.count == 1
                        ? AppText.text("已卸载应用")
                        : AppText.text("已卸载 \(outcome.removed.count) 个应用")
                } else {
                    UX.warning()
                    let failedSummary = outcome.failed.prefix(3).map { "\($0.bundleID)：\($0.message)" }.joined(separator: "\n")
                    if !outcome.removed.isEmpty {
                        store.errorMessage = AppText.text("已卸载 \(outcome.removed.count) 个应用，\(outcome.failed.count) 个失败：\n\(failedSummary)")
                    } else {
                        store.errorMessage = AppText.text("卸载失败：\n\(failedSummary)")
                    }
                }
            } catch is CancellationError {
            } catch {
                UX.error()
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func updateSingle(_ listing: StoreApp, storeID: String, ownerID: String?, country: String?) {
        guard !updatingAppIDs.contains(storeID) else { return }
        updatingAppIDs.insert(storeID)
        UX.feedback()
        Task {
            defer { updatingAppIDs.remove(storeID) }
            let result = await store.startDownloadsRouted(
                [(app: listing, accountID: ownerID, country: country)]
            ) { _ in }
            if result.added > 0 {
                UX.success()
                store.infoMessage = AppText.text("已开始下载新版本")
            }
            if !result.failures.isEmpty {
                store.errorMessage = result.failures.joined(separator: "\n")
            }
        }
    }

    /// Store retries do not need another connection to the installation service.
    private func refreshListings() async {
        #if DEBUG
        if LocalResources.isPreview {
            catalog.preview(Self.previewListings, country: store.watchCountry)
            return
        }
        #endif
        let installedByStoreID: [String: (version: String, versionID: String)] = Dictionary(
            apps.compactMap { app -> (String, (String, String))? in
                guard app.manifestInstall != true, !app.updatesBlocked,
                      let id = InstalledAppCatalog.storeID(app),
                      let installedVersion = app.version, !installedVersion.isEmpty,
                      let storeVersionID = app.storeVersionID, !storeVersionID.isEmpty else { return nil }
                return (id, (installedVersion, storeVersionID))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let fallbackCountries = store.signedInAccountCountries
        await catalog.load(
            ids: apps.compactMap(InstalledAppCatalog.storeID),
            country: store.watchCountry,
            fallbackCountries: fallbackCountries,
            installedCandidates: installedByStoreID
        )
        let updatables = apps.filter { group(of: $0) == .update }
        let widgetUpdates: [WidgetSharedSnapshot.UpdatableItem] = updatables.compactMap { app in
            guard let latest = listing(app), let storeID = InstalledAppCatalog.storeID(app) else { return nil }
            let iconKey = WidgetSnapshotBridge.safeIconKey("as_\(storeID)")
            let cc = catalog.resolvedCountries[storeID] ?? store.watchCountry
            return WidgetSharedSnapshot.UpdatableItem(
                appID: storeID,
                name: latest.name,
                oldVersion: app.version ?? "",
                newVersion: latest.version,
                country: cc,
                isTestFlight: false,
                iconKey: iconKey
            )
        }
        var iconURLs: [String: URL] = [:]
        for app in updatables {
            if let latest = listing(app), let storeID = InstalledAppCatalog.storeID(app), let art = latest.iconURL {
                iconURLs[WidgetSnapshotBridge.safeIconKey("as_\(storeID)")] = art
            }
        }
        WidgetSnapshotBridge.shared.updateInstalledUpdates(widgetUpdates, iconURLs: iconURLs)
        await resolveFallbackBundleIcons()
        await resolveDeviceSpringBoardIcons()
        if !catalog.listings.isEmpty || !catalog.bundleIcons.isEmpty {
            InstalledAppsCache.shared.save(
                apps: apps,
                listings: catalog.listings,
                resolvedCountries: catalog.resolvedCountries,
                country: catalog.country,
                bundleIcons: catalog.bundleIcons
            )
        }
    }

    private func resolveDeviceSpringBoardIcons() async {
        guard NativeInstaller.deviceIconsAvailable, refreshedLive else { return }
        let missing: [String] = apps.compactMap { app in
            guard listing(app)?.iconURL == nil,
                  let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bid.isEmpty else { return nil }
            let lower = bid.lowercased()
            if catalog.deviceIcons[lower] != nil || catalog.bundleIcons[lower] != nil { return nil }
            return bid
        }
        guard !missing.isEmpty else { return }
        let dir = InstalledAppsCache.deviceIconsDirectoryURL
        let saved = await NativeInstaller.fetchDeviceIcons(bundleIDs: missing, outputDirectory: dir)
        guard !saved.isEmpty else { return }
        var resolved: [String: URL] = [:]
        for bid in saved {
            let fileURL = InstalledAppsCache.deviceIconFileURL(for: bid)
            resolved[bid.lowercased()] = fileURL
        }
        catalog.mergeDeviceIcons(resolved)
        InstalledAppsCache.shared.mergeDeviceIcons(resolved)
        store.registerBundleArtwork(resolved)
    }

    private func resolveFallbackBundleIcons() async {
        let missingBundles: [String] = apps.compactMap { app in
            guard listing(app)?.iconURL == nil,
                  let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bid.isEmpty else { return nil }
            return bid
        }
        guard !missingBundles.isEmpty else { return }
        let countries = [store.watchCountry] + store.signedInAccountCountries + ["CN", "US", "JP"]
        await catalog.loadBundleIcons(bundleIDs: missingBundles, countries: countries)
        if !catalog.bundleIcons.isEmpty {
            store.registerBundleArtwork(catalog.bundleIcons)
            InstalledAppsCache.shared.save(
                apps: apps,
                listings: catalog.listings,
                resolvedCountries: catalog.resolvedCountries,
                country: catalog.country,
                bundleIcons: catalog.bundleIcons
            )
        }
    }

    private func load() async {
        guard paired, !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        #if DEBUG
        if LocalResources.isPreview {
            apps = Self.previewApps
            var listings = Self.previewListings
            if ProcessInfo.processInfo.arguments.contains("--installed-missing-preview") {
                listings.removeValue(forKey: PreviewData.updatable[2].id)
            }
            let failed = ProcessInfo.processInfo.arguments.contains("--installed-failed-preview")
            catalog.preview(failed ? [:] : listings, country: store.watchCountry, failed: failed)
            issue = nil
            return
        }
        #endif
        do {
            let found = try await NativeInstaller.installedApps().filter { $0.placeholder != true }
            apps = found
            refreshedLive = true
            InstalledAppsCache.shared.saveAppsOnly(found)
            InstalledAppSnapshotStore.shared.update(from: found)
            store.syncBlockedUpdateApps(found)
            issue = nil
            await refreshListings()
        } catch is CancellationError {
        } catch {
            refreshedLive = false
            issue = error.localizedDescription
        }
    }

    private func updateAll(_ rows: [NativeInstaller.InstalledApp]) {
        let targets: [(app: StoreApp, accountID: String?, country: String?)] = rows.compactMap { app in
            guard let item = listing(app) else { return nil }
            let storeID = InstalledAppCatalog.storeID(app)
            let country = storeID.flatMap { catalog.resolvedCountries[$0] }
            let owner = storeID.flatMap { store.preferredOwnerAccount(for: $0, preferredCountry: country) }
            return (item, owner?.id, country)
        }
        guard !targets.isEmpty else { return }
        updating = true
        UX.feedback()
        Task {
            defer { updating = false }
            let result = await store.startDownloadsRouted(targets) { _ in }
            if result.added > 0 { store.infoMessage = AppText.text("已添加 \(result.added) 个下载任务") }
            if !result.failures.isEmpty { store.errorMessage = result.failures.joined(separator: "\n") }
        }
    }

    #if DEBUG
    /// Screenshot data: one app per group.
    static var previewApps: [NativeInstaller.InstalledApp] {
        let apps = PreviewData.updatable
        func make(_ app: StoreApp, version: String, link: Bool = false) -> NativeInstaller.InstalledApp {
            var installed = NativeInstaller.InstalledApp(installed: true)
            installed.bundleID = app.bundleID; installed.name = app.name; installed.version = version
            installed.storeItemID = app.id; installed.hasPurchaseRecord = !link; installed.manifestInstall = link
            return installed
        }
        var other = NativeInstaller.InstalledApp(installed: true)
        other.bundleID = "com.example.tool"; other.name = "LocalDevVPN"; other.version = "1.2"
        return [make(apps[0], version: "26.4.0"), make(apps[1], version: "9.1.98", link: true), make(apps[2], version: "1.7.353"), other]
    }
    static var previewListings: [String: StoreApp] {
        Dictionary(uniqueKeysWithValues: PreviewData.updatable.map { app in
            var latest = app
            if app.id == PreviewData.updatable[0].id { latest.version = "26.5.0" }
            return (app.id, latest)
        })
    }
    #endif
}

/// Device discovery and storefront availability are independent. A successful
/// empty lookup is not a network failure, and neither confirms delisting.
@MainActor
final class InstalledAppCatalog: ObservableObject {
    enum State: Equatable { case idle, loading, ready, failed(String) }
    typealias Fetch = ([String], String) async throws -> [String: StoreApp]
    typealias FetchExternalVersionIDs = ([String], String) async -> [String: String]
    @Published private(set) var listings: [String: StoreApp] = [:]
    @Published private(set) var resolvedCountries: [String: String] = [:]
    @Published private(set) var bundleIcons: [String: URL] = [:]
    @Published private(set) var deviceIcons: [String: URL] = [:]
    @Published private(set) var state: State = .idle
    @Published private(set) var country = ""
    private var generation = UUID()
    private let fetch: Fetch
    private let fetchExternalVersionIDs: FetchExternalVersionIDs

    init(
        initialListings: [String: StoreApp] = [:],
        initialCountries: [String: String] = [:],
        initialCountry: String = "",
        initialBundleIcons: [String: URL] = [:],
        initialDeviceIcons: [String: URL] = [:],
        fetch: @escaping Fetch = { ids, country in
            try await StoreService.lookup(ids: ids, country: country).apps
        },
        fetchExternalVersionIDs: @escaping FetchExternalVersionIDs = { ids, country in
            await StoreService.latestExternalVersionIDs(ids: ids, country: country)
        }
    ) {
        self.listings = initialListings
        self.resolvedCountries = initialCountries
        self.country = initialCountry
        self.bundleIcons = initialBundleIcons
        self.deviceIcons = initialDeviceIcons
        if !initialListings.isEmpty {
            self.state = .ready
        }
        self.fetch = fetch
        self.fetchExternalVersionIDs = fetchExternalVersionIDs
    }

    func hydrateFromCacheIfEmpty(
        listings cachedListings: [String: StoreApp],
        resolvedCountries cachedCountries: [String: String],
        country cachedCountry: String,
        bundleIcons cachedBundleIcons: [String: URL] = [:],
        deviceIcons cachedDeviceIcons: [String: URL] = [:]
    ) {
        if listings.isEmpty, !cachedListings.isEmpty {
            listings = cachedListings
            resolvedCountries = cachedCountries
            if country.isEmpty { country = cachedCountry }
            if state == .idle { state = .ready }
        }
        if !cachedBundleIcons.isEmpty {
            for (k, v) in cachedBundleIcons where bundleIcons[k] == nil {
                bundleIcons[k] = v
            }
        }
        if !cachedDeviceIcons.isEmpty {
            for (k, v) in cachedDeviceIcons where deviceIcons[k] == nil {
                deviceIcons[k] = v
            }
        }
    }

    func mergeDeviceIcons(_ icons: [String: URL]) {
        for (k, v) in icons {
            deviceIcons[k.lowercased()] = v
        }
    }

    /// Batch-resolves App Store artwork URLs by Bundle ID for sideloaded / link-installed
    /// apps that have no `storeItemID` metadata on device.
    func loadBundleIcons(bundleIDs: [String], countries: [String]) async {
        var remaining = Set(bundleIDs.map { $0.lowercased() }.filter { !$0.isEmpty && bundleIcons[$0] == nil })
        guard !remaining.isEmpty else { return }
        var seenCountries = Set<String>()
        let uniqueCountries = countries.map { $0.uppercased() }.filter { !$0.isEmpty && seenCountries.insert($0).inserted }
        for cc in uniqueCountries {
            guard !remaining.isEmpty, !Task.isCancelled else { break }
            let list = Array(remaining).sorted()
            for start in stride(from: 0, to: list.count, by: 40) {
                guard !Task.isCancelled else { return }
                let chunk = Array(list[start..<min(list.count, start + 40)])
                var comps = URLComponents(string: "https://itunes.apple.com/lookup")
                comps?.queryItems = [
                    URLQueryItem(name: "bundleId", value: chunk.joined(separator: ",")),
                    URLQueryItem(name: "country", value: cc),
                ]
                guard let url = comps?.url,
                      let root = try? await HTTPClient.shared.json(url) as? [String: Any],
                      let rows = root["results"] as? [[String: Any]] else { continue }
                for row in rows {
                    guard let bid = (row["bundleId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          !bid.isEmpty else { continue }
                    let rawArt = (row["artworkUrl512"] as? String) ?? (row["artworkUrl100"] as? String) ?? ""
                    if let artURL = StoreService.icon(rawArt) {
                        bundleIcons[bid] = artURL
                        remaining.remove(bid)
                    }
                }
            }
        }
    }

    nonisolated static func storeID(_ app: NativeInstaller.InstalledApp) -> String? {
        guard let id = app.storeItemID, let number = UInt64(id), number > 0 else { return nil }
        return String(number)
    }
    func listing(for app: NativeInstaller.InstalledApp) -> StoreApp? {
        Self.storeID(app).flatMap { listings[$0] }
    }
    var missingTitle: LocalizedStringKey {
        switch state {
        case .idle: return "尚未查询商店资料"
        case .loading: return "正在查询商店资料…"
        case .ready: return "当前地区未查到商店资料"
        case .failed: return "商店查询失败"
        }
    }
    var missingTitleText: String {
        switch state {
        case .idle: return AppText.text("尚未查询商店资料")
        case .loading: return AppText.text("正在查询商店资料…")
        case .ready: return AppText.text("当前地区未查到商店资料")
        case .failed: return AppText.text("商店查询失败")
        }
    }
    var isLoading: Bool { state == .loading }

    func load(
        ids: [String],
        country: String,
        fallbackCountries: [String] = [],
        installedCandidates: [String: (version: String, versionID: String)] = [:]
    ) async {
        let token = UUID()
        generation = token
        let normalizedCountry = country.uppercased()
        let regionChanged = !self.country.isEmpty && self.country != normalizedCountry
        self.country = normalizedCountry
        // Only clear listings when region actually changed so icons & cached store info
        // stay immediately visible without flashing blank placeholders during refresh.
        if regionChanged {
            listings = [:]
            resolvedCountries = [:]
        }
        state = .loading
        let ids = Array(Set(ids.compactMap { UInt64($0) }.filter { $0 > 0 }.map(String.init))).sorted()
        guard !ids.isEmpty else { state = .ready; return }
        do {
            try Task.checkCancellation()
            let result = try await fetch(ids, self.country)
            try Task.checkCancellation()
            guard generation == token else { return }
            let requested = Set(ids)
            var resolved = result.filter { requested.contains($0.key) }
            var countriesByID: [String: String] = Dictionary(uniqueKeysWithValues: resolved.keys.map { ($0, self.country) })
            var missing = requested.subtracting(resolved.keys)
            if !missing.isEmpty {
                var tried = Set([self.country])
                for fallback in fallbackCountries.map({ $0.uppercased() }) where !fallback.isEmpty && tried.insert(fallback).inserted {
                    guard !missing.isEmpty, !Task.isCancelled, generation == token else { break }
                    if let extra = try? await fetch(Array(missing).sorted(), fallback) {
                        for (id, app) in extra where missing.remove(id) != nil {
                            resolved[id] = app
                            countriesByID[id] = fallback
                        }
                    }
                }
            }
            try Task.checkCancellation()
            guard generation == token else { return }
            // Verify version-string update candidates against authoritative App Store externalVersionIDs
            // grouped by each app's resolved storefront so cross-region apps (e.g. ICBC CN while on JP)
            // are verified accurately and never falsely flagged as updatable.
            var checkByCountry: [String: [String]] = [:]
            for (id, listing) in resolved {
                guard listing.externalVersionID == nil,
                      let candidate = installedCandidates[id],
                      InstalledAppsView.isUpdate(listing, installed: candidate.version, versionID: candidate.versionID) else {
                    continue
                }
                let targetCountry = countriesByID[id] ?? self.country
                checkByCountry[targetCountry, default: []].append(id)
            }
            for (targetCountry, batchIDs) in checkByCountry {
                guard !Task.isCancelled, generation == token else { break }
                let externalIDs = await fetchExternalVersionIDs(batchIDs, targetCountry)
                try Task.checkCancellation()
                guard generation == token else { return }
                for (id, externalID) in externalIDs {
                    resolved[id]?.externalVersionID = externalID
                }
            }
            listings = resolved
            resolvedCountries = countriesByID
            state = .ready
        } catch is CancellationError {
            guard generation == token else { return }
            state = .idle
        } catch {
            guard generation == token else { return }
            state = .failed(error.localizedDescription)
        }
    }

    #if DEBUG
    func preview(_ listings: [String: StoreApp], country: String, failed: Bool = false) {
        generation = UUID()
        self.country = country.uppercased()
        self.listings = listings
        state = failed ? .failed(AppText.text("网络连接暂时不可用，请检查网络后重试。")) : .ready
    }
    #endif
}

/// The installed identity stays readable without a matching store listing.
@MainActor
private struct InstalledAppInfoView: View {
    let app: NativeInstaller.InstalledApp
    @ObservedObject var catalog: InstalledAppCatalog
    var canUninstall = false
    let retry: () async -> Void
    var onUninstall: ((NativeInstaller.InstalledApp) -> Void)? = nil
    @State private var confirmingUninstall = false
    @State private var liveApp: NativeInstaller.InstalledApp?

    private var shownApp: NativeInstaller.InstalledApp { liveApp ?? app }

    var body: some View {
        let current = shownApp
        Form {
            Section("本机信息") {
                field("名称", current.name ?? app.name, id: "name")
                field("Bundle ID", current.bundleID ?? app.bundleID, id: "bundle-id", monospaced: true)
                field("版本", current.version ?? app.version, id: "version")
                field("构建号", current.build ?? app.build, id: "build")
                if let staticBytes = current.staticDiskUsage, staticBytes > 0 {
                    field("应用本体", staticBytes.byteLabel, id: "static-size")
                }
                if let dynamicBytes = current.dynamicDiskUsage, dynamicBytes > 0 {
                    field("文稿与数据", dynamicBytes.byteLabel, id: "dynamic-size")
                }
                if let totalBytes = current.totalDiskUsage, totalBytes > 0 {
                    field("总占用空间", totalBytes.byteLabel, id: "total-size")
                }
                field("App ID", current.storeItemID ?? app.storeItemID, id: "app-id")
                field("商店版本 ID", current.storeVersionID ?? app.storeVersionID, id: "store-version-id")
                field("签名标识", current.signer ?? app.signer, id: "signer")
            }
            if canUninstall {
                Section {
                    Button(role: .destructive) {
                        UX.feedback()
                        confirmingUninstall = true
                    } label: {
                        Label("卸载此应用", systemImage: "trash")
                    }
                    .accessibilityIdentifier("installed.info.uninstall")
                } footer: {
                    Text("将从本机卸载此应用并清除其本地数据，此操作不可撤销。")
                }
            }
            Section {
                if InstalledAppCatalog.storeID(app) == nil {
                    Text("此应用没有商店 App ID，仅显示本机信息。")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("installed.lookup.no-id")
                } else {
                    LabeledContent("商店地区", value: StoreRegions.name(catalog.country))
                    if let listing = catalog.listing(for: app) {
                        NavigationLink { AppDetailView(app: listing) } label: { Text("查看商店详情") }
                            .accessibilityIdentifier("installed.store-details")
                    } else {
                        HStack(spacing: 10) {
                            if catalog.isLoading { ProgressView() }
                            Text(catalog.missingTitle).foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("installed.lookup.status")
                        if case .failed(let message) = catalog.state {
                            Text(verbatim: message).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button("重新查询") { Task { await retry() } }
                        .disabled(catalog.isLoading)
                        .accessibilityIdentifier("installed.lookup.retry")
                }
            } header: { Text("商店资料") } footer: {
                if InstalledAppCatalog.storeID(app) != nil, catalog.listing(for: app) == nil, catalog.state == .ready {
                    Text("未查到资料不代表应用已下架，也不影响查看本机信息。")
                }
            }
        }
        .toolPage().navigationTitle(app.name ?? app.bundleID ?? AppText.text("本机信息"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.bundleID) {
            guard app.dynamicDiskUsage == nil,
                  let bid = app.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bid.isEmpty,
                  NativeInstaller.isAvailable,
                  NativeInstaller.hasMatchingPairingFile else { return }
            if let detailed = try? await NativeInstaller.lookup(bundleID: bid), detailed.installed {
                liveApp = detailed
            }
        }
        .actionConfirmation(
            isPresented: $confirmingUninstall,
            title: "确认卸载此应用？",
            detail: AppText.text("将从本机卸载「\(app.name ?? app.bundleID ?? "")」并清除其本地应用数据，此操作不可撤销。"),
            confirmTitle: "卸载",
            destructive: true
        ) {
            onUninstall?(app)
        }
    }

    @ViewBuilder private func field(_ title: LocalizedStringKey, _ value: String?, id: String, monospaced: Bool = false) -> some View {
        if let value, !value.isEmpty {
            LabeledContent(title) {
                Text(verbatim: value)
                    .font(monospaced ? .footnote.monospaced() : .body.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(verbatim: value))
            .accessibilityIdentifier("installed.field." + id)
        }
    }
}

/// Lists and manages provisioning profiles installed on this device via `misagent`.
@MainActor
struct DeviceProfilesView: View {
    @EnvironmentObject private var store: ToolStore
    @State private var profiles: [NativeInstaller.ProvisioningProfile] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var issue: String?
    @State private var query = ""
    @State private var pendingRemove: NativeInstaller.ProvisioningProfile?
    @State private var removing = false

    private enum StatusGroup: CaseIterable {
        case expired, expiringSoon, active
    }

    private func group(of profile: NativeInstaller.ProvisioningProfile) -> StatusGroup {
        if profile.isExpired { return .expired }
        if let days = profile.daysRemaining, days <= 7 { return .expiringSoon }
        return .active
    }

    private var filtered: [NativeInstaller.ProvisioningProfile] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return profiles }
        return profiles.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.teamName.localizedCaseInsensitiveContains(needle)
                || $0.teamID.localizedCaseInsensitiveContains(needle)
                || $0.applicationIdentifier.localizedCaseInsensitiveContains(needle)
                || $0.uuid.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        let grouped = Dictionary(grouping: filtered, by: group(of:))
        List {
            if let issue, profiles.isEmpty {
                Section {
                    InlineIssue(message: issue) {
                        UX.tapLight()
                        Task { await load() }
                    }
                }
            } else if loading && profiles.isEmpty {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取本机描述文件…").foregroundStyle(.secondary)
                    }
                }
            } else {
                if !profiles.isEmpty {
                    Section {
                        SearchInput(text: $query, placeholder: "搜索描述文件、团队或 App ID", capsule: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowBackground(Color.clear)
                    }
                }
                profileSection(.expired, grouped[.expired] ?? [])
                profileSection(.expiringSoon, grouped[.expiringSoon] ?? [])
                profileSection(.active, grouped[.active] ?? [])
                if loaded && filtered.isEmpty {
                    Section {
                        Text(profiles.isEmpty ? "本机未找到已安装的描述文件" : "没有匹配的描述文件")
                            .foregroundStyle(.secondary)
                    } footer: {
                        Text("描述文件包含签名证书与权限授权信息，仅在本机读取。删除过期的残留描述文件不会影响已正常运行的 App Store 应用。")
                    }
                }
            }
        }
        .toolPage()
        .navigationTitle("描述文件")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            if !loaded { await load() }
        }
        .actionConfirmation(
            isPresented: Binding(
                get: { pendingRemove != nil },
                set: { if !$0 { pendingRemove = nil } }
            ),
            title: "删除此描述文件？",
            detail: pendingRemove.map {
                AppText.text("将从本机移除「\($0.name.isEmpty ? $0.uuid : $0.name)」。如仍有自签应用依赖此描述文件，移除后可能无法打开。")
            },
            confirmTitle: "删除",
            destructive: true
        ) {
            if let target = pendingRemove {
                pendingRemove = nil
                remove(target)
            }
        }
        .overlay { if removing { BlockingHUD() } }
    }

    @ViewBuilder
    private func profileSection(_ kind: StatusGroup, _ items: [NativeInstaller.ProvisioningProfile]) -> some View {
        if !items.isEmpty {
            let sorted = items.sorted { lhs, rhs in
                let lExp = lhs.expirationDateEpoch ?? .greatestFiniteMagnitude
                let rExp = rhs.expirationDateEpoch ?? .greatestFiniteMagnitude
                if lExp != rExp { return lExp < rExp }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            Section {
                ForEach(Array(sorted.enumerated()), id: \.element.id) { idx, profile in
                    let grouping: RevealRowGrouping = sorted.count == 1 ? .standalone : (idx == 0 ? .first : .middle)
                    profileRow(profile, kind: kind, grouping: grouping)
                }
            } header: {
                (Text(sectionTitle(kind)) + Text(verbatim: " · \(items.count)")).monospacedDigit()
            }
        }
    }

    private func sectionTitle(_ kind: StatusGroup) -> LocalizedStringKey {
        switch kind {
        case .expired: return "已过期"
        case .expiringSoon: return "即将到期（7 天内）"
        case .active: return "有效"
        }
    }

    private func badge(for profile: NativeInstaller.ProvisioningProfile) -> (text: String, tint: Color)? {
        if profile.isExpired {
            return (AppText.text("已过期"), .red)
        }
        guard let days = profile.daysRemaining else { return nil }
        if days <= 0 {
            return (AppText.text("今天到期"), .red)
        }
        if days <= 7 {
            return (AppText.text("剩余 \(days) 天"), .orange)
        }
        return (AppText.text("剩余 \(days) 天"), .green)
    }

    private func profileRow(_ profile: NativeInstaller.ProvisioningProfile, kind: StatusGroup, grouping: RevealRowGrouping) -> some View {
        let title = profile.name.isEmpty ? profile.appIDName : profile.name
        let teamLine = [profile.teamName, profile.teamID].filter { !$0.isEmpty }.joined(separator: " · ")
        let statusBadge = badge(for: profile)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: title.isEmpty ? profile.uuid : title)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if let statusBadge {
                    Text(verbatim: statusBadge.text)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(statusBadge.tint.opacity(0.14), in: Capsule())
                        .foregroundStyle(statusBadge.tint)
                        .fixedSize()
                }
            }
            if !profile.applicationIdentifier.isEmpty {
                Text(verbatim: profile.applicationIdentifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                if !teamLine.isEmpty {
                    Text(verbatim: teamLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let exp = profile.expirationDate {
                    Text(exp.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !profile.appGroups.isEmpty {
                Text(AppText.text("App Groups：\(profile.appGroups.count) 个"))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
        .revealDelete(id: "profile." + profile.uuid, grouping: grouping) { pendingRemove = profile }
        .contextMenu {
            Button("复制 UUID", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = profile.uuid
                UX.feedback()
                store.infoMessage = AppText.text("已复制描述文件 UUID")
            }
            if !profile.applicationIdentifier.isEmpty {
                Button("复制应用标识", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = profile.applicationIdentifier
                    UX.feedback()
                    store.infoMessage = AppText.text("已复制应用标识")
                }
            }
            Button("删除描述文件", systemImage: "trash", role: .destructive) {
                UX.feedback()
                pendingRemove = profile
            }
        }
        .accessibilityIdentifier("profiles.row." + profile.uuid)
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false; loaded = true }
        do {
            profiles = try await NativeInstaller.installedProfiles()
            issue = nil
        } catch is CancellationError {
        } catch {
            issue = error.localizedDescription
        }
    }

    private func remove(_ profile: NativeInstaller.ProvisioningProfile) {
        guard !removing else { return }
        removing = true
        Task {
            defer { removing = false }
            do {
                try await NativeInstaller.removeProfile(uuid: profile.uuid)
                profiles.removeAll { $0.uuid == profile.uuid }
                UX.success()
                store.infoMessage = AppText.text("已删除描述文件")
            } catch is CancellationError {
            } catch {
                UX.error()
                store.errorMessage = error.localizedDescription
            }
        }
    }
}

extension NativeInstaller.InstalledApp {
    /// Stable row identity: the bundle ID, unique on a device, with deterministic non-empty fallbacks.
    var identity: String {
        if let bundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty {
            return bundle
        }
        if let itemID = storeItemID?.trimmingCharacters(in: .whitespacesAndNewlines), !itemID.isEmpty {
            return "item:" + itemID
        }
        let fallbackName = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackVersion = (version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBuild = (build ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "unnamed:\(fallbackName)|\(fallbackVersion)|\(fallbackBuild)"
    }
}

/// Memory + disk cache for `InstalledAppsView` so re-opening the Installed Apps screen
/// displays the previous list, icons, and store listings immediately on frame 1 while
/// refreshing live data in the background without blank placeholder flashes.
@MainActor
final class InstalledAppsCache {
    static let shared = InstalledAppsCache()

    private struct DiskPayload: Codable {
        var apps: [NativeInstaller.InstalledApp]
        var listings: [String: StoreApp]
        var resolvedCountries: [String: String]
        var country: String
        var bundleIcons: [String: URL]?
        var updatedAt: Date
    }

    private nonisolated static let filename = "installed-apps-cache.json"
    private let ioQueue = DispatchQueue(label: "iPadn.installed-apps.cache", qos: .utility)

    private(set) var apps: [NativeInstaller.InstalledApp] = []
    private(set) var listings: [String: StoreApp] = [:]
    private(set) var resolvedCountries: [String: String] = [:]
    private(set) var country: String = ""
    private(set) var bundleIcons: [String: URL] = [:]
    private(set) var deviceIcons: [String: URL] = [:]
    private var didHydrateDisk = false

    nonisolated static var deviceIconsDirectoryURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("installed-device-icons", isDirectory: true)
    }

    nonisolated static func deviceIconFileURL(for bundleID: String) -> URL {
        let safe = String(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).map { ch in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-")) ? ch : "_"
        })
        return deviceIconsDirectoryURL.appendingPathComponent("\(safe).png")
    }

    private init() {}

    func hydrateFromDiskIfNeeded() async {
        guard !didHydrateDisk else { return }
        didHydrateDisk = true
        let iconsDir = Self.deviceIconsDirectoryURL
        let (loaded, diskIcons) = await Task.detached(priority: .userInitiated) { () -> (DiskPayload?, [String: URL]) in
            let payload = try? LocalResources.loadChecked(DiskPayload.self, filename: Self.filename)
            var foundIcons: [String: URL] = [:]
            if let names = try? FileManager.default.contentsOfDirectory(atPath: iconsDir.path) {
                for name in names where name.hasSuffix(".png") {
                    let stem = String(name.dropLast(4)).lowercased()
                    if !stem.isEmpty {
                        foundIcons[stem] = iconsDir.appendingPathComponent(name)
                    }
                }
            }
            return (payload, foundIcons)
        }.value
        if !diskIcons.isEmpty {
            for (k, v) in diskIcons where deviceIcons[k] == nil {
                deviceIcons[k] = v
            }
        }
        guard let loaded else { return }
        if apps.isEmpty { apps = loaded.apps }
        if listings.isEmpty {
            listings = loaded.listings
            resolvedCountries = loaded.resolvedCountries
            country = loaded.country
        }
        if bundleIcons.isEmpty, let cached = loaded.bundleIcons {
            bundleIcons = cached
        }
    }

    func mergeDeviceIcons(_ icons: [String: URL]) {
        for (k, v) in icons {
            deviceIcons[k.lowercased()] = v
        }
    }

    func saveAppsOnly(_ freshApps: [NativeInstaller.InstalledApp]) {
        apps = freshApps
        persist()
    }

    func save(
        apps freshApps: [NativeInstaller.InstalledApp],
        listings freshListings: [String: StoreApp],
        resolvedCountries freshCountries: [String: String],
        country freshCountry: String,
        bundleIcons freshBundleIcons: [String: URL]? = nil
    ) {
        apps = freshApps
        listings = freshListings
        resolvedCountries = freshCountries
        country = freshCountry
        if let freshBundleIcons {
            bundleIcons = freshBundleIcons
        }
        persist()
    }

    private func persist() {
        let payload = DiskPayload(
            apps: apps,
            listings: listings,
            resolvedCountries: resolvedCountries,
            country: country,
            bundleIcons: bundleIcons,
            updatedAt: Date()
        )
        ioQueue.async {
            try? LocalResources.save(payload, filename: Self.filename)
        }
    }
}

/// Isolated row for an updatable installed app so toggling release notes
/// animates smoothly in place without invalidating the full installed-apps list.
private struct InstalledUpdateRow: View {
    let app: StoreApp
    let subtitle: String
    let footerNote: String?
    let notesText: String?
    let isRowUpdating: Bool
    let isUpdateDisabled: Bool
    let updateAccessibilityID: String
    let onSelect: () -> Void
    let onUpdate: () -> Void

    @State private var isNotesExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var hasNotes: Bool { notesText?.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                Button(action: onSelect) {
                    AppIcon(url: app.iconURL, size: 64)
                }
                .buttonStyle(RevealRowButtonStyle())

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 8) {
                        Button(action: onSelect) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name.isEmpty ? app.bundleID : app.name)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                if !subtitle.isEmpty {
                                    MarqueeText(text: subtitle)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RevealRowButtonStyle())

                        Button(action: onUpdate) {
                            if isRowUpdating {
                                ProgressView().controlSize(.small)
                                    .frame(minWidth: 44, minHeight: 28)
                            } else {
                                Text("更新")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                                    .fixedSize()
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isUpdateDisabled)
                        .accessibilityIdentifier(updateAccessibilityID)
                    }

                    if (footerNote?.isEmpty == false) || hasNotes {
                        metadataNotesRow
                            .padding(.top, 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isNotesExpanded, let notesText, !notesText.isEmpty {
                Text(verbatim: notesText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 78)
                    .padding(.top, 6)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: -4)),
                            removal: .opacity
                        )
                    )
            }
        }
        .padding(.vertical, 4)
        .clipped()
    }

    @ViewBuilder
    private var metadataNotesRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                if let footerNote, !footerNote.isEmpty {
                    Text(verbatim: footerNote)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if hasNotes {
                    notesToggleButton
                }
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let footerNote, !footerNote.isEmpty {
                    Text(verbatim: footerNote)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }
                if hasNotes {
                    notesToggleButton
                }
            }
        }
    }

    private var notesToggleButton: some View {
        Button {
            UX.tapLight()
            withAnimation(UX.Motion.layout(reduceMotion)) {
                isNotesExpanded.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text(isNotesExpanded ? "收起更新说明" : "更新说明")
                    .transaction { $0.animation = nil }
                Image(systemName: "chevron.down")
                    .rotationEffect(.degrees(isNotesExpanded ? 180 : 0))
                    .animation(UX.Motion.interactive(reduceMotion), value: isNotesExpanded)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .fixedSize()
    }
}
