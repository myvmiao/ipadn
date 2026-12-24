import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications

struct SettingsView: View {
    /// Settings are grouped into pages, like the system's Settings app, so
    /// the first screen stays short.
    enum Page: String, Hashable, Codable {
        case root, downloads, notifications, follow, appearance, widgets, lock, sources, maintenance
        var title: LocalizedStringKey {
            switch self {
            case .root: return "设置"
            case .downloads: return "下载"
            case .notifications: return "通知"
            case .follow: return "关注"
            case .appearance: return "外观与图标"
            case .widgets: return "小组件"
            case .lock: return "隐私与安全"
            case .sources: return "历史版本来源"
            case .maintenance: return "备份与维护"
            }
        }
    }
    var page = Page.root
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var chrome: AppChromeState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.openURL) private var openURL
    @AppStorage("ui.hasRegularCanvas") private var hasRegularCanvas = false
    @ObservedObject private var icons = AppIconService.shared
    @ObservedObject private var locationKeepAlive = BackgroundLocationKeepAlive.shared
    /// Results of the last "check all sources", by source.
    @State private var sourceChecks: [UUID: SourceCheckState] = [:]
    @State private var iconIssue: String?
    @State private var testingWebhook = false
    @State private var webhookTestResult: (ok: Bool, message: String)?
    private enum ActiveSheet: Identifiable {
        case addSource
        case exportBackup
        case importBackup
        case encryptedBackup(UUID, Data)
        case backupPreview(UUID, UnifiedBackupPreview)
        case share(SharedFile)
        case sponsorUpdateAuth

        var id: String {
            switch self {
            case .addSource: return "add-source"
            case .exportBackup: return "export-backup"
            case .importBackup: return "import-backup"
            case .encryptedBackup(let id, _): return "encrypted-\(id.uuidString)"
            case .backupPreview(let id, _): return "preview-\(id.uuidString)"
            case .share(let file): return "share-\(file.id.uuidString)"
            case .sponsorUpdateAuth: return "sponsor-update-auth"
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @State private var presentedShareURL: URL?
    @State private var resetSettings = false
    @State private var pendingExportURL: URL?
    @State private var deferredBackupImport: Result<BackupInspectResult, Error>?
    @State private var pendingBackup: Data?
    @State private var pendingDecryptedPreview: UnifiedBackupPreview?
    @State private var backupConflictPolicy: AccountBackupConflictPolicy = .skipExisting
    @State private var restoreDeviceIdentity = true
    @State private var clearCache = false
    @State private var backupPresentationTask: Task<Void, Never>?
    /// The appearance the home screen icon has: fixed by the icon theme, or the
    /// system's (not iPadn's own appearance setting) when following the system.
    private var iconScheme: ColorScheme {
        switch icons.theme {
        case .light: return .light
        case .dark: return .dark
        case .automatic:
            guard #available(iOS 18, *) else { return .light }
            let style = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive })?.screen.traitCollection.userInterfaceStyle
                ?? UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.screen.traitCollection.userInterfaceStyle
            if let style { return style == .dark ? .dark : .light }
            return colorScheme
        }
    }
    private var availableIconThemes: [AppIconService.Theme] {
        if #available(iOS 18, *) { return AppIconService.Theme.allCases }
        if icons.theme == .automatic { return AppIconService.Theme.allCases }
        return [.dark, .light]
    }
    private var supportsDownloadLiveActivity: Bool {
        if #available(iOS 16.2, *), !InstallLog.insideLiveContainer { return true }
        return false
    }
    private var supportsContinuedProcessingDownloadActivity: Bool {
        if #available(iOS 26.0, *), !InstallLog.insideLiveContainer {
            return DownloadActivity.supportsContinuedProcessingTask
        }
        return false
    }
    private func pageLink(_ page: Page, _ symbol: String, _ identifier: String) -> some View {
        CompatNavigationLink(value: AccountRoute.settings(page)) { Label(page.title, systemImage: symbol) }
            .accessibilityIdentifier(identifier)
    }
    var body: some View {
        ScrollViewReader { reader in
        Form {
            if page == .root {
            Section {
                pageLink(.downloads, "arrow.down.circle", "settings.page.downloads")
                pageLink(.notifications, "bell.badge", "settings.page.notifications")
                pageLink(.follow, "star", "settings.page.follow")
                pageLink(.appearance, "paintbrush", "settings.page.appearance")
                pageLink(.widgets, "square.grid.2x2", "settings.page.widgets")
                pageLink(.lock, "lock.shield", "settings.page.lock")
                pageLink(.sources, "clock.arrow.circlepath", "settings.page.sources")
                CompatNavigationLink(value: AccountRoute.installation) { Label("安装设置", systemImage: "arrow.down.app") }
                    .accessibilityIdentifier("settings.installation")
                pageLink(.maintenance, "wrench.and.screwdriver", "settings.page.maintenance")
            }
            }
            if page == .notifications {
            Section {
                Toggle("下载完成与失败通知", isOn: $store.settings.notifications)
                    .compatibleOnChange(of: store.settings.notifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.downloads")
                Toggle("已下载应用新版本提醒", isOn: $store.settings.updateNotifications)
                    .compatibleOnChange(of: store.settings.updateNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.updates")
                Toggle("关注应用动态提醒", isOn: $store.settings.watchNotifications)
                    .compatibleOnChange(of: store.settings.watchNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.watch")
                Toggle("iPadn 新版本通知", isOn: $store.settings.appUpdateNotifications)
                    .compatibleOnChange(of: store.settings.appUpdateNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.app-update")
                Toggle("TestFlight 即将过期预警（7 天内）", isOn: $store.settings.tfExpiryNotifications)
                    .compatibleOnChange(of: store.settings.tfExpiryNotifications) { on in
                        if on { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
                    }
                    .accessibilityIdentifier("settings.notifications.tf-expiry")
            } header: {
                Text("通知类别")
            } footer: {
                Text("可按需单独开启或关闭各类本地通知。安装时启用「阻止 App Store 更新」的应用会自动静音该版本的新版本提醒。")
            }
            Section {
                Toggle("启用外部推送（Webhook / Bark）", isOn: $store.settings.webhookEnabled)
                    .accessibilityIdentifier("settings.notifications.webhook-enabled")
                if store.settings.webhookEnabled {
                    TextField("https://api.day.app/你的Key", text: $store.settings.webhookURL)
                        .font(.footnote.monospaced())
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("settings.notifications.webhook-url")
                    Toggle("同步关注应用动态", isOn: $store.settings.webhookNotifyWatch)
                    Toggle("同步应用新版本提醒", isOn: $store.settings.webhookNotifyUpdates)
                    Toggle("同步 TestFlight 空位与更新", isOn: $store.settings.webhookNotifyTestFlight)
                    Toggle("同步 iPadn 新版本通知", isOn: $store.settings.webhookNotifyAppUpdate)
                    Button {
                        testWebhookEndpoint()
                    } label: {
                        HStack(spacing: 8) {
                            if testingWebhook {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "paperplane")
                            }
                            Text(testingWebhook ? "正在发送测试…" : "发送测试推送")
                        }
                    }
                    .disabled(testingWebhook || store.settings.webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("settings.notifications.webhook-test")
                    if let result = webhookTestResult {
                        Label {
                            Text(verbatim: result.message)
                                .font(.footnote)
                                .foregroundStyle(result.ok ? UX.Semantic.positiveText : UX.Semantic.dangerText)
                        } icon: {
                            Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(result.ok ? UX.Semantic.positiveText : UX.Semantic.dangerText)
                        }
                    }
                }
            } header: {
                Text("外部推送（Webhook / Bark）")
            } footer: {
                Text("支持 Bark 推送地址、Discord Webhook、自定义 JSON POST 接口，或包含 {title} 与 {body} 占位符的 GET 模板链接。发送前会自动脱敏，不包含账号信息。")
            }
            Section {
                Button {
                    if let url = URL(string: UIApplication.compatOpenNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开系统通知设置", systemImage: "gearshape")
                }
            }
            }
            if page == .downloads {
            Section {
                Stepper("同时下载：\(store.settings.maxConcurrentDownloads)", value: $store.settings.maxConcurrentDownloads, in: 1...6)
                    .monospacedDigit()
                Stepper("等待任务上限：\(store.settings.maxQueuedDownloads)", value: $store.settings.maxQueuedDownloads, in: 1...100)
                    .monospacedDigit()
                Toggle("仅使用 Wi‑Fi 下载", isOn: $store.settings.wifiOnlyDownloads)
                    .accessibilityIdentifier("settings.wifi-only")
                Toggle(isOn: $store.settings.autoSelectAccountByRegion) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("按商店地区自动选用对应账号")
                        Text("下载或领取免费许可时，自动切换至已登录的同地区 Apple 账号。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.auto-select-account")
            } header: {
                Text("队列与网络")
            } footer: {
                Text("开启「仅使用 Wi‑Fi 下载」后，蜂窝网络下任务会暂停排队，连上 Wi‑Fi 后自动继续。")
            }
            Section {
                Toggle(isOn: $store.settings.autoInstall) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("下载完成后自动安装")
                        Text("原生安装可在后台直接完成（本机回环需保持连接），其他方式需打开 iPadn 确认。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.auto-install")
                Picker("原生安装完成后", selection: $store.settings.postInstallPackagePolicy) {
                    Text("保留安装包").tag(PostInstallPackagePolicy.keep)
                    Text("每次安装后询问").tag(PostInstallPackagePolicy.ask)
                    Text("自动删除").tag(PostInstallPackagePolicy.delete)
                }
                .accessibilityIdentifier("settings.delete-after-install")
                if supportsDownloadLiveActivity {
                    Toggle("实时活动显示下载进度", isOn: $store.settings.downloadLiveActivity)
                        .accessibilityIdentifier("settings.download-activity")
                    if store.settings.downloadLiveActivity && supportsContinuedProcessingDownloadActivity {
                        Picker("灵动岛样式", selection: $store.settings.downloadLiveActivityStyle) {
                            Text("系统进度环（推荐）").tag("system")
                            Text("数字百分比").tag("percent")
                        }
                        .compatibleOnChange(of: store.settings.downloadLiveActivityStyle) { style in
                            guard style == "percent", BackgroundLocationKeepAlive.isBackgroundLocationDeclared else { return }
                            locationKeepAlive.refreshAuthorizationStatus()
                            if locationKeepAlive.isDenied {
                                store.settings.downloadLiveActivityLocationKeepAlive = false
                            } else {
                                store.settings.downloadLiveActivityLocationKeepAlive = true
                                locationKeepAlive.requestAuthorization()
                            }
                        }
                        .accessibilityIdentifier("settings.download-activity-style")
                    }
                    if BackgroundLocationKeepAlive.isBackgroundLocationDeclared {
                        Toggle("后台定位保活（突破 30 秒限制）", isOn: $store.settings.downloadLiveActivityLocationKeepAlive)
                            .compatibleOnChange(of: store.settings.downloadLiveActivityLocationKeepAlive) { enabled in
                                guard enabled else { return }
                                locationKeepAlive.refreshAuthorizationStatus()
                                if locationKeepAlive.isDenied {
                                    store.settings.downloadLiveActivityLocationKeepAlive = false
                                } else {
                                    locationKeepAlive.requestAuthorization()
                                }
                            }
                            .compatibleOnChange(of: locationKeepAlive.authorizationStatus) { _ in
                                if !locationKeepAlive.isAuthorized
                                    && locationKeepAlive.authorizationStatus != .notDetermined
                                    && store.settings.downloadLiveActivityLocationKeepAlive {
                                    store.settings.downloadLiveActivityLocationKeepAlive = false
                                }
                            }
                            .accessibilityIdentifier("settings.download-activity-location-keepalive")
                        if locationKeepAlive.isDenied {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            } label: {
                                Label("尚未授予位置权限，点按前往系统设置开启", systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                            }
                            .accessibilityIdentifier("settings.download-activity-location-settings")
                        }
                    }
                }
                CompatNavigationLink(value: AccountRoute.settings(.notifications)) {
                    Label("通知与新版本提醒", systemImage: "bell")
                }
            } header: {
                Text("自动行为与提醒")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("「原生安装完成后」仅对原生安装成功的下载安装包生效，不会删除网页安装或解密导出包；选择「每次安装后询问」时，手动与批量安装完成后会弹窗确认，后台静默自动安装仍保留安装包不打断。")
                    if supportsDownloadLiveActivity {
                        if supportsContinuedProcessingDownloadActivity {
                            Text("「系统进度环」使用 iOS 26 系统持续后台任务，后台不限时长不卡顿，展开或锁屏显示百分比与体积；「数字百分比」与「本机配对」开启「后台定位保活」后可突破系统 30 秒限制（最低功耗、仅用于维持刷新，不读取或上传位置信息）。")
                        } else {
                            Text("在锁定屏幕与灵动岛实时显示下载进度。开启「后台定位保活」后，后台下载与本机配对均可突破系统约 30 秒刷新限制（最低功耗、仅用于维持刷新，不读取或上传任何位置信息）。")
                        }
                    }
                }
            }
            Section {
                Toggle("兼容下载模式", isOn: $store.settings.compatibleDownloadMode)
                if store.downloads.backgroundDownloadsUnavailable && !store.settings.compatibleDownloadMode && !InstallLog.insideLiveContainer {
                    Button(AppText.text("重新尝试后台下载")) { UX.feedback(); store.downloads.retryBackgroundDownloads(); store.infoMessage = AppText.text("下一个下载任务会重新尝试后台下载") }
                }
            } header: {
                Text("兼容模式")
            } footer: {
                if InstallLog.insideLiveContainer {
                    Text("在 LiveContainer 中运行时已自动改用应用内下载，下载时请保持 iPadn 在前台。")
                } else if store.downloads.backgroundDownloadsUnavailable && !store.settings.compatibleDownloadMode {
                    Text("当前签名下系统后台下载无法保存文件，已自动改用应用内下载，下载时请保持 iPadn 在前台。更换签名后可以点按「重新尝试后台下载」。")
                } else {
                    Text("如在企业证书重签或特定环境下遇到“无法创建文件”报错，请开启兼容下载模式（使用应用前台直接下载，下载时请保持应用在前台）。")
                }
            }
            }
            if page == .follow {
            Section {
                Toggle("目标价提醒", isOn: $store.settings.targetPrices)
                    .accessibilityIdentifier("settings.target-prices")
                CompatNavigationLink(value: AccountRoute.settings(.notifications)) {
                    Label("关注应用动态提醒", systemImage: "bell")
                }
            } header: { Text("关注") } footer: {
                Text("可在「通知」中开关关注动态提醒；开启目标价后，可为单个应用设置降价触发价格。")
            }
            }
            if page == .widgets {
                WidgetsSettingsView()
            }
            if page == .lock {
            Section {
                Toggle(isOn: Binding(get: { store.settings.appLock }, set: { on in
                    Task {
                        guard await AppLock.shared.authenticate(reason: AppText.text(on ? "开启应用锁" : "关闭应用锁")) else { return }
                        withAnimation { store.settings.appLock = on }
                    }
                })) {
                    switch AppLock.method {
                    case .faceID: Text("使用面容 ID 锁定")
                    case .touchID: Text("使用触控 ID 锁定")
                    default: Text("使用密码锁定")
                    }
                }
                .disabled(AppLock.method == .unavailable && !store.settings.appLock)
                .accessibilityIdentifier("settings.app-lock")
                if store.settings.appLock {
                    Picker("需要验证", selection: $store.settings.appLockDelay) {
                        Text("立即").tag(0)
                        Text("1 分钟后").tag(60)
                        Text("5 分钟后").tag(300)
                        Text("15 分钟后").tag(900)
                    }
                }
            } header: {
                Text("应用锁")
            } footer: {
                if AppLock.method == .unavailable && !store.settings.appLock {
                    Text("这台设备没有设置密码，无法使用应用锁。")
                } else {
                    Text("打开 iPadn 或离开一段时间后回来时需要验证身份；多任务界面中也会隐藏内容。下载会在后台照常进行。")
                }
            }
            Section {
                Toggle(isOn: $store.settings.privacyMode) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("隐私模式")
                        Text("自动对界面中的邮箱、账号余额与标识等敏感数据打码，方便截图、录屏或公共场合使用。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.privacy-mode")
            } header: {
                Text("隐私保护")
            } footer: {
                Text("仅影响界面展示，不会修改本地保存的账号数据。")
            }
            }
            if page == .appearance {
            Section {
                CompatNavigationLink(value: AccountRoute.searchRegions) {
                    HStack {
                        Text("商店地区")
                        Spacer()
                        Text("\(store.settings.searchRegions.count) 个地区")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings.search-regions")
                Picker("搜索结果数量", selection: $store.settings.searchLimit) {
                    ForEach([10, 30, 50, 100, 200], id: \.self) { Text("\($0)").monospacedDigit().tag($0) }
                }
                Toggle("搜索时优先显示已下架应用", isOn: $store.settings.prioritizeDelistedSearchResults)
                    .accessibilityIdentifier("settings.prioritize-delisted-search")
                Toggle("在搜索页显示「发现」", isOn: $store.settings.showDiscover.animation())
                    .accessibilityIdentifier("settings.show-discover")
                Toggle("显示应用预览图", isOn: $store.settings.showAppScreenshots.animation())
                    .accessibilityIdentifier("settings.show-screenshots")
                Toggle("显示应用评论", isOn: $store.settings.showAppReviews.animation())
                    .accessibilityIdentifier("settings.show-reviews")
                Toggle("显示历史版本图标", isOn: $store.settings.showHistoryIcons)
                    .accessibilityIdentifier("settings.history-icons")
                Picker("外观", selection: $store.settings.appearance) {
                    Text("跟随系统").tag("system"); Text("浅色").tag("light"); Text("深色").tag("dark")
                }
                if UIDevice.current.userInterfaceIdiom == .pad || hasRegularCanvas || (sizeClass == .regular && verticalSizeClass == .regular) {
                    let navLabel: LocalizedStringKey = UIDevice.current.userInterfaceIdiom == .pad ? "iPad 导航栏" : "大屏导航栏"
                    Picker(navLabel, selection: $store.settings.iPadNavigationStyle) {
                        ForEach(IPadNavigationStyle.allCases) { option in
                            Text(verbatim: option.title).tag(option)
                        }
                    }
                    .accessibilityIdentifier("settings.ipad-navigation-style")
                }
                Picker("账号姓名顺序", selection: $store.settings.accountNameOrder) {
                    ForEach(AccountNameOrder.allCases) { option in
                        Text(verbatim: option.title).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.account-name-order")
                Picker("默认头像样式", selection: $store.settings.accountAvatarStyle) {
                    ForEach(AccountAvatarStyle.allCases) { option in
                        Text(verbatim: option.title).tag(option)
                    }
                }
                .accessibilityIdentifier("settings.account-avatar-style")
            } header: { Text("搜索与外观") } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("关闭后，应用详情页将隐藏预览图或评论区块并停止请求对应额外资源，应用基本信息与开发者信息不受影响。")
                    Text("关闭「显示历史版本图标」可跳过读取历史版本图标以节省流量和加载时间；已缓存的图标文件仍会保留。")
                }
            }
            Section {
                ForEach(AppIconService.Choice.allCases) { choice in
                    Button {
                        Task {
                            do { try await icons.select(choice) }
                            catch { if !isCancellation(error) { iconIssue = error.localizedDescription } }
                        }
                    } label: {
                        HStack(spacing: 14) {
                            // The preview shows the chosen theme (or the current one when following the system).
                            Image(choice.preview).resizable().scaledToFit().frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: 48 * UX.iconCorner, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 48 * UX.iconCorner, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                                .accessibilityHidden(true)
                                .environment(\.colorScheme, iconScheme)
                            Text(choice.title).foregroundStyle(.primary)
                            Spacer()
                            if icons.changing && choice != icons.selected { ProgressView() }
                            else if icons.awaitingSystem?.style == choice {
                                Image(systemName: "clock").foregroundStyle(.secondary)
                                    .accessibilityLabel("等待系统同步")
                            }
                            else if icons.selected == choice { Image(systemName: "checkmark").foregroundStyle(.primary) }
                        }.frame(minHeight: 54).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(icons.changing || !icons.supported)
                        .accessibilityIdentifier("settings.icon." + choice.rawValue)
                        .accessibilityAddTraits(icons.selected == choice ? .isSelected : [])
                        .accessibilityRemoveTraits(icons.selected == choice ? [] : .isSelected)
                        .accessibilityValue(icons.selected == choice ? "已选中" : "未选中")
                }
                Picker("图标主题", selection: Binding(get: { icons.theme }, set: { theme in
                    Task {
                        do { try await icons.select(theme: theme) }
                        catch { if !isCancellation(error) { iconIssue = error.localizedDescription } }
                    }
                })) {
                    ForEach(availableIconThemes) { Text($0.title).tag($0) }
                }
                .disabled(icons.changing || !icons.supported)
                .accessibilityIdentifier("settings.icon.theme")
            } header: { Text("应用图标") } footer: {
                if let status = icons.statusHint {
                    Text(status)
                        .accessibilityIdentifier("settings.icon.status")
                } else if !icons.supported {
                    Text("当前设备不支持更换图标。")
                } else if #available(iOS 18, *) {
                    Text("默认使用深色图标。「跟随系统」会随主屏幕的浅色、深色和着色外观切换（iOS 18 及更新版本），也可以固定使用浅色图标。")
                } else {
                    Text("默认使用深色图标，也可以切换为浅色图标。")
                }
            }
            if TranslateButton.available {
                TranslationSettingsSections()
            }
            }
            if page == .sources {
            if !store.settings.versionSources.isEmpty {
                Section("历史版本来源") {
                    ForEach($store.settings.versionSources) { $source in
                        CompatNavigationLink(value: AccountRoute.versionSource(source.id)) {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(source.name).foregroundStyle(.primary)
                                    Text(source.urlTemplate)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let check = sourceChecks[source.id] { SourceCheckLabel(state: check) }
                                }
                                Spacer()
                                Text(source.enabled ? "已启用" : "已停用").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("settings.source." + source.name)
                        .revealDelete(id: "source." + source.id.uuidString, title: "移除", fills: true) {
                            let id = source.id
                            withAnimation { store.settings.versionSources.removeAll { $0.id == id } }
                        }
                    }
                }
            }
            Section {
                Button { checkSources() } label: {
                    HStack {
                        Label("检测全部来源", systemImage: "checkmark.circle")
                        Spacer()
                        if sourceChecks.values.contains(.checking) { ProgressView() }
                    }
                }
                .disabled(sourceChecks.values.contains(.checking) || store.settings.versionSources.isEmpty)
                .accessibilityIdentifier("settings.sources.check")
                Button("添加版本来源", systemImage: "plus") { activeSheet = .addSource }
            } footer: {
                Text("用于查询应用的历史版本。检测会用微信的版本记录逐个请求每个来源，显示是否可用、返回的版本数和耗时。")
            }
            }
            if page == .downloads {
            Section {
                Toggle("加快重复下载", isOn: $store.settings.useSignerCache)
                Button("清除缓存") { UX.feedback(); store.signer.clearCache(); store.infoMessage = AppText.text("已清除缓存") }
            } header: { Text("性能") } footer: {
                Text("缓存仅在本次运行期间保留。")
            }
            }
            if page == .root {
            Section {
                Toggle("专业模式", isOn: $store.settings.proMode)
                    .accessibilityIdentifier("settings.pro-mode")
                    .compatibleOnChange(of: store.settings.proMode) { enabled in
                        if enabled {
                            UX.success()
                            store.infoMessage = AppText.text("已开启专业模式，底部栏已新增「应用包」")
                        } else {
                            UX.feedback()
                            store.infoMessage = AppText.text("已关闭专业模式，「应用包」已收起")
                        }
                    }
                if store.settings.proMode {
                    CompatNavigationLink(value: AccountRoute.credentials) { Label("账号与设备标识", systemImage: "key") }
                        .accessibilityIdentifier("settings.credentials")
                }
            } footer: {
                Text(store.settings.proMode
                     ? "可以在下载任务详情中浏览安装包内容、查看账号令牌和设备标识，并在「应用包」页对 IPA 发起 FairPlay 解密与导出。"
                     : "打开后可以浏览安装包内容、查看账号令牌、修改设备标识，并启用「应用包」解密功能。")
            }
            }
            if page == .maintenance {
            Section {
                Button {
                    UX.feedback()
                    if store.settings.appLock && AppLock.method != .unavailable {
                        Task {
                            guard await AppLock.shared.authenticate(reason: AppText.text("导出备份")) else { return }
                            activeSheet = .exportBackup
                        }
                    } else {
                        activeSheet = .exportBackup
                    }
                } label: {
                    Label("导出备份", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("settings.export-backup")
                Button {
                    activeSheet = .importBackup
                } label: {
                    Label("导入备份", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("settings.import-backup")
            } header: { Text("备份") } footer: {
                Text("导出或恢复应用设置、版本来源、关注与应用记录、最近搜索，以及全部 Apple 账号资料、自定义头像、Cookie、登录令牌、密码与设备凭证。导出时可设置密码加密或直接明文导出，不包含已下载的安装包。")
            }
            Section("维护") {
                CompatNavigationLink(value: AccountRoute.storage) { Label("存储空间", systemImage: "internaldrive") }
                    .accessibilityIdentifier("settings.storage")
                Button("清除历史版本缓存", systemImage: "trash") { clearCache = true }
                    .actionConfirmation(isPresented: $clearCache, title: "清除历史版本缓存？", confirmTitle: "清除缓存") {
                        Task { do { try await store.clearVersionCaches(); store.infoMessage = AppText.text("已清除缓存") } catch { store.errorMessage = error.localizedDescription } }
                    }
                Button("导出诊断信息", systemImage: "square.and.arrow.up") {
                    do { activeSheet = .share(SharedFile(url: try store.exportDiagnostics())) } catch { store.errorMessage = error.localizedDescription }
                }
                Button("复制诊断信息", systemImage: "doc.on.doc") { store.copyDiagnostics(); UX.feedback() }
                    .accessibilityIdentifier("settings.copy-diagnostics")
                Button("重置操作提示", systemImage: "lightbulb") {
                    UX.feedback()
                    MicroHintStore.shared.resetAll()
                    store.infoMessage = AppText.text("已重置操作提示")
                }
                .accessibilityIdentifier("settings.reset-hints")
                Button("恢复默认设置", systemImage: "arrow.counterclockwise", role: .destructive) { resetSettings = true }
            }
            }
            if page == .root {
            Section {
                // One compact row: the icon as chosen in 应用图标 (in the appearance
                // it currently shows), with the name, version and description beside it.
                HStack(alignment: .center, spacing: 14) {
                    Image(icons.selected.preview).resizable().scaledToFit().frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 52 * UX.iconCorner, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 52 * UX.iconCorner, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                        .environment(\.colorScheme, iconScheme)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(verbatim: "iPadn").font(.headline)
                            Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text("搜索、下载和管理你拥有许可的应用安装包，支持 iPhone、iPad、Apple TV 与 Mac。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                if let update = store.appUpdate {
                    CompatNavigationLink(value: AccountRoute.appUpdate) {
                        Label("iPadn \(update.version) 可以更新", systemImage: "arrow.down.app.fill")
                            .foregroundStyle(.tint).compatFontWeight(.semibold)
                    }
                    .accessibilityIdentifier("settings.app-update")
                }
                Button {
                    Task {
                        let reached = await store.checkAppUpdate(force: true)
                        if !reached { store.errorMessage = AppText.text("暂时无法检查更新，请稍后重试。") }
                        else if store.appUpdate != nil { store.accountNav.push(.appUpdate) }
                        else { store.infoMessage = AppText.text("已是最新版本") }
                    }
                } label: {
                    HStack {
                        Text("检查更新")
                        Spacer()
                        if store.appUpdateChecking { ProgressView() }
                    }
                }
                .disabled(store.appUpdateChecking)
                Toggle("自动检查更新", isOn: $store.settings.appUpdateCheck)
                    .compatibleOnChange(of: store.settings.appUpdateCheck) { on in
                        if on {
                            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                            Task { await store.checkAppUpdate() }
                        }
                    }
                if SponsorUpdateService.isConfigured {
                    Button {
                        UX.feedback()
                        activeSheet = .sponsorUpdateAuth
                    } label: {
                        HStack {
                            Text("在线更新授权")
                            Spacer()
                            Text(SponsorUpdateService.isBoundSnapshot
                                 ? (SponsorUpdateService.sponsorHintSnapshot ?? AppText.text("已绑定"))
                                 : AppText.text("未绑定（可选）"))
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            DisclosureChevron()
                        }
                    }
                    .accessibilityIdentifier("settings.sponsor-update-auth")
                }
                Button {
                    UX.feedback()
                    store.presentWelcomeReplay()
                } label: {
                    Text("上手向导")
                }
                .accessibilityIdentifier("settings.welcome-guide")
                CompatNavigationLink(value: AccountRoute.feedback) {
                    Text("问题反馈")
                }
                .accessibilityIdentifier("settings.feedback")
                Link("前往爱发电赞助支持", destination: SupportLinks.afdian)
            }
            Section {
                CompatNavigationLink(value: AccountRoute.support) { SupportRow() }
                    .accessibilityIdentifier("settings.support")
                Link(destination: SupportLinks.telegram) { TelegramChannelRow() }
                    .accessibilityIdentifier("settings.telegram")
            }
            }
        }
        .compatibleOnChange(of: store.settings.directTranslation) { on in
            guard on, page == .appearance else { return }
            Task { @MainActor in
                try? await compatSleep(milliseconds: Double(150))
                guard store.settings.directTranslation else { return }
                withAnimation { reader.scrollTo("settings.translation.resources", anchor: .bottom) }
            }
        }
        }
        .toolPage().navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
        .compatibleOnChange(of: scenePhase) { phase in
            if phase == .active {
                icons.refresh()
                locationKeepAlive.refreshAuthorizationStatus()
            }
        }
        .alert("图标未更改", isPresented: Binding(get: { iconIssue != nil }, set: { if !$0 { iconIssue = nil } })) {
            Button("知道了", role: .cancel) { iconIssue = nil }
        } message: { Text(iconIssue ?? "") }
        .sheet(item: $activeSheet, onDismiss: {
            if let url = presentedShareURL {
                presentedShareURL = nil
                TemporaryExportSweeper.scheduleDelayedRemoval(of: url)
            }
            if let url = pendingExportURL {
                pendingExportURL = nil
                presentSheetWhenReady(.share(SharedFile(url: url)))
            } else if let preview = pendingDecryptedPreview {
                pendingDecryptedPreview = nil
                presentImportPreview(preview)
            } else if deferredBackupImport != nil {
                scheduleBackupImportPresentation()
            }
        }) { sheet in
            switch sheet {
            case .addSource:
                AddVersionSourceView()
            case .exportBackup:
                BackupExportSheet(
                    accountCount: store.apple.accounts.count,
                    signedInCount: store.apple.accounts.filter(\.hasValidSession).count,
                    deviceGUID: store.apple.guid,
                    onExport: { password in
                        try store.exportBackup(password: password)
                    },
                    onPreparedFile: { url in
                        pendingExportURL = url
                        activeSheet = nil
                    },
                    onCancel: {
                        if let url = pendingExportURL {
                            try? FileManager.default.removeItem(at: url)
                            pendingExportURL = nil
                        }
                        activeSheet = nil
                    }
                )
            case .importBackup:
                DocumentImportPicker(contentTypes: [.json, .plainText, .data, .item]) { urls in
                    activeSheet = nil
                    guard let url = urls.first else { return }
                    Task {
                        let outcome: Result<BackupInspectResult, Error>
                        do {
                            let data = try await Task.detached(priority: .userInitiated) {
                                try Self.readPickedBackupData(from: url)
                            }.value
                            outcome = .success(try await store.previewBackupAsync(data: data))
                        } catch {
                            outcome = .failure(error)
                        }
                        deferredBackupImport = outcome
                        scheduleBackupImportPresentation()
                    }
                }
                .ignoresSafeArea()
            case .encryptedBackup(_, let encryptedData):
                EncryptedBackupPasswordSheet(
                    onUnlock: { password in
                        let preview = try store.decryptAndPreviewBackup(data: encryptedData, password: password)
                        pendingDecryptedPreview = preview
                        activeSheet = nil
                    },
                    onCancel: {
                        pendingDecryptedPreview = nil
                        activeSheet = nil
                    }
                )
            case .backupPreview(_, let preview):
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
                        activeSheet = nil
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
                    onCancel: { activeSheet = nil }
                )
            case .share(let file):
                ShareSheet(items: [file.url])
                    .onAppear { presentedShareURL = file.url }
            case .sponsorUpdateAuth:
                SponsorUpdateAuthSheet()
            }
        }
        .actionConfirmation(isPresented: Binding(get: { pendingBackup != nil }, set: { if !$0 { pendingBackup = nil } }),
                            title: "导入这个备份？", message: "当前设置会被备份中的设置替换，关注的应用会合并。账号和已下载的安装包不受影响。",
                            confirmTitle: "导入", destructive: false) {
            guard let data = pendingBackup else { return }
            Task { do { try await store.importBackup(data) } catch { store.errorMessage = error.localizedDescription } }
        }
        .actionConfirmation(isPresented: $resetSettings, title: "恢复默认设置？", message: "账号、已下载的安装包和已购记录不受影响。", confirmTitle: "恢复默认设置") {
            Task {
                if store.settings.appLock && AppLock.method != .unavailable {
                    guard await AppLock.shared.authenticate(reason: AppText.text("恢复默认设置")) else { return }
                }
                store.settings = ToolSettings()
            }
        }
        .onDisappear {
            backupPresentationTask?.cancel()
            backupPresentationTask = nil
        }
    }
}

extension SettingsView {
    /// Reads a picked backup file URL via `DocumentImportReader` (handling both
    /// `asCopy: true` local copies and security-scoped FileProvider URLs, then removing temp copies).
    nonisolated static func readPickedBackupData(from url: URL) throws -> Data {
        try DocumentImportReader.readData(
            from: url,
            maxBytes: AccountProfileBackup.maxImportBytes,
            tooLargeError: AccountBackupError.fileTooLarge
        )
    }

    private static var hasActiveModalPresentation: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController?
            .presentedViewController != nil
    }

    private func waitUntilModalDismissedThen(_ action: @escaping @MainActor () -> Void) {
        backupPresentationTask?.cancel()
        backupPresentationTask = Task { @MainActor in
            // Let SwiftUI/UIKit finish dismissing UIDocumentPickerViewController or the previous sheet
            // (especially on iOS 16 where overlapping presentations are silently dropped).
            try? await Task.sleep(nanoseconds: 180_000_000)
            for _ in 0..<24 {
                if Task.isCancelled { return }
                if activeSheet == nil && !Self.hasActiveModalPresentation { break }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            guard !Task.isCancelled else { return }
            action()
        }
    }

    private func presentSheetWhenReady(_ sheet: ActiveSheet) {
        waitUntilModalDismissedThen {
            activeSheet = sheet
        }
    }

    private func scheduleBackupImportPresentation() {
        guard activeSheet == nil, deferredBackupImport != nil else { return }
        waitUntilModalDismissedThen {
            guard activeSheet == nil, let outcome = deferredBackupImport else { return }
            deferredBackupImport = nil
            switch outcome {
            case .success(.needsPassword(let encryptedData)):
                pendingDecryptedPreview = nil
                activeSheet = .encryptedBackup(UUID(), encryptedData)
            case .success(.ready(let preview)):
                presentImportPreview(preview)
            case .failure(let error):
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func presentImportPreview(_ preview: UnifiedBackupPreview) {
        if !preview.wasEncrypted && preview.accountEntries.isEmpty && preview.deviceGUID == nil && !preview.hasStoreProofs {
            waitUntilModalDismissedThen {
                pendingBackup = preview.data
            }
        } else {
            backupConflictPolicy = .skipExisting
            restoreDeviceIdentity = preview.deviceGUID != nil || preview.hasStoreProofs
            presentSheetWhenReady(.backupPreview(UUID(), preview))
        }
    }

    /// Checks every source at once, enabled or not, and shows each result
    /// under its row as it arrives.
    private func testWebhookEndpoint() {
        guard !testingWebhook else { return }
        let raw = store.settings.webhookURL
        testingWebhook = true
        webhookTestResult = nil
        UX.tapLight()
        Task { @MainActor in
            defer { testingWebhook = false }
            do {
                let code = try await WebhookNotificationService.sendTest(rawURL: raw)
                UX.success()
                webhookTestResult = (true, AppText.text("测试推送已发送（HTTP \(code)）"))
            } catch {
                UX.error()
                webhookTestResult = (false, error.localizedDescription)
            }
        }
    }

    private func checkSources() {
        let sources = store.settings.versionSources
        UX.feedback()
        for source in sources { sourceChecks[source.id] = .checking }
        for source in sources {
            Task {
                let result: SourceCheckState
                do {
                    let check = try await VersionService.check(source)
                    result = .available(versions: check.versions, seconds: check.seconds)
                } catch { result = .unavailable(error.localizedDescription) }
                sourceChecks[source.id] = result
            }
        }
    }
}

enum SourceCheckState: Equatable {
    case checking
    case available(versions: Int, seconds: Double)
    case unavailable(String)
}

/// One line under a version source: whether it answered, and how.
struct SourceCheckLabel: View {
    let state: SourceCheckState
    var body: some View {
        Group {
            switch state {
            case .checking:
                Label("正在检测…", systemImage: "clock").foregroundStyle(.secondary)
            case .available(let versions, let seconds):
                Label("可用 · \(versions) 个版本 · \(String(format: "%.1f", seconds)) 秒", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(UX.Semantic.positiveText)
            case .unavailable(let reason):
                Label("不可用：\(reason)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(UX.Semantic.warningText).lineLimit(2)
            }
        }
        .font(.caption.monospacedDigit())
        .accessibilityIdentifier("settings.sourceCheckResult")
    }
}

struct VersionSourceEditor: View {
    @Binding var source: VersionSource
    var body: some View {
        Form {
            Section("来源设置") {
                Toggle("启用", isOn: $source.enabled)
                TextField("来源名称", text: $source.name)
                TextField("接口地址，用 {id} 或 {appId} 代表 App ID", text: $source.urlTemplate)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("列表字段名（可留空）", text: $source.containerKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("倒序显示", isOn: $source.reverse)
            }
            Section("接口格式") {
                Text("[{\"external_identifier\":\"123\",\"bundle_version\":\"1.0\"}]")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Text("若返回 {\"data\":[…]}，列表容器键填写 data。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .toolPage()
        .navigationTitle(source.name).navigationBarTitleDisplayMode(.inline)
    }
}

struct AddVersionSourceView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var chrome: AppChromeState
    @Environment(\.dismiss) private var dismiss
    @State private var source = VersionSource(name: AppText.text("新来源"), urlTemplate: "https://", containerKey: "data", reverse: false)
    @State private var error: String?
    var body: some View {
        CompatStack {
            VersionSourceEditor(source: $source)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            guard !source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                  source.url(for: "123") != nil else { error = AppText.text("请填写名称，以及包含 {id} 或 {appId} 的 https 接口地址"); return }
                            store.settings.versionSources.append(source); dismiss()
                        }
                    }
                }
                .alert("无法添加", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                    Button("知道了", role: .cancel) { error = nil }
                } message: { Text(error ?? "") }
        }
    }
}
