import SwiftUI
import UniformTypeIdentifiers
import UIKit
#if canImport(TestFlightKit)
import TestFlightKit
#endif

struct DownloadsView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var filter: DownloadFilter = .all
    @State private var term = ""
    @State private var headerAway = false
    @State private var showingActions = false
    @State private var addLink = false
    @State private var link = ""
    @State private var share: SharedFile?
    @State private var presentedShareURL: URL?
    private enum SelectionItem: Hashable {
        case job(UUID)
        #if canImport(TestFlightKit)
        case tf(String)
        #endif
    }

    @State private var pendingDeleteJobs: Set<UUID> = []
    #if canImport(TestFlightKit)
    @State private var pendingDeleteTF: [TFProductItem] = []
    #endif
    @State private var swipingDelete: Set<UUID> = []
    @State private var confirmingDelete = false
    @State private var installing: DownloadJob?
    /// The LiveContainer setup tip, once read, stays closed.
    @AppStorage("liveContainerTipDismissed") private var liveContainerTipDismissed = false
    @State private var inspecting: DownloadJob?
    private struct PackageInspectTarget: Identifiable {
        let id = UUID()
        let file: URL
        let job: DownloadJob?
    }
    @State private var inspectingPackage: PackageInspectTarget?
    @State private var editing = false
    @State private var selection = Set<SelectionItem>()
    @State private var actionBusy = false
    @State private var retryingJobIDs: Set<UUID> = []
    /// FairPlay decryption of a downloaded or imported IPA.
    @ObservedObject private var fairPlay = FairPlayHub.shared.service
    @ObservedObject private var decryptRecords = DecryptRecordStore.shared
    @ObservedObject private var packages = FairPlayPresentation.shared
    @State private var pendingPackage: PackageRoute?
    @State private var pendingStart: UUID?
    @State private var pendingLibrary = false
    @State private var pendingAddLink = false
    @State private var pendingActionError: String?
    @State private var viewingStoreApp: StoreApp?
    @State private var pendingStoreApp: StoreApp?
    #if canImport(TestFlightKit)
    @ObservedObject private var tfProducts = TFProductIndex.shared
    @ObservedObject private var tfModel = TFHomeModel.shared
    @State private var installingTFItem: TFProductItem?
    @State private var inspectingTFItem: TFProductItem?
    @State private var viewingTFApp: TFBetaApp?
    @State private var pendingTFApp: TFBetaApp?
    private var filteredActiveTFItems: [TFActiveDownloadItem] {
        tfModel.activeDownloads.filter { item in
            let state = tfModel.rows[item.id] ?? TFRowState()
            let isBusy = state.isBusy
            let isPaused = state.stage == .paused
            let isFailed = state.stage == .failed
            guard filter.includesActiveTestFlight(isBusy: isBusy, isPaused: isPaused, isFailed: isFailed) else { return false }
            return term.isEmpty
                || item.displayName.localizedCaseInsensitiveContains(term)
                || item.bundleID.localizedCaseInsensitiveContains(term)
                || item.versionLabel.localizedCaseInsensitiveContains(term)
                || "TestFlight".localizedCaseInsensitiveContains(term)
                || "TF".localizedCaseInsensitiveContains(term)
        }
    }
    private var filteredTFItems: [TFProductItem] {
        guard filter.includesTestFlight else { return [] }
        let activeBuildKeys: Set<String> = Set(tfModel.activeDownloads.compactMap { active -> String? in
            let stage = tfModel.rows[active.id]?.stage ?? .idle
            guard stage == .resolving || stage == .installing || stage == .downloading || stage == .paused || stage == .verifying else { return nil }
            let p = (active.platform ?? "ios").lowercased()
            let b = active.buildID ?? ""
            return "\(active.id)|\(p)|\(b)"
        })
        return tfProducts.items.filter { item in
            let exactKey = "\(item.appID)|\(item.normalizedPlatform)|\(item.buildID)"
            let wildcardKey = "\(item.appID)|\(item.normalizedPlatform)|"
            guard !activeBuildKeys.contains(exactKey) && !activeBuildKeys.contains(wildcardKey) else { return false }
            return term.isEmpty
                || item.displayName.localizedCaseInsensitiveContains(term)
                || item.bundleID.localizedCaseInsensitiveContains(term)
                || item.shortVersion.localizedCaseInsensitiveContains(term)
                || item.buildVersion.localizedCaseInsensitiveContains(term)
                || PlatformGlyph.displayName(for: item.clientPlatformKey).localizedCaseInsensitiveContains(term)
                || "TestFlight".localizedCaseInsensitiveContains(term)
                || "TF".localizedCaseInsensitiveContains(term)
        }
    }
    private var hasAnyDownloads: Bool { !manager.jobs.isEmpty || !tfProducts.items.isEmpty || !tfModel.activeDownloads.isEmpty }
    private var pendingDeleteCount: Int { pendingDeleteJobs.count + pendingDeleteTF.count }
    #else
    private var hasAnyDownloads: Bool { !manager.jobs.isEmpty }
    private var pendingDeleteCount: Int { pendingDeleteJobs.count }
    #endif
    private var filteredJobs: [DownloadJob] {
        manager.jobs.filter { !swipingDelete.contains($0.id) && filter.includes($0.status) && (term.isEmpty || $0.app.name.localizedCaseInsensitiveContains(term) || $0.app.bundleID.localizedCaseInsensitiveContains(term) || $0.app.version.localizedCaseInsensitiveContains(term)) }
    }
    private var selectableItems: [SelectionItem] {
        var items: [SelectionItem] = filteredJobs.compactMap { job in
            let blocked = packages.protects(job.id) || job.status == .processing || job.status == .pausing
            return blocked ? nil : .job(job.id)
        }
        #if canImport(TestFlightKit)
        items.append(contentsOf: filteredTFItems.compactMap { item in
            packages.protects(url: item.fileURL) ? nil : .tf(item.id)
        })
        #endif
        return items
    }
    private var selectionPruneKey: [String] {
        guard editing || !selection.isEmpty else { return [] }
        var keys = filteredJobs.map { "\($0.id.uuidString):\($0.status.rawValue)" }
        #if canImport(TestFlightKit)
        keys.append(contentsOf: filteredTFItems.map { "tf:\($0.id)" })
        #endif
        return keys
    }
    private var completedJobsTaskID: Int {
        var hasher = Hasher()
        for job in manager.jobs where job.status == .completed {
            hasher.combine(job.id)
        }
        return hasher.finalize()
    }
    /// The newest finished download of each app with a newer store version.
    private var updateTargets: [UUID: StoreApp] {
        // "New version alerts" off: no hints here either.
        guard store.settings.updateNotifications else { return [:] }
        var targets: [UUID: StoreApp] = [:]
        var seen = Set<String>()
        for job in manager.jobs where job.status == .completed {
            guard let key = job.updateKey, seen.insert(key).inserted, let latest = store.availableUpdates[key] else { continue }
            targets[job.id] = latest
        }
        return targets
    }
    var body: some View {
        // Filter once per render; rows and headers read this copy.
        let visible = filteredJobs
        let updates = updateTargets
        downloadList(visible: visible, updates: updates)
        .task(id: completedJobsTaskID) {
            await manager.loadPackageIcons()
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            if store.settings.updateNotifications { await store.checkForUpdates() }
            // Automatic starts are coordinated by RootView, including while
            // this tab is not visible. Existing products are never replaced.
        }
        .onAppear {
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
        }
        .refreshable {
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            await store.checkForUpdates(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnRefreshActivePage)) { _ in
            guard store.tabs.id == .downloads else { return }
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            Task { await store.checkForUpdates(force: true) }
        }
        .toolPage()
        .compatibleListSectionSpacing(12)
        .rootTabBar("下载", headerScrolledAway: headerAway)
        .toolbar {
            ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
                if editing {
                    Button("完成") {
                        withAnimation(UX.Motion.layout(reduceMotion)) {
                            editing = false
                            selection.removeAll()
                        }
                        UX.feedback()
                    }
                    .compatFontWeight(.semibold)
                    .accessibilityIdentifier("downloads.edit")
                } else {
                    Button { showingActions = true } label: { Image(systemName: "plus") }
                        .disabled(actionBusy)
                        .accessibilityLabel("添加下载")
                        .accessibilityIdentifier("downloads.add")
                    if hasAnyDownloads {
                        downloadsMoreMenu
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if editing {
                BatchSelectionBar {
                    let items = Set(selectableItems)
                    let all = !items.isEmpty && items.isSubset(of: selection)
                    Button(all ? "取消全选" : "全选") {
                        if all { selection.subtract(items) } else { selection.formUnion(items) }
                        UX.feedback()
                    }
                    .disabled(items.isEmpty)
                    .accessibilityIdentifier("downloads.select-all")
                    Text("已选 \(selection.count) 项")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("删除所选", systemImage: "trash", role: .destructive) { askDelete(selection) }
                        .compatFontWeight(.semibold)
                        .disabled(selection.isEmpty)
                        .accessibilityIdentifier("downloads.delete-selected")
                }
            }
        }
        .compatibleOnChange(of: filter) { _ in
            guard !selection.isEmpty else { return }
            selection.formIntersection(Set(selectableItems))
        }
        .compatibleOnChange(of: term) { _ in
            guard !selection.isEmpty else { return }
            selection.formIntersection(Set(selectableItems))
        }
        .compatibleOnChange(of: selectionPruneKey) { _ in
            if !selection.isEmpty {
                selection.formIntersection(Set(selectableItems))
            }
            if editing && !hasAnyDownloads {
                editing = false
            }
        }
        .sheet(isPresented: $showingActions, onDismiss: flushPackageNavigation) {
            #if canImport(TestFlightKit)
            let tfCanPause = tfModel.activeDownloads.contains {
                let stage = tfModel.rows[$0.id]?.stage ?? .idle
                return stage == .resolving || stage == .installing || stage == .downloading
            }
            let tfCanResume = tfModel.activeDownloads.contains { tfModel.rows[$0.id]?.stage == .paused }
            #else
            let tfCanPause = false
            let tfCanResume = false
            #endif
            AddDownloadSheet(
                hasActiveJobs: manager.jobs.contains { [.running, .queued, .paused].contains($0.status) } || tfCanPause || tfCanResume,
                canPause: manager.jobs.contains { [.running, .queued].contains($0.status) } || tfCanPause,
                canResume: manager.jobs.contains { $0.status == .paused } || tfCanResume,
                onImport: { urls in
                    showingActions = false
                    importPicked(urls)
                },
                proMode: store.settings.proMode,
                onPackages: {
                    pendingLibrary = true
                    showingActions = false
                },
                onLink: {
                    pendingAddLink = true
                    showingActions = false
                },
                onPauseAll: {
                    showingActions = false
                    pauseAllActiveDownloads()
                },
                onResumeAll: {
                    showingActions = false
                    resumeAllPausedDownloads()
                },
                onError: {
                    pendingActionError = $0
                    showingActions = false
                }
            )
        }
        .sheet(item: $share, onDismiss: {
            if let url = presentedShareURL {
                presentedShareURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
        }) { file in
            ShareSheet(items: [file.url])
                .onAppear { presentedShareURL = file.url }
        }
        .sheet(item: $inspecting, onDismiss: flushPackageNavigation) { item in
            CompatStack {
                if let job = manager.jobs.first(where: { $0.id == item.id }) {
                    Form {
                        Section {
                            AppRow(app: packageDisplayApp(job))
                            TaskStatusPill(status: job.status)
                            if let detailTarget = storeDetailApp(for: job, update: updateTargets[job.id]) {
                                Button {
                                    UX.tapLight()
                                    pendingStoreApp = detailTarget
                                    inspecting = nil
                                } label: {
                                    Label("查看应用详情", systemImage: "arrow.up.right.square")
                                }
                                .accessibilityIdentifier("download.detail.open-app")
                            }
                        }
                        Section("任务信息") {
                            LabeledContent("客户端") {
                                HStack(spacing: 6) {
                                    PlatformGlyph(platform: job.platformLabel, size: 14)
                                    Text(verbatim: PlatformGlyph.displayName(for: job.platformLabel))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            LabeledContent("添加时间", value: job.createdAt.formatted(date: .abbreviated, time: .shortened))
                            TaskSizeRows(job: job, progress: manager.progress(for: job.id))
                            if let marketing = job.resolvedMarketingVersion {
                                LabeledContent("商店版本", value: marketing)
                            }
                            let packageShort = job.app.version.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !packageShort.isEmpty && packageShort != AppVersion.unknown {
                                LabeledContent("包内版本", value: packageShort)
                            }
                            if let build = job.resolvedBundleVersion {
                                LabeledContent("构建号", value: build)
                            }
                            if let versionID = job.resolvedExternalVersionID {
                                LabeledContent("商店版本 ID", value: versionID)
                            }
                            if let account = job.account {
                                LabeledContent("Apple 账号", value: PrivacyMask.email(account, enabled: store.settings.privacyMode))
                            }
                        }
                        if let error = job.error { Section("未完成原因") { Text(error).font(.subheadline) } }
                        if job.status == .completed {
                            if let file = manager.fileURL(job) {
                                if job.rawFormat == nil {
                                    Section {
                                        PackagePlatformRow(file: file)
                                        PackageBuildInfoRows(file: file)
                                        NavigationLink { PackageInfoView(file: file, job: job) } label: {
                                            Label("安装包信息", systemImage: "info.circle")
                                        }
                                        .accessibilityIdentifier("download.package-info")
                                        if store.settings.proMode {
                                            NavigationLink { PackageContentsView(file: file) } label: {
                                                Label("浏览安装包内容", systemImage: "folder")
                                            }
                                            .accessibilityIdentifier("download.package-contents")
                                        }
                                    }
                                }
                                Section { CompatShareLink(item: file) { Label("导出文件", systemImage: "square.and.arrow.up") } }
                                if store.settings.proMode {
                                    decryptSection(job: job, file: file)
                                }
                            }
                        }
                    }.toolPage().navigationTitle("任务详情").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { inspecting = nil } } }
                }
            }.compatPresentationDetents([.medium, .large]).compatPresentationDragIndicator(.visible).compatibleFormSheetSizing()
        }
        .alert("通过链接下载", isPresented: $addLink) {
            TextField("https://…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("加入下载") {
                do {
                    guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw ToolError.message(AppText.text("链接无效")) }
                    try manager.enqueueURL(url); link = ""; filter = .all; term = ""; store.infoMessage = AppText.text("已开始下载")
                } catch { store.errorMessage = error.localizedDescription }
            }
            Button("取消", role: .cancel) { }
        } message: { Text("输入 IPA 安装包的下载链接。") }
        .actionConfirmation(isPresented: $confirmingDelete, title: "删除 \(pendingDeleteCount) 项任务？", message: "已下载的安装包也会一并删除。", confirmTitle: "删除任务与文件") {
            let jobIDs = pendingDeleteJobs.filter { !packages.protects($0) }
            pendingDeleteJobs.removeAll()
            #if canImport(TestFlightKit)
            let tfItems = pendingDeleteTF.filter { !packages.protects(url: $0.fileURL) }
            pendingDeleteTF.removeAll()
            #endif
            withAnimation(UX.motion(reduceMotion)) {
                selection.removeAll()
                editing = false
            }
            perform {
                #if canImport(TestFlightKit)
                try await store.removeDownloadsBatchImmediately(jobIDs: jobIDs, tfItems: tfItems)
                #else
                try await store.removeDownloadsBatchImmediately(jobIDs: jobIDs)
                #endif
            }
        }
        .sheet(item: $inspectingPackage) { target in
            CompatStack {
                PackageInfoView(file: target.file, job: target.job)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { inspectingPackage = nil }
                        }
                    }
            }
            .compatPresentationDetents([.medium, .large])
            .compatPresentationDragIndicator(.visible)
            .compatibleFormSheetSizing()
        }
        #if canImport(TestFlightKit)
        .sheet(item: $inspectingTFItem, onDismiss: flushPackageNavigation) { item in
            tfTaskDetailSheet(item)
        }
        #endif
        .sheet(item: $installing) { job in
            PackageInstallationView(job: job).sheetNotice().environmentObject(store).environmentObject(manager)
                .compatibleFormSheetSizing()
        }
        #if canImport(TestFlightKit)
        .sheet(item: $installingTFItem) { item in
            PackageInstallationView(
                job: item.makeInstallJob(),
                packageFileURL: item.fileURL,
                packageIconURL: item.iconURL,
                isTestFlight: true
            )
            .sheetNotice()
            .environmentObject(store)
            .environmentObject(manager)
            .compatibleFormSheetSizing()
        }
        #endif
        .compatibleNavigationDestination(item: $viewingStoreApp) { app in
            AppDetailView(app: app)
        }
        #if canImport(TestFlightKit)
        .compatibleNavigationDestination(item: $viewingTFApp) { app in
            TestFlightDetailView(app: app, model: tfModel)
        }
        #endif
        .overlay { if actionBusy { BlockingHUD(title: "正在处理…") } }
    }
    /// Row-header count: visible item count, then how many have updates.
    private func headerSummary(totalCount: Int, updates: [UUID: StoreApp]) -> String {
        var text = AppText.text("\(totalCount) 个项目")
        if !updates.isEmpty { text += AppText.text(" · \(updates.count) 个可更新") }
        return text
    }

    private var downloadsMoreMenu: some View {
        Menu {
            Section {
                Button {
                    withAnimation(UX.Motion.layout(reduceMotion)) {
                        editing = true
                        selection.removeAll()
                    }
                    UX.feedback()
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }
                .disabled(!hasAnyDownloads)
                .accessibilityIdentifier("downloads.edit")
            }

            Section {
                Menu {
                    ForEach(DownloadFilter.allCases) { item in
                        Button {
                            UX.feedback()
                            withAnimation(UX.Motion.layout(reduceMotion)) { filter = item }
                        } label: {
                            Label(item.title, systemImage: filter == item ? "checkmark" : item.symbol)
                        }
                        .accessibilityAddTraits(filter == item ? .isSelected : [])
                    }
                } label: {
                    Label("筛选", systemImage: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    Text(filter.title)
                }
            }
        } label: {
            Image(systemName: UX.toolbarMoreSymbol)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("downloads.more")
    }

    private var inlineFilterMenu: some View {
        Menu {
            // Buttons rather than a Picker: each menu item keeps its
            // own accessibility identifier, which a Picker does not
            // reliably carry through to the menu.
            ForEach(DownloadFilter.allCases) { item in
                Button {
                    UX.feedback()
                    withAnimation(UX.Motion.layout(reduceMotion)) { filter = item }
                } label: {
                    Label(item.title, systemImage: filter == item ? "checkmark" : item.symbol)
                }
                .accessibilityIdentifier("download.filter." + item.id)
                .accessibilityAddTraits(filter == item ? .isSelected : [])
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .font(.caption2.weight(.semibold))
                    .compatibleSymbolBounce(value: filter)
                Text(filter.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(filter == .all ? Color.secondary : UX.tint)
            .textCase(nil)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(AppText.text("筛选下载任务，当前\(filter.title)"))
        .accessibilityIdentifier("download.filter.menu")
    }

    private enum UnifiedDownloadEntry: Identifiable {
        case job(DownloadJob)
        #if canImport(TestFlightKit)
        case activeTF(TFActiveDownloadItem)
        case tfProduct(TFProductItem)
        #endif

        var id: String {
            switch self {
            case .job(let job): return "job:" + job.id.uuidString
            #if canImport(TestFlightKit)
            case .activeTF(let item): return "tf-active:" + item.id
            case .tfProduct(let item): return "tf:" + item.id
            #endif
            }
        }

        var sortDate: Date {
            switch self {
            case .job(let job): return job.createdAt
            #if canImport(TestFlightKit)
            case .activeTF(let item): return item.startedAt
            case .tfProduct(let item): return item.modifiedAt
            #endif
            }
        }

        var isActiveTransfer: Bool {
            switch self {
            case .job(let job): return job.status != .completed && job.status != .failed
            #if canImport(TestFlightKit)
            case .activeTF: return true
            case .tfProduct: return false
            #endif
            }
        }
    }
    private func taskContent(_ job: DownloadJob, update: StoreApp?, editing: Bool = false) -> some View {
        let hasDecrypted = store.settings.proMode
            && job.status == .completed
            && job.rawFormat == nil
            && packageRecord(job).map { DecryptOutcomeStyle($0) == .success && packages.currentOutput($0) != nil } == true
        return DownloadTaskRow(
            snapshot: job,
            progress: manager.progress(for: job.id),
            update: update,
            kept: store.keepsVersion(job),
            decrypted: hasDecrypted,
            retrying: retryingJobIDs.contains(job.id),
            editing: editing,
            inspecting: { inspecting = job },
            primary: { primary(job) },
            updating: { downloadUpdate(job) }
        )
    }
    private func packageRecord(_ job: DownloadJob) -> DecryptRecord? {
        guard let url = manager.fileURL(job) else { return decryptRecords.record(for: job.id) }
        let knownSize = job.app.size > 0 ? Int(job.app.size) : nil
        return packages.attempts(url: url, jobID: job.id, knownSize: knownSize).first
    }
    /// All cross-tab requests wait for the actual sheet onDismiss callback.
    private func openPackage(_ route: PackageRoute, start: UUID? = nil) {
        pendingPackage = route
        pendingStart = start
        if inspecting != nil { inspecting = nil }
        else if showingActions { showingActions = false }
        else { flushPackageNavigation() }
    }
    private func storeDetailApp(for job: DownloadJob, update: StoreApp?) -> StoreApp? {
        if let update { return update }
        let trimmedID = job.app.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return packageDisplayApp(job)
    }
    #if canImport(TestFlightKit)
    private func testFlightDetailApp(for item: TFProductItem) -> TFBetaApp? {
        tfModel.apps.first(where: { $0.id == item.appID })
            ?? tfModel.cachedOtherAccountApps.first(where: { $0.app.id == item.appID })?.app
    }
    #endif
    private func flushPackageNavigation() {
        #if canImport(TestFlightKit)
        guard !showingActions, inspecting == nil, inspectingTFItem == nil else { return }
        #else
        guard !showingActions, inspecting == nil else { return }
        #endif
        if let error = pendingActionError {
            pendingActionError = nil
            store.errorMessage = error
        }
        if let storeApp = pendingStoreApp {
            pendingStoreApp = nil
            viewingStoreApp = storeApp
            return
        }
        #if canImport(TestFlightKit)
        if let tfApp = pendingTFApp {
            pendingTFApp = nil
            viewingTFApp = tfApp
            return
        }
        #endif
        if pendingAddLink {
            pendingAddLink = false
            addLink = true
            return
        }
        guard store.settings.proMode else {
            pendingLibrary = false
            pendingPackage = nil
            pendingStart = nil
            return
        }
        if pendingLibrary { pendingLibrary = false; packages.showLibrary() }
        guard let route = pendingPackage else { return }
        let start = pendingStart
        pendingPackage = nil; pendingStart = nil
        packages.navigate(route)
        if let id = start, let job = manager.jobs.first(where: { $0.id == id }), let url = manager.fileURL(job) {
            packages.requestStart(url: url, job: job)
        }
    }
    private func startDecrypt(_ job: DownloadJob) {
        guard store.settings.proMode, job.status == .completed, manager.fileURL(job) != nil else { return }
        openPackage(.source(job.id), start: job.id)
    }
    @ViewBuilder private func decryptSection(job: DownloadJob, file: URL) -> some View {
        let record = packageRecord(job)
        Section("应用包") {
            LabeledContent(
                "原始 IPA",
                value: packages.detecting.contains(file)
                    ? AppText.text("正在检查…")
                    : PackageStage.detection(packages.detections[file] ?? record?.detection)
            )
            .task(id: file) { await packages.detect(file) }
            if let record {
                let style = DecryptOutcomeStyle(record)
                LabeledContent("最近处理", value: style.title)
                if style == .running {
                    Button("查看解密进度", systemImage: "circle.dotted") { openPackage(.record(record.id)) }
                } else if style == .success && packages.currentOutput(record) != nil {
                    Button("查看解密结果", systemImage: "lock.open") { openPackage(.record(record.id)) }
                } else if style == .partial && packages.currentOutput(record) != nil {
                    Button("查看部分成功产物", systemImage: "exclamationmark.triangle") { openPackage(.record(record.id)) }
                } else {
                    Button("查看处理记录", systemImage: "clock") { openPackage(.record(record.id)) }
                    if packages.detections[file]?.state != .plain {
                        Button("重新解密", systemImage: "lock.open") { startDecrypt(job) }
                            .accessibilityIdentifier("download.details.decrypt")
                    }
                }
            } else if packages.detections[file]?.state != .plain {
                Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                    .accessibilityIdentifier("download.details.decrypt")
            }
            Button("查看原始 IPA", systemImage: "shippingbox") { openPackage(.source(job.id)) }
        }
    }
    private func shareAction(_ job: DownloadJob) -> [RevealAction] {
        guard job.status == .completed, manager.fileURL(job) != nil else { return [] }
        return [RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
            Task { @MainActor in
                if let file = await manager.exportURLAsync(job) { share = SharedFile(url: file) }
            }
        }]
    }
    private func downloadUpdate(_ job: DownloadJob) {
        guard !retryingJobIDs.contains(job.id) else { return }
        UX.feedback()
        runRowOperation(for: job.id) {
            try await store.downloadUpdate(of: job)
            filter = .all
            term = ""
        }
    }
    private func pauseAllActiveDownloads() {
        UX.feedback()
        manager.pauseAll()
        #if canImport(TestFlightKit)
        tfModel.pauseAllDownloads()
        #endif
        store.infoMessage = AppText.text("已暂停下载")
    }
    private func resumeAllPausedDownloads() {
        UX.feedback()
        manager.resumeAll()
        #if canImport(TestFlightKit)
        tfModel.resumeAllDownloads()
        #endif
        store.infoMessage = AppText.text("已继续全部下载")
    }
    private func downloadAllUpdates() {
        let jobs = manager.jobs.filter { updateTargets[$0.id] != nil }
        UX.feedback()
        perform { try await store.downloadAllUpdates(of: jobs); filter = .all; term = "" }
    }
    @ViewBuilder private func selectableRow<Content: View, Active: View>(
        _ item: SelectionItem,
        disabled: Bool,
        identifier: String,
        accessibilityName: String,
        @ViewBuilder content: () -> Content,
        @ViewBuilder active: () -> Active
    ) -> some View {
        if editing {
            let selected = selection.contains(item)
            Button {
                if !selection.insert(item).inserted { selection.remove(item) }
                UX.feedback()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .compatibleSymbolReplacement()
                    content()
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityLabel(selected ? AppText.text("取消选择 \(accessibilityName)") : AppText.text("选择 \(accessibilityName)"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier(identifier)
        } else {
            active()
        }
    }

    @ViewBuilder private func downloadList(visible: [DownloadJob], updates: [UUID: StoreApp]) -> some View {
            #if canImport(TestFlightKit)
            let visibleActiveTF = filteredActiveTFItems
            let visibleTF = filteredTFItems
            #endif
            let entries: [UnifiedDownloadEntry] = {
                var activeItems: [UnifiedDownloadEntry] = []
                var settledItems: [UnifiedDownloadEntry] = []
                for job in visible {
                    let entry = UnifiedDownloadEntry.job(job)
                    if entry.isActiveTransfer { activeItems.append(entry) }
                    else { settledItems.append(entry) }
                }
                #if canImport(TestFlightKit)
                for item in visibleActiveTF {
                    activeItems.append(.activeTF(item))
                }
                for item in visibleTF {
                    settledItems.append(.tfProduct(item))
                }
                #endif
                activeItems.sort { $0.sortDate > $1.sortDate }
                settledItems.sort { $0.sortDate > $1.sortDate }
                return activeItems + settledItems
            }()
            List {
                Section {
                    PageHeader(title: "下载")
                        .onScrolledUnderBar { headerAway = $0 }
                        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                }
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
                if hasAnyDownloads {
                    Section {
                        SearchInput(text: $term, placeholder: "搜索名称、版本或 Bundle ID", capsule: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if let error = manager.storageError { Section { InlineIssue(message: error) } }
                if InstallLog.insideLiveContainer && !liveContainerTipDismissed {
                    Section {
                        LiveContainerTip { withAnimation { liveContainerTipDismissed = true } }
                    }
                }
                if let autoInstall = manager.autoInstalling {
                    Section {
                        HStack(spacing: 12) {
                            Group {
                                if autoInstall.hasProgress || !autoInstall.canCancel {
                                    ProgressView(value: autoInstall.fraction)
                                        .progressViewStyle(.circular)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                }
                            }
                            .tint(UX.tint)
                            .frame(width: 24, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(autoInstall.hasProgress || !autoInstall.canCancel
                                         ? AppText.text("正在自动安装 \(autoInstall.name)")
                                         : AppText.text("正在准备自动安装 \(autoInstall.name)"))
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    if autoInstall.hasProgress || !autoInstall.canCancel {
                                        Text(verbatim: "\(Int((autoInstall.fraction * 100).rounded()))%")
                                            .font(.subheadline.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .fixedSize()
                                    }
                                }
                                Text(autoInstall.stage == .installing || !autoInstall.canCancel
                                     ? AppText.text("已进入系统安装阶段，无法取消")
                                     : autoInstall.stage == .uploading
                                     ? AppText.text("正在传输安装包，可随时取消")
                                     : AppText.text("正在连接本机安装服务，可随时取消"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            if autoInstall.canCancel {
                                Button("取消") {
                                    UX.feedback()
                                    _ = manager.cancelAutoInstall(autoInstall.id)
                                }
                                .buttonStyle(CapsuleButtonStyle())
                                .accessibilityIdentifier("downloads.auto-install.cancel")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            if manager.waitingForWiFi, manager.jobs.contains(where: { [.queued, .pausing].contains($0.status) }) {
                Section { WiFiWaitRow() }
            }
                if let warning = manager.discoveryWarning { Section { InlineIssue(message: warning) } }
                if let warning = manager.saveWarning { Section { InlineIssue(message: warning) } }
                if entries.isEmpty {
                    Section {
                        EmptyState(title: !hasAnyDownloads ? "暂无下载任务" : "没有匹配任务", message: !hasAnyDownloads ? "在搜索中获取应用，或点按右上角的 + 导入安装包。" : "试试其他筛选条件。", symbol: !hasAnyDownloads ? "tray.and.arrow.down" : "line.3.horizontal.decrease.circle", actionTitle: !hasAnyDownloads ? "搜索应用" : "显示全部", action: {
                            if !hasAnyDownloads { store.selectTab(.search) } else { term = ""; filter = .all }
                        })
                    }
                } else {
                    let firstCompletedEntryID = entries.first(where: { !$0.isActiveTransfer })?.id
                    #if canImport(TestFlightKit)
                    let duplicateTFVersionKeys: Set<String> = {
                        var seen = Set<String>()
                        var duplicates = Set<String>()
                        for item in tfProducts.items {
                            let key = "\(item.bundleID.lowercased())|\(item.shortVersion)"
                            if !seen.insert(key).inserted { duplicates.insert(key) }
                        }
                        return duplicates
                    }()
                    #endif
                    Section {
                        ForEach(entries) { entry in
                            Group {
                                switch entry {
                                case .job(let job):
                                    let displayName = job.app.name.isEmpty ? job.app.bundleID : job.app.name
                                    let blocked = packages.protects(job.id) || job.status == .processing || job.status == .pausing
                                    selectableRow(
                                        .job(job.id),
                                        disabled: blocked,
                                        identifier: "download.select." + job.id.uuidString,
                                        accessibilityName: displayName,
                                        content: { taskContent(job, update: updates[job.id], editing: true) }
                                    ) {
                                        taskContent(job, update: updates[job.id], editing: false)
                                        .accessibilityElement(children: .contain)
                                        .accessibilityIdentifier("download.task." + job.app.id + "." + job.status.rawValue)
                                        // Swipe for Delete (full swipe) and, with a file, Share: the row keeps its room for the version.
                                        .revealActions(id: "download." + job.id.uuidString,
                                                       enabled: !actionBusy && job.status != .processing && job.status != .pausing,
                                                       restored: manager.recentlyRestoredIDs.contains(job.id),
                                                       cardSpacing: 12,
                                                       [.delete(fills: true) { swipeDelete(job.id) }] + shareAction(job))
                                        .contextMenu {
                                            if let latest = updates[job.id] {
                                                Button("下载新版本 \(latest.version)", systemImage: "arrow.down.circle") { downloadUpdate(job) }
                                            }
                                            if let detailTarget = storeDetailApp(for: job, update: updates[job.id]) {
                                                Button("查看应用详情", systemImage: "arrow.up.right.square") {
                                                    viewingStoreApp = detailTarget
                                                }
                                            }
                                            if job.status == .completed && job.updateKey != nil {
                                                if store.keepsVersion(job) {
                                                    Button("恢复更新提醒", systemImage: "bell") { store.keepVersion(false, of: job); UX.feedback() }
                                                } else {
                                                    Button("保留此版本", systemImage: "pin") {
                                                        store.keepVersion(true, of: job); UX.feedback()
                                                        store.infoMessage = AppText.text("已保留此版本，不再提醒更新")
                                                    }
                                                }
                                            }
                                            Button("任务详情", systemImage: "info.circle") { inspecting = job }
                                            if job.status == .completed, job.rawFormat == nil, let file = manager.fileURL(job) {
                                                Button("安装包信息", systemImage: "doc.text.magnifyingglass") {
                                                    inspectingPackage = PackageInspectTarget(file: file, job: job)
                                                }
                                            }
                                            if store.settings.proMode, job.status == .completed, job.rawFormat == nil, manager.fileURL(job) != nil {
                                                if let record = packageRecord(job) {
                                                    let style = DecryptOutcomeStyle(record)
                                                    if style == .running {
                                                        Button("查看解密进度", systemImage: "circle.dotted") { openPackage(.record(record.id)) }
                                                    } else if style == .success && packages.currentOutput(record) != nil {
                                                        Button("查看解密结果", systemImage: "lock.open") { openPackage(.record(record.id)) }
                                                    } else if style == .partial && packages.currentOutput(record) != nil {
                                                        Button("查看部分成功产物", systemImage: "exclamationmark.triangle") { openPackage(.record(record.id)) }
                                                    } else {
                                                        Button("重新解密", systemImage: "lock.open") { startDecrypt(job) }
                                                    }
                                                } else {
                                                    Button("解密 IPA", systemImage: "lock.open") { startDecrypt(job) }
                                                }
                                            }
                                            if let file = manager.fileURL(job) {
                                                Button("导出文件", systemImage: "square.and.arrow.up") {
                                                    Task { @MainActor in
                                                        let exported = await manager.exportURLAsync(job) ?? file
                                                        share = SharedFile(url: exported)
                                                    }
                                                }
                                                if job.canInstallOnCurrentDevice {
                                                    Button("安装", systemImage: "square.and.arrow.down") { installing = job }
                                                }
                                                Button("复制本机链接", systemImage: "link") {
                                                    MicroHintStore.shared.complete(.downloadsSwipeAndMenu)
                                                    perform {
                                                        let url = try await store.installation.localURL(file: file)
                                                        UIPasteboard.general.string = url.absoluteString
                                                        UX.feedback()
                                                        store.infoMessage = AppText.text("已复制到剪贴板")
                                                    }
                                                }
                                            }
                                            if job.status != .processing && job.status != .pausing {
                                                Button("删除任务及文件", systemImage: "trash", role: .destructive) { askDelete([.job(job.id)]) }
                                            }
                                        }
                                    }
                                #if canImport(TestFlightKit)
                                case .activeTF(let item):
                                    tfActiveDownloadRow(item)
                                case .tfProduct(let item):
                                    let hasSibling = duplicateTFVersionKeys.contains("\(item.bundleID.lowercased())|\(item.shortVersion)")
                                    tfProductRow(item, hasSiblingVersion: hasSibling)
                                #endif
                                }
                            }
                            .microHintPopover(
                                id: .downloadsSwipeAndMenu,
                                message: "左滑可分享或删除（5 秒内可撤销），长按查看更多",
                                symbol: "hand.draw",
                                arrowEdge: .top,
                                when: !editing && entry.id == firstCompletedEntryID
                            )
                        }
                    } header: {
                        let activeEntriesCount = entries.filter(\.isActiveTransfer).count
                        let canPauseHeader = manager.jobs.contains { [.running, .queued].contains($0.status) }
                            || {
                                #if canImport(TestFlightKit)
                                return tfModel.activeDownloads.contains {
                                    let stage = tfModel.rows[$0.id]?.stage ?? .idle
                                    return stage == .resolving || stage == .installing || stage == .downloading
                                }
                                #else
                                return false
                                #endif
                            }()
                        let canResumeHeader = manager.jobs.contains { $0.status == .paused }
                            || {
                                #if canImport(TestFlightKit)
                                return tfModel.activeDownloads.contains { tfModel.rows[$0.id]?.stage == .paused }
                                #else
                                return false
                                #endif
                            }()
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(headerSummary(totalCount: entries.count, updates: updates))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 8)
                            if !editing && activeEntriesCount >= 2 && (canPauseHeader || canResumeHeader) {
                                Button(canPauseHeader ? "全部暂停" : "全部继续") {
                                    if canPauseHeader { pauseAllActiveDownloads() } else { resumeAllPausedDownloads() }
                                }
                                .font(.caption.weight(.semibold)).textCase(nil).buttonStyle(.borderless)
                                .accessibilityIdentifier("downloads.header.pause-resume-all")
                            } else if !editing && updates.count > 1 {
                                Button("全部更新") { downloadAllUpdates() }
                                    .font(.caption.weight(.semibold)).textCase(nil).buttonStyle(.borderless)
                                    .disabled(actionBusy)
                                    .accessibilityIdentifier("downloads.update-all")
                            }
                            if !editing {
                                inlineFilterMenu
                            }
                        }
                    }
                }
            }
    }

    #if canImport(TestFlightKit)
    private func tfActiveDownloadRow(_ item: TFActiveDownloadItem) -> some View {
        let state = tfModel.rows[item.id] ?? TFRowState()
        let isFailed = state.stage == .failed
        let isPaused = state.stage == .paused
        let isDownloading = state.stage == .downloading
        let sizeText = state.total > 0 ? state.total.byteLabel : ""

        let heading = HStack(spacing: 14) {
            TFAppIconView(
                fileURL: item.iconURL,
                colors: item.iconColors,
                appName: item.displayName,
                size: 64,
                revision: tfModel.iconRevisions[item.id] ?? 0
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    TestFlightIcon(size: 14)
                        .frame(minWidth: 16)
                    if let badge = item.nonPhonePlatformBadge {
                        PlatformGlyph(platform: badge, size: 14)
                            .frame(minWidth: 16)
                    }
                    if !item.versionLabel.isEmpty {
                        Text(verbatim: item.versionLabel)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !sizeText.isEmpty {
                        if !item.versionLabel.isEmpty {
                            Text(verbatim: "·")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: sizeText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(2)
                    }
                }
                tfActiveStatusLine(item: item, state: state)
                    .id(state.stage)
                    .transition(.statusSwap(reduceMotion: reduceMotion))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        return VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    heading
                    if !editing {
                        tfActiveTrailingControl(item: item, state: state)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .trailing)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    heading
                    if !editing {
                        tfActiveTrailingControl(item: item, state: state)
                            .frame(minWidth: 74, minHeight: 44, alignment: .center)
                    }
                }
            }
            if (isDownloading || isPaused), state.total > 0 {
                ProgressView(value: state.fraction)
                    .tint(isDownloading ? UX.tint : .secondary)
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: state.fraction)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isDownloading)
                    .transition(.opacity)
                    .accessibilityLabel("下载进度")
                    .accessibilityValue("\(Int(state.fraction * 100))%")
            }
            if isFailed, let error = state.message, !error.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(verbatim: error).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(.red)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: state.stage)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: state.total > 0)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86), value: state.message)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("download.tf.active." + item.id)
        .revealActions(
            id: "download.tf.active." + item.id,
            enabled: !editing && state.stage != .verifying,
            cardSpacing: 12,
            [
                .delete(isFailed ? "移除" : "删除", fills: true) {
                    UX.tapLight()
                    if isFailed { tfModel.dismissFailedDownload(item.id) }
                    else { tfModel.cancel(item.app) }
                }
            ]
        )
        .contextMenu {
            Button("查看应用详情", systemImage: "arrow.up.right.square") {
                viewingTFApp = item.app
            }
            if isFailed {
                Button("重试", systemImage: "arrow.clockwise") {
                    UX.tapLight()
                    tfModel.start(item.app)
                }
                Button("移除", systemImage: "trash", role: .destructive) {
                    UX.tapLight()
                    tfModel.dismissFailedDownload(item.id)
                }
            } else if isPaused {
                Button("继续", systemImage: "play.fill") {
                    UX.tapLight()
                    tfModel.resume(item.app)
                }
                Button("取消", systemImage: "xmark.circle", role: .destructive) {
                    UX.tapLight()
                    tfModel.cancel(item.app)
                }
            } else if state.stage != .verifying {
                Button("暂停", systemImage: "pause.fill") {
                    UX.tapLight()
                    tfModel.pause(item.app)
                }
                Button("取消", systemImage: "xmark.circle", role: .destructive) {
                    UX.tapLight()
                    tfModel.cancel(item.app)
                }
            }
        }
    }

    @ViewBuilder
    private func tfActiveStatusLine(item: TFActiveDownloadItem, state: TFRowState) -> some View {
        switch state.stage {
        case .resolving:
            Text("读取构建信息…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .installing:
            Text("准备下载…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .downloading:
            TFActiveDownloadingStatusHost(
                itemID: item.id,
                fallbackReceived: state.received,
                fallbackTotal: state.total,
                progressState: tfModel.progressStore.state(for: item.id),
                metricsProvider: { tfModel.metrics(for: item.id) }
            )
        case .paused:
            let progress = state.total > 0
                ? "\(state.received.byteLabel) / \(state.total.byteLabel)"
                : (state.received > 0 ? state.received.byteLabel : "")
            Text([AppText.text("已暂停"), progress].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .verifying:
            Text("校验安装包…")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .failed:
            TaskStatusPill(status: .failed)
        case .idle, .done:
            EmptyView()
        }
    }

    @ViewBuilder
    private func tfActiveTrailingControl(item: TFActiveDownloadItem, state: TFRowState) -> some View {
        TFActiveTrailingControlHost(
            item: item,
            state: state,
            progressState: tfModel.progressStore.state(for: item.id)
        ) {
            switch state.stage {
            case .resolving, .installing, .downloading:
                tfModel.pause(item.app)
            case .paused:
                tfModel.resume(item.app)
            case .failed:
                tfModel.start(item.app)
            case .verifying, .idle, .done:
                break
            }
        }
    }

    private func tfRowContent(_ item: TFProductItem, record: DecryptRecord?, hasSiblingVersion: Bool, editing: Bool) -> some View {
        let isInstalling = tfModel.installingAppIDs.contains(item.appID)
        let hasDecrypted = store.settings.proMode
            && record.map { DecryptOutcomeStyle($0) == .success && packages.currentOutput($0) != nil } == true
        let sizeText = item.fileSize > 0 ? item.fileSize.byteLabel : ""
        let versionText = hasSiblingVersion ? item.versionBuildLabel : item.compactVersionLabel

        let heading = HStack(spacing: 14) {
            TFAppIconView(
                fileURL: item.iconURL,
                colors: item.iconColors,
                appName: item.displayName,
                size: 64,
                revision: tfModel.iconRevisions[item.appID] ?? 0
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    TestFlightIcon(size: 14)
                        .frame(minWidth: 16)
                    if let badge = item.nonPhonePlatformBadge {
                        PlatformGlyph(platform: badge, size: 14)
                            .frame(minWidth: 16)
                    }
                    if !versionText.isEmpty {
                        Text(verbatim: versionText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    if !sizeText.isEmpty {
                        if !versionText.isEmpty {
                            Text(verbatim: "·")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Text(verbatim: sizeText)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .layoutPriority(2)
                    }
                }
                HStack(spacing: 8) {
                    TaskStatusPill(status: .completed)
                    if hasDecrypted {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.open.fill").imageScale(.small).accessibilityHidden(true)
                            Text("已解密")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())

        let actionControl = Group {
            if !editing && item.canInstallOnCurrentDevice {
                AppStoreActionButton(
                    phase: isInstalling
                        ? .loading
                        : .capsule(title: AppText.text("安装"), filled: true, enabled: true),
                    insideNavigationLink: false,
                    accessibilityLabelText: isInstalling ? AppText.text("正在处理…") : AppText.text("安装")
                ) {
                    installingTFItem = item
                }
                .accessibilityIdentifier("download.tf.install." + item.id)
            }
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    if editing {
                        heading
                    } else {
                        Button { inspectingTFItem = item } label: { heading }
                            .buttonStyle(RevealRowButtonStyle())
                    }
                    actionControl
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 12) {
                    if editing {
                        heading
                    } else {
                        Button { inspectingTFItem = item } label: { heading }
                            .buttonStyle(RevealRowButtonStyle())
                    }
                    actionControl
                }
            }
        }
        .padding(.vertical, 8)
    }

    private func tfTaskDetailSheet(_ item: TFProductItem) -> some View {
        let record = packages.attempts(url: item.fileURL).first
        return CompatStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        TFAppIconView(
                            fileURL: item.iconURL,
                            colors: item.iconColors,
                            appName: item.displayName,
                            size: 64,
                            revision: tfModel.iconRevisions[item.appID] ?? 0
                        )
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.displayName)
                                .font(.body.weight(.medium))
                                .lineLimit(2)
                            HStack(spacing: 6) {
                                TestFlightIcon(size: 14)
                                PlatformGlyph(platform: item.clientPlatformKey, size: 14)
                                Text(verbatim: PlatformGlyph.displayName(for: item.clientPlatformKey))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if !item.versionBuildLabel.isEmpty {
                                Text(verbatim: item.versionBuildLabel)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    TaskStatusPill(status: .completed)
                    if let tfApp = testFlightDetailApp(for: item) {
                        Button {
                            UX.tapLight()
                            pendingTFApp = tfApp
                            inspectingTFItem = nil
                        } label: {
                            Label("查看应用详情", systemImage: "arrow.up.right.square")
                        }
                        .accessibilityIdentifier("download.tf.detail.open-app")
                    }
                }

                Section("任务信息") {
                    LabeledContent("来源") {
                        HStack(spacing: 6) {
                            TestFlightIcon(size: 14)
                            Text(verbatim: "TestFlight")
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("客户端") {
                        HStack(spacing: 6) {
                            PlatformGlyph(platform: item.clientPlatformKey, size: 14)
                            Text(verbatim: PlatformGlyph.displayName(for: item.clientPlatformKey))
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("下载时间") {
                        Text(item.modifiedAt.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                    }
                    if item.fileSize > 0 {
                        LabeledContent("大小") { Text(item.fileSize.byteLabel).monospacedDigit() }
                    }
                    if !item.shortVersion.isEmpty {
                        LabeledContent("包内版本") { Text(verbatim: item.shortVersion).monospacedDigit() }
                    }
                    if !item.buildVersion.isEmpty {
                        LabeledContent("构建号") { Text(verbatim: item.buildVersion).monospacedDigit() }
                    }
                    if !item.bundleID.isEmpty {
                        LabeledContent("Bundle ID") {
                            Text(verbatim: item.bundleID)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                Section {
                    PackagePlatformRow(file: item.fileURL)
                    PackageBuildInfoRows(file: item.fileURL)
                    NavigationLink { PackageInfoView(file: item.fileURL, isTestFlight: true) } label: {
                        Label("安装包信息", systemImage: "info.circle")
                    }
                    if store.settings.proMode {
                        NavigationLink { PackageContentsView(file: item.fileURL) } label: {
                            Label("浏览安装包内容", systemImage: "folder")
                        }
                    }
                }

                Section {
                    CompatShareLink(item: item.fileURL) {
                        Label("导出文件", systemImage: "square.and.arrow.up")
                    }
                }

                if store.settings.proMode {
                    Section("解密") {
                        if let record {
                            let style = DecryptOutcomeStyle(record)
                            if style == .running {
                                Button("查看解密进度", systemImage: "circle.dotted") {
                                    inspectingTFItem = nil
                                    openPackage(.record(record.id))
                                }
                            } else if style == .success && packages.currentOutput(record) != nil {
                                Button("查看解密结果", systemImage: "lock.open") {
                                    inspectingTFItem = nil
                                    openPackage(.record(record.id))
                                }
                            } else {
                                Button("解密 IPA", systemImage: "lock.open") {
                                    inspectingTFItem = nil
                                    openPackage(.file(item.fileURL))
                                    packages.requestStart(url: item.fileURL)
                                }
                            }
                        } else {
                            Button("解密 IPA", systemImage: "lock.open") {
                                inspectingTFItem = nil
                                openPackage(.file(item.fileURL))
                                packages.requestStart(url: item.fileURL)
                            }
                        }
                        Button("查看原始 IPA", systemImage: "shippingbox") {
                            inspectingTFItem = nil
                            openPackage(.file(item.fileURL))
                        }
                    }
                }
            }
            .toolPage()
            .navigationTitle("任务详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { inspectingTFItem = nil }
                }
            }
        }
        .compatPresentationDetents([.medium, .large])
        .compatPresentationDragIndicator(.visible)
        .compatibleFormSheetSizing()
    }

    private func tfProductRow(_ item: TFProductItem, hasSiblingVersion: Bool) -> some View {
        let knownSize = item.fileSize > 0 ? Int(item.fileSize) : nil
        let record = packages.attempts(url: item.fileURL, knownSize: knownSize).first
        let isProtected = packages.protects(url: item.fileURL, knownSize: knownSize)
        return selectableRow(
            .tf(item.id),
            disabled: isProtected,
            identifier: "download.select.tf." + item.id,
            accessibilityName: item.displayName,
            content: { tfRowContent(item, record: record, hasSiblingVersion: hasSiblingVersion, editing: true) }
        ) {
            tfRowContent(item, record: record, hasSiblingVersion: hasSiblingVersion, editing: false)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("download.tf." + item.id)
                .revealActions(
                    id: "download.tf." + item.id,
                    enabled: !actionBusy && !isProtected,
                    restored: tfProducts.recentlyRestoredBundleIDs.contains(item.id),
                    cardSpacing: 12,
                    [
                        .delete(fills: true) { removeTFWithUndo(item) },
                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                            share = SharedFile(url: item.fileURL)
                        }
                    ]
                )
                .contextMenu {
                    if let tfApp = testFlightDetailApp(for: item) {
                        Button("查看应用详情", systemImage: "arrow.up.right.square") {
                            viewingTFApp = tfApp
                        }
                    }
                    Button("任务详情", systemImage: "info.circle") {
                        inspectingTFItem = item
                    }
                    if item.canInstallOnCurrentDevice {
                        Button("安装", systemImage: "square.and.arrow.down") {
                            installingTFItem = item
                        }
                    }
                    Button("安装包信息", systemImage: "doc.text.magnifyingglass") {
                        inspectingPackage = PackageInspectTarget(file: item.fileURL, job: nil)
                    }
                    if store.settings.proMode {
                        if let record {
                            let style = DecryptOutcomeStyle(record)
                            if style == .running {
                                Button("查看解密进度", systemImage: "circle.dotted") { openPackage(.record(record.id)) }
                            } else if style == .success && packages.currentOutput(record) != nil {
                                Button("查看解密结果", systemImage: "lock.open") { openPackage(.record(record.id)) }
                            } else {
                                Button("解密 IPA", systemImage: "lock.open") {
                                    openPackage(.file(item.fileURL))
                                    packages.requestStart(url: item.fileURL)
                                }
                            }
                        } else {
                            Button("解密 IPA", systemImage: "lock.open") {
                                openPackage(.file(item.fileURL))
                                packages.requestStart(url: item.fileURL)
                            }
                        }
                        Button("查看原始 IPA", systemImage: "shippingbox") {
                            openPackage(.file(item.fileURL))
                        }
                    }
                    Button("导出文件", systemImage: "square.and.arrow.up") {
                        share = SharedFile(url: item.fileURL)
                    }
                    Button("删除任务及文件", systemImage: "trash", role: .destructive) {
                        askDelete([.tf(item.id)])
                    }
                    .disabled(packages.protects(url: item.fileURL))
                }
        }
    }

    private func removeTFWithUndo(_ item: TFProductItem) {
        guard !packages.protects(url: item.fileURL) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removeTFProductWithUndo(item)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }
    #endif

    private func importPicked(_ files: [URL]) {
        guard !files.isEmpty else { return }
        perform {
            var imported = 0
            var failures: [String] = []
            for url in files {
                do { try await manager.importFile(url); imported += 1 }
                catch { failures.append(AppText.text("\(url.lastPathComponent)：\(error.localizedDescription)")) }
                // The picker hands over a private copy; don't leave a second copy of a large IPA behind.
                DocumentImportReader.cleanupImportedCopyIfTemporary(url)
            }
            if imported > 0 { filter = .all; term = ""; store.infoMessage = AppText.text("已导入 \(imported) 个安装包") }
            if !failures.isEmpty { store.errorMessage = failures.joined(separator: "\n") }
        }
    }
    private func packageDisplayApp(_ job: DownloadJob) -> StoreApp {
        var app = job.displayApp(packageIcon: manager.packageIconURL(job))
        app.version = job.userFacingVersion
        return app
    }
    private func primary(_ job: DownloadJob) {
        #if DEBUG
        if LocalResources.isPreview, ProcessInfo.processInfo.arguments.contains("--completion-preview"), job.status == .running {
            manager.completePreviewDownload(job.id)
            return
        }
        #endif
        switch job.status {
        case .running, .queued: manager.pause(job.id)
        case .paused: manager.resume(job.id)
        case .failed:
            let isRetryableOfficialMacPkg = job.rawFormat == "pkg" && UInt64(job.app.id) != nil && store.apple.active != nil
            if job.asset != nil || isRetryableOfficialMacPkg {
                runRowOperation(for: job.id) { try await store.refreshDownload(job) }
            } else {
                manager.resume(job.id)
            }
        case .completed:
            if job.rawFormat != nil {
                Task { @MainActor in
                    if let file = await manager.exportURLAsync(job) {
                        share = SharedFile(url: file)
                    } else {
                        installing = job
                    }
                }
            } else { installing = job }
        default: break
        }
    }
    private func swipeDelete(_ id: UUID) {
        guard !actionBusy, !swipingDelete.contains(id), !packages.protects(id) else { return }
        MicroHintStore.shared.complete(.downloadsSwipeAndMenu)
        withAnimation(UX.motion(reduceMotion)) { _ = swipingDelete.insert(id) }
        Task { @MainActor in
            defer { _ = withAnimation(UX.motion(reduceMotion)) { swipingDelete.remove(id) } }
            do {
                try await SAPSigner.$userInitiated.withValue(true) {
                    try await store.removeDownloadWithUndo(id)
                }
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }
    private func askDelete(_ items: Set<SelectionItem>) {
        var requestedJobIDs = Set<UUID>()
        #if canImport(TestFlightKit)
        var requestedTFBundles = Set<String>()
        #endif
        for item in items {
            switch item {
            case .job(let id): requestedJobIDs.insert(id)
            #if canImport(TestFlightKit)
            case .tf(let bundleID): requestedTFBundles.insert(bundleID)
            #endif
            }
        }
        pendingDeleteJobs = Set(
            manager.jobs.filter {
                requestedJobIDs.contains($0.id)
                    && !packages.protects($0.id)
                    && $0.status != .processing
                    && $0.status != .pausing
            }.map(\.id)
        )
        #if canImport(TestFlightKit)
        pendingDeleteTF = tfProducts.items.filter {
            requestedTFBundles.contains($0.id)
                && !packages.protects(url: $0.fileURL)
        }
        #endif
        if pendingDeleteCount == 0 { store.infoMessage = AppText.text("任务处理完成后才能删除") }
        else { confirmingDelete = true }
    }
    private func runRowOperation(for id: UUID, _ operation: @escaping () async throws -> Void) {
        guard retryingJobIDs.insert(id).inserted else { return }
        Task {
            defer { retryingJobIDs.remove(id) }
            do { try await SAPSigner.$userInitiated.withValue(true) { try await operation() } }
            catch is CancellationError { }
            catch AppleLoginError.verificationRequired { store.requestVerification { runRowOperation(for: id, operation) } }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !actionBusy else { return }; actionBusy = true
        Task {
            defer { actionBusy = false }
            do { try await SAPSigner.$userInitiated.withValue(true) { try await operation() } }
            catch is CancellationError { }
            catch AppleLoginError.verificationRequired { store.requestVerification { perform(operation) } }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}

struct DownloadTaskRow: View {
    @EnvironmentObject private var manager: DownloadManager
    let snapshot: DownloadJob
    @ObservedObject var progress: DownloadProgressState
    private var job: DownloadJob { progress.applying(to: snapshot) }
    /// The store's newer version of this app, when there is one.
    var update: StoreApp? = nil
    /// Kept at this version: no update reminders.
    var kept = false
    var decrypted = false
    var retrying = false
    var editing = false
    var inspecting: () -> Void
    var primary: () -> Void
    var updating: () -> Void = {}
    private final class StatusTracker {
        var seen: DownloadStatus?
    }
    /// The status seen last, kept in a reference box so `.onAppear` never triggers a redundant SwiftUI body pass during scroll.
    @State private var statusTracker = StatusTracker()
    /// Just finished: the ring closes into a check before Install appears.
    @State private var celebrating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var displayedApp: StoreApp {
        job.displayApp(packageIcon: manager.packageIconURL(job))
    }
    private var platformSymbol: String {
        switch job.platformLabel {
        case "tvOS": return "appletv"
        case "iPad": return "ipad"
        case "Mac":
            if #available(iOS 17, *) { return "macbook" }
            return "laptopcomputer"
        case "iOS": return "iphone"
        default: return "shippingbox"
        }
    }
    /// Platform shown as its device glyph, like the App Store's compatibility icons.
    private var platformIcon: some View {
        Image(systemName: platformSymbol)
            .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            .frame(minWidth: 16)
            .accessibilityLabel(job.platformLabel)
            .accessibilityIdentifier("download.platform." + job.platformLabel)
    }
    private var appHeading: some View {
        let displayedApp = self.displayedApp
        let versionText = job.conciseVersionLabel
        let sizeText = displayedApp.size > 0 ? displayedApp.size.byteLabel : ""
        return HStack(alignment: .center, spacing: 14) {
            AppIcon(url: displayedApp.iconURL, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(displayedApp.name).font(.body.weight(.medium)).lineLimit(2)
                HStack(spacing: 6) {
                    platformIcon
                    if !versionText.isEmpty || !sizeText.isEmpty {
                        // Keep file size visible when version labels are long or screens are narrow.
                        HStack(spacing: 4) {
                            if !versionText.isEmpty {
                                Text(verbatim: versionText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(0)
                            }
                            if !versionText.isEmpty && !sizeText.isEmpty {
                                Text(verbatim: "·")
                                    .layoutPriority(1)
                            }
                            if !sizeText.isEmpty {
                                Text(verbatim: sizeText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.8 : 1.0)
                                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                                    .layoutPriority(2)
                            }
                        }
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("download.size." + job.app.id)
                    }
                }
                statusLine
                    .id(controlKey)
                    .transition(.statusSwap(reduceMotion: reduceMotion))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
    private var activeAutoInstall: DownloadManager.AutoInstallProgress? {
        guard let current = manager.autoInstalling, current.id == job.id else { return nil }
        return current
    }
    /// Identity of the status line and trailing control: a change swaps them
    /// with the sequential transition below instead of a cross-fade.
    private var controlKey: String {
        "\(job.status.rawValue)-\(manager.cancelling.contains(job.id))-\(activeAutoInstall != nil)"
    }
    @ViewBuilder private var statusLine: some View {
        if let install = activeAutoInstall {
            let pct = Int((install.fraction * 100).rounded())
            Text(install.hasProgress ? "\(AppText.text("正在安装")) \(pct)%" : AppText.text("正在安装"))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            switch job.status {
            case .running:
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let metric = manager.metrics(for: job.id)
                    let now = ProcessInfo.processInfo.systemUptime
                    let speed = metric?.rate(at: now) ?? 0
                    Text([progressText, speed > 0 ? "\(Int64(min(speed, Double(Int64.max / 2))).byteLabel)/s" : "",
                          etaText(metric?.remaining(expected: job.expected, at: now))]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                }
            case .paused, .pausing:
                Text([job.status.title, progressText].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            case .processing:
                Text(manager.cancelling.contains(job.id) ? AppText.text("正在取消…") : manager.processingDetail[job.id] ?? job.status.title)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
            case .completed:
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 3) {
                        completedStatusItems
                    }
                } else {
                    HStack(spacing: 8) {
                        completedStatusItems
                    }
                }
            default:
                TaskStatusPill(status: job.status)
            }
        }
    }
    @ViewBuilder private var completedStatusItems: some View {
        TaskStatusPill(status: job.status)
        if decrypted {
            HStack(spacing: 3) {
                Image(systemName: "lock.open.fill").imageScale(.small).accessibilityHidden(true)
                Text("已解密")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }
    private var progressText: String {
        job.expected > 0 ? "\(job.downloaded.byteLabel) / \(job.expected.byteLabel)" : job.downloaded > 0 ? job.downloaded.byteLabel : ""
    }
    private func etaText(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return "" }
        return seconds < 60 ? AppText.text("剩余 \(max(1, Int(seconds))) 秒")
            : seconds < 3600 ? AppText.text("剩余 \(Int(ceil(seconds / 60))) 分钟")
            : AppText.text("剩余 \(Int(ceil(min(seconds / 3600, 999)))) 小时")
    }
    private var trailingPhase: AppStoreActionPhase? {
        if retrying { return .loading }
        if let install = activeAutoInstall {
            return install.hasProgress ? .downloading(install.fraction) : .processing
        }
        switch job.status {
        case .running:
            return job.expected > 0 ? .downloading(job.progress) : .loading
        case .queued:
            return .loading
        case .processing where manager.cancelling.contains(job.id):
            return .processing
        case .processing where job.protectedMacPackage == true:
            return .capsule(title: "取消", filled: false, enabled: true)
        case .pausing:
            return .loading
        case .processing:
            return .processing
        case .paused:
            return .capsule(title: "继续", filled: false, enabled: true)
        case .failed:
            return .capsule(title: "重试", filled: false, enabled: true)
        case .completed where celebrating:
            return .completedCheck
        case .completed:
            return job.canInstallOnCurrentDevice ? .capsule(title: "安装", filled: true, enabled: true) : nil
        }
    }
    private var trailingAccessibilityLabel: String {
        if let install = activeAutoInstall {
            return install.canCancel ? AppText.text("取消") : AppText.text("正在安装")
        }
        switch job.status {
        case .running: return AppText.text("暂停")
        case .queued: return AppText.text("等待下载，点按暂停")
        case .processing where manager.cancelling.contains(job.id): return AppText.text("正在取消")
        case .processing where job.protectedMacPackage == true: return AppText.text("取消处理")
        case .pausing: return job.status.title
        case .processing: return AppText.text("正在处理")
        case .paused: return AppText.text("继续")
        case .failed: return AppText.text("重试")
        case .completed where celebrating: return AppText.text("下载完成")
        case .completed: return AppText.text("安装")
        }
    }
    private var trailingAccessibilityValue: String? {
        if let install = activeAutoInstall, install.hasProgress {
            return "\(Int((install.fraction * 100).rounded()))%"
        }
        return job.status == .running && job.expected > 0 ? "\(Int(job.progress * 100))%" : nil
    }
    private func handleTrailingTap() {
        guard !retrying else { return }
        if let install = activeAutoInstall {
            if install.canCancel {
                UX.feedback()
                _ = manager.cancelAutoInstall(job.id)
            }
            return
        }
        switch job.status {
        case .processing where manager.cancelling.contains(job.id):
            break
        case .processing where job.protectedMacPackage == true:
            manager.cancelProcessing(job.id)
        case .pausing, .processing:
            break
        case .completed where celebrating:
            break
        case .running, .queued, .paused, .failed, .completed:
            primary()
        }
    }
    private var showsTrailingControl: Bool {
        !editing && trailingPhase != nil
    }
    @ViewBuilder private var trailingControls: some View {
        if showsTrailingControl, let phase = trailingPhase {
            let install = activeAutoInstall
            AppStoreActionButton(
                phase: phase,
                alignment: .center,
                insideNavigationLink: false,
                showsStopSquare: install?.canCancel ?? false,
                ringSymbol: install == nil ? "pause.fill" : "",
                usesSpinningProcessingRing: true,
                accessibilityLabelText: trailingAccessibilityLabel,
                accessibilityValueText: trailingAccessibilityValue,
                action: handleTrailingTap
            )
            .accessibilityIdentifier(
                install == nil && job.status == .completed && !celebrating && job.canInstallOnCurrentDevice
                    ? "download.install." + job.app.id
                    : "download.action." + job.app.id
            )
            .frame(minWidth: dynamicTypeSize.isAccessibilitySize ? nil : 74, minHeight: 44, alignment: .center)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    Button(action: inspecting) { appHeading }.buttonStyle(RevealRowButtonStyle())
                    trailingControls
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    Button(action: inspecting) { appHeading }.buttonStyle(RevealRowButtonStyle())
                    trailingControls
                }
            }
            if let install = activeAutoInstall, install.hasProgress {
                ProgressView(value: install.fraction).tint(UX.tint)
            } else if [.running, .pausing, .paused].contains(job.status), job.expected > 0 {
                ProgressView(value: job.progress).tint(job.status == .running ? UX.tint : .secondary)
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: job.progress)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: job.status == .running)
                    .transition(.opacity)
                    .accessibilityLabel("下载进度").accessibilityValue("\(Int(job.progress * 100))%")
            }
            if job.status == .completed && kept {
                HStack(spacing: 4) {
                    Image(systemName: "pin.fill").imageScale(.small).accessibilityHidden(true)
                    Text("已保留此版本，不提醒更新")
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("download.kept." + job.app.id)
            } else if job.status == .completed, let update {
                // Its own button: the heading above is already one.
                Button(action: updating) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill").imageScale(.small).accessibilityHidden(true)
                        Text("有新版本 \(update.version)，点按下载")
                    }
                    .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(UX.tint).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(RevealRowButtonStyle())
                .transition(.opacity)
                .accessibilityLabel("下载新版本 \(update.version)")
                .accessibilityIdentifier("download.update." + job.app.id)
            }
            if let error = job.error {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(error).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption).foregroundStyle(.red)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: controlKey)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: celebrating)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.error)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.34), value: job.expected > 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: update?.version)
        .onAppear { statusTracker.seen = job.status }
        .compatibleOnChange(of: job.status) { status in
            let before = statusTracker.seen
            statusTracker.seen = status
            if status != .completed { celebrating = false }
            // Finished while on screen: give tactile confirmation and celebrate briefly.
            guard status == .completed, before == .running || before == .processing else { return }
            UX.success()
            guard !reduceMotion else { return }
            celebrating = true
        }
        .task(id: celebrating) {
            guard celebrating else { return }
            try? await compatSleep(milliseconds: Double(1100))
            guard !Task.isCancelled else { return }
            celebrating = false
        }
    }
}

/// Reads the platforms a downloaded IPA declares (UIDeviceFamily and
/// CFBundleSupportedPlatforms) off the main thread.
private struct PackagePlatformRow: View {
    let file: URL
    @State private var summary: String?
    var body: some View {
        LabeledContent("适用设备", value: summary ?? "…")
            .accessibilityIdentifier("download.package-platform")
            .task(id: file) {
                let url = file
                summary = await Task.detached(priority: .utility) {
                    (try? PackageService.platformSummary(url)) ?? AppText.text("未知")
                }.value
            }
    }
}

/// Size rows of a task's details. Running and paused tasks read the live
/// byte counter, which the stored task only catches up with on save.
private struct TaskSizeRows: View {
    let job: DownloadJob
    @ObservedObject var progress: DownloadProgressState
    var body: some View {
        let current = progress.applying(to: job)
        let total = current.expected > 0 ? current.expected : current.app.size
        if current.status == .completed {
            if total > 0 { LabeledContent("大小") { Text(total.byteLabel).monospacedDigit() } }
        } else {
            let pct = total > 0 ? Int((Double(current.downloaded) / Double(total) * 100).rounded(.down)) : 0
            LabeledContent("已下载") {
                Text(total > 0 && current.downloaded > 0
                     ? AppText.text("\(current.downloaded.byteLabel)（\(pct)%）")
                     : current.downloaded.byteLabel)
                    .monospacedDigit()
            }
            .accessibilityIdentifier("download.detail.downloaded")
            if total > 0 { LabeledContent("大小") { Text(total.byteLabel).monospacedDigit() } }
        }
    }
}

/// "Add download" menu. It owns the document picker itself: a picker presented
/// from the dismissing menu sheet is dropped by SwiftUI, which is why importing
/// and decrypt-import used to do nothing.
private struct AddDownloadSheet: View {
    let hasActiveJobs: Bool
    let canPause: Bool
    let canResume: Bool
    let onImport: ([URL]) -> Void
    let proMode: Bool
    let onPackages: () -> Void
    let onLink: () -> Void
    let onPauseAll: () -> Void
    let onResumeAll: () -> Void
    let onError: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var picking = false

    var body: some View {
        CompatStack {
            List {
                Section {
                    Button { picking = true } label: {
                        Label("导入 IPA", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("downloads.import")

                    Button(action: onLink) {
                        Label("通过链接下载", systemImage: "link")
                    }

                    if proMode {
                        Button(action: onPackages) {
                            Label("管理与解密 IPA", systemImage: "shippingbox")
                        }
                        .accessibilityIdentifier("downloads.decrypt-import")
                    }
                }

                if hasActiveJobs {
                    Section {
                        Button(action: onPauseAll) {
                            Label("暂停全部", systemImage: "pause.circle")
                        }
                        .disabled(!canPause)

                        Button(action: onResumeAll) {
                            Label("继续全部", systemImage: "play.circle")
                        }
                        .disabled(!canResume)
                    }
                }
            }
            .toolPage()
            .navigationTitle("添加下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .compatPresentationDetents([.medium, .large])
        .compatPresentationDragIndicator(.visible)
        .compatibleFormSheetSizing()
        .background {
            PackageDocumentPicker(isPresented: $picking) { result in
                switch result {
                case .success(let urls):
                    onImport(urls)
                case .failure(let error):
                    onError(error.localizedDescription)
                }
            }
            .frame(width: 0, height: 0)
        }
    }
}

#if canImport(TestFlightKit)
/// Leaf status-line host observing only one TestFlight download's isolated byte progress.
private struct TFActiveDownloadingStatusHost: View {
    let itemID: String
    let fallbackReceived: Int64
    let fallbackTotal: Int64
    @ObservedObject var progressState: TFRowProgressState
    let metricsProvider: () -> TransferMetrics?

    private var received: Int64 {
        progressState.received > 0 || progressState.total > 0 ? progressState.received : fallbackReceived
    }
    private var total: Int64 {
        progressState.total > 0 ? progressState.total : fallbackTotal
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let metric = metricsProvider()
            let now = ProcessInfo.processInfo.systemUptime
            let speed = metric?.rate(at: now) ?? 0
            let progress = total > 0
                ? "\(received.byteLabel) / \(total.byteLabel)"
                : (received > 0 ? received.byteLabel : "")
            let speedText = speed > 0 ? "\(Int64(min(speed, Double(Int64.max / 2))).byteLabel)/s" : ""
            let eta: String = {
                guard let seconds = metric?.remaining(expected: total, at: now), seconds.isFinite else { return "" }
                return seconds < 60 ? AppText.text("剩余 \(max(1, Int(seconds))) 秒")
                    : seconds < 3600 ? AppText.text("剩余 \(Int(ceil(seconds / 60))) 分钟")
                    : AppText.text("剩余 \(Int(ceil(min(seconds / 3600, 999)))) 小时")
            }()
            Text([progress, speedText, eta].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

/// Leaf trailing button host observing only one TestFlight download's isolated byte progress.
private struct TFActiveTrailingControlHost: View {
    let item: TFActiveDownloadItem
    let state: TFRowState
    @ObservedObject var progressState: TFRowProgressState
    let action: () -> Void

    private var effectiveTotal: Int64 {
        progressState.total > 0 ? progressState.total : state.total
    }
    private var effectiveFraction: Double {
        progressState.total > 0 ? progressState.fraction : state.fraction
    }

    var body: some View {
        let phase: AppStoreActionPhase? = {
            switch state.stage {
            case .resolving, .installing:
                return .loading
            case .downloading:
                return effectiveTotal > 0 ? .downloading(effectiveFraction) : .loading
            case .paused:
                return .capsule(title: "继续", filled: false, enabled: true)
            case .verifying:
                return .processing
            case .failed:
                return .capsule(title: "重试", filled: false, enabled: true)
            case .idle, .done:
                return nil
            }
        }()
        if let phase {
            let label: String = {
                switch state.stage {
                case .resolving, .installing: return AppText.text("等待下载，点按暂停")
                case .downloading: return AppText.text("暂停")
                case .paused: return AppText.text("继续")
                case .verifying: return AppText.text("正在校验 \(item.displayName)")
                case .failed: return AppText.text("重试")
                case .idle, .done: return ""
                }
            }()
            let valueText: String? = state.stage == .downloading && effectiveTotal > 0
                ? "\(Int(effectiveFraction * 100))%"
                : nil
            AppStoreActionButton(
                phase: phase,
                alignment: .center,
                insideNavigationLink: false,
                showsStopSquare: false,
                ringSymbol: "pause.fill",
                usesSpinningProcessingRing: true,
                accessibilityLabelText: label,
                accessibilityValueText: valueText,
                action: action
            )
        }
    }
}
#endif
