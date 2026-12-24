import SwiftUI

struct PackageSourceDetailView: View {
    var jobID: UUID? = nil
    var file: URL? = nil
    @EnvironmentObject private var manager: DownloadManager
    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var ui = FairPlayPresentation.shared
    @ObservedObject private var service = FairPlayHub.shared.service
    @ObservedObject private var records = DecryptRecordStore.shared
    @State private var presentation: PackageFilePresentation?
    @State private var confirmingDelete = false
    @State private var deleting = false
    @State private var quickBuildInfo: QuickBuildInfo?
    @State private var quickBuildInfoLoaded = false
    @State private var fileExistsCache: Bool?
    @Environment(\.dismiss) private var dismiss

    private var job: DownloadJob? { manager.jobs.first { $0.id == jobID } }
    private var url: URL? { job.flatMap { manager.fileURL($0) } ?? file }
    private var exists: Bool {
        if let cached = fileExistsCache { return cached }
        guard let resolved = url else { return false }
        if job != nil { return true }
        return FileManager.default.fileExists(atPath: resolved.path)
    }
    private var attempts: [DecryptRecord] { url.map { ui.attempts(url: $0, jobID: jobID) } ?? [] }
    private var localMeta: StandalonePackageMeta? { url.flatMap { ui.localMetadata[$0] } }
    #if canImport(TestFlightKit)
    private var tfItem: TFProductItem? { url.flatMap { TFProductIndex.shared.item(forFile: $0) } }
    #endif

    private var name: String {
        #if canImport(TestFlightKit)
        let tfName = tfItem?.displayName
        #else
        let tfName: String? = nil
        #endif
        return PackageStage.displayName(
            job?.app.name
                ?? tfName
                ?? localMeta?.name
                ?? url?.deletingPathExtension().lastPathComponent
                ?? AppText.text("原始 IPA")
        )
    }

