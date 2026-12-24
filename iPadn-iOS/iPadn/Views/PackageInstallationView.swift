import SwiftUI

struct PackageInstallationView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var loopback = BuiltInLoopbackManager.shared
    let job: DownloadJob
    /// Opened because the download just finished: start installing right away.
    var startsAutomatically = false
    /// Optional explicit IPA file URL for external packages (such as TestFlight builds)
    /// that live outside `DownloadManager`'s managed jobs directory.
    var packageFileURL: URL? = nil
    /// Optional explicit icon URL for external packages.
    var packageIconURL: URL? = nil
    /// TestFlight IPAs carry SINF without an App Store `iTunesMetadata.plist` purchase record.
    var isTestFlight = false
    /// False for SINF-transferred IPAs that intentionally omit `iTunesMetadata.plist`.
    var supportsUpdateBlocking = true
    /// Called when native installation completes successfully.
    var onInstalled: (() -> Void)? = nil
    @State private var busy = false
    /// The link is open and the system is loading the install details: the
    /// button keeps showing progress until its prompt actually appears.
    @State private var openingSystem = false
    @State private var message: String?
    @State private var issue: String?
    @State private var sharedFile: SharedFile?
    /// The system took the install link; show how far it has got.
    @State private var started = false
    @State private var attempted = false
    /// Which request the delayed connection check belongs to.
    @State private var attempt = 0
    @State private var proxied = false
    /// How far a native installation has got; nil when none is running.
    @State private var nativePhase: NativeInstaller.Phase?
    @State private var cancelling = false
    @State private var autoStartPending = false
    @State private var autoStartTask: Task<Void, Never>?
    @State private var installTask: Task<Void, Never>?
    @State private var followUpTask: Task<Void, Never>?
    /// Native installation only: keep the App Store from offering updates.
    @State private var blockUpdates = false
    /// Set once post-install auto-cleanup deleted the local downloaded package.
    @State private var packageDeletedAfterInstall = false
    /// Non-nil when post-install policy is `.ask` and the installed IPA can be deleted.
    @State private var pendingDeleteFileAfterInstall: URL?
    /// Structured Code 46 conflict surfaced by the last native install attempt.
    @State private var code46Conflict: NativeInstaller.Code46Conflict?
    @State private var confirmingCode46Reset = false
    @State private var resettingCode46 = false
    @State private var issueOffersBuiltInLoopback = false
    private var native: Bool { store.settings.usesNativeInstallation }
    private var resolvedFileURL: URL? { packageFileURL ?? manager.fileURL(job) }
    private var resolvedIconURL: URL? { packageIconURL ?? job.displayApp(packageIcon: manager.packageIconURL(job)).iconURL }
    private var isNativeCancellable: Bool { nativePhase?.isCancellable == true }
    private var isLockedInSystemInstall: Bool { nativePhase?.isCancellable == false }
    private var canCancel: Bool { autoStartPending || busy || isNativeCancellable }
    private var canResetConflictingApp: Bool {
        guard NativeInstaller.uninstallIsAvailable else { return false }
        let target = job.app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let selfID = Bundle.main.bundleIdentifier?.lowercased()
        return !target.isEmpty && target != "app.local.ipadn" && target != selfID
    }
    private var appStoreDirectURL: URL? {
        guard !isTestFlight else { return nil }
        let digits = job.app.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return URL(string: "itms-apps://itunes.apple.com/app/id\(digits)")
        }
        return URL(string: "itms-apps://")
    }
    private var isLoopbackSelfUpdateRisk: Bool {
        native
            && NativeInstaller.isSystemVersionSupported
            && !loopback.isConnected
            && !loopback.liveState.isDirect
            && NativeInstaller.isKnownLoopbackVPNApp(bundleID: job.app.bundleID, name: job.app.name)
    }
    var body: some View {
        CompatStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        AppIcon(url: resolvedIconURL, size: 80)
                        VStack(spacing: 4) {
                            Text(job.app.name).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                            let subtitle = [job.userFacingVersion.isEmpty ? "" : AppText.text("版本 \(job.userFacingVersion)"), job.app.size > 0 ? job.app.size.byteLabel : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · ")
                            if isTestFlight || !subtitle.isEmpty {
                                HStack(spacing: 5) {
                                    if isTestFlight {
                                        TestFlightIcon(size: 14)
                                    }
                                    if !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        let isInstallWorking = autoStartPending || busy || openingSystem || cancelling || resettingCode46 || nativePhase != nil
                        Button {
                            MicroHintStore.shared.complete(.packageNativeInstall)
                            requestInstallation()
                        } label: {
                            HStack(spacing: 8) {
                                if autoStartPending || busy || openingSystem { ProgressView().tint(UX.onAccent) }
                                Text(cancelling ? "正在取消…"
                                     : isLockedInSystemInstall ? "系统正在安装…"
                                     : nativePhase != nil ? "正在安装…"
                                     : (autoStartPending || busy) ? "正在准备…"
                                     : openingSystem ? "正在打开安装…" : "安装")
                                    .compatContentTransitionOpacity()
                            }
                            .frame(maxWidth: .infinity)
                            .animation(UX.Motion.gentle(reduceMotion), value: isInstallWorking)
                        }
                        .buttonStyle(PrimaryButtonStyle(isLoading: isInstallWorking))
                        .frame(maxWidth: 420)
                        .disabled(isInstallWorking || packageDeletedAfterInstall)
                        .microHintPopover(
                            id: .packageNativeInstall,
                            message: "原生安装与电脑安装效果相同，保留原应用数据，且后续可在 App Store 正常更新",
                            symbol: "arrow.down.app",
                            arrowEdge: .top,
                            when: native && !isInstallWorking
                        )
                        .accessibilityIdentifier("installation.request")
                        if native && NativeInstaller.isSystemVersionSupported && BuiltInLoopbackManager.isSupported && !loopback.isConnected && !loopback.liveState.isDirect && !isInstallWorking {
                            Button {
                                startBuiltInLoopbackAndInstall()
                            } label: {
                                HStack(spacing: 8) {
                                    if loopback.busy || loopback.isTransitioning {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "network")
                                    }
                                    Text(loopback.busy || loopback.isTransitioning ? "正在开启内置回环…" : "开启内置回环")
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(CapsuleButtonStyle())
                            .frame(maxWidth: 420, minHeight: 36)
                            .disabled(loopback.busy || loopback.isTransitioning)
                            .accessibilityIdentifier("installation.enable-loopback")
                        }
                        if canCancel || isLockedInSystemInstall {
                            Button {
                                cancelInstallation()
                            } label: {
                                Label(isLockedInSystemInstall ? "系统安装阶段无法取消" : cancelling ? "正在取消…" : "取消安装",
                                      systemImage: isLockedInSystemInstall ? "lock.fill" : "xmark.circle")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(isLockedInSystemInstall || cancelling ? Color.secondary : Color.red)
                            .frame(maxWidth: 420, minHeight: 44)
                            .disabled(isLockedInSystemInstall || cancelling)
                            .accessibilityIdentifier("installation.cancel")
                        }
                        if !native, attempted || InstallLog.insideLiveContainer {
                            Button { requestInstallation(viaBrowser: true) } label: {
                                Label("在 Safari 中安装", systemImage: "safari").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderless)
                            .frame(maxWidth: 420, minHeight: 44)
                            .disabled(busy || openingSystem || cancelling)
                            .accessibilityIdentifier("installation.browser")
                        }
                        Button {
                            if let file = resolvedFileURL { sharedFile = SharedFile(url: file) }
                            else { issue = AppText.text("找不到安装包文件，请重新下载。") }
                        } label: { Label("导出安装包", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderless)
                        .frame(maxWidth: 420, minHeight: 44)
                        .disabled(packageDeletedAfterInstall)
                        SideloadHandoffMenu(
                            fileURL: resolvedFileURL,
                            disabled: packageDeletedAfterInstall || isInstallWorking,
                            style: .borderlessButton
                        )
                        .buttonStyle(.borderless)
                        .frame(maxWidth: 420, minHeight: 44)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                if let nativePhase {
                    Section { NativeProgressRow(phase: nativePhase, cancelling: cancelling) }
                } else if resettingCode46 {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在清除冲突任务并准备重装…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } else if started {
                    Section {
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            InstallProgressRow(progress: InstallLog.shared.currentProgress, note: message)
                        }
                    }
                } else if let message {
                    Section { Label(message, systemImage: "checkmark.circle.fill").font(.subheadline).foregroundStyle(.primary) }
                }
                if let conflict = code46Conflict, native, nativePhase == nil, !busy, !resettingCode46 {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.body)
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(code46Headline(for: conflict))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(code46Summary(for: conflict))
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        if let storeURL = appStoreDirectURL, conflict.creator != .mobileBackup {
                            Button {
                                UX.tapLight()
                                openURL(storeURL)
                            } label: {
                                Label("前往 App Store 查看", systemImage: "arrow.up.forward.app")
                            }
                            .accessibilityIdentifier("installation.code46-open-appstore")
                        }
                        if canResetConflictingApp {
                            Button(role: conflict.mayEraseUserData ? .destructive : nil) {
                                UX.tapLight()
                                confirmingCode46Reset = true
                            } label: {
                                Label(
                                    conflict.mayEraseUserData ? "卸载旧应用并重新安装" : "清除冲突占位并重新安装",
                                    systemImage: conflict.mayEraseUserData ? "trash" : "arrow.clockwise"
                                )
                            }
                            .accessibilityIdentifier("installation.code46-reset-reinstall")
                        }
                    }
                    .accessibilityIdentifier("installation.code46-recovery")
                }
                if isLoopbackSelfUpdateRisk {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.body)
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(BuiltInLoopbackManager.isSupported
                                 ? "检测到此应用为代理/VPN 工具：若当前正用它提供 10.7.0.1 回环，覆盖安装它自身时系统会先停止其扩展导致安装卡住或中断。建议先点上方「开启内置回环」再安装。"
                                 : "检测到此应用为代理/VPN 工具：若当前正用它提供 10.7.0.1 回环，覆盖安装它自身时系统会先停止其扩展导致安装卡住或中断。请先改用 LocalDevVPN 或其他回环工具后再安装。")
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                    .accessibilityIdentifier("installation.loopback-self-update-warning")
                }
                if native && !isTestFlight && supportsUpdateBlocking {
                    Section {
                        Toggle("阻止 App Store 更新", isOn: $blockUpdates)
                            .disabled(nativePhase != nil)
                            .accessibilityIdentifier("installation.block-updates")
                    } footer: {
                        Text("开启后，App Store 会把这个应用当作最新版本，不再提示或自动更新，同时 iPadn 也会静音该版本的新版本提醒。想恢复更新时，关闭此项再安装一次即可。")
                    }
                }
                Section {
                    NavigationLink { InstallationSettingsView() } label: {
                        LabeledContent("安装方式", value: store.settings.installationMethodTitle)
                    }.accessibilityIdentifier("installation.settings")
                    .disabled(nativePhase != nil)
                    if !isTestFlight, let boundAccount = job.account, !boundAccount.isEmpty {
                        LabeledContent("绑定账号", value: boundAccount)
                    }
                    if isTestFlight && !native {
                        InlineIssue(message: AppText.text("TestFlight 未解密原包不支持一键安装或 OTA（会在桌面留下无法验证的小云朵），请切换到「原生安装」，或在专业模式解密后再用自签工具安装。"))
                    }
                    if isTestFlight {
                        DisclosureGroup("提示「无法验证」或出现小云朵？") {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("iOS 仅允许系统官方「TestFlight」写入 30 天测试描述文件（第三方安装通道会遇到系统权限限制）。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("• 原生直装 / 降级历史版本：请先用官方「TestFlight」App 安装过一次该应用，待本机保有 30 天测试描述文件后，即可在 iPadn 直接原生安装或切换历史版本；")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("• 不装官方 TestFlight：可在专业模式对该包使用「解密导出」，再用自签工具重新签名安装。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Menu {
                                    ForEach(SystemStorefrontSwitcher.presets) { option in
                                        Button {
                                            UX.tapLight()
                                            if let url = option.url { openURL(url) }
                                        } label: {
                                            Text(option.titleKey)
                                        }
                                    }
                                } label: {
                                    Label("官方 TestFlight 地区缓存异常？临时切换系统商店区", systemImage: "globe")
                                        .font(.footnote.weight(.medium))
                                }
                                .padding(.top, 4)
                            }
                            .padding(.vertical, 4)
                        }
                    } else {
                        DisclosureGroup("安装后打不开或提示登录 App Store？") {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("加密原包依赖本机系统 FairPlay 授权；仅在 iPadn 内登录账号不会向系统写入授权密钥。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("• 请在系统「App Store」或弹窗提示中用下载该包的 Apple 账号登录授权一次（同一账号本机授权一次后即可切回主号长期使用）；")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("• 若不想在系统登录该账号，可在专业模式「应用包」对该包使用「转移 SINF 授权」或「解密」后再安装。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    if !native && !isTestFlight {
                        DisclosureGroup("如何在保留数据的情况下降级或替换？") {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("非原生安装无法直接覆盖已安装的 App Store 应用，直接删除桌面图标会清空本地数据。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("1. 前往系统「设置 › 通用 › iPhone 储存空间」，找到对应应用；")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("2. 点按蓝色的「卸载 App」（切勿点红色的「删除 App」），系统会保留文稿与数据；")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Text("3. 回到此页点击「安装」即可恢复原本地数据（仅限同 Bundle ID 的 App Store 官方包；如需直接原地覆盖，建议改用「原生安装」）。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                        .accessibilityIdentifier("installation.ota-offload-guide")
                    }
                } footer: {
                    if native {
                        if case .connectedDirect(let viaHotspot) = loopback.liveState {
                            Text(viaHotspot
                                 ? "当前已通过个人热点免回环直连就绪，无需开启 VPN 或回环，完成前请勿退出 iPadn。\n安装后 App Store 能识别并更新这个应用；设备上已有的 App Store 版本会被直接覆盖，数据保留。"
                                 : "当前已通过 Wi-Fi 免回环直连就绪，无需开启 VPN 或回环，完成前请勿退出 iPadn。\n安装后 App Store 能识别并更新这个应用；设备上已有的 App Store 版本会被直接覆盖，数据保留。")
                        } else if loopback.isCellularOnly {
                            Text(NativeInstaller.hasClassicPairingFile
                                 ? "当前为纯蜂窝网络：推荐直接开启「个人热点」即可免回环直连安装；若不开热点且已配置远程配对，可先开启内置回环再临时关闭「蜂窝数据」安装。\n安装后 App Store 能识别并正常更新，同应用会直接覆盖且保留数据。"
                                 : "当前正在使用蜂窝数据：无需开飞行模式，先开启内置回环，再下拉控制中心临时关闭「蜂窝数据」即可原生安装，装完再打开蜂窝数据。\n安装后 App Store 能识别并正常更新，同应用会直接覆盖且保留数据。")
                        } else {
                            Text("安装前请先开启内置回环或连接本机回环（如 LocalDevVPN），完成前请勿退出 iPadn。\n安装后 App Store 能识别并更新这个应用；设备上已有的 App Store 版本会被直接覆盖，数据保留。")
                        }
                    } else {
                        Text(installationHint)
                    }
                }
            }.toolPage().navigationTitle("安装").navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    if native && (NativeInstaller.isSystemVersionSupported || NativeInstaller.hasClassicPairingFile) {
                        loopback.startLiveMonitoring()
                    }
                }
                .onDisappear {
                    if native && (NativeInstaller.isSystemVersionSupported || NativeInstaller.hasClassicPairingFile) {
                        loopback.stopLiveMonitoring()
                    }
                }
                .task {
                    if native && NativeInstaller.isSystemVersionSupported {
                        await loopback.refreshStatus()
                    }
                    proxied = await Task.detached(priority: .utility) { LocalHostRecord.proxyOrVPNActive }.value
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") {
                    cancelInstallation(silent: true)
                    dismiss()
                }.disabled(isLockedInSystemInstall || cancelling || resettingCode46) } }
                .interactiveDismissDisabled(isLockedInSystemInstall || cancelling || resettingCode46)
                .sheet(item: $sharedFile) { ShareSheet(items: [$0.url]) }
                .compatibleOnChange(of: scenePhase) { phase in if phase != .active { openingSystem = false } }
                .onAppear {
                    guard startsAutomatically, !attempted, autoStartTask == nil else { return }
                    autoStartPending = true
                    autoStartTask = Task { @MainActor in
                        defer { autoStartPending = false; autoStartTask = nil }
                        do { try await compatSleep(milliseconds: Double(500)) } catch { return }
                        guard !Task.isCancelled else { return }
                        requestInstallation()
                    }
                }
                .onDisappear { cancelInstallation(silent: true) }
                .actionConfirmation(
                    isPresented: Binding(get: { pendingDeleteFileAfterInstall != nil }, set: { if !$0 { pendingDeleteFileAfterInstall = nil } }),
                    title: "安装完成，是否删除安装包？",
                    message: "可删除本地下载的安装包以释放空间，或保留以便日后重新安装。",
                    detail: [job.userFacingTitle, job.app.size > 0 ? job.app.size.byteLabel : ""].filter { !$0.isEmpty }.joined(separator: " · "),
                    confirmTitle: "删除安装包",
                    cancelTitle: "保留"
                ) {
                    guard let file = pendingDeleteFileAfterInstall else { return }
                    pendingDeleteFileAfterInstall = nil
                    Task { @MainActor in
                        if await cleanupDownloadedPackageAfterNativeInstall(file: file) {
                            packageDeletedAfterInstall = true
                            message = (message ?? "") + "\n" + AppText.text("已删除本地安装包。")
                        }
                    }
                }
                .actionConfirmation(
                    isPresented: $confirmingCode46Reset,
                    title: code46Conflict?.mayEraseUserData == true ? "确认卸载并重新安装？" : "确认清除冲突占位并重装？",
                    message: code46Conflict?.mayEraseUserData == true
                        ? "此操作会卸载设备上的现有应用并清空其本地数据，随后重新发起安装。如需保留数据，请先在 App Store 取消队列或重启手机后再试。"
                        : "将先清除系统为此应用保留的异常安装占位（不会影响正常本地数据），随后立即重新安装。",
                    detail: job.userFacingTitle,
                    confirmTitle: code46Conflict?.mayEraseUserData == true ? "卸载并重装" : "清除并重装",
                    destructive: code46Conflict?.mayEraseUserData == true
                ) {
                    resetCode46AndReinstall()
                }
                .alert(attempted && native ? "安装失败" : "安装未开始", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil; issueOffersBuiltInLoopback = false } })) {
                    if issueOffersBuiltInLoopback && BuiltInLoopbackManager.isSupported && !loopback.isConnected {
                        Button("开启内置回环并重试") {
                            issue = nil
                            issueOffersBuiltInLoopback = false
                            startBuiltInLoopbackAndInstall()
                        }
                    }
                    Button("知道了", role: .cancel) {
                        issue = nil
                        issueOffersBuiltInLoopback = false
                    }
                } message: { Text(issue ?? "") }
        }
    }
    /// What this install method needs to succeed.
    private var installationHint: String {
        var text = store.settings.automaticInstallation ? AppText.text("安装完成前请勿退出 iPadn。")
            : store.settings.localInstallation ? AppText.text("需先在安装方式中创建证书、安装描述文件并开启信任。")
            : AppText.text("需要已配置的代理规则。")
        if InstallLog.insideLiveContainer && store.settings.automaticInstallation {
            text += "\n" + AppText.text("在 LiveContainer 中运行时，请在 LiveContainer 里长按 iPadn，打开设置中的「修复文件导入」，一键安装才能弹出系统安装窗口；仍不行时可以改用「本机证书」。")
        }
        text += proxied ? proxyHint : ""
        text += "\n" + AppText.text("这种方式安装的应用 App Store 无法识别和更新，也不能覆盖设备上已有的 App Store 版本；需要这两项时请改用「原生安装」或导出到电脑安装。")
        return text
    }
    /// Shown while a proxy or VPN is on: the address this method needs to reach directly.
    private var proxyHint: String {
        let host = store.settings.automaticInstallation ? "api.palera.in"
            : store.settings.localInstallation ? "ipadn.localtest.me" : nil
        guard let host else { return "" }
        return "\n" + AppText.text("已开启代理：如果无法安装，请为 \(host) 添加直连（DIRECT）规则。")
    }
    private func cancelInstallation(silent: Bool = false) {
        autoStartTask?.cancel(); autoStartTask = nil
        autoStartPending = false
        followUpTask?.cancel(); followUpTask = nil
        openingSystem = false
        if isLockedInSystemInstall {
            cancelling = false
            if !silent {
                message = AppText.text("已进入系统安装阶段，无法中断，请等待完成。")
            }
            return
        }
        guard busy || isNativeCancellable || installTask != nil else {
            if !silent, attempted { message = AppText.text("已取消安装。") }
            return
        }
        UX.feedback()
        if nativePhase != nil {
            cancelling = true
            NativeInstaller.cancel()
            installTask?.cancel()
            return
        }
        attempt += 1
        installTask?.cancel(); installTask = nil
        store.installation.stopHosting()
        busy = false
        cancelling = false
        started = false
        message = silent ? nil : AppText.text("已取消安装。")
    }

    private func startBuiltInLoopbackAndInstall() {
        guard !loopback.busy, !loopback.isTransitioning else { return }
        UX.tapLight()
        Task {
            if await loopback.startAndWait() {
                UX.success()
                if loopback.isCellularOnly {
                    message = AppText.text("内置回环已开启，请下拉控制中心临时关闭「蜂窝数据」后再点按「安装」。")
                } else if NativeInstaller.hasPairingFile {
                    requestNativeInstallation()
                }
            } else {
                UX.warning()
                if let err = loopback.lastError, !err.isEmpty {
                    issueOffersBuiltInLoopback = false
                    issue = err
                }
            }
        }
    }

    /// Hands the package to the system installer and waits for it to finish.
    private func requestNativeInstallation() {
        guard !busy, !cancelling, nativePhase == nil else { return }
        if manager.isAutoInstalling(bundleID: job.app.bundleID) {
            UX.warning()
            issue = AppText.text("后台自动安装正在安装此应用，请等待其完成后再试。")
            return
        }
        UX.tapLight()
        autoStartTask?.cancel(); autoStartTask = nil; autoStartPending = false
        followUpTask?.cancel(); followUpTask = nil
        installTask?.cancel()
        attempt += 1
        let current = attempt
        busy = true; cancelling = false; message = nil; issue = nil; issueOffersBuiltInLoopback = false; code46Conflict = nil; started = false; attempted = true; nativePhase = .connecting; pendingDeleteFileAfterInstall = nil
        installTask = Task { @MainActor in
            defer {
                if attempt == current {
                    busy = false
                    cancelling = false
                    nativePhase = nil
                    installTask = nil
                }
            }
            do {
                guard let file = resolvedFileURL else { throw ToolError.message(AppText.text("找不到安装包文件，请重新下载。")) }
                let outcome = try await NativeInstaller.install(package: file, bundleID: job.app.bundleID, blockUpdates: !isTestFlight && supportsUpdateBlocking && blockUpdates) { phase in
                    Task { @MainActor in
                        guard attempt == current, nativePhase != nil else { return }
                        nativePhase = phase
                        if !phase.isCancellable && cancelling {
                            cancelling = false
                            message = AppText.text("已进入系统安装阶段，无法中断，请等待完成。")
                        }
                    }
                }
                guard attempt == current else { return }
                UX.success()
                onInstalled?()
                message = (!isTestFlight && outcome.after?.recognisedByAppStore == false)
                    ? AppText.text("安装完成，但系统没有保留这个安装包的购买记录，App Store 可能无法识别它。")
                    : outcome.upgraded ? AppText.text("已覆盖安装，原有数据保留。") : AppText.text("安装完成。")
                if !isTestFlight {
                    if blockUpdates {
                        store.keepVersion(true, of: job)
                        if outcome.after?.updatesBlocked == true {
                            message = (message ?? "") + "\n" + AppText.text("已阻止 App Store 更新，并已静音 iPadn 对此版本的新版本提醒。")
                        }
                    } else if store.keepsVersion(job) {
                        store.keepVersion(false, of: job)
                    }
                }
                switch store.settings.postInstallPackagePolicy {
                case .delete:
                    if await cleanupDownloadedPackageAfterNativeInstall(file: file) {
                        packageDeletedAfterInstall = true
                        message = (message ?? "") + "\n" + AppText.text("已自动删除本地安装包。")
                    }
                case .ask:
                    if canCleanupDownloadedPackage(file: file) {
                        pendingDeleteFileAfterInstall = file
                    }
                case .keep:
                    break
                }
            } catch is CancellationError {
                guard attempt == current else { return }
                message = AppText.text("已取消安装。")
            } catch {
                guard attempt == current else { return }
                UX.warning()
                if let failure = error as? NativeInstaller.Failure {
                    code46Conflict = failure.code46Conflict
                    let isLoopbackError = failure.stage == "connect"
                        || (failure.stage == "pairing" && NativeInstaller.isPairingTransportFailure(failure.detail))
                        || ((failure.stage == "upload" || failure.stage == "install")
                            && NativeInstaller.isKnownLoopbackVPNApp(bundleID: job.app.bundleID, name: job.app.name)
                            && NativeInstaller.isPairingTransportFailure(failure.detail))
                    issueOffersBuiltInLoopback = isLoopbackError
                        && BuiltInLoopbackManager.isSupported
                        && !loopback.isConnected
                } else {
                    code46Conflict = nil
                    issueOffersBuiltInLoopback = false
                }
                issue = error.localizedDescription
            }
        }
    }

    private func code46Headline(for conflict: NativeInstaller.Code46Conflict) -> LocalizedStringKey {
        switch conflict.creator {
        case .appStore:
            return "App Store 正占用此应用的安装队列"
        case .mobileBackup:
            return "iCloud 云备份恢复正占用此应用"
        case .testFlight:
            return "官方 TestFlight 正占用此应用的安装队列"
        case .other, .unknown:
            return "系统安装队列冲突（Code 46）"
        }
    }

    private func code46Summary(for conflict: NativeInstaller.Code46Conflict) -> LocalizedStringKey {
        switch conflict.creator {
        case .appStore:
            if conflict.mayEraseUserData {
                return "请先前往 App Store 取消排队或等待下载完成，若无进度可重启手机；如无需保留本地数据，也可在下方卸载旧应用后重装。"
            }
            return "检测到 App Store 存在未完成的安装占位，可先前往 App Store 取消，或直接清除占位后重试。"
        case .mobileBackup:
            return "请前往「系统设置 › Apple 账户 › iCloud › iCloud 云备份」等待恢复完成或停止恢复后再试。"
        case .testFlight:
            return "请先打开官方 TestFlight 取消或等待安装完成，或重启手机清空队列后重试。"
        case .other, .unknown:
            if conflict.mayEraseUserData {
                return "请先在 App Store 取消排队或重启手机清空队列；如无需保留本地数据，也可在下方卸载旧应用后重装。"
            }
            return "可尝试清除系统残留占位并重新安装，或重启手机清空队列后再试。"
        }
    }

    private func resetCode46AndReinstall() {
        guard !busy, !cancelling, !resettingCode46, nativePhase == nil, canResetConflictingApp else { return }
        UX.tapLight()
        resettingCode46 = true
        issue = nil
        message = nil
        let targetBundleID = job.app.bundleID
        Task { @MainActor in
            do {
                let result = try await NativeInstaller.uninstallApps(bundleIDs: [targetBundleID])
                if let failed = result.failed.first {
                    resettingCode46 = false
                    UX.warning()
                    issue = AppText.text("清除冲突任务失败：\(failed.message)")
                    return
                }
                try? await compatSleep(milliseconds: Double(450))
                resettingCode46 = false
                code46Conflict = nil
                requestNativeInstallation()
            } catch {
                resettingCode46 = false
                UX.warning()
                issue = error.localizedDescription
            }
        }
    }

    /// True only for iPadn-managed downloaded IPAs (Store download jobs or indexed TestFlight downloads),
    /// never for manually imported or decrypted user archives.
    private func canCleanupDownloadedPackage(file: URL) -> Bool {
        if !isTestFlight && packageFileURL == nil {
            return manager.jobs.contains { $0.id == job.id }
        }
        #if canImport(TestFlightKit)
        if isTestFlight {
            let targetPath = file.standardizedFileURL.path
            return TFProductIndex.shared.items.contains { $0.fileURL.standardizedFileURL.path == targetPath }
        }
        #endif
        return false
    }

    /// Deletes only iPadn-managed downloaded IPAs (Store download jobs or indexed TestFlight downloads),
    /// never touching manually imported or decrypted user archives.
    private func cleanupDownloadedPackageAfterNativeInstall(file: URL) async -> Bool {
        if !isTestFlight && packageFileURL == nil {
            do {
                try manager.remove(job.id)
                return true
            } catch {
                InstallLog.shared.add("post-install package cleanup skipped for \(job.app.name): \(error.localizedDescription)")
                return false
            }
        }
        #if canImport(TestFlightKit)
        if isTestFlight {
            let targetPath = file.standardizedFileURL.path
            if let item = TFProductIndex.shared.items.first(where: { $0.fileURL.standardizedFileURL.path == targetPath }) {
                await TFProductIndex.shared.deleteAsync(item)
                FairPlayPresentation.shared.markFilesChanged()
                return true
            }
        }
        #endif
        return false
    }
    private func requestInstallation(viaBrowser: Bool = false) {
        if native, !viaBrowser { requestNativeInstallation(); return }
        guard !busy, !openingSystem, !cancelling else { return }
        UX.feedback()
        autoStartTask?.cancel(); autoStartTask = nil; autoStartPending = false
        followUpTask?.cancel(); followUpTask = nil
        installTask?.cancel()
        busy = true; cancelling = false; message = nil; issue = nil; started = false; attempted = true
        attempt += 1
        let current = attempt
        installTask = Task { @MainActor in
            defer {
                if attempt == current {
                    busy = false
                    cancelling = false
                    installTask = nil
                }
            }
            do {
                guard let file = resolvedFileURL else { throw ToolError.message(AppText.text("找不到安装包文件，请重新下载。")) }
                let url: URL
                if store.settings.automaticInstallation {
                    url = try await store.installation.automaticInstallURL(job: job, file: file)
                } else if store.settings.localInstallation {
                    url = try await store.installation.localInstallURL(job: job, file: file, host: store.settings.localInstallHost,
                        icon: resolvedIconURL)
                } else {
                    url = try await store.installation.installURL(job: job, file: file, plistServer: store.settings.plistServer)
                }
                try Task.checkCancellation()
                guard attempt == current else { return }
                let local = !store.settings.automaticInstallation && store.settings.localInstallation
                let served = InstallLog.shared.manifestCount
                let target = try viaBrowser ? store.installation.browserPage(installURL: url, app: job.app) : url
                try Task.checkCancellation()
                guard attempt == current else { return }
                InstallLog.shared.beginInstallation()
                openURL(target) { accepted in
                    guard attempt == current else { return }
                    InstallLog.shared.add((viaBrowser ? "install page handed to Safari: " : "install link handed to the system: ")
                                          + (accepted ? "accepted" : "refused"))
                    if accepted {
                        started = true
                        // Until the prompt (or Safari) takes over the screen.
                        openingSystem = true
                        message = viaBrowser ? AppText.text("请在 Safari 中确认安装，然后回到 iPadn 等待完成。") : AppText.text("请在系统弹窗中确认安装，完成前请勿退出 iPadn。")
                        followUpTask?.cancel()
                        followUpTask = Task { @MainActor in
                            if local, !viaBrowser {
                                do { try await compatSleep(seconds: Double(6)) } catch { return }
                                guard attempt == current else { return }
                                if InstallLog.shared.manifestCount == served {
                                    message = nil; started = false; openingSystem = false
                                    issue = proxied
                                        ? AppText.text("系统没能连接到 iPadn 的本机安装服务。开启代理或 VPN 时，请在代理规则中为 ipadn.localtest.me 添加直连（DIRECT）规则，或暂时关闭代理；也可以改用一键安装。")
                                        : AppText.text("系统没能连接到 iPadn 的本机安装服务。请在「设置 › 通用 › 关于本机 › 证书信任设置」中确认已开启 iPadn 本机安装 CA；也可以改用一键安装。")
                                    return
                                }
                                do { try await compatSleep(seconds: Double(6)) } catch { return }
                            } else {
                                do { try await compatSleep(seconds: Double(12)) } catch { return }
                            }
                            if attempt == current { openingSystem = false }
                        }
                    }
                    else { issue = AppText.text("无法开始安装，请检查安装方式，或导出安装包。"); store.installation.stopHosting() }
                }
            } catch is CancellationError {
                store.installation.stopHosting()
                guard attempt == current else { return }
                message = AppText.text("已取消安装。")
            } catch {
                guard attempt == current else { return }
                UX.warning()
                issue = error.localizedDescription
            }
        }
    }
}

