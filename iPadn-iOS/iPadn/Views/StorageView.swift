import SwiftUI

/// How much space downloaded packages take, and a quick way to drop the
/// older versions of apps that have a newer download.
struct StorageView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject private var decryptRecords = DecryptRecordStore.shared
    @ObservedObject private var packages = FairPlayPresentation.shared
    #if canImport(TestFlightKit)
    @ObservedObject private var tfProducts = TFProductIndex.shared
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var standaloneFiles: [URL] = []
    @State private var decryptedFiles: [URL] = []
    @State private var sizes: [String: Int64] = [:]
    @State private var available: Int64?
    @State private var measuring = true
    @State private var confirmingCleanup = false
    @State private var pendingDelete: StorageEntry?
    @State private var deleting = false

    private enum StorageEntry: Identifiable {
        case job(DownloadJob)
        #if canImport(TestFlightKit)
        case tf(TFProductItem)
        #endif
        case standalone(URL)
        case decrypted(URL)

        var id: String {
            switch self {
            case .job(let job): return "job:" + job.id.uuidString
            #if canImport(TestFlightKit)
            case .tf(let item): return "tf:" + item.id
            #endif
            case .standalone(let url): return "standalone:" + PackageOutputPolicy.canonicalPath(url)
            case .decrypted(let url): return "decrypted:" + PackageOutputPolicy.canonicalPath(url)
            }
        }
    }

    private var completed: [DownloadJob] { manager.jobs.filter { $0.status == .completed && manager.fileURL($0) != nil } }

    private var entries: [StorageEntry] {
        var list: [StorageEntry] = completed.map { .job($0) }
        #if canImport(TestFlightKit)
        for item in tfProducts.items where FileManager.default.fileExists(atPath: item.fileURL.path) {
            list.append(.tf(item))
        }
        #endif
        for url in standaloneFiles {
            list.append(.standalone(url))
        }
        for url in decryptedFiles {
            list.append(.decrypted(url))
        }
        return list
    }

    private var deviceStorageFolderText: LocalizedStringKey {
        UIDevice.current.userInterfaceIdiom == .pad
            ? "安装包保存在 iPadn 中，也可以在「文件」App 的「我的 iPad › iPadn › Packages」中查看。"
            : "安装包保存在 iPadn 中，也可以在「文件」App 的「我的 iPhone › iPadn › Packages」中查看。"
    }

    /// Finished downloads of an app that also has a newer finished download
    /// for the same platform.
    private var olderVersions: [DownloadJob] {
        var newest: [String: DownloadJob] = [:]
        for job in completed {
            let key = job.updateKey ?? "\(job.platformLabel)|\(job.app.id)|\(job.app.bundleID)"
            if let current = newest[key], !VersionOrder.isNewer(job.app.version, than: current.app.version),
               !(job.app.version == current.app.version && job.createdAt > current.createdAt) { continue }
            newest[key] = job
        }
        let kept = Set(newest.values.map(\.id))
        return completed.filter { !kept.contains($0.id) }
    }
    private func size(of entry: StorageEntry) -> Int64 {
        if let measured = sizes[entry.id] { return measured }
        switch entry {
        case .job, .standalone, .decrypted: return 0
        #if canImport(TestFlightKit)
        case .tf(let item): return item.fileSize
        #endif
        }
    }
    private func total(_ entries: [StorageEntry]) -> Int64 { entries.reduce(0) { $0 + size(of: $1) } }
    private func totalJobs(_ jobs: [DownloadJob]) -> Int64 { jobs.reduce(0) { $0 + (sizes["job:" + $1.id.uuidString] ?? 0) } }

    var body: some View {
        let allEntries = entries
        let older = olderVersions
        List {
            Section {
                LabeledContent("安装包") {
                    Text(measuring ? AppText.text("正在计算…") : AppText.text("\(allEntries.count) 个 · \(total(allEntries).byteLabel)"))
                        .monospacedDigit()
                }
                if let available {
                    LabeledContent("设备可用空间") {
                        Text(verbatim: available.byteLabel).monospacedDigit()
                    }
                }
            } footer: {
                Text(deviceStorageFolderText)
            }
            if !older.isEmpty {
                Section {
                    Button(role: .destructive) { confirmingCleanup = true } label: {
                        LabeledContent("删除旧版本") {
                            Text(verbatim: AppText.text("\(older.count) 个 · \(totalJobs(older).byteLabel)"))
                                .monospacedDigit()
                        }
                    }
                    .accessibilityIdentifier("storage.remove-older")
                } footer: {
                    Text("同一应用有更新的下载时，删除较旧版本的安装包，每个应用保留最新的一个。")
                }
            }
            if !allEntries.isEmpty {
                Section("按大小") {
                    ForEach(allEntries.sorted { size(of: $0) > size(of: $1) }) { entry in
                        entryRow(entry)
                    }
                }
            } else if !measuring {
                Section { Text("还没有下载的安装包。").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .animation(UX.motion(reduceMotion), value: allEntries.map(\.id))
        .disabled(deleting)
        .overlay { if deleting { BlockingHUD(title: "正在删除…") } }
        .toolPage().navigationTitle("存储空间").navigationBarTitleDisplayMode(.inline)
        .task {
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            await scanExtraFiles()
        }
        .task(id: allEntries.map(\.id)) { await measure(allEntries) }
        .refreshable {
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            await scanExtraFiles()
            await measure(self.entries)
        }
        .actionConfirmation(isPresented: $confirmingCleanup, title: "删除 \(older.count) 个旧版本？",
                            message: "将释放 \(totalJobs(older).byteLabel)。每个应用保留最新下载的版本。", confirmTitle: "删除旧版本") {
            remove(older)
        }
        .actionConfirmation(isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            title: "删除这个安装包？",
                            message: pendingDeleteMessage,
                            confirmTitle: "删除安装包") {
            if let entry = pendingDelete { removeEntry(entry) }
            pendingDelete = nil
        }
    }

    private var pendingDeleteMessage: LocalizedStringKey {
        switch pendingDelete {
        case .job:
            return "下载任务和文件会一并删除。"
        case .decrypted:
            return "将删除此解密产物文件，原始安装包不受影响。"
        case .standalone:
            return "将从设备中永久删除此独立导入的 IPA 文件。"
        #if canImport(TestFlightKit)
        case .tf:
            return "将从设备中删除此 TestFlight 安装包文件。"
        #endif
        case nil:
            return "文件将被删除。"
        }
    }

    @ViewBuilder private func entryRow(_ entry: StorageEntry) -> some View {
        switch entry {
        case .job(let job):
            HStack(spacing: 12) {
                AppIcon(url: job.displayApp(packageIcon: manager.packageIconURL(job)).iconURL, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.app.name.isEmpty ? job.app.bundleID : job.app.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text([job.platformLabel, job.app.version.isEmpty ? "" : "v\(job.app.version)"]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(sizes[entry.id].map(\.byteLabel) ?? "…")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .revealDelete(id: "storage." + entry.id, enabled: !deleting) { pendingDelete = entry }
        #if canImport(TestFlightKit)
        case .tf(let item):
            HStack(spacing: 12) {
                AppIcon(url: item.iconURL, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.displayName).font(.subheadline.weight(.medium)).lineLimit(1)
                    HStack(spacing: 4) {
                        TestFlightIcon(size: 13)
                        if let badge = item.nonPhonePlatformBadge {
                            PlatformGlyph(platform: badge, size: 13)
                        }
                        if !item.versionBuildLabel.isEmpty {
                            Text(verbatim: item.versionBuildLabel)
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                Text((sizes[entry.id] ?? item.fileSize).byteLabel)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .revealDelete(id: "storage." + entry.id, enabled: !deleting) { pendingDelete = entry }
        #endif
        case .standalone(let url):
            HStack(spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 40, height: 40)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 40 * UX.iconCorner, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: url.deletingPathExtension().lastPathComponent).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text("本地导入 IPA")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(sizes[entry.id].map(\.byteLabel) ?? "…")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .revealDelete(id: "storage." + entry.id, enabled: !deleting && !packages.protects(url: url)) { pendingDelete = entry }
        case .decrypted(let url):
            HStack(spacing: 12) {
                Image(systemName: "lock.open.fill")
                    .font(.title3)
                    .foregroundStyle(UX.Semantic.positiveText)
                    .frame(width: 40, height: 40)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 40 * UX.iconCorner, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: url.deletingPathExtension().lastPathComponent).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text("已解密安装包")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(sizes[entry.id].map(\.byteLabel) ?? "…")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .revealDelete(id: "storage." + entry.id, enabled: !deleting && !packages.protects(url: url)) { pendingDelete = entry }
        }
    }

    private func scanExtraFiles() async {
        let jobPaths = Set(manager.jobs.compactMap { manager.fileURL($0) }.map(PackageOutputPolicy.canonicalPath))
        #if canImport(TestFlightKit)
        let tfPaths = Set(tfProducts.items.map { PackageOutputPolicy.canonicalPath($0.fileURL) })
        #else
        let tfPaths = Set<String>()
        #endif
        let docs = FairPlayEnvironment.documentsDirectory
        let outputDir = decryptRecords.outputDirectory
        let scanned = await Task.detached(priority: .utility) { () -> ([URL], [URL]) in
            let fm = FileManager.default
            let standalone = [docs, docs.appendingPathComponent("Packages")].flatMap {
                (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? []
            }.filter { url in
                guard url.pathExtension.lowercased() == "ipa" else { return false }
                let canonical = PackageOutputPolicy.canonicalPath(url)
                return !jobPaths.contains(canonical) && !tfPaths.contains(canonical)
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }

            let decrypted = ((try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "ipa" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            return (standalone, decrypted)
        }.value
        guard !Task.isCancelled else { return }
        standaloneFiles = scanned.0
        decryptedFiles = scanned.1
    }

    private func measure(_ entries: [StorageEntry]) async {
        let files: [(String, URL)] = entries.compactMap { entry in
            switch entry {
            case .job(let job):
                return manager.fileURL(job).map { (entry.id, $0) }
            #if canImport(TestFlightKit)
            case .tf(let item):
                return (entry.id, item.fileURL)
            #endif
            case .standalone(let url), .decrypted(let url):
                return (entry.id, url)
            }
        }
        let result = await Task.detached(priority: .utility) { () -> ([String: Int64], Int64?) in
            var sizes: [String: Int64] = [:]
            for (id, url) in files {
                sizes[id] = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            let free = (try? URL(fileURLWithPath: NSHomeDirectory())
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage)
            return (sizes, free)
        }.value
        guard !Task.isCancelled else { return }
        sizes = result.0; available = result.1; measuring = false
    }

    private func removeEntry(_ entry: StorageEntry) {
        switch entry {
        case .job(let job):
            remove([job])
        #if canImport(TestFlightKit)
        case .tf(let item):
            guard !FairPlayPresentation.shared.protects(url: item.fileURL) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            let freed = size(of: entry)
            let entryID = entry.id
            guard !deleting else { return }
            deleting = true
            Task {
                defer { deleting = false }
                await TFProductIndex.shared.deleteAsync(item)
                sizes.removeValue(forKey: entryID)
                UX.success()
                store.infoMessage = AppText.text("已释放 \(freed.byteLabel)")
            }
        #endif
        case .standalone(let url), .decrypted(let url):
            guard !packages.protects(url: url) else {
                store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
                return
            }
            let freed = size(of: entry)
            let entryID = entry.id
            guard !deleting else { return }
            deleting = true
            Task {
                defer { deleting = false }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try FileManager.default.removeItem(at: url)
                    }.value
                    let canonical = PackageOutputPolicy.canonicalPath(url)
                    standaloneFiles.removeAll { PackageOutputPolicy.canonicalPath($0) == canonical }
                    decryptedFiles.removeAll { PackageOutputPolicy.canonicalPath($0) == canonical }
                    sizes.removeValue(forKey: entryID)
                    packages.markFilesChanged()
                    UX.success()
                    store.infoMessage = AppText.text("已释放 \(freed.byteLabel)")
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func remove(_ jobs: [DownloadJob]) {
        guard !jobs.contains(where: { FairPlayPresentation.shared.protects($0.id) }) else {
            store.errorMessage = AppText.text("安装包正在解密，请等待处理结束后再删除。")
            return
        }
        let freed = totalJobs(jobs)
        guard !deleting else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                _ = try await manager.removeBatch(Set(jobs.map(\.id)))
                UX.success()
                store.infoMessage = AppText.text("已释放 \(freed.byteLabel)")
            } catch { store.errorMessage = error.localizedDescription }
        }
    }
}