    private var subtitleText: String {
        let version: String
        let bytes: Int64
        if let job {
            version = job.conciseVersionLabel
            bytes = job.app.size
        } else {
            #if canImport(TestFlightKit)
            if let tfItem {
                version = tfItem.versionBuildLabel
                bytes = tfItem.fileSize
                return [version, bytes > 0 ? bytes.byteLabel : ""].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            #endif
            let v = (localMeta?.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            version = v.isEmpty ? "" : "v\(v)"
            bytes = localMeta?.bytes ?? 0
        }
        return [version, bytes > 0 ? bytes.byteLabel : ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var iconURL: URL? {
        if let job { return manager.packageIconURL(job) ?? job.app.iconURL }
        if let icon = localMeta?.iconURL { return icon }
        #if canImport(TestFlightKit)
        if let icon = tfItem?.iconURL { return icon }
        #endif
        return nil
    }

    private var activeAttempt: DecryptRecord? {
        guard service.isRunning else { return nil }
        return attempts.first { $0.id == service.activeRecordID }
    }

    private var latestCleanOutput: DecryptRecord? {
        attempts.first { DecryptOutcomeStyle($0) == .success && ui.currentOutput($0) != nil }
    }

    var body: some View {
        let resolvedURL = url
        let fileAvailable = exists && resolvedURL != nil
        List {
            heroSection
            if fileAvailable, let resolvedURL {
                if ui.detections[resolvedURL]?.state != .plain {
                    Section {
                        Toggle("解密后清理商店与账号信息", isOn: $service.stripStoreMetadata)
                            .disabled(service.isRunning)
                            .accessibilityIdentifier("source.strip-store-metadata")
                    } footer: {
                        Text("默认开启。完全解密时会自动清理商店购买记录、Apple ID 信息与原加密授权文件；部分解密仍保留原授权文件。")
                    }
                }
                detailsSection(resolvedURL)
                exportSection
            }
            if !attempts.isEmpty {
                Section("处理记录") {
                    ForEach(attempts) { record in
                        let style = DecryptOutcomeStyle(record)
                        CompatNavigationLink(value: PackageRoute.record(record.id)) {
                            HStack(spacing: 12) {
                                Image(systemName: style.symbol)
                                    .foregroundStyle(style.color)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: style.title).font(.body)
                                    Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            if fileAvailable {
                Section {
                    Button("删除原始 IPA", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                        .disabled(isProtected || deleting)
                }
            }
        }
        .toolPage()
        .navigationTitle("原始 IPA")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if fileAvailable, let resolvedURL {
                ToolbarItem(placement: .compatibleTopBarTrailing) {
                    Menu {
                        Button("重新检查", systemImage: "arrow.clockwise") {
                            Task { await ui.detect(resolvedURL, force: true) }
                        }.disabled(ui.detecting.contains(resolvedURL))
                        if ui.detections[resolvedURL]?.state != .plain {
                            Button("重新解密", systemImage: "lock.open") { ui.requestStart(url: resolvedURL, job: job) }
                        }
                        Button("删除原始 IPA", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                            .disabled(isProtected || deleting)
                    } label: {
                        Image(systemName: UX.toolbarMoreSymbol)
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        }
        .task(id: resolvedURL) {
            quickBuildInfoLoaded = false
            guard let resolvedURL else {
                fileExistsCache = false
                quickBuildInfo = nil
                quickBuildInfoLoaded = true
                return
            }
            let present = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: resolvedURL.path)
            }.value
            guard !Task.isCancelled else { return }
            fileExistsCache = present
            if present {
                if job == nil { await ui.loadMetadata(for: resolvedURL) }
                let info = await Task.detached(priority: .utility) { PackageInfoService.quickBuildInfo(resolvedURL) }.value
                guard !Task.isCancelled else { return }
                quickBuildInfo = info
                quickBuildInfoLoaded = true
                await ui.detect(resolvedURL)
            } else {
                quickBuildInfo = nil
                quickBuildInfoLoaded = true
            }
        }
        .onAppear {
            MicroHintStore.shared.complete(.packagesSegmentIntro)
        }
        .packageFilePresenter($presentation)
        .actionConfirmation(
            isPresented: $confirmingDelete,
            title: "删除原始 IPA？",
            message: deleteConfirmationMessage,
            confirmTitle: "删除原始 IPA"
        ) {
            remove()
        }
    }

    private var deleteConfirmationMessage: LocalizedStringKey {
        if job != nil {
            return "对应下载任务和原始文件会一并移除。已生成的解密文件和记录会保留。"
        }
        #if canImport(TestFlightKit)
        if tfItem != nil {
            return "已下载的 TestFlight 安装包会被删除，TestFlight 页对应应用将恢复为「获取」。已生成的解密文件和记录会保留。"
        }
        #endif
        return "将从设备删除这个原始 IPA 文件。已生成的解密文件和记录会保留。"
    }

    private var isProtected: Bool {
        if let job, ui.protects(job.id) { return true }
        if let url, ui.protects(url: url) { return true }
        return false
    }

    private var heroSection: some View {
        Section {
            VStack(spacing: 14) {
                AppIcon(url: iconURL, size: 80)
                VStack(spacing: 4) {
                    Text(verbatim: name)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                    let isTF: Bool = {
                        #if canImport(TestFlightKit)
                        return tfItem != nil || url?.path.contains("/TestFlight/") == true
                        #else
                        return false
                        #endif
                    }()
                    let clientPlatform: String? = {
                        #if canImport(TestFlightKit)
                        if let p = tfItem?.clientPlatformKey { return p }
                        #endif
                        if let p = quickBuildInfo?.platformKey { return p }
                        if let label = job?.platformLabel, label != "IPA" { return label }
                        return nil
                    }()
                    if isTF || clientPlatform != nil || !subtitleText.isEmpty {
                        HStack(spacing: 5) {
                            if isTF {
                                TestFlightIcon(size: 14)
                            }
                            if let clientPlatform {
                                PlatformGlyph(platform: clientPlatform, size: 14)
                            }
                            if !subtitleText.isEmpty {
                                Text(verbatim: subtitleText)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if exists, let url {
                    let status = PackageStage.sourceSummary(
                        checking: ui.detecting.contains(url),
                        detection: ui.detections[url],
                        latest: attempts.first,
                        hasOutput: latestCleanOutput != nil
                    )
                    Label {
                        Text(verbatim: status.text)
                    } icon: {
                        Image(systemName: status.symbol)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(status.color)

                    heroPrimaryControl(url: url)
                } else {
                    Label("原始 IPA 已不存在，请重新导入。", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder private func heroPrimaryControl(url: URL) -> some View {
        if let active = activeAttempt {
            Button {
                ui.push(.record(active.id))
            } label: {
                Text("查看解密进度").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .frame(maxWidth: 420)
        } else if let output = latestCleanOutput {
            VStack(spacing: 10) {
                Button {
                    ui.push(.record(output.id))
                } label: {
                    Text("查看解密结果").frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 420)

                if ui.detections[url]?.state != .plain {
                    Button("重新解密") { ui.requestStart(url: url, job: job) }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
        } else if ui.detections[url]?.state == .plain {
            Button {
                export(.save)
            } label: {
                Text("保存原始 IPA").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle())
            .frame(maxWidth: 420)
        } else {
            let isDetecting = ui.detecting.contains(url)
            Button {
                ui.requestStart(url: url, job: job)
            } label: {
                HStack(spacing: 8) {
                    if isDetecting { ProgressView().tint(UX.onAccent) }
                    Text(isDetecting ? "正在检查…"
                         : ui.detections[url]?.state == .encrypted ? "解密 IPA" : "检查并解密…")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(isLoading: isDetecting))
            .frame(maxWidth: 420)
            .disabled(isDetecting)
            .accessibilityIdentifier("source.decrypt")
        }
    }

    private func detailsSection(_ url: URL) -> some View {
        Section("文件与检测") {
            LabeledContent(
                "加密状态",
                value: ui.detecting.contains(url) ? AppText.text("正在检查…") : PackageStage.detection(ui.detections[url])
            )
            if let checked = ui.detections[url]?.checkedAt {
                LabeledContent("检测时间") {
                    Text(checked.formatted(date: .abbreviated, time: .shortened))
                        .monospacedDigit()
                }
            }
            if let platformKey = resolvedDetailPlatform {
                LabeledContent("客户端") {
                    HStack(spacing: 6) {
                        PlatformGlyph(platform: platformKey, size: 14)
                        Text(verbatim: PlatformGlyph.displayName(for: platformKey))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            PackageBuildInfoRows(file: url, preloaded: quickBuildInfo, preloadedReady: quickBuildInfoLoaded)
            if let detection = ui.detections[url] {
                DisclosureGroup("检测详情") {
                    if let note = detection.note {
                        Text(verbatim: note).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(detection.binaries) { binary in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: binary.path).font(.footnote.monospaced()).textSelection(.enabled)
                            Text(verbatim: PackageStage.detection(IPADetection(state: binary.state)))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            NavigationLink { PackageInfoView(file: url, job: job) } label: {
                Label("安装包信息", systemImage: "info.circle")
            }
            NavigationLink { PackageContentsView(file: url) } label: {
                Label("浏览安装包内容", systemImage: "folder")
            }
            if ui.detections[url]?.state == .plain, store.settings.proMode {
                NavigationLink {
                    PackageRepackagerView(sourceURL: url, displayName: name, iconURL: iconURL)
                } label: {
                    Label("裁剪与定制 IPA", systemImage: "scissors")
                }
                .accessibilityIdentifier("source.repackage")
            }
            if ui.detections[url]?.state != .plain {
                NavigationLink {
                    SINFTransferView(sourceURL: url, displayName: name, iconURL: iconURL)
                } label: {
                    Label("转移 SINF 授权", systemImage: "arrow.left.arrow.right.circle")
                }
            }
            Text(verbatim: url.lastPathComponent)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private var resolvedDetailPlatform: String? {
        #if canImport(TestFlightKit)
        if let p = tfItem?.clientPlatformKey { return p }
        #endif
        if let p = quickBuildInfo?.platformKey { return p }
        if let label = job?.platformLabel, label != "IPA" { return label }
        return nil
    }

    private var exportSection: some View {
        Section {
            Button("保存原始 IPA", systemImage: "folder") { export(.save) }
            Button("分享原始 IPA", systemImage: "square.and.arrow.up") { export(.share) }
            SideloadHandoffMenu(fileURL: url, style: .formRow)
        } footer: {
            Text("解密会生成独立的新安装包，原始 IPA 保持不变。")
        }
    }

    private func export(_ kind: PackageFilePresentation.Kind) {
        guard let url else { return }
        let fileName = name + ".ipa"
        Task { @MainActor in
            do { presentation = try await PackageFileActions.prepareAsync(url, name: fileName, kind: kind) }
            catch { store.errorMessage = error.localizedDescription }
        }
    }

    private func remove() {
        guard !isProtected, !deleting else { return }
        deleting = true
        Task { @MainActor in
            defer { deleting = false }
            do {
                if let job {
                    _ = try await manager.removeBatch([job.id])
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除原始 IPA")
                } else if let url {
                    #if canImport(TestFlightKit)
                    if let tfItem = TFProductIndex.shared.item(forFile: url) {
                        await TFProductIndex.shared.deleteAsync(tfItem)
                        ui.markFilesChanged()
                        store.infoMessage = AppText.text("已删除原始 IPA")
                    } else {
                        try await Task.detached(priority: .userInitiated) {
                            try FileManager.default.removeItem(at: url)
                        }.value
                        ui.markFilesChanged()
                        store.infoMessage = AppText.text("已删除原始 IPA")
                    }
                    #else
                    try await Task.detached(priority: .userInitiated) {
                        try FileManager.default.removeItem(at: url)
                    }.value
                    ui.markFilesChanged()
                    store.infoMessage = AppText.text("已删除原始 IPA")
                    #endif
                }
                dismiss()
            } catch { store.errorMessage = error.localizedDescription }
        }
    }
}
