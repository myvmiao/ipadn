import SwiftUI
import UIKit

/// A newer iPadn release: what changed, and its installation package.
struct AppUpdateView: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let release: AppRelease
    @State private var selectedVariant: AppRelease.Variant
    @State private var progress: Double?
    @State private var downloaded: URL?
    @State private var share: SharedFile?
    @State private var downloading: Task<Void, Never>?
    @State private var showSponsorAuth = false
    @State private var sponsorBound = SponsorUpdateService.isBoundSnapshot
    @State private var sponsorHint = SponsorUpdateService.sponsorHintSnapshot
    @State private var sponsorCount = SponsorUpdateService.deviceCountSnapshot
    @State private var sponsorLimit = SponsorUpdateService.deviceLimitSnapshot

    init(release: AppRelease) {
        self.release = release
        _selectedVariant = State(initialValue: AppUpdateService.defaultVariant(for: release))
    }

    private var selectedSize: Int64 {
        release.size(for: selectedVariant)
    }

    private var isAfdianPage: Bool {
        release.page.host?.lowercased().contains("afdian") == true
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("iPadn \(release.version)").font(.title2.weight(.bold).monospacedDigit())
                    Text([release.published?.formatted(date: .abbreviated, time: .omitted),
                          selectedSize > 0 ? selectedSize.byteLabel : nil,
                          AppText.text("当前 \(AppUpdateService.currentVersion)")].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            if release.hasBothVariants {
                Section {
                    Picker("安装包版本", selection: $selectedVariant) {
                        Text("标准版").tag(AppRelease.Variant.standard)
                        Text("精简版").tag(AppRelease.Variant.lite)
                    }
                    .pickerStyle(.segmented)
                    .disabled(progress != nil)
                    .accessibilityIdentifier("update.variant")
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
            }

            Section {
                if release.url(for: selectedVariant) != nil {
                    if let downloaded {
                        Button { share = SharedFile(url: downloaded) } label: {
                            HStack {
                                Label("安装新版本", systemImage: "square.and.arrow.up")
                                Spacer()
                                Text("已下载").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("update.share")
                    } else {
                        Button { download() } label: {
                            HStack {
                                Label(progress == nil ? "下载安装包" : "正在下载…", systemImage: "arrow.down.circle")
                                Spacer()
                                if let progress {
                                    Text("\(Int(progress * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(progress != nil)
                        .accessibilityIdentifier("update.download")
                        if let progress {
                            ProgressView(value: progress)
                                .transition(.opacity)
                        }
                    }
                    if AppUpdateService.installedByTrollStore,
                       let url = AppUpdateService.trollStoreURL(for: release, variant: selectedVariant) {
                        Button("用 TrollStore 安装", systemImage: "square.and.arrow.down") {
                            UIApplication.shared.open(url) { opened in
                                if !opened { store.errorMessage = AppText.text("没有打开 TrollStore，请在 TrollStore 设置中开启 URL Scheme，或下载后通过分享安装。") }
                            }
                        }
                    }
                    Link(destination: release.page) {
                        Label(isAfdianPage ? "在爱发电查看" : "在 GitHub 查看", systemImage: "arrow.up.forward.square")
                    }
                } else {
                    if SponsorUpdateService.isConfigured {
                        if sponsorBound {
                            if let downloaded {
                                Button { share = SharedFile(url: downloaded) } label: {
                                    HStack {
                                        Label("安装 / 分享新版本", systemImage: "square.and.arrow.up")
                                        Spacer()
                                        Text("已下载").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }
                                .accessibilityIdentifier("update.sponsor.share")
                                SideloadHandoffMenu(fileURL: downloaded, style: .formRow)
                            } else {
                                Button { downloadViaSponsor() } label: {
                                    HStack {
                                        Label(progress == nil ? "在线下载安装包" : "正在下载…", systemImage: "arrow.down.circle.fill")
                                            .compatFontWeight(.semibold)
                                        Spacer()
                                        if let progress {
                                            Text("\(Int(progress * 100))%").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .disabled(progress != nil)
                                .accessibilityIdentifier("update.sponsor.download")
                                if let progress {
                                    ProgressView(value: progress)
                                        .transition(.opacity)
                                }
                            }
                            Button {
                                UX.feedback()
                                showSponsorAuth = true
                            } label: {
                                HStack {
                                    Label("在线更新授权", systemImage: "checkmark.seal")
                                    Spacer()
                                    Text(sponsorAuthSummary)
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .accessibilityIdentifier("update.sponsor.manage")
                        } else {
                            Button {
                                UX.feedback()
                                showSponsorAuth = true
                            } label: {
                                Label("绑定赞助凭证在线下载（可选）", systemImage: "key.horizontal")
                                    .compatFontWeight(.semibold)
                            }
                            .accessibilityIdentifier("update.sponsor.bind")
                        }
                    }
                    Link(destination: release.page) {
                        Label(isAfdianPage ? "前往爱发电获取新版本" : "查看新版本发布页", systemImage: "arrow.up.forward.square")
                            .compatFontWeight(SponsorUpdateService.isConfigured ? .regular : .semibold)
                    }
                    .accessibilityIdentifier("update.open-page")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if release.hasBothVariants {
                        Text("标准版含灵动岛实时活动与桌面小组件（推荐证书签 / TrollStore / LiveContainer 用户）；精简版移除扩展，仅在免费个人自签时少占 1 个 App ID 签名名额（并非登录账号数），其余功能完全一致。")
                    }
                    if release.hasAnyPackage {
                        Text(downloaded == nil
                             ? "安装包未签名。下载后在分享面板中选择你安装 iPadn 时用的签名工具（例如 TrollStore、轻松签），按原来的方式安装新版本即可。"
                             : "安装包已保存在本机，离开这个页面也不用重新下载。点「安装新版本」后，在分享面板中选择你安装 iPadn 时用的签名工具。")
                    } else if SponsorUpdateService.isConfigured {
                        Text(sponsorBound
                             ? "官方编译版未签名 IPA 会在下载完成时自动校验完整性；下载后可直接发送到已装签名工具或经系统分享导入 LiveContainer / 自签工具。原有赞助群与 @ipadn_bot 获取方式及同版本源码归档保持不变。"
                             : "官方编译版未签名 IPA 及同版本源码归档照常通过赞助群与 @ipadn_bot 发放（爱发电为一次性赞助，非强制按月缴费，仅因平台限制显示为「月」）。如需免切群应用内直下，可自愿绑定爱发电订单号或 @ipadn_bot 绑定码（每份凭证最多绑定 3 台设备）。")
                    } else {
                        Text("官方编译版未签名 IPA 及同版本源码归档通过赞助群与 @ipadn_bot 发放（支持爱发电一次性赞助验证，非强制按月缴费，仅因平台限制显示为「月」）。获取后使用原签名工具覆盖安装即可。")
                    }
                }
            }

            let notes = AppUpdateService.blocks(release.notes, version: release.version)
            if !notes.isEmpty {
                Section("更新内容") {
                    ReleaseNotesText(blocks: notes).padding(.vertical, 4)
                }
            }
        }
        .toolPage()
        .navigationTitle("iPadn 更新")
        .navigationBarTitleDisplayMode(.inline)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.25), value: progress != nil)
        .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.25), value: downloaded != nil)
        .compatibleOnChange(of: selectedVariant) { next in
            guard progress == nil else { return }
            downloaded = AppUpdateService.downloadedPackage(for: release, variant: next)
        }
        .sheet(item: $share) { file in ShareSheet(items: [file.url]) }
        .sheet(isPresented: $showSponsorAuth, onDismiss: refreshSponsorSnapshot) {
            SponsorUpdateAuthSheet(onUpdated: refreshSponsorSnapshot)
        }
        .onAppear {
            refreshSponsorSnapshot()
            if downloaded == nil {
                downloaded = AppUpdateService.downloadedPackage(for: release, variant: selectedVariant)
                    ?? SponsorUpdateService.cachedPackageURL(version: release.version)
            }
        }
        .onDisappear { if share == nil { downloading?.cancel() } }
    }

    private var sponsorAuthSummary: String {
        if let sponsorHint, !sponsorHint.isEmpty {
            return sponsorCount > 0 ? "\(sponsorHint) · \(sponsorCount)/\(sponsorLimit)" : sponsorHint
        }
        return AppText.text("已绑定")
    }

    private func refreshSponsorSnapshot() {
        sponsorBound = SponsorUpdateService.isBoundSnapshot
        sponsorHint = SponsorUpdateService.sponsorHintSnapshot
        sponsorCount = SponsorUpdateService.deviceCountSnapshot
        sponsorLimit = SponsorUpdateService.deviceLimitSnapshot
    }

    private func downloadViaSponsor() {
        guard downloading == nil else { return }
        let version = release.version
        UX.tapLight()
        progress = 0
        downloading = Task {
            defer { downloading = nil }
            do {
                let file = try await SponsorUpdateService.downloadPackage(version: version) { value in
                    Task { @MainActor in if progress != nil { progress = value } }
                }
                progress = nil
                downloaded = file
                UX.success()
                if SideloadHandoffService.installedTools().isEmpty {
                    share = SharedFile(url: file)
                }
            } catch {
                progress = nil
                refreshSponsorSnapshot()
                if !(error is CancellationError) {
                    UX.error()
                    store.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func download() {
        guard downloading == nil else { return }
        let variant = selectedVariant
        UX.tapLight()
        progress = 0
        downloading = Task {
            defer { downloading = nil }
            do {
                let file = try await AppUpdateService.download(release, variant: variant) { value in
                    // A late report must not bring back a finished download's bar.
                    Task { @MainActor in if progress != nil { progress = value } }
                }
                progress = nil
                downloaded = file
                UX.success()
                share = SharedFile(url: file)
            } catch {
                progress = nil
                if !(error is CancellationError) { store.errorMessage = AppText.text("下载失败，请检查网络后重试。") }
            }
        }
    }
}

/// Release notes from Markdown: section headings, bullets and paragraphs,
/// with inline links and emphasis.
private struct ReleaseNotesText: View {
    let blocks: [AppUpdateService.NoteBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                switch block {
                case .heading(let text):
                    Text(inline(text)).font(.subheadline.weight(.semibold))
                        .padding(.top, index == 0 ? 0 : 6)
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(inline(text))
                    }
                    .font(.subheadline)
                case .paragraph(let text):
                    Text(inline(text)).font(.subheadline)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// Optional sheet to bind, inspect, or unbind devices for sponsor in-app online updates.
struct SponsorUpdateAuthSheet: View {
    var onUpdated: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var mode: SponsorUpdateBindMode = .afdian
    @State private var credential = ""
    @State private var busy = false
    @State private var loadingStatus = false
    @State private var status: SponsorUpdateStatus?
    @State private var isBound = SponsorUpdateService.isBoundSnapshot
    @State private var feedbackError: String?
    @State private var feedbackInfo: String?
    @State private var pendingUnbindDevice: SponsorBoundDevice?
    @State private var confirmUnbindSelf = false

    var body: some View {
        CompatStack {
            Form {
                if isBound {
                    boundSections
                } else {
                    bindSections
                }
                if let feedbackError {
                    Section {
                        Text(feedbackError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                if let feedbackInfo {
                    Section {
                        Text(feedbackInfo)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("在线更新授权")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if isBound {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            Task { await loadStatus() }
                        } label: {
                            if loadingStatus {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(loadingStatus || busy)
                        .accessibilityLabel("刷新")
                    }
                }
            }
            .task {
                if isBound {
                    await loadStatus()
                }
            }
            .actionConfirmation(
                isPresented: Binding(get: { pendingUnbindDevice != nil }, set: { if !$0 { pendingUnbindDevice = nil } }),
                title: "解绑设备",
                message: "解绑后该设备将释放名额并需重新绑定才可在线下载更新。",
                confirmTitle: "解绑"
            ) {
                if let dev = pendingUnbindDevice {
                    Task { await performUnbind(targetDeviceID: dev.deviceID) }
                }
            }
            .actionConfirmation(
                isPresented: $confirmUnbindSelf,
                title: "解除本机在线更新授权",
                message: "解除后将释放本机设备名额；原有赞助群与 @ipadn_bot 获取方式不受影响。",
                confirmTitle: "解除本机绑定"
            ) {
                Task { await performUnbind(targetDeviceID: nil) }
            }
        }
    }

    @ViewBuilder
    private var bindSections: some View {
        Section {
            Picker("验证方式", selection: $mode) {
                Text("爱发电订单号").tag(SponsorUpdateBindMode.afdian)
                Text("Bot 绑定码").tag(SponsorUpdateBindMode.code)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        }

        Section {
            HStack(spacing: 8) {
                TextField(
                    mode == .afdian ? "粘贴爱发电完整订单号" : "粘贴 @ipadn_bot 绑定码（如 ABCD-EFGH）",
                    text: $credential
                )
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(.body.monospaced())
                Button("粘贴") {
                    if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
                        UX.tapLight()
                        credential = pasted
                    }
                }
                .buttonStyle(.borderless)
                .font(.subheadline.weight(.medium))
            }
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            Button {
                Task { await submitBind() }
            } label: {
                HStack {
                    Spacer()
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("验证并绑定此设备")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(busy || credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("sponsor-auth.submit")
        } footer: {
            Text(mode == .afdian
                 ? "在爱发电「我的 › 订单」详情中复制完整订单号。本功能为可选项（每份赞助最多绑定 3 台设备），原有赞助群与 @ipadn_bot 获取方式保持不变。"
                 : "USDT 赞助者或已在赞助群的成员，私聊 @ipadn_bot 发送 /updatekey 即可获得 5 分钟一次性绑定码（每份赞助最多绑定 3 台设备）。")
        }
    }

    @ViewBuilder
    private var boundSections: some View {
        Section("当前授权") {
            HStack {
                Text("赞助凭证")
                Spacer()
                Text(status?.sponsorHint ?? SponsorUpdateService.sponsorHintSnapshot ?? "—")
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("已绑定设备")
                Spacer()
                let count = status?.deviceCount ?? SponsorUpdateService.deviceCountSnapshot
                let limit = status?.deviceLimit ?? SponsorUpdateService.deviceLimitSnapshot
                Text("\(count) / \(limit)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }

        if let devices = status?.devices, !devices.isEmpty {
            Section {
                ForEach(devices) { dev in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(dev.deviceName)
                                    .font(.body.weight(.medium))
                                if dev.isCurrent {
                                    TagBadge(text: "本机", tint: UX.tint, flexibleWidth: true)
                                }
                            }
                            Text(Date(timeIntervalSince1970: dev.boundAt).formatted(date: .abbreviated, time: .shortened))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !dev.isCurrent {
                            Button("解绑", role: .destructive) {
                                UX.feedback()
                                pendingUnbindDevice = dev
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                            .disabled(busy)
                        }
                    }
                }
            } header: {
                Text("设备列表")
            } footer: {
                Text("每份赞助凭证最多绑定 3 台设备；解绑旧设备可释放名额。每次在线下载的安装包均包含独立校验信息，请勿外传安装包或分享授权凭证。")
            }
        }

        Section {
            Button("解除本机绑定", role: .destructive) {
                UX.feedback()
                confirmUnbindSelf = true
            }
            .disabled(busy)
        }
    }

    private func submitBind() async {
        guard !busy else { return }
        busy = true
        feedbackError = nil
        feedbackInfo = nil
        defer { busy = false }
        do {
            let result = try await SponsorUpdateService.bind(mode: mode, credential: credential)
            status = result
            isBound = true
            credential = ""
            UX.success()
            feedbackInfo = AppText.text("绑定成功，现在可以直接在应用内下载官方更新包。")
            onUpdated?()
        } catch {
            UX.error()
            feedbackError = error.localizedDescription
        }
    }

    private func loadStatus() async {
        guard !loadingStatus else { return }
        loadingStatus = true
        feedbackError = nil
        defer { loadingStatus = false }
        do {
            let result = try await SponsorUpdateService.fetchStatus()
            status = result
            isBound = true
            onUpdated?()
        } catch {
            isBound = SponsorUpdateService.isBoundSnapshot
            feedbackError = error.localizedDescription
            onUpdated?()
        }
    }

    private func performUnbind(targetDeviceID: String?) async {
        guard !busy else { return }
        busy = true
        feedbackError = nil
        feedbackInfo = nil
        defer { busy = false; pendingUnbindDevice = nil }
        do {
            let updated = try await SponsorUpdateService.unbind(targetDeviceID: targetDeviceID)
            if let updated {
                status = updated
                isBound = true
                feedbackInfo = AppText.text("已解绑该设备并释放名额。")
            } else {
                status = nil
                isBound = false
                feedbackInfo = AppText.text("已解除本机在线更新绑定。")
            }
            UX.success()
            onUpdated?()
        } catch {
            UX.error()
            feedbackError = error.localizedDescription
        }
    }
}