/// The step a native installation is at.
private struct NativeProgressRow: View {
    let phase: NativeInstaller.Phase
    var cancelling = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch phase {
            case .connecting:
                Label(cancelling ? "正在取消连接…" : "正在连接本机安装服务…", systemImage: "point.3.connected.trianglepath.dotted")
                ProgressView().tint(UX.tint)
            case .uploading(let fraction):
                Label(cancelling ? "正在取消传输…" : "正在传输安装包 \(Int(fraction * 100))%", systemImage: "arrow.down.app")
                ProgressView(value: fraction).tint(UX.tint).animation(.linear(duration: 0.3), value: fraction)
            case .installing(let fraction):
                Label("系统正在安装 \(Int(fraction * 100))%", systemImage: "gearshape.2")
                ProgressView(value: fraction).tint(UX.tint).animation(.linear(duration: 0.3), value: fraction)
                Text("已进入系统安装阶段，请等待完成，期间无法取消。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.subheadline.monospacedDigit())
        .padding(.vertical, 4)
        .accessibilityIdentifier("installation.native-progress")
    }
}

/// What the system is doing with the installation right now.
private struct InstallProgressRow: View {
    let progress: InstallLog.Progress
    let note: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if progress.finished {
                Label("安装包已传输完成，可以在主屏幕查看安装进度。", systemImage: "checkmark.circle.fill")
            } else if progress.started {
                Label("正在传输安装包 \(Int(progress.fraction * 100))%", systemImage: "arrow.down.app")
                ProgressView(value: progress.fraction).tint(UX.tint)
                    .animation(.linear(duration: 0.4), value: progress.fraction)
            } else {
                Label(note ?? AppText.text("请在系统弹窗中确认安装。"), systemImage: "hand.tap")
            }
        }
        .font(.subheadline.monospacedDigit())
        .padding(.vertical, 4)
        .accessibilityIdentifier("installation.progress")
    }
}
