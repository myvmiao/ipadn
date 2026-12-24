import SwiftUI

struct PackagesView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var ui = FairPlayPresentation.shared
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var records = DecryptRecordStore.shared
    @ObservedObject private var packageRemovals = PackageFileRemovalStore.shared

    @State private var products = false
    @State private var picking = false
    @State private var importing = false
    @State private var term = ""
    @State private var headerAway = false
    @State private var sort = 0
    @State private var standalone: [URL] = []
    @State private var orphanedOutputs: [URL] = []
    @State private var canonicalPaths: [URL: String] = [:]
    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private func canonicalPath(for url: URL) -> String {
        canonicalPaths[url] ?? url.standardizedFileURL.path
    }
    @State private var importedIDs: Set<UUID> = []
    @State private var importTotal = 0
    @State private var importProcessed = 0
    @State private var importSucceeded = 0
    @State private var importAllowsAutoOpen = false
    @State private var importIssue: String?
    @State private var refreshTask: Task<Void, Never>?
    @State private var presentation: PackageFilePresentation?
    @State private var pendingDelete: PendingDelete?
    @State private var swipingDeleteJobs = Set<UUID>()
    @State private var editing = false
    @State private var selection = Set<SelectionItem>()
    @State private var confirmingBatchDelete = false
    @State private var confirmingBatchInstall = false
    @State private var confirmingBatchDecrypt = false
    @State private var pendingBatchCleanupTargets: [BatchInstallTarget] = []
    @State private var batchShareSheet: BatchSharePayload?
    @State private var batchInstallTask: Task<Void, Never>?
    @State private var batchInstallProgress: BatchInstallProgress?
    @State private var canBatchNativeInstall = false
    @State private var installingJob: DownloadJob?
    #if canImport(TestFlightKit)
    @ObservedObject private var tfProducts = TFProductIndex.shared
    @State private var installingTFItem: TFProductItem?
    #endif

    private struct BatchSharePayload: Identifiable {
        let id = UUID()
        let urls: [URL]
    }

    private struct BatchInstallTarget {
        let url: URL
        let name: String
        let bundleID: String
        let source: PackageSource
        var cleanupJobID: UUID? = nil
        #if canImport(TestFlightKit)
        var cleanupTFItem: TFProductItem? = nil
        #endif
    }

    private struct BatchInstallProgress {
        var currentIndex: Int
        var total: Int
        var currentName: String
        var phaseText: String
    }

    private enum SelectionItem: Hashable {
        case job(UUID)
        case standalone(URL)
        case output(UUID)
        case orphan(URL)
        #if canImport(TestFlightKit)
        case tf(String)
        #endif
    }

    private enum PendingDelete: Identifiable {
        case originalJob(DownloadJob)
        case standaloneFile(URL)
        case outputRecord(DecryptRecord, URL)
        case unlinkedFile(URL)
        #if canImport(TestFlightKit)
        case tfProduct(TFProductItem)
        #endif

        var id: String {
            switch self {
            case .originalJob(let job): return "job-\(job.id.uuidString)"
            case .standaloneFile(let url): return "file-\(url.path)"
            case .outputRecord(let record, _): return "rec-\(record.id.uuidString)"
            case .unlinkedFile(let url): return "orphan-\(url.path)"
            #if canImport(TestFlightKit)
            case .tfProduct(let item): return "tf-\(item.id)"
            #endif
            }
        }
    }

    private var importFailures: [DownloadJob] {
        manager.jobs.filter { job in importedIDs.contains(job.id) && job.status == .failed }
    }

    private var allOriginals: [DownloadJob] {
        manager.jobs.filter { $0.rawFormat == nil && $0.status == .completed && manager.fileURL($0) != nil }
    }

    private var originals: [DownloadJob] {
        allOriginals.filter {
            matches([$0.app.name, $0.app.version, $0.app.bundleID, $0.localFilename ?? ""])
        }.sorted {
            sort == 1 ? $0.app.name.localizedStandardCompare($1.app.name) == .orderedAscending
                : sort == 2 ? $0.app.size > $1.app.size
                : $0.createdAt > $1.createdAt
        }
    }

    private var filteredStandalone: [URL] {
        standalone.filter { url in
            let meta = ui.localMetadata[url]
            return matches([meta?.name ?? "", meta?.version ?? "", meta?.bundleID ?? "", url.lastPathComponent])
        }.sorted { lhs, rhs in
            let lMeta = ui.localMetadata[lhs], rMeta = ui.localMetadata[rhs]
            let lName = PackageStage.displayName(lMeta?.name ?? lhs.deletingPathExtension().lastPathComponent)
            let rName = PackageStage.displayName(rMeta?.name ?? rhs.deletingPathExtension().lastPathComponent)
            if sort == 1 { return lName.localizedStandardCompare(rName) == .orderedAscending }
            if sort == 2 { return (lMeta?.bytes ?? 0) > (rMeta?.bytes ?? 0) }
            return lName.localizedStandardCompare(rName) == .orderedAscending
        }
    }

    private var allOutputs: [DecryptRecord] {
        records.records.filter { ui.currentOutput($0) != nil && $0.state != .plain }
    }

    private var outputs: [DecryptRecord] {
        allOutputs.filter { record in
            #if canImport(TestFlightKit)
            let source = ui.source(for: record, manager: manager)
            let tfItem = source.flatMap { tfProducts.item(forFile: $0) }
            let isTF = record.isTestFlight == true || tfItem != nil || source?.path.contains("/TestFlight/") == true
            var fields = [record.appName, tfItem?.displayName ?? "", record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
            if isTF { fields.append(contentsOf: ["TestFlight", "TF"]) }
            return matches(fields)
            #else
            var fields = [record.appName, record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
            if record.isTestFlight == true { fields.append(contentsOf: ["TestFlight", "TF"]) }
            return matches(fields)
            #endif
        }.sorted {
            sort == 1 ? $0.appName.localizedStandardCompare($1.appName) == .orderedAscending
                : sort == 2 ? ($0.outputBytes ?? 0) > ($1.outputBytes ?? 0)
                : $0.startedAt > $1.startedAt
        }
    }

    private var filteredOrphans: [URL] {
        orphanedOutputs.filter { matches([$0.lastPathComponent]) }
    }

    #if canImport(TestFlightKit)
    private var filteredTFItems: [TFProductItem] {
        tfProducts.items.filter { item in
            matches([item.displayName, item.shortVersion, item.buildVersion, item.bundleID, "TestFlight", "TF"])
        }.sorted { lhs, rhs in
            if sort == 1 { return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending }
            if sort == 2 { return lhs.fileSize > rhs.fileSize }
            return lhs.modifiedAt > rhs.modifiedAt
        }
    }
    private var tfCount: Int { tfProducts.items.count }
    #else
    private var tfCount: Int { 0 }
    #endif

    private var originalCount: Int { allOriginals.count + standalone.count + tfCount }
    private var outputCount: Int { allOutputs.count + orphanedOutputs.count }
    private var allEmpty: Bool { originalCount == 0 && outputCount == 0 && !service.isRunning && !importing && importedIDs.isEmpty }
    private var hasVisibleItems: Bool {
        if products { return !(outputs.isEmpty && filteredOrphans.isEmpty) }
        #if canImport(TestFlightKit)
        return !(originals.isEmpty && filteredStandalone.isEmpty && filteredTFItems.isEmpty)
        #else
        return !(originals.isEmpty && filteredStandalone.isEmpty)
        #endif
    }
    private var selectableItems: [SelectionItem] {
        if products {
            return outputs.compactMap { !service.isRunning ? .output($0.id) : nil }
                + filteredOrphans.compactMap { !service.isRunning ? .orphan($0) : nil }
        }
        var items: [SelectionItem] = originals.compactMap { !ui.protects($0.id) ? .job($0.id) : nil }
            + filteredStandalone.compactMap { !ui.protects(url: $0) ? .standalone($0) : nil }
        #if canImport(TestFlightKit)
        items.append(contentsOf: filteredTFItems.compactMap { !ui.protects(url: $0.fileURL) ? .tf($0.id) : nil })
        #endif
        return items
    }

    private struct LibrarySnapshot {
        let originalCount: Int
        let outputCount: Int
        let allEmpty: Bool
        let hasVisibleItems: Bool
        let unifiedOriginals: [UnifiedOriginalEntry]
        let currentStandalone: [URL]
        let currentOutputs: [DecryptRecord]
        let currentOrphans: [URL]
    }

    private func buildLibrarySnapshot() -> LibrarySnapshot {
        let allOriginalsList = allOriginals
        let allOutputsList = allOutputs
        let origCount = allOriginalsList.count + standalone.count + tfCount
        let outCount = allOutputsList.count + orphanedOutputs.count
        let empty = origCount == 0 && outCount == 0 && !service.isRunning && !importing && importedIDs.isEmpty

        if products {
            let filteredOutputs = allOutputsList.filter { record in
                #if canImport(TestFlightKit)
                let job = ui.job(for: record, manager: manager)
                let source = ui.source(for: record, job: job, manager: manager)
                let tfItem = source.flatMap { tfProducts.item(forFile: $0) }
                let isTF = record.isTestFlight == true || tfItem != nil || source?.path.contains("/TestFlight/") == true
                var fields = [record.appName, tfItem?.displayName ?? "", record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
                if isTF { fields.append(contentsOf: ["TestFlight", "TF"]) }
                return matches(fields)
                #else
                var fields = [record.appName, record.version ?? "", record.bundleID ?? "", record.outputName ?? ""]
                if record.isTestFlight == true { fields.append(contentsOf: ["TestFlight", "TF"]) }
                return matches(fields)
                #endif
            }.sorted {
                sort == 1 ? $0.appName.localizedStandardCompare($1.appName) == .orderedAscending
                    : sort == 2 ? ($0.outputBytes ?? 0) > ($1.outputBytes ?? 0)
                    : $0.startedAt > $1.startedAt
            }
            let currentOrphans = filteredOrphans
            return LibrarySnapshot(
                originalCount: origCount,
                outputCount: outCount,
                allEmpty: empty,
                hasVisibleItems: !(filteredOutputs.isEmpty && currentOrphans.isEmpty),
                unifiedOriginals: [],
                currentStandalone: [],
                currentOutputs: filteredOutputs,
                currentOrphans: currentOrphans
            )
        } else {
            var entries: [UnifiedOriginalEntry] = []
            entries.reserveCapacity(allOriginalsList.count + tfCount)
            for job in allOriginalsList where matches([job.app.name, job.app.version, job.app.bundleID, job.localFilename ?? ""]) {
                entries.append(.job(job))
            }
            #if canImport(TestFlightKit)
            for item in tfProducts.items where matches([item.displayName, item.shortVersion, item.buildVersion, item.bundleID, "TestFlight", "TF"]) {
                entries.append(.tf(item))
            }
            #endif
            entries.sort { lhs, rhs in
                if sort == 1 { return lhs.sortName.localizedStandardCompare(rhs.sortName) == .orderedAscending }
                if sort == 2 { return lhs.sortSize > rhs.sortSize }
                return lhs.sortDate > rhs.sortDate
            }
            let currentStandalone = filteredStandalone
            return LibrarySnapshot(
                originalCount: origCount,
                outputCount: outCount,
                allEmpty: empty,
                hasVisibleItems: !(entries.isEmpty && currentStandalone.isEmpty),
                unifiedOriginals: entries,
                currentStandalone: currentStandalone,
                currentOutputs: [],
                currentOrphans: []
            )
        }
    }

    var body: some View {
        let snapshot = buildLibrarySnapshot()
        library(snapshot: snapshot)
            .toolPage()
            .rootTabBar("应用包", headerScrolledAway: headerAway)
            .toolbar { libraryToolbar(snapshot: snapshot) }
            .packageFilePresenter($presentation)
            .sheet(item: $installingJob) { job in
                PackageInstallationView(job: job)
                    .sheetNotice()
                    .environmentObject(store)
                    .environmentObject(store.downloads)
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
                .environmentObject(store.downloads)
            }
            #endif
            .background {
                PackageDocumentPicker(isPresented: $picking) { result in
                    switch result {
                    case .success(let urls): importFiles(urls)
                    case .failure(let error): importIssue = error.localizedDescription
                    }
                }.frame(width: 0, height: 0)
            }
            .actionConfirmation(
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                title: deleteTitle,
                message: deleteMessage,
                confirmTitle: deleteConfirmTitle
            ) {
                if let item = pendingDelete { executeDelete(item) }
                pendingDelete = nil
            }
            .actionConfirmation(
                isPresented: $confirmingBatchDelete,
                title: "删除 \(selection.count) 个应用包？",
                message: products
                    ? "只删除所选产物和未关联文件，原始 IPA 和处理记录保留。"
                    : "将删除所选原始 IPA 及对应下载任务，解密产物和处理记录保留。",
                confirmTitle: "删除所选"
            ) {
                executeBatchDelete()
            }
            .actionConfirmation(
                isPresented: $confirmingBatchInstall,
                title: "批量原生安装 \(selectedInstallableTargets.count) 个应用包？",
                message: "将按顺序通过原生通道安装所选 IPA（自动跳过非 IPA 文件）。请保持本机回环已开启。",
                confirmTitle: "开始安装"
            ) {
                executeBatchInstall()
            }
            .actionConfirmation(
                isPresented: $confirmingBatchDecrypt,
                title: "批量解密 \(selectedDecryptTargets.count) 个安装包？",
                message: "将按顺序依次对所选原始 IPA 执行本机 FairPlay 解密，已在处理队列中的任务会自动顺延。",
                confirmTitle: "开始解密",
                destructive: false
            ) {
                executeBatchDecrypt()
            }
            .actionConfirmation(
                isPresented: Binding(get: { !pendingBatchCleanupTargets.isEmpty }, set: { if !$0 { pendingBatchCleanupTargets = [] } }),
                title: "批量安装完成，是否删除安装包？",
                message: "已成功安装 \(pendingBatchCleanupTargets.count) 个应用，可删除对应下载安装包以释放空间，或选择保留。",
                confirmTitle: "删除安装包",
                cancelTitle: "保留"
            ) {
                let targetsToDelete = pendingBatchCleanupTargets
                pendingBatchCleanupTargets = []
                Task { @MainActor in
                    var deleted = 0
                    for target in targetsToDelete {
                        if let cleanupJobID = target.cleanupJobID {
                            if (try? manager.remove(cleanupJobID)) != nil { deleted += 1 }
                        }
                        #if canImport(TestFlightKit)
                        if let tfItem = target.cleanupTFItem {
                            await TFProductIndex.shared.deleteAsync(tfItem)
                            ui.markFilesChanged()
                            deleted += 1
                        }
                        #endif
                    }
                    if deleted > 0 {
                        store.infoMessage = AppText.text("已删除 \(deleted) 个本地安装包")
                    }
                }
            }
            .sheet(item: $batchShareSheet) { payload in
                ShareSheet(items: payload.urls)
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
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .disabled(items.isEmpty)

                        Text("已选 \(selection.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Spacer(minLength: 4)

                        HStack(spacing: 6) {
                            if !products {
                                Button {
                                    UX.feedback()
                                    confirmingBatchDecrypt = true
                                } label: {
                                    Image(systemName: "lock.open")
                                        .font(.body.weight(.semibold))
                                        .frame(minWidth: 36, minHeight: 36)
                                        .contentShape(Rectangle())
                                }
                                .disabled(selectedDecryptTargets.isEmpty)
                                .accessibilityLabel("批量解密")
                                .accessibilityIdentifier("packages.batch.decrypt")
                            }

                            if canBatchNativeInstall {
                                Button {
                                    UX.feedback()
                                    confirmingBatchInstall = true
                                } label: {
                                    Image(systemName: "square.and.arrow.down")
                                        .font(.body.weight(.semibold))
                                        .frame(minWidth: 36, minHeight: 36)
                                        .contentShape(Rectangle())
                                }
                                .disabled(selectedInstallableTargets.isEmpty || batchInstallProgress != nil)
                                .accessibilityLabel("安装")
                                .accessibilityIdentifier("packages.batch.install")
                            }

                            Button {
                                UX.feedback()
                                executeBatchShare()
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.body.weight(.semibold))
                                    .frame(minWidth: 36, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .disabled(selectedShareURLs.isEmpty)
                            .accessibilityLabel("分享")
                            .accessibilityIdentifier("packages.batch.share")

                            Button(role: .destructive) {
                                confirmingBatchDelete = true
                            } label: {
                                Image(systemName: "trash")
                                    .font(.body.weight(.semibold))
                                    .frame(minWidth: 36, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .disabled(selection.isEmpty)
                            .accessibilityLabel("删除所选")
                            .accessibilityIdentifier("packages.batch.delete")
                        }
                    }
                }
            }
            .compatibleOnChange(of: products) { _ in selection.removeAll() }
            .compatibleOnChange(of: term) { _ in
                guard !selection.isEmpty else { return }
                selection.formIntersection(Set(selectableItems))
            }
            .compatibleOnChange(of: sort) { _ in UX.feedback() }
            .task {
                canBatchNativeInstall = NativeInstaller.isAvailable
                    && NativeInstaller.isSystemVersionSupported
                    && NativeInstaller.hasPairingFile
                scheduleRefreshFiles(debounceMs: 0, invalidateCaches: false)
            }
            .compatibleOnChange(of: completionKey) { _ in
                finishImports()
                scheduleRefreshFiles(debounceMs: 60, invalidateCaches: false)
            }
            .compatibleOnChange(of: ui.fileRevision) { _ in
                scheduleRefreshFiles(debounceMs: 60, invalidateCaches: false)
            }
            .compatibleOnChange(of: service.phase) { _ in
                scheduleRefreshFiles(debounceMs: 60, invalidateCaches: false)
            }
            .compatibleOnChange(of: outputRevision) { _ in
                scheduleRefreshFiles(debounceMs: 60, invalidateCaches: false)
            }
            .compatibleOnChange(of: scenePhase) { phase in
                if phase == .active { scheduleRefreshFiles(debounceMs: 0, invalidateCaches: true) }
            }
            .onDisappear { refreshTask?.cancel(); refreshTask = nil }
            .refreshable { await refreshFiles(invalidateCaches: true) }
    }

    private var completionKey: Int {
        var hasher = Hasher()
        for job in manager.jobs {
            hasher.combine(job.id)
            hasher.combine(job.status)
        }
        return hasher.finalize()
    }
    private var outputRevision: Int {
        var hasher = Hasher()
        for record in records.records {
            hasher.combine(record.id)
            hasher.combine(record.state)
            hasher.combine(record.outputName)
            hasher.combine(record.outputIdentity)
        }
        return hasher.finalize()
    }

    private func library(snapshot: LibrarySnapshot) -> some View {
        List {
            Section {
                PageHeader(title: "应用包")
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
            DecryptLiveSummary()
            if let progress = batchInstallProgress {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在批量安装（\(progress.currentIndex)/\(progress.total)）：\(progress.currentName)")
                                .font(.subheadline.weight(.medium).monospacedDigit())
                                .lineLimit(1)
                            if !progress.phaseText.isEmpty {
                                Text(verbatim: progress.phaseText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("取消") {
                            UX.feedback()
                            batchInstallTask?.cancel()
                            batchInstallTask = nil
                            batchInstallProgress = nil
                        }
                        .font(.footnote.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                }
            }
            if importing || !importedIDs.isEmpty { importProgress }
            if let importIssue {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        InlineIssue(message: importIssue)
                        Spacer(minLength: 4)
                        Button {
                            withAnimation(UX.motion(reduceMotion)) {
                                self.importIssue = nil
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("关闭错误提示")
                    }
                }
            }
            if snapshot.allEmpty && term.isEmpty {
                Section {
                    VStack(spacing: 4) {
                        EmptyState(
                            title: "添加你的第一个 IPA",
                            message: "导入安装包，或在下载完成后到这里处理和管理。",
                            symbol: "shippingbox",
                            actionTitle: "导入 IPA"
                        ) { picking = true }
                        Button("前往下载") { store.selectTab(.downloads) }
                            .font(.subheadline.weight(.medium))
                            .buttonStyle(.borderless)
                            .frame(minHeight: 44)
                    }
                    .frame(maxWidth: .infinity)
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    SearchInput(text: $term, placeholder: "搜索名称、版本或 Bundle ID", capsule: true)
                    categoryPicker(snapshot: snapshot)
                        .microHintPopover(
                            id: .packagesSegmentIntro,
                            message: "点按原始 IPA 可进入详情解密、裁剪改包或无损转移账号授权（SINF）",
                            symbol: "shippingbox",
                            arrowEdge: .top,
                            when: snapshot.originalCount > 0 && !editing
                        )
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                if products { productSections(snapshot: snapshot) } else { originalSections(snapshot: snapshot) }
            }
        }
    }

    @ViewBuilder private func categoryPicker(snapshot: LibrarySnapshot) -> some View {
        let originalLabel = AppText.text("原始 IPA（\(snapshot.originalCount)）")
        let outputLabel = AppText.text("已解密（\(snapshot.outputCount)）")
        if typeSize.isAccessibilitySize {
            Picker("应用包分类", selection: $products) {
                Text(verbatim: originalLabel).monospacedDigit().tag(false)
                Text(verbatim: outputLabel).monospacedDigit().tag(true)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous))
            .accessibilityLabel("应用包分类")
        } else {
            Picker("应用包分类", selection: $products) {
                Text(verbatim: originalLabel).monospacedDigit().tag(false)
                Text(verbatim: outputLabel).monospacedDigit().tag(true)
            }.pickerStyle(.segmented).labelsHidden()
        }
    }

    private var importProgress: some View {
        Section {
            HStack(spacing: 10) {
                ProgressView()
                if importTotal > 1 {
                    Text("正在添加安装包（\(min(importProcessed, importTotal))/\(importTotal)）…")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("正在添加安装包…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(importFailures) { job in
                Text(verbatim: job.error ?? AppText.text("安装包未能添加"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ToolbarContentBuilder private func libraryToolbar(snapshot: LibrarySnapshot) -> some ToolbarContent {
        ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
            if editing {
                Button("完成") {
                    withAnimation(UX.Motion.layout(reduceMotion)) {
                        editing = false
                        selection.removeAll()
                    }
                }
                .compatFontWeight(.semibold)
            } else {
                Button("导入", systemImage: "plus") { picking = true }
                    .disabled(importing)
                    .accessibilityIdentifier("packages.choose")
                moreMenu(snapshot: snapshot)
            }
        }
    }

    private var sortSubtitle: String {
        switch sort {
        case 1: return AppText.text("名称")
        case 2: return AppText.text("大小")
        default: return AppText.text("添加时间")
        }
    }

    private func moreMenu(snapshot: LibrarySnapshot) -> some View {
        Menu {
            Section {
                Button {
                    withAnimation(UX.motion(reduceMotion)) {
                        editing = true
                        selection.removeAll()
                    }
                    UX.feedback()
                } label: {
                    Label("选择", systemImage: "checkmark.circle")
                }
                .disabled(snapshot.allEmpty || !snapshot.hasVisibleItems)
            }

            Section {
                Button { ui.push(.history) } label: {
                    Label(
                        records.records.isEmpty
                            ? AppText.text("处理记录")
                            : AppText.text("处理记录（\(records.records.count)）"),
                        systemImage: "clock"
                    )
                }
                Button { ui.push(.options) } label: {
                    Label("处理选项", systemImage: "slider.horizontal.3")
                }
                Button { ui.push(.storage) } label: {
                    Label("存储空间", systemImage: "internaldrive")
                }
                Button { ui.push(.help) } label: {
                    Label("使用说明与兼容性", systemImage: "questionmark.circle")
                }
            }

            Section {
                Menu {
                    Picker("排序", selection: $sort) {
                        Text("添加时间").tag(0)
                        Text("名称").tag(1)
                        Text("大小").tag(2)
                    }
                } label: {
                    Label("排序", systemImage: "arrow.up.arrow.down")
                    Text(verbatim: sortSubtitle)
                }
            }
        } label: {
            Image(systemName: UX.toolbarMoreSymbol)
        }
        .accessibilityLabel("更多操作")
    }

    private func finishImports() {
        let existingIDs = Set(manager.jobs.map(\.id))
        importedIDs.formIntersection(existingIDs)
        var finished = Set<UUID>()
        var singleCompletedID: UUID?
        for job in manager.jobs {
            guard importedIDs.contains(job.id) else { continue }
            if job.status == .completed {
                importSucceeded += 1
                if !importing && importAllowsAutoOpen && importedIDs.count == 1,
                   store.tabs.id == .packages, ui.path.isEmpty {
                    singleCompletedID = job.id
                }
                finished.insert(job.id)
            } else if job.status == .failed {
                importIssue = (importIssue.map { $0 + "\n" } ?? "") + (job.error ?? AppText.text("安装包未能添加"))
                finished.insert(job.id)
            }
        }
        importedIDs.subtract(finished)
        if let singleCompletedID {
            importAllowsAutoOpen = false
            importTotal = 0
            importProcessed = 0
            importSucceeded = 0
            UX.success()
            ui.navigate(.source(singleCompletedID))
            return
        }
        if !importing && importedIDs.isEmpty && importTotal > 0 {
            let total = importTotal
            let succeeded = importSucceeded
            importTotal = 0
            importProcessed = 0
            importSucceeded = 0
            importAllowsAutoOpen = false
            if total > 1 && succeeded > 0 {
                UX.success()
                store.infoMessage = AppText.text("已添加 \(succeeded) 个安装包")
            }
        }
    }

    private enum UnifiedOriginalEntry: Identifiable {
        case job(DownloadJob)
        #if canImport(TestFlightKit)
        case tf(TFProductItem)
        #endif

        var id: String {
            switch self {
            case .job(let job): return "job:" + job.id.uuidString
            #if canImport(TestFlightKit)
            case .tf(let item): return "tf:" + item.id
            #endif
            }
        }

        var sortName: String {
            switch self {
            case .job(let job): return job.app.name
            #if canImport(TestFlightKit)
            case .tf(let item): return item.displayName
            #endif
            }
        }

        var sortSize: Int64 {
            switch self {
            case .job(let job): return job.app.size
            #if canImport(TestFlightKit)
            case .tf(let item): return item.fileSize
            #endif
            }
        }

        var sortDate: Date {
            switch self {
            case .job(let job): return job.createdAt
            #if canImport(TestFlightKit)
            case .tf(let item): return item.modifiedAt
            #endif
            }
        }
    }

    @ViewBuilder private func originalSections(snapshot: LibrarySnapshot) -> some View {
        let unifiedOriginals = snapshot.unifiedOriginals
        let currentStandalone = snapshot.currentStandalone
        if unifiedOriginals.isEmpty && currentStandalone.isEmpty {
            Section {
                if term.isEmpty {
                    EmptyState(
                        title: "还没有原始 IPA",
                        message: "点右上角导入安装包，或从下载页获取应用。",
                        symbol: "shippingbox",
                        actionTitle: "导入 IPA"
                    ) { picking = true }
                } else {
                    EmptyState(
                        title: "没有匹配的应用包",
                        message: "试试换个关键词，或清除搜索条件。",
                        symbol: "magnifyingglass",
                        actionTitle: "清除搜索"
                    ) { term = "" }
                }
            }.listRowBackground(Color.clear)
        } else {
            if !unifiedOriginals.isEmpty {
                Section {
                    ForEach(unifiedOriginals) { entry in
                        switch entry {
                        case .job(let job):
                            originalJobRow(job)
                        #if canImport(TestFlightKit)
                        case .tf(let item):
                            tfProductRow(item)
                        #endif
                        }
                    }
                }
            }
            if !currentStandalone.isEmpty {
                Section {
                    ForEach(currentStandalone, id: \.self) { url in
                        standaloneRow(url)
                    }
                } header: {
                    if !unifiedOriginals.isEmpty { Text("本地文件") }
                }
            }
        }
    }

    #if canImport(TestFlightKit)
    private func tfProductRow(_ item: TFProductItem) -> some View {
        let knownSize = item.fileSize > 0 ? Int(item.fileSize) : nil
        let result = ui.attempts(url: item.fileURL, knownSize: knownSize).first
        let isProtected = ui.protects(url: item.fileURL, knownSize: knownSize)
        let hasOutput = result.flatMap { ui.currentOutput($0) } != nil
        let status = PackageStage.sourceSummary(
            checking: ui.detecting.contains(item.fileURL),
            detection: ui.detections[item.fileURL],
            latest: result,
            hasOutput: hasOutput
        )
        let sizeText = item.fileSize > 0 ? item.fileSize.byteLabel : ""
        let metadata = [item.versionBuildLabel, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        let row = PackageLibraryRow(
            name: item.displayName,
            icon: item.iconURL,
            metadata: metadata,
            status: status.text,
            symbol: status.symbol,
            color: status.color,
            isTestFlight: true,
            platform: item.nonPhonePlatformBadge
        )

        let suggestedExportName: String = {
            let ver = [item.shortVersion, item.buildVersion]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "_")
            return ver.isEmpty ? "\(item.displayName).ipa" : "\(item.displayName)_\(ver).ipa"
        }()

        return selectableRow(.tf(item.id), disabled: isProtected, content: { row }) {
            packageNavRow(route: .file(item.fileURL)) { row }
                .accessibilityIdentifier("packages.tf." + item.id)
                .revealActions(
                    id: "pkg.tf." + item.id,
                    enabled: !isProtected,
                    restored: tfProducts.recentlyRestoredBundleIDs.contains(item.id),
                    [
                        .delete(fills: true) {
                            guard !ui.protects(url: item.fileURL, knownSize: knownSize) else {
                                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                                return
                            }
                            do {
                                try store.removeTFProductWithUndo(item, fromPackages: true)
                            } catch {
                                store.errorMessage = error.localizedDescription
                            }
                        },
                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                            exportFile(item.fileURL, suggestedName: suggestedExportName, kind: .share)
                        }
                    ]
                )
                .contextMenu {
                    if item.canInstallOnCurrentDevice {
                        Button("安装", systemImage: "square.and.arrow.down") {
                            installingTFItem = item
                        }
                    }
                    if let output = result, DecryptOutcomeStyle(output) == .success, ui.currentOutput(output) != nil {
                        Button("查看解密结果", systemImage: "checkmark.circle") { ui.navigate(.record(output.id)) }
                        Button("重新解密", systemImage: "arrow.clockwise") { ui.requestStart(url: item.fileURL) }
                    } else if ui.detections[item.fileURL]?.state != .plain {
                        Button("解密 IPA", systemImage: "lock.open") { ui.requestStart(url: item.fileURL) }
                    }
                    Button("保存原始 IPA", systemImage: "folder") { exportFile(item.fileURL, suggestedName: suggestedExportName, kind: .save) }
                    Button("分享原始 IPA", systemImage: "square.and.arrow.up") { exportFile(item.fileURL, suggestedName: suggestedExportName, kind: .share) }
                    Button("重新检查", systemImage: "arrow.triangle.2.circlepath") { Task { await ui.detect(item.fileURL, force: true) } }
                    Button("删除原始 IPA", systemImage: "trash", role: .destructive) { requestDeleteTFProduct(item) }
                        .disabled(isProtected)
                }
        }
    }

    private func requestDeleteTFProduct(_ item: TFProductItem) {
        guard !ui.protects(url: item.fileURL) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        pendingDelete = .tfProduct(item)
    }
    #endif

    private func packageNavRow<Content: View>(route: PackageRoute, @ViewBuilder content: () -> Content) -> some View {
        Button {
            ui.push(route)
        } label: {
            HStack(spacing: 10) {
                content()
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(RevealRowButtonStyle())
    }

    @ViewBuilder private func selectableRow<Content: View, Active: View>(
        _ item: SelectionItem,
        disabled: Bool,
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
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(disabled)
        } else {
            active()
        }
    }

    @ViewBuilder
    private func originalJobRow(_ job: DownloadJob) -> some View {
        if let url = manager.fileURL(job) {
            let knownSize = job.app.size > 0 ? Int(job.app.size) : nil
            let result = ui.attempts(url: url, jobID: job.id, knownSize: knownSize).first
            let isProtected = ui.protects(job.id)
            let hasOutput = result.flatMap { ui.currentOutput($0) } != nil
            let status = PackageStage.sourceSummary(
                checking: ui.detecting.contains(url),
                detection: ui.detections[url],
                latest: result,
                hasOutput: hasOutput
            )
            let metadata = [job.conciseVersionLabel, job.app.size > 0 ? job.app.size.byteLabel : ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            let rowName = PackageStage.displayName(job.app.name)
            let jobPlatform: String? = (job.platformLabel == "tvOS" || job.platformLabel == "iPad") ? job.platformLabel : nil
            let row = PackageLibraryRow(
                name: rowName,
                icon: manager.packageIconURL(job) ?? job.app.iconURL,
                metadata: metadata,
                status: status.text,
                symbol: status.symbol,
                color: status.color,
                platform: jobPlatform
            )
            selectableRow(.job(job.id), disabled: isProtected, content: { row }) {
                packageNavRow(route: .source(job.id)) { row }
                    .revealActions(
                        id: "pkg.job." + job.id.uuidString,
                        enabled: !isProtected && !swipingDeleteJobs.contains(job.id),
                        restored: manager.recentlyRestoredIDs.contains(job.id),
                        [
                            .delete(fills: true) { swipeDeleteOriginalJob(job) },
                            RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                                exportFile(url, suggestedName: rowName + ".ipa", kind: .share)
                            }
                        ]
                    )
                    .contextMenu {
                        if job.canInstallOnCurrentDevice {
                            Button("安装", systemImage: "square.and.arrow.down") {
                                UX.tapLight()
                                installingJob = job
                            }
                        }
                        if let active = result, active.id == service.activeRecordID, service.isRunning {
                            Button("查看解密进度", systemImage: "circle.dotted") { ui.navigate(.record(active.id)) }
                        } else if let output = result, DecryptOutcomeStyle(output) == .success, ui.currentOutput(output) != nil {
                            Button("查看解密结果", systemImage: "checkmark.circle") { ui.navigate(.record(output.id)) }
                            Button("重新解密", systemImage: "arrow.clockwise") { ui.requestStart(url: url, job: job) }
                        } else if ui.detections[url]?.state != .plain {
                            Button("解密 IPA", systemImage: "lock.open") { ui.requestStart(url: url, job: job) }
                        }
                        Button("保存原始 IPA", systemImage: "folder") { exportFile(url, suggestedName: rowName + ".ipa", kind: .save) }
                        Button("分享原始 IPA", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: rowName + ".ipa", kind: .share) }
                        Button("重新检查", systemImage: "arrow.triangle.2.circlepath") { Task { await ui.detect(url, force: true) } }
                        Button("删除原始 IPA", systemImage: "trash", role: .destructive) { requestDeleteOriginalJob(job) }
                            .disabled(isProtected)
                    }
            }
        }
    }

    private func standaloneRow(_ url: URL) -> some View {
        let meta = ui.localMetadata[url]
        let displayName = PackageStage.displayName(meta?.name ?? url.deletingPathExtension().lastPathComponent)
        let bytes = meta?.bytes ?? 0
        let knownSize = bytes > 0 ? Int(bytes) : nil
        let result = ui.attempts(url: url, knownSize: knownSize).first
        let isProtected = ui.protects(url: url, knownSize: knownSize)
        let canonical = canonicalPath(for: url)
        let hasOutput = result.flatMap { ui.currentOutput($0) } != nil
        let status = PackageStage.sourceSummary(
            checking: ui.detecting.contains(url),
            detection: ui.detections[url],
            latest: result,
            hasOutput: hasOutput
        )
        let version = (meta?.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sizeText = bytes > 0 ? bytes.byteLabel : ""
        let metadata = [version.isEmpty ? "" : "v\(version)", sizeText, AppText.text("本地文件")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let row = PackageLibraryRow(
            name: displayName,
            icon: meta?.iconURL,
            metadata: metadata,
            status: status.text,
            symbol: status.symbol,
            color: status.color
        )

        return selectableRow(.standalone(url), disabled: isProtected, content: { row }) {
            packageNavRow(route: .file(url)) { row }
                .revealActions(
                    id: "pkg.file." + canonical,
                    enabled: !isProtected,
                    restored: packageRemovals.recentlyRestoredPaths.contains(canonical),
                    [
                        .delete(fills: true) { swipeDeleteStandaloneFile(url) },
                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                            exportFile(url, suggestedName: displayName + ".ipa", kind: .share)
                        }
                    ]
                )
                .contextMenu {
                    if let output = result, DecryptOutcomeStyle(output) == .success, ui.currentOutput(output) != nil {
                        Button("查看解密结果", systemImage: "checkmark.circle") { ui.navigate(.record(output.id)) }
                        Button("重新解密", systemImage: "arrow.clockwise") { ui.requestStart(url: url) }
                    } else if ui.detections[url]?.state != .plain {
                        Button("解密 IPA", systemImage: "lock.open") { ui.requestStart(url: url) }
                    }
                    Button("保存原始 IPA", systemImage: "folder") { exportFile(url, suggestedName: displayName + ".ipa", kind: .save) }
                    Button("分享原始 IPA", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: displayName + ".ipa", kind: .share) }
                    Button("重新检查", systemImage: "arrow.triangle.2.circlepath") { Task { await ui.detect(url, force: true) } }
                    Button("删除文件", systemImage: "trash", role: .destructive) { requestDeleteStandaloneFile(url) }
                        .disabled(isProtected)
                }
        }
    }

    @ViewBuilder private func productSections(snapshot: LibrarySnapshot) -> some View {
        let currentOutputs = snapshot.currentOutputs
        let currentOrphans = snapshot.currentOrphans
        let partitioned: (verified: [DecryptRecord], review: [DecryptRecord]) = {
            var verified: [DecryptRecord] = []
            var review: [DecryptRecord] = []
            for record in currentOutputs {
                if DecryptOutcomeStyle(record) == .success { verified.append(record) }
                else { review.append(record) }
            }
            return (verified, review)
        }()
        let verified = partitioned.verified
        let review = partitioned.review
        if verified.isEmpty && review.isEmpty && currentOrphans.isEmpty {
            Section {
                if term.isEmpty {
                    EmptyState(
                        title: "还没有解密产物",
                        message: "在「原始 IPA」中选择应用发起解密，完成后产物会出现在这里。",
                        symbol: "lock.open",
                        actionTitle: "查看原始 IPA"
                    ) { products = false }
                } else {
                    EmptyState(
                        title: "没有匹配的应用包",
                        message: "试试换个关键词，或清除搜索条件。",
                        symbol: "magnifyingglass",
                        actionTitle: "清除搜索"
                    ) { term = "" }
                }
            }.listRowBackground(Color.clear)
        } else {
            if !verified.isEmpty {
                Section("校验通过") {
                    ForEach(verified) { record in productRow(record) }
                }
            }
            if !review.isEmpty {
                Section("需要检查") {
                    ForEach(review) { record in productRow(record) }
                }
            }
            if !currentOrphans.isEmpty {
                Section {
                    ForEach(currentOrphans, id: \.self) { url in
                        let row = PackageLibraryRow(
                            name: url.deletingPathExtension().lastPathComponent,
                            icon: nil,
                            metadata: AppText.text("缺少处理记录"),
                            status: AppText.text("尚未确认校验结果"),
                            symbol: "questionmark.circle"
                        )
                        let canonical = canonicalPath(for: url)
                        selectableRow(.orphan(url), disabled: service.isRunning, content: { row }) {
                            packageNavRow(route: .unlinked(url)) { row }
                                .revealActions(
                                    id: "pkg.orphan." + canonical,
                                    enabled: !service.isRunning,
                                    restored: packageRemovals.recentlyRestoredPaths.contains(canonical),
                                    [
                                        .delete(fills: true) { swipeDeleteUnlinkedFile(url) },
                                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                                            exportFile(url, suggestedName: url.lastPathComponent, kind: .share)
                                        }
                                    ]
                                )
                                .contextMenu {
                                    Button("保存未验证的 IPA…", systemImage: "folder") { exportFile(url, suggestedName: url.lastPathComponent, kind: .save) }
                                    Button("分享未验证的 IPA…", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: url.lastPathComponent, kind: .share) }
                                    Button("删除文件", systemImage: "trash", role: .destructive) { pendingDelete = .unlinkedFile(url) }
                                        .disabled(service.isRunning)
                                }
                        }
                    }
                } header: { Text("未关联文件") } footer: { Text("记录移除后文件仍会保留，不能据此确认过去的解密和校验结果。") }
            }
        }
    }

    private func productRow(_ record: DecryptRecord) -> some View {
        let style = DecryptOutcomeStyle(record)
        let job = ui.job(for: record, manager: manager)
        let source = ui.source(for: record, job: job, manager: manager)
        #if canImport(TestFlightKit)
        let tfItem = source.flatMap { tfProducts.item(forFile: $0) }
        let resolvedName = job?.app.name ?? tfItem?.displayName ?? record.appName
        let isTF = record.isTestFlight == true || tfItem != nil || source?.path.contains("/TestFlight/") == true
        let tfVersionLabel = tfItem?.versionBuildLabel ?? ""
        #else
        let resolvedName = job?.app.name ?? record.appName
        let isTF = record.isTestFlight == true
        let tfVersionLabel = ""
        #endif
        let cleanName = PackageStage.displayName(resolvedName)
        let rawVersion = (record.version ?? job?.app.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let versionLabel = !tfVersionLabel.isEmpty ? tfVersionLabel : (rawVersion.isEmpty ? "" : "v\(rawVersion)")
        let sizeText = record.outputBytes.map { Int64($0).byteLabel } ?? ""
        let metadata = [versionLabel, sizeText].filter { !$0.isEmpty }.joined(separator: " · ")
        let outputURL = ui.currentOutput(record)
        let suggestedName = [cleanName, record.version].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "_")
            + (record.verification == .clean ? "_decrypted.ipa" : "_PARTIAL.ipa")
        let productPlatform: String? = {
            #if canImport(TestFlightKit)
            if let badge = tfItem?.nonPhonePlatformBadge { return badge }
            #endif
            if let label = job?.platformLabel, label == "tvOS" || label == "iPad" { return label }
            return nil
        }()
        let row = PackageLibraryRow(
            name: cleanName,
            icon: ui.iconURL(for: record, job: job, source: source, manager: manager),
            metadata: metadata,
            status: style.title,
            symbol: style.symbol,
            color: style.color,
            trailingNote: record.finishedAt.map { Self.shortTimeFormatter.string(from: $0) },
            isTestFlight: isTF,
            platform: productPlatform
        )

        return selectableRow(.output(record.id), disabled: service.isRunning, content: { row }) {
            packageNavRow(route: .record(record.id)) { row }
                .revealActions(
                    id: "pkg.out." + record.id.uuidString,
                    enabled: !service.isRunning && outputURL != nil,
                    restored: packageRemovals.recentlyRestoredRecordIDs.contains(record.id),
                    [
                        .delete(fills: true) {
                            if let url = outputURL { swipeDeleteOutput(record: record, url: url) }
                        },
                        RevealAction(title: "分享", systemImage: "square.and.arrow.up", tint: .blue, role: nil) {
                            if let url = outputURL, style == .success {
                                exportFile(url, suggestedName: suggestedName, kind: .share)
                            } else {
                                ui.navigate(.record(record.id))
                            }
                        }
                    ]
                )
                .contextMenu {
                    if let url = outputURL {
                        if style == .success {
                            Button("保存到文件", systemImage: "folder") { exportFile(url, suggestedName: suggestedName, kind: .save) }
                            Button("分享 IPA", systemImage: "square.and.arrow.up") { exportFile(url, suggestedName: suggestedName, kind: .share) }
                        } else {
                            Button("查看详情并导出…", systemImage: "exclamationmark.triangle") { ui.navigate(.record(record.id)) }
                        }
                    }
                    if let source {
                        Button("重新解密", systemImage: "arrow.clockwise") { ui.requestStart(url: source, job: job) }
                    }
                    Button("删除产物文件", systemImage: "trash", role: .destructive) {
                        if let url = outputURL { pendingDelete = .outputRecord(record, url) }
                    }.disabled(service.isRunning || outputURL == nil)
                    let removeRecordSymbol: String = {
                        if #available(iOS 17, *) { return "clock.badge.xmark" }
                        return "trash"
                    }()
                    Button("移除处理记录", systemImage: removeRecordSymbol, role: .destructive) {
                        records.remove(id: record.id)
                        ui.markFilesChanged()
                    }.disabled(service.activeRecordID == record.id && service.isRunning)
                }
        }
    }

    // MARK: - Deletion & Export Helpers

    private var deleteTitle: LocalizedStringKey {
        switch pendingDelete {
        case .originalJob: return "删除原始 IPA？"
        case .standaloneFile, .unlinkedFile: return "删除这个文件？"
        case .outputRecord: return "删除产物文件？"
        #if canImport(TestFlightKit)
        case .tfProduct: return "删除 TestFlight 安装包？"
        #endif
        case nil: return "删除？"
        }
    }

    private var deleteMessage: LocalizedStringKey? {
        switch pendingDelete {
        case .originalJob: return "对应下载任务和原始文件会一并移除。解密产物和处理记录保留。"
        case .standaloneFile: return "将从设备删除这个 IPA 文件，处理记录保留。"
        case .outputRecord: return "只删除当前产物，原始 IPA 和处理记录保留。"
        case .unlinkedFile: return "将从设备删除这个未关联文件。"
        #if canImport(TestFlightKit)
        case .tfProduct: return "已下载的 TestFlight 安装包会被删除，TestFlight 页对应应用将同步恢复为「获取」。"
        #endif
        case nil: return nil
        }
    }

    private var deleteConfirmTitle: LocalizedStringKey {
        switch pendingDelete {
        case .originalJob: return "删除原始 IPA"
        case .outputRecord: return "删除产物文件"
        #if canImport(TestFlightKit)
        case .tfProduct: return "删除文件"
        #endif
        case .standaloneFile, .unlinkedFile, nil: return "删除文件"
        }
    }

    private func swipeDeleteOriginalJob(_ job: DownloadJob) {
        guard !swipingDeleteJobs.contains(job.id) else { return }
        guard !ui.protects(job.id) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        withAnimation(UX.motion(reduceMotion)) { _ = swipingDeleteJobs.insert(job.id) }
        Task { @MainActor in
            defer { _ = withAnimation(UX.motion(reduceMotion)) { swipingDeleteJobs.remove(job.id) } }
            do {
                try await SAPSigner.$userInitiated.withValue(true) {
                    try await store.removeDownloadWithUndo(job.id, fromPackages: true)
                }
            } catch is CancellationError {
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func swipeDeleteStandaloneFile(_ url: URL) {
        guard !ui.protects(url: url) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removePackageFileWithUndo(url)
            let target = PackageOutputPolicy.canonicalPath(url)
            withAnimation(UX.motion(reduceMotion)) {
                standalone.removeAll { PackageOutputPolicy.canonicalPath($0) == target }
            }
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func swipeDeleteOutput(record: DecryptRecord, url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removeDecryptOutputWithUndo(recordID: record.id, fileURL: url)
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func swipeDeleteUnlinkedFile(_ url: URL) {
        guard !service.isRunning else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        do {
            try store.removePackageFileWithUndo(url)
            let target = PackageOutputPolicy.canonicalPath(url)
            withAnimation(UX.motion(reduceMotion)) {
                orphanedOutputs.removeAll { PackageOutputPolicy.canonicalPath($0) == target }
            }
        } catch {
            store.errorMessage = error.localizedDescription
        }
    }

    private func requestDeleteOriginalJob(_ job: DownloadJob) {
        guard !ui.protects(job.id) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        pendingDelete = .originalJob(job)
    }

    private func requestDeleteStandaloneFile(_ url: URL) {
        guard !ui.protects(url: url) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        pendingDelete = .standaloneFile(url)
    }

    private func executeDelete(_ item: PendingDelete) {
        switch item {
        case .originalJob(let job):
            guard !ui.protects(job.id) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                do {
                    _ = try await manager.removeBatch([job.id])
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除原始 IPA")
                } catch { store.errorMessage = error.localizedDescription }
            }
        case .standaloneFile(let url):
            guard !ui.protects(url: url) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.removeItem(at: url) }.value
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除文件")
                } catch { store.errorMessage = error.localizedDescription }
            }
        case .outputRecord(let record, let url):
            guard !service.isRunning else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.removeItem(at: url) }.value
                    records.update(id: record.id) { $0.outputIdentity = "removed" }
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除产物文件")
                } catch { store.errorMessage = error.localizedDescription }
            }
        case .unlinkedFile(let url):
            guard !service.isRunning else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.removeItem(at: url) }.value
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除文件")
                } catch { store.errorMessage = error.localizedDescription }
            }
        #if canImport(TestFlightKit)
        case .tfProduct(let item):
            guard !ui.protects(url: item.fileURL) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            Task { @MainActor in
                await tfProducts.deleteAsync(item)
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除原始 IPA")
            }
        #endif
        }
    }

    private var selectedShareURLs: [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        for item in selection {
            let resolved: URL?
            switch item {
            case .job(let id):
                resolved = originals.first(where: { $0.id == id }).flatMap { manager.fileURL($0) }
            case .standalone(let url):
                resolved = url
            case .output(let id):
                resolved = outputs.first(where: { $0.id == id }).flatMap { ui.currentOutput($0) }
            case .orphan(let url):
                resolved = url
            #if canImport(TestFlightKit)
            case .tf(let tfID):
                resolved = filteredTFItems.first(where: { $0.id == tfID })?.fileURL
            #endif
            }
            if let url = resolved, seen.insert(PackageOutputPolicy.canonicalPath(url)).inserted {
                urls.append(url)
            }
        }
        return urls
    }

    private var selectedInstallableTargets: [BatchInstallTarget] {
        var targets: [BatchInstallTarget] = []
        var seen = Set<String>()
        for item in selection {
            let candidate: BatchInstallTarget?
            switch item {
            case .job(let id):
                if let job = originals.first(where: { $0.id == id }),
                   let url = manager.fileURL(job),
                   url.pathExtension.lowercased() == "ipa" {
                    candidate = BatchInstallTarget(
                        url: url,
                        name: job.app.name.isEmpty ? url.deletingPathExtension().lastPathComponent : job.app.name,
                        bundleID: job.app.bundleID,
                        source: .appStore,
                        cleanupJobID: job.id
                    )
                } else { candidate = nil }
            case .standalone(let url):
                if url.pathExtension.lowercased() == "ipa" {
                    let meta = ui.localMetadata[url]
                    candidate = BatchInstallTarget(
                        url: url,
                        name: PackageStage.displayName(meta?.name ?? url.deletingPathExtension().lastPathComponent),
                        bundleID: meta?.bundleID ?? "",
                        source: .local
                    )
                } else { candidate = nil }
            case .output(let id):
                if let record = outputs.first(where: { $0.id == id }),
                   let url = ui.currentOutput(record),
                   url.pathExtension.lowercased() == "ipa" {
                    candidate = BatchInstallTarget(
                        url: url,
                        name: record.appName.isEmpty ? url.deletingPathExtension().lastPathComponent : record.appName,
                        bundleID: record.bundleID ?? "",
                        source: record.isTestFlight == true ? .testFlight : .local
                    )
                } else { candidate = nil }
            case .orphan(let url):
                if url.pathExtension.lowercased() == "ipa" {
                    let meta = ui.localMetadata[url]
                    candidate = BatchInstallTarget(
                        url: url,
                        name: PackageStage.displayName(meta?.name ?? url.deletingPathExtension().lastPathComponent),
                        bundleID: meta?.bundleID ?? "",
                        source: .local
                    )
                } else { candidate = nil }
            #if canImport(TestFlightKit)
            case .tf(let tfID):
                if let tf = filteredTFItems.first(where: { $0.id == tfID }),
                   tf.fileURL.pathExtension.lowercased() == "ipa" {
                    candidate = BatchInstallTarget(
                        url: tf.fileURL,
                        name: tf.displayName,
                        bundleID: tf.bundleID,
                        source: .testFlight,
                        cleanupTFItem: tf
                    )
                } else { candidate = nil }
            #endif
            }
            if let target = candidate, seen.insert(PackageOutputPolicy.canonicalPath(target.url)).inserted {
                targets.append(target)
            }
        }
        return targets
    }

    private var selectedDecryptTargets: [FairPlayService.BatchItem] {
        guard !products else { return [] }
        var items: [FairPlayService.BatchItem] = []
        var seen = Set<String>()
        for item in selection {
            let candidate: FairPlayService.BatchItem?
            switch item {
            case .job(let id):
                if let job = originals.first(where: { $0.id == id }),
                   let url = manager.fileURL(job),
                   url.pathExtension.lowercased() == "ipa" {
                    let name = job.app.name.isEmpty ? url.deletingPathExtension().lastPathComponent : job.app.name
                    candidate = FairPlayService.BatchItem(source: url, displayName: name, appName: job.app.name, jobID: job.id)
                } else { candidate = nil }
            case .standalone(let url):
                if url.pathExtension.lowercased() == "ipa" {
                    let meta = ui.localMetadata[url]
                    let name = PackageStage.displayName(meta?.name ?? url.deletingPathExtension().lastPathComponent)
                    candidate = FairPlayService.BatchItem(source: url, displayName: name, appName: name, jobID: nil)
                } else { candidate = nil }
            #if canImport(TestFlightKit)
            case .tf(let tfID):
                if let tf = filteredTFItems.first(where: { $0.id == tfID }),
                   tf.fileURL.pathExtension.lowercased() == "ipa" {
                    candidate = FairPlayService.BatchItem(source: tf.fileURL, displayName: tf.displayName, appName: tf.displayName, jobID: nil)
                } else { candidate = nil }
            #endif
            case .output, .orphan:
                candidate = nil
            }
            if let candidate, seen.insert(PackageOutputPolicy.canonicalPath(candidate.source)).inserted {
                items.append(candidate)
            }
        }
        return items
    }

    private func executeBatchDecrypt() {
        let targets = selectedDecryptTargets
        guard !targets.isEmpty else { return }
        selection.removeAll()
        editing = false
        service.enqueueBatch(targets)
        UX.success()
        store.infoMessage = AppText.text("已将 \(targets.count) 个安装包加入解密队列")
    }

    private func executeBatchShare() {
        let urls = selectedShareURLs
        guard !urls.isEmpty else { return }
        batchShareSheet = BatchSharePayload(urls: urls)
    }

    private func executeBatchInstall() {
        let targets = selectedInstallableTargets
        guard !targets.isEmpty, batchInstallProgress == nil else { return }
        selection.removeAll()
        editing = false
        batchInstallTask?.cancel()
        batchInstallTask = Task { @MainActor in
            defer {
                batchInstallProgress = nil
                batchInstallTask = nil
            }
            var succeeded = 0
            var failures: [String] = []
            var cleanableSucceeded: [BatchInstallTarget] = []
            for (idx, target) in targets.enumerated() {
                if Task.isCancelled { break }
                batchInstallProgress = BatchInstallProgress(
                    currentIndex: idx + 1,
                    total: targets.count,
                    currentName: target.name,
                    phaseText: AppText.text("准备安装…")
                )
                let resolvedBundleID: String = await {
                    if !target.bundleID.isEmpty { return target.bundleID }
                    let fileURL = target.url
                    return await Task.detached(priority: .utility) {
                        (try? PackageService.inspect(fileURL))?.bundleID ?? ""
                    }.value
                }()
                do {
                    _ = try await InstallCoordinator.shared.accept(
                        package: target.url,
                        bundleID: resolvedBundleID,
                        source: target.source,
                        method: .native
                    ) { statusText in
                        Task { @MainActor in
                            if var current = self.batchInstallProgress, current.currentIndex == idx + 1 {
                                current.phaseText = statusText
                                self.batchInstallProgress = current
                            }
                        }
                    }
                    succeeded += 1
                    switch store.settings.postInstallPackagePolicy {
                    case .delete:
                        if let cleanupJobID = target.cleanupJobID {
                            try? manager.remove(cleanupJobID)
                        }
                        #if canImport(TestFlightKit)
                        if let tfItem = target.cleanupTFItem {
                            await TFProductIndex.shared.deleteAsync(tfItem)
                            ui.markFilesChanged()
                        }
                        #endif
                    case .ask:
                        #if canImport(TestFlightKit)
                        let canClean = target.cleanupJobID != nil || target.cleanupTFItem != nil
                        #else
                        let canClean = target.cleanupJobID != nil
                        #endif
                        if canClean { cleanableSucceeded.append(target) }
                    case .keep:
                        break
                    }
                } catch is CancellationError {
                    break
                } catch {
                    failures.append("\(target.name)：\(error.localizedDescription)")
                }
            }
            InstalledAppSnapshotStore.shared.refreshSilentlyIfNeeded(force: true)
            if succeeded > 0 && failures.isEmpty {
                UX.success()
                store.infoMessage = AppText.text("批量安装完成：成功 \(succeeded) 个")
            } else if succeeded > 0 {
                UX.warning()
                store.infoMessage = AppText.text("批量安装完成：成功 \(succeeded) 个，失败 \(failures.count) 个")
                store.errorMessage = failures.first
            } else if let first = failures.first {
                UX.error()
                store.errorMessage = first
            }
            if !cleanableSucceeded.isEmpty {
                pendingBatchCleanupTargets = cleanableSucceeded
            }
        }
    }

    private func executeBatchDelete() {
        let targets = selection
        selection.removeAll()
        editing = false
        guard !targets.isEmpty else { return }

        var jobIDs: [UUID] = []
        var fileURLs: [URL] = []
        var outputRecordIDs: [UUID] = []
        #if canImport(TestFlightKit)
        var tfBundles: [String] = []
        #endif
        for item in targets {
            switch item {
            case .job(let id):
                if !ui.protects(id) { jobIDs.append(id) }
            case .standalone(let url):
                if !ui.protects(url: url) { fileURLs.append(url) }
            case .output(let id):
                if !service.isRunning { outputRecordIDs.append(id) }
            case .orphan(let url):
                if !service.isRunning { fileURLs.append(url) }
            #if canImport(TestFlightKit)
            case .tf(let bundle):
                tfBundles.append(bundle)
            #endif
            }
        }

        Task { @MainActor in
            var removed = 0
            var firstError: Error?
            if !jobIDs.isEmpty {
                do { removed += try await manager.removeBatch(Set(jobIDs)) }
                catch { firstError = firstError ?? error }
            }
            #if canImport(TestFlightKit)
            for tfID in tfBundles {
                if let item = tfProducts.items.first(where: { $0.id == tfID }),
                   !ui.protects(url: item.fileURL) {
                    await tfProducts.deleteAsync(item)
                    removed += 1
                }
            }
            #endif
            for url in fileURLs {
                do {
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.removeItem(at: url) }.value
                    removed += 1
                } catch { firstError = firstError ?? error }
            }
            for id in outputRecordIDs {
                guard !service.isRunning,
                      let record = records.records.first(where: { $0.id == id }),
                      let url = ui.currentOutput(record) else { continue }
                do {
                    try await Task.detached(priority: .userInitiated) { try FileManager.default.removeItem(at: url) }.value
                    records.update(id: id) { $0.outputIdentity = "removed" }
                    removed += 1
                } catch { firstError = firstError ?? error }
            }
            if removed > 0 {
                ui.markFilesChanged()
                store.infoMessage = AppText.text("已删除 \(removed) 个应用包")
            }
            if let firstError {
                store.errorMessage = firstError.localizedDescription
            }
        }
    }

    private func exportFile(_ url: URL, suggestedName: String, kind: PackageFilePresentation.Kind) {
        Task { @MainActor in
            do { presentation = try await PackageFileActions.prepareAsync(url, name: suggestedName, kind: kind) }
            catch { store.errorMessage = error.localizedDescription }
        }
    }

    // MARK: - Search & Scanning

    private func matches(_ values: [String]) -> Bool {
        term.isEmpty || values.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    private func scheduleRefreshFiles(debounceMs: Int, invalidateCaches: Bool) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor in
            if debounceMs > 0 {
                try? await compatSleep(milliseconds: Double(debounceMs))
                guard !Task.isCancelled else { return }
            }
            await refreshFiles(invalidateCaches: invalidateCaches)
        }
    }

    private func refreshFiles(invalidateCaches: Bool = false) async {
        if invalidateCaches {
            records.invalidateFileCaches()
            await manager.revalidatePackageURLsAsync()
        }
        let jobURLs = manager.jobs.compactMap { manager.fileURL($0) }
        let knownOutputURLs = records.records.compactMap { ui.currentOutput($0) }
        let docs = FairPlayEnvironment.documentsDirectory
        let output = records.outputDirectory
        let scanned = await Task.detached(priority: .utility) { () -> ([URL], [URL], [URL: String]) in
            let sourcePaths = Set(jobURLs.map(PackageOutputPolicy.canonicalPath))
            let knownOutputPaths = Set(knownOutputURLs.map(PackageOutputPolicy.canonicalPath))
            let fm = FileManager.default
            var resolvedPaths: [URL: String] = [:]
            let sources = [docs, docs.appendingPathComponent("Packages")].flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
            }.filter { url in
                guard url.pathExtension.lowercased() == "ipa" else { return false }
                let canonical = PackageOutputPolicy.canonicalPath(url)
                guard !sourcePaths.contains(canonical) else { return false }
                resolvedPaths[url] = canonical
                return true
            }
            let outputs = PackageOutputPolicy.unlinkedOutputs(in: output, knownOutputPaths: knownOutputPaths, fileManager: fm)
            for url in outputs {
                resolvedPaths[url] = PackageOutputPolicy.canonicalPath(url)
            }
            return (sources.sorted { $0.lastPathComponent < $1.lastPathComponent }, outputs, resolvedPaths)
        }.value
        guard !Task.isCancelled else { return }
        if canonicalPaths != scanned.2 { canonicalPaths = scanned.2 }
        if standalone != scanned.0 { standalone = scanned.0 }
        if orphanedOutputs != scanned.1 { orphanedOutputs = scanned.1 }
        #if canImport(TestFlightKit)
        tfProducts.refresh()
        #endif
        var detectTargets: [URL] = []
        detectTargets.reserveCapacity(allOriginals.count + scanned.0.count + 8)
        for job in allOriginals {
            if let url = manager.fileURL(job) { detectTargets.append(url) }
        }
        #if canImport(TestFlightKit)
        for item in tfProducts.items {
            detectTargets.append(item.fileURL)
        }
        #endif
        detectTargets.append(contentsOf: scanned.0)
        await ui.detectBatch(detectTargets, loadMetadataFor: scanned.0)
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        importing = true
        importTotal = urls.count
        importProcessed = 0
        importSucceeded = 0
        importAllowsAutoOpen = urls.count == 1
        products = false
        term = ""
        importIssue = nil
        Task { @MainActor in
            for url in urls {
                let before = Set(manager.jobs.map(\.id))
                do {
                    try await manager.importFile(url)
                    importedIDs.formUnion(Set(manager.jobs.map(\.id)).subtracting(before))
                } catch {
                    importIssue = (importIssue.map { $0 + "\n" } ?? "") + url.lastPathComponent + ": " + error.localizedDescription
                }
                importProcessed += 1
                DocumentImportReader.cleanupImportedCopyIfTemporary(url)
            }
            importing = false
            finishImports()
            await refreshFiles()
        }
    }
}

struct DecryptOptionsView: View {
    @ObservedObject private var service = FairPlayHub.shared.service
    var body: some View {
        Form {
            Section {
                Toggle("下载完成后自动解密", isOn: $service.autoDecryptOnComplete)
            } footer: {
                Text("仅在专业模式开启时生效。同一时间处理一份 IPA；已有产物或其他任务正在运行时不会自动开始，也不会排队或覆盖文件。")
            }
            Section {
                Toggle("解密后清理商店与账号信息", isOn: $service.stripStoreMetadata)
            } footer: {
                Text("默认开启。完全解密时会自动清理商店购买记录、Apple ID 信息与原加密授权文件，避免导出或分享时暴露账号信息；部分解密仍保留原授权文件。")
            }
            Section {
                NavigationLink {
                    FairPlayModelManagerView()
                } label: {
                    Label("SINF 授权模型管理", systemImage: "key.horizontal")
                }
            } footer: {
                Text("导入 4184 字节 FPSENR2 账号模型或 16 字节经典 credential.bin 凭据后，可在原始 IPA 详情页一键转移 SINF 授权，或直接纯离线解密对应账号的 IPA。")
            }
        }
        .toolPage()
        .toggleStyle(TintedSwitchToggleStyle())
        .navigationTitle("处理选项")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct UnlinkedPackageView: View {
    let url: URL
    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var ui = FairPlayPresentation.shared
    @State private var presentation: PackageFilePresentation?
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: url.lastPathComponent).font(.body.weight(.medium)).textSelection(.enabled)
                    Text("缺少处理记录，尚未确认校验结果。").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            Section {
                NavigationLink { PackageInfoView(file: url) } label: { Label("安装包信息", systemImage: "info.circle") }
                Button("保存未验证的 IPA…", systemImage: "folder") { export(.save) }.disabled(service.isRunning)
                Button("分享未验证的 IPA…", systemImage: "square.and.arrow.up") { export(.share) }.disabled(service.isRunning)
            }
            Section {
                Button("删除文件", systemImage: "trash", role: .destructive) { deleting = true }.disabled(service.isRunning)
            }
        }
        .toolPage()
        .navigationTitle("未关联文件")
        .navigationBarTitleDisplayMode(.inline)
        .packageFilePresenter($presentation)
        .actionConfirmation(isPresented: $deleting, title: "删除这个文件？", message: "将从设备删除这个未关联文件。", confirmTitle: "删除文件") {
            guard !service.isRunning else { return }
            let targetURL = url
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try FileManager.default.removeItem(at: targetURL)
                    }.value
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除文件")
                    dismiss()
                } catch { store.errorMessage = error.localizedDescription }
            }
        }
    }
    private func export(_ kind: PackageFilePresentation.Kind) {
        let targetURL = url
        Task { @MainActor in
            do { presentation = try await PackageFileActions.prepareAsync(targetURL, kind: kind) }
            catch { store.errorMessage = error.localizedDescription }
        }
    }
}
