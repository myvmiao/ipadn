import SwiftUI
import UIKit
import CoreImage
import CoreImage.CIFilterBuiltins

/// Lets a computer on the same Wi-Fi download finished packages in a browser.
/// The server runs while this page is open. In the background it keeps going
/// as long as iOS allows; when iOS suspends iPadn it restarts on return, at
/// the same address, so an address sent from another app keeps working.
struct WiFiTransferView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @ObservedObject private var records = DecryptRecordStore.shared
    #if canImport(TestFlightKit)
    @ObservedObject private var tfProducts = TFProductIndex.shared
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var server: WiFiTransferServer?
    @State private var address: URL?
    @State private var qrImage: UIImage?
    @State private var accesses: [WiFiTransferServer.Access] = []
    @State private var importingFilename: String?
    @State private var issue: String?
    @State private var stoppedReason: String?
    @State private var lastActivity = Date()
    @State private var starting = false
    @State private var copiedAddress = false
    /// The address of this page visit: kept across a suspension, new when
    /// the page is opened again.
    @State private var sessionKey: String?
    @State private var sessionPort: UInt16?
    @State private var background: UIBackgroundTaskIdentifier = .invalid
    /// iOS ended the background time: start again when iPadn is back.
    @State private var resumeOnReturn = false
    private enum BackupSheet: Identifiable {
        case encrypted(UUID, Data)
        case preview(UUID, UnifiedBackupPreview)
        var id: String {
            switch self {
            case .encrypted(let id, _): return "enc-\(id.uuidString)"
            case .preview(let id, _): return "prev-\(id.uuidString)"
            }
        }
    }
    @State private var backupSheet: BackupSheet?
    @State private var pendingPlainBackup: Data?
    @State private var pendingDecryptedPreview: UnifiedBackupPreview?
    @State private var backupConflictPolicy: AccountBackupConflictPolicy = .skipExisting
    @State private var restoreDeviceIdentity = false
    private static let idleLimit: TimeInterval = 600

    private struct TransferEntry: Sendable {
        let id: String
        let name: String
        let version: String
        let filename: String
        let file: URL
        let fallbackSize: Int64
    }

    private var transferEntries: [TransferEntry] {
        var result: [TransferEntry] = manager.jobs.compactMap { job in
            guard job.status == .completed, let file = manager.fileURL(job) else { return nil }
            let name = job.app.name.isEmpty ? file.deletingPathExtension().lastPathComponent : job.app.name
            return TransferEntry(
                id: job.id.uuidString,
                name: name,
                version: job.app.version,
                filename: Self.publicName(file.lastPathComponent, id: job.id),
                file: file,
                fallbackSize: job.app.size
            )
        }
        #if canImport(TestFlightKit)
        for item in tfProducts.items {
            guard FileManager.default.fileExists(atPath: item.fileURL.path) else { continue }
            let version = item.versionBuildLabel.isEmpty
                ? (item.shortVersion.isEmpty ? item.buildVersion : item.shortVersion)
                : item.versionBuildLabel
            let safeID = "tf-" + item.id.replacingOccurrences(of: ":", with: "-")
            let buildSuffix = item.buildVersion.isEmpty ? item.buildID : item.buildVersion
            let uniqueFilename: String = {
                guard !buildSuffix.isEmpty else { return item.fileURL.lastPathComponent }
                let stem = item.fileURL.deletingPathExtension().lastPathComponent
                let ext = item.fileURL.pathExtension
                return ext.isEmpty ? "\(stem)-\(buildSuffix)" : "\(stem)-\(buildSuffix).\(ext)"
            }()
            result.append(TransferEntry(
                id: safeID,
                name: item.displayName,
                version: version,
                filename: uniqueFilename,
                file: item.fileURL,
                fallbackSize: item.fileSize
            ))
        }
        #endif
        if store.settings.proMode {
            let ui = FairPlayPresentation.shared
            var seenPaths = Set(result.map { PackageOutputPolicy.canonicalPath($0.file) })
            for record in records.records {
                guard record.state != .plain,
                      DecryptOutcomeStyle(record) == .success,
                      let file = ui.currentOutput(record) else { continue }
                let canonical = PackageOutputPolicy.canonicalPath(file)
                guard seenPaths.insert(canonical).inserted else { continue }
                let cleanName = PackageStage.displayName(record.appName)
                let ver = (record.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let filename = [cleanName, ver].filter { !$0.isEmpty }.joined(separator: "_") + "_decrypted.ipa"
                result.append(TransferEntry(
                    id: "dec-" + record.id.uuidString,
                    name: cleanName + " (" + AppText.text("已解密") + ")",
                    version: ver,
                    filename: filename,
                    file: file,
                    fallbackSize: Int64(record.outputBytes ?? 0)
                ))
            }
        }
        return result
    }

    /// Stored packages start with the task's ID; the computer gets the readable rest.
    nonisolated static func publicName(_ stored: String, id: UUID) -> String {
        let prefix = id.uuidString + "-"
        return stored.hasPrefix(prefix) ? String(stored.dropFirst(prefix.count)) : stored
    }

    var body: some View {
        Form {
            Section {
                if let address {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("正在传输", systemImage: "dot.radiowaves.left.and.right").foregroundStyle(UX.Semantic.positiveText)
                            .font(.subheadline.weight(.semibold))
                        if let qrImage {
                            HStack {
                                Spacer()
                                Image(uiImage: qrImage)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 164, height: 164)
                                    .padding(12)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                                    )
                                    .accessibilityLabel("局域网传输二维码")
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                        Text(verbatim: address.absoluteString)
                            .font(.system(.body, design: .monospaced).weight(.medium))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("transfer.address")
                        CompatChipFlow(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = address.absoluteString
                                copiedAddress = true
                                UX.feedback()
                                Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                                    copiedAddress = false
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    CopyFeedbackIcon(copied: copiedAddress, font: .subheadline, idleColor: UX.onAccent)
                                    Text(copiedAddress ? "已复制" : "复制地址")
                                }
                            }
                            .buttonStyle(CapsuleButtonStyle(filled: true))
                            CompatShareLink(item: address) {
                                HStack(spacing: 5) {
                                    Image(systemName: "square.and.arrow.up")
                                    Text("分享")
                                }
                            }
                            .buttonStyle(CapsuleButtonStyle(filled: false))
                        }
                    }
                    .padding(.vertical, 6)
                    if let importingFilename {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text("正在导入 \(importingFilename)…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Button("停止传输", role: .destructive) { UX.tapLight(); stop(nil) }
                } else if starting {
                    HStack(spacing: 10) { ProgressView(); Text("正在开启…").foregroundStyle(.secondary) }
                } else {
                    if let issue { InlineIssue(message: issue) }
                    else if let stoppedReason { Text(stoppedReason).foregroundStyle(.secondary) }
                    Button("开始传输", systemImage: "wifi") { UX.tapLight(); Task { await start() } }
                        .accessibilityIdentifier("transfer.start")
                }
            } footer: {
                if transferEntries.isEmpty {
                    Text("在同一 Wi‑Fi 下的浏览器打开此地址或扫描二维码，即可直接上传 IPA、配对文件或备份到 iPadn。")
                } else {
                    Text("在同一 Wi‑Fi 下的浏览器打开此地址或扫描二维码，可下载设备上的安装包（\(transferEntries.count) 个），或拖拽上传 IPA、配对文件与备份。")
                }
            }
            if !accesses.isEmpty {
                Section("传输记录") {
                    ForEach(accesses.reversed()) { access in
                        HStack(spacing: 10) {
                            Image(systemName: access.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                                .foregroundStyle(access.direction == .upload ? UX.Semantic.positiveText : Color.accentColor)
                                .font(.body)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: access.filename)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: "\(access.direction == .upload ? AppText.text("已接收") : AppText.text("已下载")) · \(access.client) · \(access.date.formatted(date: .omitted, time: .standard))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section {
                Label("只在这个页面打开时运行。切到后台后会在系统允许的时间内继续运行，被系统暂停后回到 iPadn 会在原地址自动恢复；离开页面或闲置 10 分钟会停止。", systemImage: "clock")
                Label("地址里带有随机密钥，每次开启都不同；多次错误访问会自动停止。", systemImage: "key")
                Label("支持在同一局域网内下载安装包，或上传 IPA、配对文件与备份；只接受局域网内的设备。", systemImage: "arrow.left.arrow.right")
                Label("传输不加密，请只在信任的网络中使用。", systemImage: "exclamationmark.shield")
            } header: { Text("安全") }
            .font(.footnote).foregroundStyle(.secondary)
        }
        .toolPage().navigationTitle("Wi‑Fi 传输").navigationBarTitleDisplayMode(.inline)
        .task {
            #if canImport(TestFlightKit)
            tfProducts.refresh()
            #endif
            await start()
        }
        .onDisappear { stop(nil, forget: true) }
        .sheet(item: $backupSheet, onDismiss: {
            if let preview = pendingDecryptedPreview {
                pendingDecryptedPreview = nil
                backupSheet = .preview(UUID(), preview)
            }
        }) { sheet in
            switch sheet {
            case .encrypted(_, let encryptedData):
                EncryptedBackupPasswordSheet(
                    onUnlock: { password in
                        let preview = try store.decryptAndPreviewBackup(data: encryptedData, password: password)
                        pendingDecryptedPreview = preview
                        backupSheet = nil
                    },
                    onCancel: {
                        pendingDecryptedPreview = nil
                        backupSheet = nil
                    }
                )
                .compatibleFormSheetSizing()
            case .preview(_, let preview):
                UnifiedBackupImportSheet(
                    preview: preview,
                    existingAccounts: store.apple.accounts,
                    privacyMode: store.settings.privacyMode,
                    policy: $backupConflictPolicy,
                    restoreDeviceIdentity: $restoreDeviceIdentity,
                    onConfirm: {
                        let data = preview.data
                        let policy = backupConflictPolicy
                        let restoreGUID = restoreDeviceIdentity
                        backupSheet = nil
                        Task {
                            do {
                                try await store.importBackup(
                                    data,
                                    accountPolicy: policy,
                                    restoreDeviceIdentity: restoreGUID
                                )
                                UX.success()
                            } catch {
                                store.errorMessage = error.localizedDescription
                            }
                        }
                    },
                    onCancel: { backupSheet = nil }
                )
                .compatibleFormSheetSizing()
            }
        }
        .actionConfirmation(
            isPresented: Binding(get: { pendingPlainBackup != nil }, set: { if !$0 { pendingPlainBackup = nil } }),
            title: "导入这个备份？",
            message: "当前设置会被备份中的设置替换，关注的应用会合并。账号和已下载的安装包不受影响。",
            confirmTitle: "导入",
            destructive: false
        ) {
            guard let data = pendingPlainBackup else { return }
            pendingPlainBackup = nil
            Task {
                do {
                    try await store.importBackup(data)
                    UX.success()
                } catch {
                    store.errorMessage = error.localizedDescription
                }
            }
        }
        .compatibleOnChange(of: scenePhase) { phase in
            switch phase {
            case .background:
                guard server != nil, background == .invalid else { return }
                // Keep serving while iOS allows, e.g. while the address is sent from another app.
                background = UIApplication.shared.beginBackgroundTask(withName: "iPadn Wi-Fi transfer") {
                    resumeOnReturn = server != nil
                    stop(nil)
                    endBackgroundTime()
                }
            case .active:
                endBackgroundTime()
                if resumeOnReturn { resumeOnReturn = false; Task { await start() } }
            default: break
            }
        }
        .compatibleOnChange(of: transferEntries.map(\.id)) { _ in
            guard let running = server else { return }
            let entries = transferEntries
            Task {
                let snapshot = await Task.detached(priority: .utility) { Self.items(for: entries) }.value
                running.update(items: snapshot)
            }
        }
        .task(id: address) {
            // Stops after ten minutes without a download.
            while address != nil, !Task.isCancelled {
                try? await compatSleep(seconds: Double(30))
                if address != nil, Date().timeIntervalSince(lastActivity) > Self.idleLimit {
                    stop(AppText.text("闲置超过 10 分钟，传输已停止。"))
                }
            }
        }
    }

    private func start() async {
        guard server == nil, !starting else { return }
        issue = nil; stoppedReason = nil
        starting = true
        defer { starting = false }
        let host = await Task.detached(priority: .userInitiated) { WiFiTransferServer.wifiAddress() }.value
        guard !Task.isCancelled else { return }
        guard let host else {
            issue = AppText.text("请先连接 Wi‑Fi，电脑也需要在同一网络中。")
            return
        }
        let entries = transferEntries
        let items = await Task.detached(priority: .userInitiated) {
            Self.items(for: entries)
        }.value
        guard !Task.isCancelled else { return }
        let next = WiFiTransferServer(key: sessionKey)
        next.onAccess = { access in
            accesses.append(access); lastActivity = Date()
            if accesses.count > 50 { accesses.removeFirst(accesses.count - 50) }
        }
        next.onUpload = { upload in
            lastActivity = Date()
            Task { @MainActor in
                await handleIncomingUpload(upload)
            }
        }
        next.onStop = { reason in
            if server === next { server = nil; address = nil; qrImage = nil; stoppedReason = reason }
        }
        do {
            var reused: UInt16?
            if let previous = sessionPort {
                // After a suspension the old listener can hold the port a moment longer.
                for attempt in 0..<3 where reused == nil && !Task.isCancelled {
                    if attempt > 0 { try? await compatSleep(milliseconds: Double(120)) }
                    reused = try? await next.start(items: items, port: previous)
                }
            }
            guard !Task.isCancelled else { next.stop(); return }
            // Still taken: same key, new port.
            let port: UInt16
            if let reused { port = reused } else { port = try await next.start(items: items) }
            guard !Task.isCancelled else { next.stop(); return }
            sessionKey = next.key; sessionPort = port
            server = next
            let resolvedURL = next.url(host: host, port: port)
            address = resolvedURL
            lastActivity = Date()
            if let urlString = resolvedURL?.absoluteString {
                qrImage = await Task.detached(priority: .utility) {
                    Self.makeQRCode(urlString)
                }.value
            }
        } catch {
            next.stop()
            issue = error.localizedDescription
        }
    }

    private func handleIncomingUpload(_ upload: WiFiTransferServer.Upload) async {
        let tempDir = upload.file.deletingLastPathComponent()
        let ext = upload.file.pathExtension.lowercased()
        importingFilename = upload.filename
        defer {
            if importingFilename == upload.filename { importingFilename = nil }
            try? FileManager.default.removeItem(at: tempDir)
        }
        do {
            if ["ipa", "zip"].contains(ext) {
                try await manager.importFile(upload.file)
                FairPlayPresentation.shared.markFilesChanged()
                if let running = server {
                    let entries = transferEntries
                    let snapshot = await Task.detached(priority: .utility) { Self.items(for: entries) }.value
                    running.update(items: snapshot)
                }
                UX.success()
                store.infoMessage = AppText.text("已通过 Wi‑Fi 导入 \(upload.filename)")
            } else if ["rppairing", "mobiledevicepairing", "pairing", "plist"].contains(ext) {
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: upload.file,
                        maxBytes: 64 * 1024,
                        tooLargeError: ToolError.message(AppText.text("这不是有效的配对文件。"))
                    )
                }.value
                try NativeInstaller.validatePairingFile(data)
                if NativeInstaller.hasPairingFile {
                    store.externalPairingPrompt = ToolStore.ExternalPairingPrompt(filename: upload.filename, data: data)
                } else {
                    try NativeInstaller.importPairingFile(data)
                    store.pairingFileRevision &+= 1
                    UX.success()
                    store.infoMessage = AppText.text("配对文件已导入。请连接本机回环后点按「检查连接」。")
                }
            } else if ["ipadnbackup", "json"].contains(ext) {
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: upload.file,
                        maxBytes: 32 * 1024 * 1024,
                        tooLargeError: ToolError.message(AppText.text("备份文件过大，无法导入。"))
                    )
                }.value
                let inspect = try await store.previewBackupAsync(data: data)
                switch inspect {
                case .needsPassword(let encryptedData):
                    backupSheet = .encrypted(UUID(), encryptedData)
                case .ready(let preview):
                    if !preview.wasEncrypted && preview.accountEntries.isEmpty && preview.deviceGUID == nil && !preview.hasStoreProofs {
                        pendingPlainBackup = data
                    } else {
                        backupConflictPolicy = .skipExisting
                        restoreDeviceIdentity = false
                        backupSheet = .preview(UUID(), preview)
                    }
                }
            }
        } catch {
            UX.error()
            store.errorMessage = error.localizedDescription
        }
    }

    nonisolated private static func makeQRCode(_ string: String) -> UIImage? {
        guard let data = string.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    nonisolated private static func items(for entries: [TransferEntry]) -> [WiFiTransferServer.Item] {
        entries.map { entry in
            .init(id: entry.id, name: entry.name,
                  version: entry.version, filename: entry.filename, file: entry.file,
                  size: ((try? FileManager.default.attributesOfItem(atPath: entry.file.path)[.size]) as? NSNumber)?.int64Value ?? entry.fallbackSize)
        }
    }

    private func endBackgroundTime() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    /// `forget` drops the address: the next start gets a new key and port.
    private func stop(_ reason: String?, forget: Bool = false) {
        if forget { sessionKey = nil; sessionPort = nil; resumeOnReturn = false; endBackgroundTime() }
        guard let current = server else { return }
        server = nil; address = nil; qrImage = nil; stoppedReason = reason
        current.onStop = nil
        current.stop()
    }
}
