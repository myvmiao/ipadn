import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(TestFlightKit)
import TestFlightKit

/// One catalog row's download state. Everything the row renders is derived from here, so
/// the view stays declarative and no byte-level progress reaches SwiftUI.
struct TFRowState: Equatable {
    enum Stage: Equatable {
        case idle, resolving, installing, downloading, paused, verifying, done, failed
    }

    var stage: Stage = .idle
    var received: Int64 = 0
    var total: Int64 = 0
    var message: String?
    var output: URL?
    var buildID: String?

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, Double(received) / Double(total))
    }

    var isBusy: Bool {
        switch stage {
        case .resolving, .installing, .downloading, .verifying: return true
        default: return false
        }
    }
}

/// Official TestFlight Store-styled page inside iPadn.
///
/// The only entry point is the single row on the account page (`AccountRoute.testFlight`).
/// Accounts, Downloads, and Decrypt pages stay untouched; all protocol invariants stay in
/// `TestFlightKit`, and all installs go through `InstallCoordinator.shared`.
struct TestFlightHomeView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Process-wide model so popping back and re-entering TestFlight is 0ms instant with
    /// zero redundant reload and uninterrupted background downloads.
    @ObservedObject private var model = TFHomeModel.shared
    @ObservedObject private var inviteManager = TFInviteManager.shared

    @State private var searchText = ""
    @State private var selectedApp: TFBetaApp?
    @State private var installingApp: TFBetaApp?
    @State private var pendingSwitchTarget: SwitchTarget?
    @State private var capabilityRefreshTick = 0
    @State private var copiedDirectDomains = false
    @State private var expandIncompatible = true
    @State private var expandPreviouslyTested = true
    @State private var confirmStopAllRemoved = false
    @State private var pendingStopRemovedApps: [TFBetaApp] = []
    @State private var pendingStopSingleApp: TFBetaApp?
    @State private var showingTermsSheet = false
    @AppStorage("tf.sortOrder") private var sortOrderRaw = SortOrder.defaultOrder.rawValue

    private enum SortOrder: String, CaseIterable, Identifiable {
        case defaultOrder
        case recentlyUpdated
        case expiringSoon
        case name

        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .defaultOrder: return "默认排序"
            case .recentlyUpdated: return "最近更新"
            case .expiringSoon: return "即将过期"
            case .name: return "按名称"
            }
        }
    }

    private var sortOrder: SortOrder {
        SortOrder(rawValue: sortOrderRaw) ?? .defaultOrder
    }

    private var sortOrderBinding: Binding<SortOrder> {
        Binding(
            get: { sortOrder },
            set: { newOrder in
                sortOrderRaw = newOrder.rawValue
                UX.feedback()
            }
        )
    }

    private enum SwitchTarget: Equatable {
        case account(TFAccountIdentity)
        case custom
    }

    private var accountStore: TFAccountStore { TFAccountStore(apple: apple) }

    private var selectedAppleAccount: AppleAccount? {
        accountStore.account(for: model.email)
    }

    private var filteredApps: [TFBetaApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched: [TFBetaApp]
        if query.isEmpty {
            matched = model.apps
        } else {
            matched = model.apps.filter { app in
                if app.name.localizedCaseInsensitiveContains(query) { return true }
                if app.bundleID.localizedCaseInsensitiveContains(query) { return true }
                if let detail = model.details[app.id] {
                    if detail.name.localizedCaseInsensitiveContains(query)
                        || detail.developerName.localizedCaseInsensitiveContains(query)
                        || detail.bundleID.localizedCaseInsensitiveContains(query) {
                        return true
                    }
                }
                return false
            }
        }
        return sortedApps(matched)
    }

    private func sortedApps(_ apps: [TFBetaApp]) -> [TFBetaApp] {
        guard sortOrder != .defaultOrder, apps.count > 1 else { return apps }
        let details = model.details
        switch sortOrder {
        case .defaultOrder:
            return apps
        case .recentlyUpdated:
            let keyed = apps.enumerated().map { (offset: $0.offset, app: $0.element, ts: Self.recencyTimestamp(for: details[$0.element.id])) }
            return keyed.sorted { lhs, rhs in
                if let a = lhs.ts, let b = rhs.ts, a != b { return a > b }
                if lhs.ts != nil || rhs.ts != nil { return lhs.ts != nil }
                return lhs.offset < rhs.offset
            }.map(\.app)
        case .expiringSoon:
            let keyed = apps.enumerated().map {
                (offset: $0.offset, app: $0.element, exp: TFAppDetail.parseISO8601(details[$0.element.id]?.expirationISO)?.timeIntervalSinceReferenceDate)
            }
            return keyed.sorted { lhs, rhs in
                if let a = lhs.exp, let b = rhs.exp, a != b { return a < b }
                if lhs.exp != nil || rhs.exp != nil { return lhs.exp != nil }
                return lhs.offset < rhs.offset
            }.map(\.app)
        case .name:
            let keyed = apps.enumerated().map { (offset: $0.offset, app: $0.element, name: details[$0.element.id]?.name ?? $0.element.name) }
            return keyed.sorted { lhs, rhs in
                let cmp = lhs.name.localizedStandardCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.offset < rhs.offset
            }.map(\.app)
        }
    }

    /// Estimates update recency on a single timeline: prefers `releaseDate`, or normalizes
    /// `expirationISO` back by TestFlight's 90-day build TTL so mixed metadata stays comparable
    /// without using `Date <= / >=`.
    private static func recencyTimestamp(for detail: TFAppDetail?) -> TimeInterval? {
        guard let detail else { return nil }
        if let release = detail.releaseDate {
            return release.timeIntervalSinceReferenceDate
        }
        if let expiration = TFAppDetail.parseISO8601(detail.expirationISO) {
            return expiration.timeIntervalSinceReferenceDate - 90 * 86_400
        }
        return nil
    }

    private var showsAvatarBadge: Bool {
        model.dsidConflict || model.hasNetworkWarning || model.pageState == .sessionExpired
    }

    var body: some View {
        List {
            if model.dsidConflict {
                Section {
                    InlineIssue(message: AppText.text("当前 TestFlight 账号与商店账号不同，已独立运行，不会影响原有账号记录。"))
                }
            }

            if let externalEmail = model.externalActiveSwitchEmail {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "person.2.circle")
                            .font(.title3)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前商店账号已切换")
                                .font(.subheadline.weight(.semibold))
                            Text(verbatim: TFHomeModel.mask(externalEmail))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("切换账号") {
                            UX.feedback()
                            let targetKey = AppleAccount.normalizedIdentifier(externalEmail)
                            if let target = accountStore.accountSummaries.first(where: { AppleAccount.normalizedIdentifier($0.email) == targetKey }) {
                                requestAccountSwitch(.account(target))
                            }
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: false))
                    }
                    .padding(.vertical, 2)
                }
            }

            if model.pendingTerms != nil {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("TestFlight 服务条款已更新")
                                .font(.subheadline.weight(.semibold))
                            Text("需先同意新版条款，方可继续接受邀请或下载测试版。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("查看并同意") {
                            UX.feedback()
                            showingTermsSheet = true
                            model.loadTermsContentIfNeeded()
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: true))
                        .accessibilityIdentifier("tf.terms.review")
                    }
                    .padding(.vertical, 2)
                }
            }

            if model.pageState == .networkBlocked, let diagnosis = model.networkDiagnosis {
                networkBlockedSection(diagnosis)
            }

            if model.pageState == .sessionExpired {
                Section {
                    InlineIssue(message: AppText.text("TestFlight 会话已过期，请重新验证。已下载的本地安装包仍可安装或分享。")) {
                        model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                    }
                }
            }

            if case let .authFailed(message, failureKind) = model.pageState {
                authFailedSection(message: message, kind: failureKind)
            }

            switch model.pageState {
            case .noAccount:
                noAccountSection
            case .customSignIn:
                customSignInSection
            case .readyToSignIn:
                if !model.apps.isEmpty {
                    catalogSection
                } else {
                    readyCompactSection
                }
            case .authFailed, .networkBlocked:
                if !model.apps.isEmpty {
                    catalogSection
                } else if model.isUsingCustomSignIn {
                    customSignInSection
                }
            case let .authenticating(stageText):
                authenticatingSection(stageText)
            case .catalogReady, .catalogEmpty, .sessionExpired:
                if model.apps.isEmpty {
                    if !crossAccountMatches.isEmpty {
                        crossAccountSearchSection
                    } else {
                        emptyCatalogSection
                    }
                } else {
                    catalogSection
                }
            }
        }
        .toolPage()
        .navigationTitle("TestFlight")
        .navigationBarTitleDisplayMode(.large)
        .modifier(ConditionalCatalogSearchable(active: !model.apps.isEmpty || !model.cachedOtherAccountApps.isEmpty, text: $searchText))
        .refreshable {
            model.refreshInstalledTestFlightSilently(force: true)
            if let errorMessage = await model.refreshCatalog(force: true) {
                UX.warning()
                store.infoMessage = errorMessage
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
                if model.phase == .working {
                    Button("取消") {
                        UX.tapLight()
                        model.cancelSignIn()
                    }
                    .accessibilityLabel(Text("取消"))
                } else {
                    inviteToolbarButton
                    avatarToolbarButton
                }
            }
        }
        .sheet(isPresented: $model.needsPhoneSelection, onDismiss: {
            model.handlePhoneSheetDismissed()
        }) {
            TFPhoneSelectionSheet(
                accountDisplay: TFHomeModel.mask(model.email),
                phones: model.trustedPhones,
                onSelect: { phone in model.selectPhone(phone) },
                onCancel: { model.cancelSignIn() }
            )
        }
        .sheet(isPresented: $model.needsCode, onDismiss: {
            model.handleCodeSheetDismissed()
        }) {
            TFVerificationSheet(
                accountDisplay: TFHomeModel.mask(model.email),
                channel: model.verificationChannel,
                code: $model.code,
                isSubmitting: model.isSubmittingCode,
                onSubmit: { model.submitCode() },
                onCancel: { model.cancelSignIn() }
            )
        }
        .sheet(item: $installingApp) { app in
            if let packageURL = model.productURL(for: app) {
                PackageInstallationView(
                    job: model.makeInstallJob(for: app, packageURL: packageURL),
                    packageFileURL: packageURL,
                    packageIconURL: model.iconFiles[app.id],
                    isTestFlight: true
                )
                .sheetNotice()
                .environmentObject(store)
                .environmentObject(store.downloads)
            }
        }
        .actionConfirmation(
            isPresented: Binding(get: { pendingSwitchTarget != nil },
                                 set: { if !$0 { pendingSwitchTarget = nil } }),
            title: "切换账号将取消正在进行的下载？",
            message: "当前有下载任务尚未完成，切换账号会中止任务并清理临时文件。",
            confirmTitle: "取消下载并切换"
        ) {
            if let target = pendingSwitchTarget {
                pendingSwitchTarget = nil
                applyAccountSwitch(target)
            }
        }
        .actionConfirmation(
            isPresented: $confirmStopAllRemoved,
            title: "退出全部已移除的测试？",
            message: "将从当前 TestFlight 账号退出这 \(pendingStopRemovedApps.count) 个已移除测试版本的应用，退出后将不再显示在「以前测试过」列表中。",
            confirmTitle: "退出全部"
        ) {
            let targets = pendingStopRemovedApps
            pendingStopRemovedApps = []
            runStopTesting(targets)
        }
        .actionConfirmation(
            isPresented: Binding(get: { pendingStopSingleApp != nil },
                                 set: { if !$0 { pendingStopSingleApp = nil } }),
            title: "退出此 TestFlight 测试？",
            message: "将从当前 TestFlight 账号退出「\(pendingStopSingleApp.map { model.details[$0.id]?.name ?? $0.name } ?? "")」。",
            confirmTitle: "退出测试"
        ) {
            if let target = pendingStopSingleApp {
                pendingStopSingleApp = nil
                runStopTesting([target])
            }
        }
        .sheet(isPresented: $showingTermsSheet) {
            TFTermsAcceptanceSheet(model: model) {
                showingTermsSheet = false
                store.infoMessage = AppText.text("已同意新版 TestFlight 条款")
            }
        }
        .compatibleNavigationDestination(item: $selectedApp) { app in
            TestFlightDetailView(app: app, model: model)
        }
        .task {
            model.bootstrapIfNeeded(using: accountStore)
            model.refreshInstalledTestFlightSilently(force: false)
            model.reloadOtherAccountCatalogCache(using: accountStore, nameOrder: store.settings.accountNameOrder)
        }
        .compatibleOnChange(of: apple.activeID) { newActiveID in
            model.handleExternalActiveAccountChange(newActiveID: newActiveID, accountStore: accountStore)
        }
        .compatibleOnChange(of: model.email) { _ in
            model.reloadOtherAccountCatalogCache(using: accountStore, nameOrder: store.settings.accountNameOrder)
        }
        .compatibleOnChange(of: model.rescueNotice) { notice in
            if let notice, !notice.isEmpty {
                store.infoMessage = notice
                model.rescueNotice = nil
            }
        }
        .compatibleOnChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                capabilityRefreshTick += 1
                model.invalidateProductCache()
                model.refreshInstalledTestFlightSilently(force: false)
            }
        }
        .onAppear {
            model.handleExternalActiveAccountChange(newActiveID: apple.activeID, accountStore: accountStore)
            model.refreshInstalledTestFlightSilently(force: false)
            model.reloadOtherAccountCatalogCache(using: accountStore, nameOrder: store.settings.accountNameOrder)
        }
    }

    // MARK: - Top-Right Invite Button & Avatar (Clean 2-Item Glass Capsule)

    private var inviteToolbarButton: some View {
        Button {
            UX.feedback()
            store.accountNav.push(.testFlightInvites)
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .symbolRenderingMode(.monochrome)
                if inviteManager.isForegroundMonitoring {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8, height: 8)
                        .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                        .offset(x: 2, y: -2)
                }
            }
        }
        .accessibilityLabel("接受邀请与公开源")
        .accessibilityIdentifier("tf.toolbar.invites")
    }

    private var inlineSortMenu: some View {
        Menu {
            Picker("排序方式", selection: sortOrderBinding) {
                ForEach(SortOrder.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.caption2.weight(.semibold))
                    .compatibleSymbolBounce(value: sortOrder)
                Text(sortOrder.title)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(sortOrder == .defaultOrder ? Color.secondary : UX.tint)
            .textCase(nil)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("排序方式"))
        .accessibilityIdentifier("tf.section.sort")
    }

    private var avatarToolbarButton: some View {
        Menu {
            Section("切换账号") {
                ForEach(accountStore.accountSummaries) { item in
                    let isCurrent = AppleAccount.normalizedIdentifier(item.email)
                        == AppleAccount.normalizedIdentifier(model.email)
                    let linked = store.apple.accounts.first {
                        AppleAccount.normalizedIdentifier($0.id) == AppleAccount.normalizedIdentifier(item.email)
                    }
                    let menuEntry: (title: String, subtitle: String?, regionCode: String?) = {
                        if let linked {
                            return linked.switcherMenuDisplay(
                                nameOrder: store.settings.accountNameOrder,
                                privacyMode: store.settings.privacyMode
                            )
                        }
                        let safeLabel = PrivacyMask.displayName(item.label, enabled: store.settings.privacyMode)
                        let safeEmail = AppleAccount.compactMenuEmail(PrivacyMask.email(item.email, enabled: store.settings.privacyMode))
                        if safeLabel.caseInsensitiveCompare(item.email) == .orderedSame {
                            return (safeEmail, nil, nil)
                        }
                        return (safeLabel, safeEmail, nil)
                    }()
                    Button {
                        MicroHintStore.shared.complete(.tfAvatarQuickSwitch)
                        requestAccountSwitch(.account(item))
                    } label: {
                        let useRegionBadge = store.settings.accountAvatarStyle == .regionCode
                        Label {
                            Text(verbatim: menuEntry.title)
                        } icon: {
                            if useRegionBadge, let code = menuEntry.regionCode, !code.isEmpty {
                                Image(uiImage: MenuRegionBadge.image(for: code, filled: isCurrent))
                            } else {
                                Image(systemName: isCurrent ? "checkmark" : "person.crop.circle")
                            }
                        }
                        if let subtitle = menuEntry.subtitle {
                            Text(verbatim: subtitle)
                        }
                    }
                }
            }
            Divider()
            Button {
                store.accountNav.push(.testFlightAccount)
            } label: {
                Label("账号与设置", systemImage: "gearshape")
            }
            Button {
                store.accountNav.push(.installation)
            } label: {
                Label("安装设置", systemImage: "square.and.arrow.down")
            }
            Button {
                store.accountNav.push(.testFlightDiagnostics)
            } label: {
                Label("网络与诊断", systemImage: "antenna.radiowaves.left.and.right")
            }
        } label: {
            ZStack(alignment: .topTrailing) {
                AccountAvatar(account: selectedAppleAccount, size: 32, nameOrder: store.settings.accountNameOrder)
                if showsAvatarBadge {
                    Circle()
                        .fill(.orange)
                        .frame(width: 8, height: 8)
                        .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                        .offset(x: 2, y: -2)
                }
            }
        } primaryAction: {
            UX.feedback()
            store.accountNav.push(.testFlightAccount)
        }
        .menuOrder(.fixed)
        .microHintPopover(
            id: .tfAvatarQuickSwitch,
            message: "长按头像可快速切换 TestFlight 账号",
            symbol: "person.2",
            arrowEdge: .top,
            inToolbar: true,
            when: model.isSignedIn && accountStore.accountSummaries.count > 1 && !model.apps.isEmpty
        )
        .accessibilityLabel(Text("账号与设置"))
        .accessibilityIdentifier("tf.toolbar.account")
    }

    // MARK: - Empty / Minimal Compact States (Login lives in Avatar Sheet)

    private var noAccountSection: some View {
        Section {
            EmptyState(
                title: "连接 TestFlight",
                message: "登录后可浏览当前 Apple 账号参与的测试版 App，并直接下载或安装。",
                symbol: "airplane",
                actionTitle: "登录 Apple 账号",
                action: {
                    UX.tapLight()
                    store.accountNav.push(.login)
                }
            )
            Button {
                UX.feedback()
                model.enterCustomSignIn()
            } label: {
                Text("使用其他 Apple 账号临时登录")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
        }
    }

    private var readyCompactSection: some View {
        let email = !model.email.isEmpty ? model.email : (selectedAppleAccount?.id ?? "")
        let masked = email.isEmpty ? "" : TFHomeModel.mask(email)
        let message: LocalizedStringKey = masked.isEmpty
            ? "Apple 将 TestFlight 与 App Store 分开验证，验证一次后将自动保持登录。"
            : "Apple 将 TestFlight 与 App Store 分开验证。使用当前账号（\(masked)）验证一次后，后续将自动保持登录。"
        return Section {
            EmptyState(
                title: "连接 TestFlight",
                message: message,
                symbol: "airplane",
                actionTitle: "验证并连接 TestFlight",
                action: {
                    UX.tapLight()
                    model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                }
            )
        }
    }

    private var customSignInSection: some View {
        Group {
            Section {
                TextField("Apple 账号", text: $model.email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码", text: $model.password)
                    .textContentType(.password)
            } footer: {
                Text("验证完成后会话将安全保存在钥匙串中，下次进入或切换账号自动恢复，无需重复登录。")
            }

            Section {
                Button {
                    UX.tapLight()
                    model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                } label: {
                    Text("登录并读取测试列表")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle(isLoading: model.phase == .working))
                .disabled(model.phase == .working || model.email.trimmingCharacters(in: .whitespaces).isEmpty || model.password.isEmpty)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }
        }
    }

    // MARK: - Auth Failed (Clean User-Facing Cards; Raw Errors Stay in Diagnostic Log)

    private func authFailedSection(message: String, kind: TFHomeModel.AuthFailureKind) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    let failureSymbol: String = {
                        guard kind == .vpnOrProxy503 else { return "exclamationmark.triangle.fill" }
                        if #available(iOS 17, *) { return "network.slash" }
                        return "wifi.exclamationmark"
                    }()
                    Image(systemName: failureSymbol)
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(authFailureTitle(for: kind))
                            .font(.subheadline.weight(.semibold))
                        Text(verbatim: message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if kind == .vpnOrProxy503 {
                    Text(verbatim: "gsa.apple.com · auth.itunes.apple.com · testflight.apple.com")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                CompatChipFlow(spacing: 10) {
                    if kind != .rateLimited {
                        Button("重试") {
                            model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: true))
                    }

                    if kind == .vpnOrProxy503 {
                        Button(copiedDirectDomains ? "已复制域名" : "复制直连域名") {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = "gsa.apple.com\nauth.itunes.apple.com\ntestflight.apple.com"
                            #endif
                            copiedDirectDomains = true
                            UX.feedback()
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: false))
                    }

                    Button("查看日志") {
                        store.accountNav.push(.testFlightDiagnostics)
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: false))
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 4)
        }
    }

    private func authFailureTitle(for kind: TFHomeModel.AuthFailureKind) -> LocalizedStringKey {
        switch kind {
        case .vpnOrProxy503: return "无法连接 Apple 登录服务"
        case .rateLimited: return "登录请求暂时受限"
        case .standard: return "暂时无法完成验证"
        }
    }

    // MARK: - Loading / Authenticating Skeleton

    private func authenticatingSection(_ stageText: String) -> some View {
        Group {
            Section {
                HStack(spacing: 12) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: stageText)
                            .font(.subheadline.weight(.medium))
                        if !model.email.isEmpty {
                            Text(verbatim: TFHomeModel.mask(model.email))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            Section {
                ForEach(0..<3, id: \.self) { _ in
                    AppSkeleton()
                }
            } header: {
                Text("正在测试")
            }
        }
    }

    // MARK: - Network Blocked Degraded Banner (Clean Human Hint, Raw Facts in Diagnostics)

    private func networkBlockedSection(_ diagnosis: TFNetDiagnosis) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.title3)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("网络连接受阻")
                            .font(.subheadline.weight(.semibold))
                        Text("当前网络无法连接 Apple 服务，建议暂时关闭 VPN 或代理，或切换为强制直连后重试。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                CompatChipFlow(spacing: 10) {
                    Button("切换为强制直连并重试") {
                        model.setNetworkMode(.direct)
                        model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: true))

                    Button("查看日志") {
                        store.accountNav.push(.testFlightDiagnostics)
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: false))
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Empty Catalog

    private var emptyCatalogSection: some View {
        Section {
            EmptyState(
                title: "暂无可测试的 App",
                message: "当前 Apple 账号尚未加入任何 TestFlight 测试项目，可刷新列表、接受邀请或浏览公开源。",
                symbol: "airplane",
                actionTitle: "刷新",
                action: {
                    UX.feedback()
                    Task {
                        if let errorMessage = await model.refreshCatalog(force: true) {
                            UX.warning()
                            store.infoMessage = errorMessage
                        }
                    }
                }
            )
            Button {
                UX.feedback()
                store.accountNav.push(.testFlightInvites)
            } label: {
                Label("接受邀请或浏览公开源", systemImage: "envelope.open")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
        }
    }

    // MARK: - Official TF 3-Bucket Sections (正在测试 / 不兼容 / 以前测试过)

    private var crossAccountMatches: [TFHomeModel.CrossAccountMatch] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let currentEmail = AppleAccount.normalizedIdentifier(model.email)
        return model.cachedOtherAccountApps.filter { item in
            guard AppleAccount.normalizedIdentifier(item.accountEmail) != currentEmail else { return false }
            return item.app.name.localizedCaseInsensitiveContains(query)
                || (item.detailName?.localizedCaseInsensitiveContains(query) ?? false)
                || item.app.id.localizedCaseInsensitiveContains(query)
                || item.app.bundleID.localizedCaseInsensitiveContains(query)
                || (item.app.developerName?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    @ViewBuilder
    private var crossAccountSearchSection: some View {
        let matches = crossAccountMatches
        if !matches.isEmpty {
            Section {
                ForEach(matches) { item in
                    Button {
                        if let identity = accountStore.accountSummaries.first(where: {
                            AppleAccount.normalizedIdentifier($0.email) == AppleAccount.normalizedIdentifier(item.accountEmail)
                        }) {
                            requestAccountSwitch(.account(identity))
                        }
                    } label: {
                        HStack(spacing: 12) {
                            TFAppIconView(
                                fileURL: item.iconURL ?? model.iconFiles[item.app.id],
                                colors: item.iconColors ?? model.iconColors[item.app.id],
                                appName: item.displayName,
                                size: 48,
                                revision: model.iconRevisions[item.app.id] ?? 0
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.displayName)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    Image(systemName: "person.crop.circle")
                                        .font(.caption2)
                                    Text(verbatim: item.accountName)
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Text("切换查看")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(UX.tint)
                        }
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("其他账号中的结果")
            }
        }
    }

    @ViewBuilder
    private var catalogSection: some View {
        let visible = filteredApps
        let otherMatches = crossAccountMatches
        if visible.isEmpty && otherMatches.isEmpty {
            Section {
                Text("未找到匹配的测试 App")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            }
        } else {
            let partitioned: (testing: [TFBetaApp], incompatible: [TFBetaApp], previouslyTested: [TFBetaApp]) = {
                var testing: [TFBetaApp] = []
                var incompatible: [TFBetaApp] = []
                var previouslyTested: [TFBetaApp] = []
                for app in visible {
                    switch model.details[app.id]?.availability ?? .testing {
                    case .testing: testing.append(app)
                    case .incompatible: incompatible.append(app)
                    case .previouslyTested: previouslyTested.append(app)
                    }
                }
                return (testing, incompatible, previouslyTested)
            }()
            let testingApps = partitioned.testing
            let incompatibleApps = partitioned.incompatible
            let previouslyTestedApps = partitioned.previouslyTested
            let updatableTestingApps: [TFBetaApp] = testingApps.filter { app in
                let st = model.rowState(app)
                return (st.stage == .idle || st.stage == .failed) && model.hasUpdateAvailable(for: app)
            }
            let firstVisibleAppID = testingApps.first?.id ?? incompatibleApps.first?.id ?? previouslyTestedApps.first?.id
            if !testingApps.isEmpty {
                Section {
                    ForEach(testingApps) { app in
                        appRow(app, availability: .testing, showSwipeHint: app.id == firstVisibleAppID)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text("正在测试")
                        if store.apple.accounts.count > 1,
                           let acct = selectedAppleAccount {
                            Text("·")
                                .foregroundStyle(.secondary)
                            Text(verbatim: acct.name.isEmpty ? TFHomeModel.mask(acct.id) : acct.displayName(order: store.settings.accountNameOrder))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .textCase(nil)
                        }
                        if model.isRestoringSilently || model.isRefreshingCatalog {
                            ProgressView().controlSize(.small)
                        }
                        Spacer(minLength: 8)
                        if !updatableTestingApps.isEmpty && model.isSignedIn {
                            Button {
                                UX.feedback()
                                model.startUpdateAll(updatableTestingApps)
                                store.infoMessage = AppText.text("已开始更新 \(updatableTestingApps.count) 个测试版")
                            } label: {
                                Text("全部更新")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(UX.tint)
                            }
                            .buttonStyle(.borderless)
                            .textCase(nil)
                            .accessibilityIdentifier("tf.section.update-all")
                        }
                        if model.apps.count > 1 {
                            inlineSortMenu
                        }
                    }
                }
            }

            if !incompatibleApps.isEmpty {
                Section {
                    if expandIncompatible {
                        ForEach(incompatibleApps) { app in
                            appRow(app, availability: .incompatible, showSwipeHint: app.id == firstVisibleAppID)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        collapsibleHeader(title: "不兼容", expanded: $expandIncompatible)
                        Spacer(minLength: 8)
                        if testingApps.isEmpty && model.apps.count > 1 {
                            inlineSortMenu
                        }
                    }
                }
            }

            if !previouslyTestedApps.isEmpty {
                Section {
                    if expandPreviouslyTested {
                        ForEach(previouslyTestedApps) { app in
                            appRow(app, availability: .previouslyTested, showSwipeHint: app.id == firstVisibleAppID)
                        }
                    }
                } header: {
                    HStack(spacing: 8) {
                        collapsibleHeader(title: "以前测试过", expanded: $expandPreviouslyTested)
                        Spacer(minLength: 8)
                        if let progress = model.bulkStopProgress {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在退出 \(progress.done)/\(progress.total)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .textCase(nil)
                        } else {
                            Button {
                                UX.feedback()
                                pendingStopRemovedApps = previouslyTestedApps
                                confirmStopAllRemoved = true
                            } label: {
                                Text("一键退出")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .textCase(nil)
                            .disabled(model.isStoppingTests)
                            .accessibilityIdentifier("tf.previously-tested.stop-all")
                        }
                        if testingApps.isEmpty && incompatibleApps.isEmpty && model.apps.count > 1 {
                            inlineSortMenu
                        }
                    }
                }
            }

            if !otherMatches.isEmpty {
                crossAccountSearchSection
            }
        }
    }

    private func runStopTesting(_ targets: [TFBetaApp]) {
        guard !targets.isEmpty, !model.isStoppingTests else { return }
        Task {
            let summary = await model.stopTesting(apps: targets)
            if summary.succeeded > 0 && summary.failed == 0 {
                UX.success()
                store.infoMessage = targets.count == 1
                    ? AppText.text("已退出 TestFlight 测试")
                    : AppText.text("已退出 \(summary.succeeded) 个已移除的测试")
            } else if summary.succeeded > 0 {
                UX.warning()
                store.infoMessage = AppText.text("已退出 \(summary.succeeded) 个，\(summary.failed) 个失败")
            } else if let err = summary.firstError, !err.isEmpty {
                UX.error()
                store.errorMessage = err
            }
        }
    }

    private func collapsibleHeader(title: LocalizedStringKey, expanded: Binding<Bool>) -> some View {
        Button {
            UX.feedback()
            withAnimation(UX.Motion.interactive(reduceMotion)) {
                expanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .foregroundStyle(.secondary)
                DisclosureChevron(rotated: expanded.wrappedValue)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
    }

    private func appRow(_ app: TFBetaApp, availability: TFAppAvailability, showSwipeHint: Bool = false) -> some View {
        let state = model.rowState(app)
        let isInstalling = model.installingAppIDs.contains(app.id)
        let isStoppingThis = model.stoppingTestAppIDs.contains(app.id)
        let canStopTesting = model.isSignedIn && !state.isBusy && !isInstalling && !model.isStoppingTests
        return HStack(spacing: 10) {
            Button {
                selectedApp = app
            } label: {
                HStack(spacing: 14) {
                    TFAppIconView(
                        fileURL: model.iconFiles[app.id],
                        colors: model.iconColors[app.id] ?? model.details[app.id]?.iconAsset?.colors,
                        appName: model.details[app.id]?.name ?? app.name,
                        size: 64,
                        revision: model.iconRevisions[app.id] ?? 0
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: model.details[app.id]?.name ?? app.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)

                        if availability == .previouslyTested {
                            Text("测试版本已移除")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if availability == .incompatible {
                            Text(verbatim: Self.officialSubtitle(app: app, detail: model.details[app.id]))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            rowSubtitleView(app: app, state: state, isInstalling: isInstalling)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(RevealRowButtonStyle())

            if isStoppingThis {
                ProgressView()
                    .controlSize(.small)
                    .padding(.horizontal, 6)
            } else if availability == .testing {
                rowAccessory(app: app, state: state, isInstalling: isInstalling)
            }

            Button {
                selectedApp = app
            } label: {
                DisclosureChevron()
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RevealRowButtonStyle())
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .microHintPopover(
            id: .tfRowSwipeStopTesting,
            message: "左滑测试应用可直接退出测试，无需进入详情页",
            symbol: "hand.draw",
            arrowEdge: .top,
            when: showSwipeHint && canStopTesting
        )
        .revealActions(
            id: "tfapp." + app.id,
            enabled: canStopTesting,
            cardSpacing: 10,
            [
                RevealAction(title: "退出测试", systemImage: "rectangle.portrait.and.arrow.right", tint: .red, role: .destructive, fillsOnCommit: false) {
                    UX.feedback()
                    MicroHintStore.shared.complete(.tfRowSwipeStopTesting)
                    pendingStopSingleApp = app
                }
            ]
        )
        .contextMenu {
            if canStopTesting {
                Button(role: .destructive) {
                    UX.feedback()
                    MicroHintStore.shared.complete(.tfRowSwipeStopTesting)
                    pendingStopSingleApp = app
                } label: {
                    Label("退出测试", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        }
    }

    @ViewBuilder
    private func rowSubtitleView(app: TFBetaApp, state: TFRowState, isInstalling: Bool) -> some View {
        let detail = model.details[app.id]
        switch state.stage {
        case .idle, .resolving, .installing, .downloading, .paused, .verifying:
            twoLineOfficialMeta(app: app, detail: detail)
        case .done:
            VStack(alignment: .leading, spacing: 2) {
                twoLineOfficialMeta(app: app, detail: detail)
                if isInstalling, let note = model.installNotes[app.id] {
                    Text(verbatim: note)
                        .font(.caption2)
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                } else if model.installFailedAppIDs.contains(app.id), let note = model.installNotes[app.id] {
                    Text(verbatim: note)
                        .font(.caption2)
                        .foregroundStyle(UX.Semantic.warningText)
                        .lineLimit(1)
                }
            }
        case .failed:
            Text(verbatim: state.message ?? AppText.text("下载失败"))
                .font(.caption)
                .foregroundStyle(UX.Semantic.dangerText)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func twoLineOfficialMeta(app: TFBetaApp, detail: TFAppDetail?) -> some View {
        let versionLine = Self.versionLine(app: app, detail: detail)
        let days = detail?.daysRemaining()
        let installed = model.installedBeta(for: app)
        let installedOutdated = installed.map { model.isInstalledBetaOutdated(for: app, installed: $0) } ?? false
        VStack(alignment: .leading, spacing: 2) {
            if !versionLine.isEmpty {
                Text(verbatim: versionLine)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 5) {
                if let days {
                    if days == 0 {
                        Text("已过期")
                            .font(.caption)
                            .foregroundStyle(UX.Semantic.dangerText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    } else {
                        Text(AppText.text("剩余 \(days) 天"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(days <= 7 ? UX.Semantic.warningText : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                } else if versionLine.isEmpty {
                    Text(verbatim: app.developerName ?? "TestFlight")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if installed != nil && !installedOutdated {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text("已安装")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let installed, installedOutdated {
                Text(AppText.text("已装 v\(installed.displayVersion)"))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(UX.tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
    }

    private static func versionLine(app: TFBetaApp, detail: TFAppDetail?) -> String {
        if let detail, !detail.versionSummary.isEmpty {
            if detail.buildVersion.count > 6, !detail.shortVersion.isEmpty {
                return "v\(detail.shortVersion)"
            }
            return "v\(detail.versionSummary)"
        }
        if let version = app.latestVersion, !version.isEmpty {
            return "v\(version)"
        }
        return ""
    }

    private static func officialSubtitle(app: TFBetaApp, detail: TFAppDetail?, compactBuild: Bool = false) -> String {
        var parts: [String] = []
        if let detail, !detail.versionSummary.isEmpty {
            if (compactBuild && detail.buildVersion.count > 4) || detail.buildVersion.count > 6,
               !detail.shortVersion.isEmpty {
                parts.append(detail.shortVersion)
            } else {
                parts.append(detail.versionSummary)
            }
        } else if let version = app.latestVersion, !version.isEmpty {
            parts.append("v\(version)")
        }
        if let days = detail?.daysRemaining() {
            if days == 0 {
                parts.append(AppText.text("已过期"))
            } else {
                parts.append(AppText.text("\(days) 天"))
            }
        } else if let dev = app.developerName, !dev.isEmpty, parts.isEmpty {
            parts.append(dev)
        }
        return parts.isEmpty ? "TestFlight" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func rowAccessory(app: TFBetaApp, state: TFRowState, isInstalling: Bool) -> some View {
        let _ = capabilityRefreshTick
        let _ = model.productRevision
        let hasUpdate = state.stage == .idle && model.hasUpdateAvailable(for: app)
        TFRowActionButtonHost(
            app: app,
            state: state,
            progressState: model.progressStore.state(for: app.id),
            hasUpdate: hasUpdate,
            isSignedIn: model.isSignedIn,
            isInstalling: isInstalling
        ) {
            switch state.stage {
            case .idle, .failed:
                model.start(app)
            case .resolving, .installing:
                model.cancel(app)
            case .downloading:
                model.pause(app)
            case .paused:
                model.resume(app)
            case .verifying:
                break
            case .done:
                installingApp = app
            }
        }
    }

    // MARK: - Account Switching (Instant L3 -> L2 -> Controlled Auto-L1)

    private func requestAccountSwitch(_ target: SwitchTarget) {
        if model.hasActiveDownloads {
            pendingSwitchTarget = target
        } else {
            applyAccountSwitch(target)
        }
    }

    private func applyAccountSwitch(_ target: SwitchTarget) {
        copiedDirectDomains = false
        switch target {
        case let .account(identity):
            let account = accountStore.account(for: identity.email)
            model.switchToAccount(
                email: identity.email,
                password: account?.password ?? "",
                storeAccountDsid: account?.dsid ?? ""
            )
        case .custom:
            model.switchToAccount(email: "", password: "", storeAccountDsid: "", custom: true)
        }
        UX.feedback()
    }
}

extension URL {
    var fileSizeBytes: Int {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    }
}

private enum TFByteFormatter {
    private static let lock = NSLock()
    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useMB, .useGB, .useKB]
        return f
    }()

    static func string(fromByteCount value: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(fromByteCount: max(0, value))
    }
}

/// Human byte text for progress and package size lines.
func byteText(_ value: Int64) -> String {
    TFByteFormatter.string(fromByteCount: value)
}

/// Lightweight badge publisher for active TestFlight downloads so `RootView`
/// updates the Downloads tab badge without observing byte-level progress ticks.
@MainActor
final class TFTransferBadge: ObservableObject {
    static let shared = TFTransferBadge()
    @Published private(set) var activeCount: Int = 0
    private init() {}

    func update(_ count: Int) {
        if activeCount != count { activeCount = count }
    }
}

/// Snapshot metadata for an in-progress or failed TestFlight download displayed in `DownloadsView`.
struct TFActiveDownloadItem: Identifiable, Equatable {
    var id: String { app.id }
    let app: TFBetaApp
    let displayName: String
    let versionLabel: String
    let bundleID: String
    let iconURL: URL?
    let iconColors: TFIconColors?
    let startedAt: Date
    let platform: String?
    let buildID: String?

    init(app: TFBetaApp, displayName: String, versionLabel: String, bundleID: String,
         iconURL: URL?, iconColors: TFIconColors?, startedAt: Date,
         platform: String?, buildID: String? = nil) {
        self.app = app
        self.displayName = displayName
        self.versionLabel = versionLabel
        self.bundleID = bundleID
        self.iconURL = iconURL
        self.iconColors = iconColors
        self.startedAt = startedAt
        self.platform = platform
        self.buildID = buildID
    }

    var nonPhonePlatformBadge: String? {
        switch (platform ?? "").lowercased() {
        case "appletvos", "tvos": return "appletvos"
        case "xros", "visionos": return "xros"
        case "ipad": return "ipad"
        default: return nil
        }
    }
}

// MARK: - Shared Process-Wide ViewModel (Zero-Reload Navigation + L3 -> L2 -> Controlled L1)

/// Per-row isolated TestFlight download byte progress so 4Hz progress ticks only
/// redraw the active row's button/status line instead of invalidating `TFHomeModel`.
@MainActor
final class TFRowProgressState: ObservableObject {
    @Published var received: Int64 = 0
    @Published var total: Int64 = 0

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(received) / Double(total)))
    }
}

/// Manages per-app `TFRowProgressState` instances cleanly isolated from `TFHomeModel`.
@MainActor
final class TFDownloadProgressStore {
    private var states: [String: TFRowProgressState] = [:]

    func state(for appID: String) -> TFRowProgressState {
        if let existing = states[appID] { return existing }
        let created = TFRowProgressState()
        states[appID] = created
        return created
    }

    func current(for appID: String) -> (received: Int64, total: Int64)? {
        guard let existing = states[appID] else { return nil }
        return (existing.received, existing.total)
    }

    func update(appID: String, received: Int64, total: Int64) {
        let box = state(for: appID)
        let resolvedTotal = total > 0 ? total : box.total
        if box.received != received { box.received = received }
        if box.total != resolvedTotal { box.total = resolvedTotal }
    }

    func clear(for appID: String) {
        if let existing = states.removeValue(forKey: appID) {
            existing.received = 0
            existing.total = 0
        }
    }

    func clearAll() {
        for box in states.values {
            box.received = 0
            box.total = 0
        }
        states.removeAll(keepingCapacity: true)
    }
}

/// Isolated diagnostic log buffer for TestFlight so every `TFLog` line does not
/// trigger `TFHomeModel.objectWillChange` across `DownloadsView` / `TestFlightHomeView`.
@MainActor
final class TFDiagnosticLogStore: ObservableObject {
    @Published private(set) var lines: [String] = []

    func push(_ line: String) {
        lines.append(TFRedaction.clean(line))
        if lines.count > 40 { lines.removeFirst(lines.count - 40) }
    }

    func reset(initialLine: String? = nil) {
        if let initialLine, !initialLine.isEmpty {
            lines = [TFRedaction.clean(initialLine)]
        } else {
            lines = []
        }
    }
}

/// Leaf host observing only one app's `TFRowProgressState` inside `TestFlightHomeView`.
private struct TFRowActionButtonHost: View {
    let app: TFBetaApp
    let state: TFRowState
    @ObservedObject var progressState: TFRowProgressState
    let hasUpdate: Bool
    let isSignedIn: Bool
    let isInstalling: Bool
    let action: () -> Void

    private var effectiveTotal: Int64 {
        progressState.total > 0 ? progressState.total : state.total
    }

    private var effectiveFraction: Double {
        progressState.total > 0 ? progressState.fraction : state.fraction
    }

    var body: some View {
        let phase: AppStoreActionPhase = {
            switch state.stage {
            case .idle:
                return .capsule(title: hasUpdate ? "更新" : "获取", filled: false, enabled: isSignedIn)
            case .resolving, .installing:
                return .loading
            case .downloading:
                return effectiveTotal > 0 ? .downloading(effectiveFraction) : .loading
            case .paused:
                return .capsule(title: "继续", filled: false, enabled: true)
            case .verifying:
                return .processing
            case .done:
                return isInstalling
                    ? .processing
                    : .capsule(title: "安装", filled: true, enabled: true)
            case .failed:
                return .capsule(title: "重试", filled: false, enabled: isSignedIn)
            }
        }()
        let label: String = {
            switch state.stage {
            case .idle: return hasUpdate ? AppText.text("更新 \(app.name)") : AppText.text("下载 \(app.name)")
            case .resolving, .installing: return AppText.text("取消下载 \(app.name)")
            case .downloading: return AppText.text("暂停")
            case .paused: return AppText.text("继续")
            case .verifying: return AppText.text("正在校验 \(app.name)")
            case .done: return isInstalling ? AppText.text("正在安装 \(app.name)") : AppText.text("安装 \(app.name)")
            case .failed: return AppText.text("重试下载 \(app.name)")
            }
        }()
        let valueText: String? = {
            if state.stage == .downloading, effectiveTotal > 0 {
                return "\(Int((effectiveFraction * 100).rounded()))%"
            }
            return nil
        }()
        AppStoreActionButton(
            phase: phase,
            insideNavigationLink: false,
            accessibilityLabelText: label,
            accessibilityValueText: valueText,
            action: action
        )
    }
}

@MainActor
final class TFHomeModel: ObservableObject {
    private(set) static var isInitialized = false
    static let shared: TFHomeModel = {
        isInitialized = true
        let model = TFHomeModel()
        DownloadActivity.shared.attachTestFlightIfNeeded(model)
        return model
    }()

    let progressStore = TFDownloadProgressStore()
    let logStore = TFDiagnosticLogStore()

    func currentProgress(for appID: String) -> (received: Int64, total: Int64)? {
        progressStore.current(for: appID)
    }

    enum Phase { case idle, working }

    enum AuthFailureKind: Equatable {
        case standard
        case rateLimited
        case vpnOrProxy503
    }

    enum PageState: Equatable {
        case noAccount
        case customSignIn
        case readyToSignIn
        case authenticating(String)
        case catalogReady
        case catalogEmpty
        case sessionExpired
        case networkBlocked
        case authFailed(String, AuthFailureKind)
    }

    @Published var email = ""
    @Published var password = ""
    @Published var code = ""
    @Published var phase: Phase = .idle
    @Published var pageState: PageState = .readyToSignIn
    @Published var needsPhoneSelection = false
    @Published var trustedPhones: [TFLogin.TrustedPhone] = []
    @Published var needsCode = false
    @Published var isSubmittingCode = false
    @Published var verificationChannel: TFLogin.VerificationChannel = .trustedDevice
    @Published var isRefreshingCatalog = false
    @Published var isRestoringSilently = false
    @Published var apps: [TFBetaApp] = []
    @Published var details: [String: TFAppDetail] = [:]
    @Published var previousBuildsCache: [String: [TFPlatformBuild]] = [:]
    @Published var loadingPreviousBuilds: Set<String> = []
    @Published var previousBuildsError: [String: String] = [:]
    @Published var probe: TFGSAProbe?
    @Published var dsidTail = ""
    @Published var rows: [String: TFRowState] = [:]
    @Published var activeDownloadBuilds: [String: TFPlatformBuild] = [:]
    @Published private(set) var activeDownloads: [TFActiveDownloadItem] = []
    @Published var productRevision: Int = 0
    @Published var networkDiagnosis: TFNetDiagnosis?
    @Published var proxyBypassed = false
    @Published var dnsPathSummary = "-"
    @Published var iconFiles: [String: URL] = [:]
    @Published var iconColors: [String: TFIconColors] = [:]
    @Published var iconRevisions: [String: Int] = [:]
    @Published var installNotes: [String: String] = [:]
    @Published var installingAppIDs: Set<String> = []
    @Published var installedAppIDs: Set<String> = []
    @Published var installFailedAppIDs: Set<String> = []
    @Published var installNeedsChannelAppIDs: Set<String> = []
    @Published var stoppingTestAppIDs: Set<String> = []
    @Published var bulkStopProgress: (done: Int, total: Int)? = nil
    var isStoppingTests: Bool { !stoppingTestAppIDs.isEmpty || bulkStopProgress != nil }
    @Published var pendingTerms: TFTermsAndConditions?
    @Published var termsContentText: String?
    @Published var isLoadingTerms = false
    @Published var isAcceptingTerms = false
    @Published var termsError: String?
    @Published var screenshotsCache: [String: [TFScreenshotAsset]] = [:]
    @Published var loadingScreenshots: Set<String> = []

    struct InstalledBetaInfo: Equatable, Sendable {
        let bundleID: String
        let shortVersion: String
        let buildVersion: String

        var displayVersion: String {
            if !shortVersion.isEmpty && !buildVersion.isEmpty && buildVersion.count <= 6 {
                return "\(shortVersion) (\(buildVersion))"
            }
            return !shortVersion.isEmpty ? shortVersion : buildVersion
        }
    }

    struct CrossAccountMatch: Identifiable, Sendable {
        var id: String { "\(accountDsid):\(app.id)" }
        let accountEmail: String
        let accountName: String
        let accountDsid: String
        let app: TFBetaApp
        let detailName: String?
        let iconURL: URL?
        let iconColors: TFIconColors?

        var displayName: String {
            if let detailName, !detailName.isEmpty { return detailName }
            return app.name
        }
    }

    struct RegionRestrictionInfo: Equatable, Sendable {
        let appID: String
        let currentCountry: String
        let availableCountries: [String]
        let inviteCode: String?

        var regionsLabel: String {
            availableCountries.joined(separator: " / ")
        }
    }

    struct PendingRegionRescue {
        let targetEmail: String
        let appID: String
        let appName: String
        let inviteCode: String?
    }

    @Published var installedTestFlightByBundle: [String: InstalledBetaInfo] = [:]
    @Published private(set) var cachedOtherAccountApps: [CrossAccountMatch] = []
    @Published private(set) var regionRestrictions: [String: RegionRestrictionInfo] = [:]
    @Published var rescueNotice: String?
    @Published var dsidConflict = false
    @Published var externalActiveSwitchEmail: String?
    @Published var networkMode: TFNetworkMode = TFNet.mode
    @Published private(set) var isUsingCustomSignIn = false

    struct TerminalOutcome {
        let name: String
        let completed: Bool
        let bytes: Int64
        let fileURL: URL?
        let at: Date
    }

    private var runs: [String: TFTransferHandle] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var downloadTokens: [String: UUID] = [:]
    private var transferMetrics: [String: TransferMetrics] = [:]
    private var lastProgressPublish: [String: TimeInterval] = [:]
    private var recentOutcomes: [String: TerminalOutcome] = [:]
    private var foregroundFallbackAppIDs: Set<String> = []
    private var tfBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var detailTask: Task<Void, Never>?
    private var hydrateTask: Task<Void, Never>?
    private var restoreTask: Task<Void, Never>?
    private var productsScanTask: Task<Void, Never>?
    private var installedScanTask: Task<Void, Never>?
    private var lastInstalledScanAt: Date = .distantPast
    private var otherAccountsScanTask: Task<Void, Never>?
    private var pendingRegionRescue: PendingRegionRescue?
    private var accountEpoch = 0
    private var session: TFSession?
    private var context: TFContext?
    private var bootstrapped = false
    private var lastObservedExternalActiveID: String?
    /// Tracks recent catalog sync per dsid so re-entering or toggling accounts within 5 min is 0ms.
    private var lastSyncedAt: [String: Date] = [:]
    /// Guards automatic first-time sign-in so each account tries at most ONCE per launch (anti-503).
    private var attemptedAutoSignInEmails: Set<String> = []
    private var productsCache: [String: String] = UserDefaults.standard.dictionary(forKey: "tf.products") as? [String: String] ?? [:]
    private var localProductsByBundle: [String: [TFProducts.Product]] = [:]
    private var checkedProductBundles: Set<String> = []
    var accountSummary = ""
    private var accountRosterSummary = ""

    private var relay: TFLogin.CodeRelay?
    private var phoneRelay: TFLogin.PhoneRelay?
    private var awaitingCodeInput = false
    private var awaitingPhoneSelection = false
    private var lastPhoneSheetDismissedAt: Date = .distantPast
    private var task: Task<Void, Never>?

    private init() {}

    var isSignedIn: Bool {
        session != nil && pageState != .sessionExpired
    }

    var activeSession: TFSession? {
        pageState == .sessionExpired ? nil : session
    }

    var currentStorefrontCountry: String? {
        guard let raw = context?.storefront ?? session?.baseHeaders["X-Apple-Store-Front"] else {
            return nil
        }
        return StoreService.country(forStorefront: raw)
    }

    /// Switches TestFlight to an eligible-region Apple account and automatically downloads
    /// (or accepts the public beta link and downloads) the region-restricted app once restored.
    func switchAccountAndRescue(account: AppleAccount, appID: String, appName: String, inviteCode: String?) {
        let rescue = PendingRegionRescue(
            targetEmail: account.id,
            appID: appID,
            appName: appName,
            inviteCode: inviteCode
        )
        switchToAccount(
            email: account.id,
            password: account.password,
            storeAccountDsid: account.dsid,
            preserveRegionRescue: rescue
        )
    }

    func acceptInvite(code: String) async -> TFInviteAcceptResult {
        guard let activeSession else { return .sessionExpired }
        let epoch = accountEpoch
        let outcome = await TFInviteAPI.acceptInvite(code: code, session: activeSession) { line in
            TFLog.append(line)
        }
        guard accountEpoch == epoch else { return outcome }
        switch outcome {
        case .joined, .alreadyJoined:
            Task { await self.refreshCatalog(force: true) }
        case .sessionExpired:
            pageState = .sessionExpired
        default:
            break
        }
        return outcome
    }

    func redeemCode(_ code: String) async -> TFInviteAcceptResult {
        guard let activeSession else { return .sessionExpired }
        let epoch = accountEpoch
        let outcome = await TFInviteAPI.redeemCode(code, session: activeSession) { line in
            TFLog.append(line)
        }
        guard accountEpoch == epoch else { return outcome }
        switch outcome {
        case .joined, .alreadyJoined:
            Task { await self.refreshCatalog(force: true) }
        case .sessionExpired:
            pageState = .sessionExpired
        default:
            break
        }
        return outcome
    }

    func acceptPrivateInvite(token: String) async -> TFInviteAcceptResult {
        guard let activeSession else { return .sessionExpired }
        let epoch = accountEpoch
        let outcome = await TFInviteAPI.acceptPrivateInvite(token: token, session: activeSession) { line in
            TFLog.append(line)
        }
        guard accountEpoch == epoch else { return outcome }
        switch outcome {
        case .joined, .alreadyJoined:
            Task { await self.refreshCatalog(force: true) }
        case .sessionExpired:
            pageState = .sessionExpired
        default:
            break
        }
        return outcome
    }

    // MARK: - Pending Terms & Conditions

    func loadTermsContentIfNeeded() {
        guard let pending = pendingTerms, let activeSession else { return }
        if let inline = pending.contentText, !inline.isEmpty {
            termsContentText = inline
            return
        }
        if let existing = termsContentText, !existing.isEmpty { return }
        guard !isLoadingTerms else { return }
        isLoadingTerms = true
        termsError = nil
        let storefront = activeSession.baseHeaders["X-Apple-Store-Front"] ?? ""
        let epoch = accountEpoch
        Task {
            do {
                let text = try await TFAPI.fetchTermsContent(storefront: storefront, session: activeSession) { line in
                    TFLog.append(line)
                }
                guard self.accountEpoch == epoch else { return }
                self.termsContentText = text
                self.isLoadingTerms = false
            } catch {
                guard self.accountEpoch == epoch else { return }
                self.isLoadingTerms = false
                self.termsError = error.localizedDescription
            }
        }
    }

    func acceptPendingTerms() async -> Bool {
        guard let pending = pendingTerms, let activeSession, !isAcceptingTerms else { return false }
        isAcceptingTerms = true
        termsError = nil
        let epoch = accountEpoch
        defer { isAcceptingTerms = false }
        do {
            try await TFAPI.acceptTerms(versionID: pending.versionID, session: activeSession) { line in
                TFLog.append(line)
            }
            guard accountEpoch == epoch else { return false }
            self.pendingTerms = nil
            self.termsContentText = nil
            self.session?.pendingTerms = nil
            UX.success()
            return true
        } catch {
            guard accountEpoch == epoch else { return false }
            self.termsError = error.localizedDescription
            UX.error()
            return false
        }
    }

    // MARK: - App Preview Screenshots

    func loadScreenshotsIfNeeded(for appID: String) {
        guard screenshotsCache[appID] == nil, !loadingScreenshots.contains(appID),
              let activeSession else { return }
        loadingScreenshots.insert(appID)
        let epoch = accountEpoch
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        Task {
            let shots = await TFAPI.screenshots(appID: appID, isPhone: isPhone, session: activeSession) { line in
                TFLog.append(line)
            }
            guard self.accountEpoch == epoch else { return }
            self.loadingScreenshots.remove(appID)
            self.screenshotsCache[appID] = shots
        }
    }

    // MARK: - Silent Installed TestFlight Detection & Cross-Account Cache

    /// Silently queries installed TestFlight apps via `NativeInstaller` when paired & supported.
    /// Completely invisible and non-blocking: any failure (unpaired, loopback off, iOS 16) is
    /// silently ignored and falls back seamlessly to local downloaded IPA comparison.
    func refreshInstalledTestFlightSilently(force: Bool = false) {
        guard NativeInstaller.listingIsAvailable,
              NativeInstaller.isSystemVersionSupported,
              NativeInstaller.hasPairingFile else { return }
        if !force, Date().timeIntervalSince(lastInstalledScanAt) < 20 { return }
        if installedScanTask != nil && !force { return }
        lastInstalledScanAt = Date()
        installedScanTask?.cancel()
        installedScanTask = Task {
            defer { self.installedScanTask = nil }
            guard let apps = try? await NativeInstaller.installedApps() else { return }
            guard !Task.isCancelled else { return }
            var map: [String: InstalledBetaInfo] = [:]
            for item in apps {
                guard item.installed, item.placeholder != true,
                      let signer = item.signer,
                      signer.localizedCaseInsensitiveContains("TestFlight"),
                      let rawBundle = item.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawBundle.isEmpty else { continue }
                map[rawBundle.lowercased()] = InstalledBetaInfo(
                    bundleID: rawBundle,
                    shortVersion: (item.version ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    buildVersion: (item.build ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
            if self.installedTestFlightByBundle != map {
                self.installedTestFlightByBundle = map
            }
            TFLog.append("installed-tf: \(map.count) beta(s) detected")
        }
    }

    /// Strict comparison for installed TestFlight beta vs remote TestFlight latest build.
    /// Only returns `true` when remote is strictly newer (never flags equal, downgrade, or unknown).
    nonisolated static func isRemoteNewer(remoteShort: String?,
                                          remoteBuild: String?,
                                          installedShort: String,
                                          installedBuild: String) -> Bool {
        let rShort = (remoteShort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rBuild = (remoteBuild ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let iShort = installedShort.trimmingCharacters(in: .whitespacesAndNewlines)
        let iBuild = installedBuild.trimmingCharacters(in: .whitespacesAndNewlines)

        if !rShort.isEmpty && !iShort.isEmpty && rShort != iShort {
            let cmp = rShort.compare(iShort, options: .numeric)
            if cmp == .orderedDescending { return true }
            if cmp == .orderedAscending { return false }
        }
        if !rBuild.isEmpty && !iBuild.isEmpty && rBuild != iBuild {
            if let rNum = Int64(rBuild), let iNum = Int64(iBuild) {
                return rNum > iNum
            }
            return rBuild.compare(iBuild, options: .numeric) == .orderedDescending
        }
        return false
    }

    func installedBeta(for app: TFBetaApp) -> InstalledBetaInfo? {
        let bundle = (products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !bundle.isEmpty else { return nil }
        return installedTestFlightByBundle[bundle]
    }

    func isInstalledBetaOutdated(for app: TFBetaApp, build: TFPlatformBuild? = nil, installed: InstalledBetaInfo? = nil) -> Bool {
        if let build, !build.isNativeToPhone { return false }
        guard let info = installed ?? installedBeta(for: app) else { return false }
        let remoteShort: String? = {
            if let v = build?.shortVersion, !v.isEmpty { return v }
            if let v = details[app.id]?.shortVersion, !v.isEmpty { return v }
            return app.latestVersion
        }()
        let remoteBuild: String? = {
            if let b = build?.buildVersion, !b.isEmpty { return b }
            if let b = details[app.id]?.buildVersion, !b.isEmpty { return b }
            return nil
        }()
        return Self.isRemoteNewer(
            remoteShort: remoteShort,
            remoteBuild: remoteBuild,
            installedShort: info.shortVersion,
            installedBuild: info.buildVersion
        )
    }

    func startUpdateAll(_ targets: [TFBetaApp]) {
        for app in targets {
            let state = rowState(app)
            if state.stage == .idle || state.stage == .failed {
                start(app)
            }
        }
    }

    /// Loads cached TestFlight catalogs of all other signed-in Apple accounts off the main thread
    /// so cross-account search works instantaneously with zero extra network calls.
    func reloadOtherAccountCatalogCache(using accountStore: TFAccountStore, nameOrder: AccountNameOrder) {
        let currentEmail = AppleAccount.normalizedIdentifier(email)
        let summaries: [(email: String, name: String, dsid: String)] = accountStore.accountSummaries.compactMap { item in
            guard AppleAccount.normalizedIdentifier(item.email) != currentEmail else { return nil }
            let linked = accountStore.account(for: item.email)
            let dsid = linked?.dsid ?? ""
            let display = linked.map { $0.name.isEmpty ? Self.mask($0.id) : $0.displayName(order: nameOrder) }
                ?? (item.displayName.isEmpty ? Self.mask(item.email) : item.displayName)
            return (item.email, display, dsid)
        }
        guard !summaries.isEmpty else {
            if !cachedOtherAccountApps.isEmpty { cachedOtherAccountApps = [] }
            return
        }
        otherAccountsScanTask?.cancel()
        otherAccountsScanTask = Task {
            let matches: [CrossAccountMatch] = await Task.detached(priority: .utility) {
                var results: [CrossAccountMatch] = []
                for acct in summaries {
                    let resolvedDsid: String = {
                        if !acct.dsid.isEmpty { return acct.dsid }
                        return TFSessionStore.load(dsid: "", email: acct.email)?.dsid ?? ""
                    }()
                    guard !resolvedDsid.isEmpty,
                          let catalog = TFSessionStore.loadCachedCatalog(dsid: resolvedDsid),
                          !catalog.isEmpty else { continue }
                    for app in catalog {
                        let cachedDetail = TFSessionStore.loadDetail(appID: app.id)
                        let cachedIcon = TFIcon.cached(appID: app.id)
                        let cachedColors = cachedDetail?.iconAsset?.colors ?? TFIcon.cachedAsset(appID: app.id)?.colors
                        results.append(CrossAccountMatch(
                            accountEmail: acct.email,
                            accountName: acct.name,
                            accountDsid: resolvedDsid,
                            app: app,
                            detailName: cachedDetail?.name,
                            iconURL: cachedIcon,
                            iconColors: cachedColors
                        ))
                    }
                }
                return results
            }.value
            guard !Task.isCancelled else { return }
            self.cachedOtherAccountApps = matches
        }
    }

    var hasActiveDownloads: Bool {
        rows.values.contains { $0.isBusy || $0.stage == .paused }
    }

    var hasBusyDownloads: Bool {
        rows.values.contains { $0.isBusy }
    }

    var needsForegroundBackgroundKeepAlive: Bool {
        hasBusyDownloads && (!foregroundFallbackAppIDs.isEmpty || TFNet.mode == .direct || TFTransfer.preferForegroundSession)
    }

    func recentTerminalOutcome(for appID: String) -> TerminalOutcome? {
        guard let outcome = recentOutcomes[appID] else { return nil }
        if Date().timeIntervalSince(outcome.at) > 30 {
            recentOutcomes.removeValue(forKey: appID)
            return nil
        }
        return outcome
    }

    func markInstalled(_ appID: String) {
        installedAppIDs.insert(appID)
        installFailedAppIDs.remove(appID)
        installNeedsChannelAppIDs.remove(appID)
        installNotes[appID] = AppText.text("已安装")
    }

    func makeInstallJob(for app: TFBetaApp, packageURL: URL) -> DownloadJob {
        let indexed = TFProductIndex.shared.item(forFile: packageURL)
        let detail = details[app.id]
        let name = indexed?.displayName ?? detail?.name ?? app.name
        let bundle = indexed?.bundleID ?? products[app.id] ?? detail?.bundleID ?? app.bundleID
        let indexedShort = (indexed?.shortVersion.isEmpty == false) ? indexed?.shortVersion : nil
        let indexedBuild = (indexed?.buildVersion.isEmpty == false) ? indexed?.buildVersion : nil
        let short = (indexedShort ?? detail?.shortVersion ?? app.latestVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (indexedBuild ?? detail?.buildVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let version = !short.isEmpty ? short : (!build.isEmpty ? build : "1.0")
        let size = Int64(packageURL.fileSizeBytes)
        let storeApp = StoreApp(
            id: app.id,
            name: name,
            bundleID: bundle,
            version: version,
            iconURL: iconFiles[app.id],
            size: size,
            bundleVersion: build.isEmpty ? nil : build
        )
        return DownloadJob(app: storeApp, status: .completed, downloaded: size, expected: size)
    }

    private func updateTFBackgroundExecution() {
        let busy = hasBusyDownloads
        if busy {
            if tfBackgroundTask == .invalid {
                tfBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "iPadn.tfDownload") { [weak self] in
                    let endNow = {
                        guard let self, self.tfBackgroundTask != .invalid else { return }
                        let current = self.tfBackgroundTask
                        self.tfBackgroundTask = .invalid
                        UIApplication.shared.endBackgroundTask(current)
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { endNow() }
                    } else {
                        DispatchQueue.main.sync { MainActor.assumeIsolated { endNow() } }
                    }
                }
            }
        } else if tfBackgroundTask != .invalid {
            let current = tfBackgroundTask
            tfBackgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(current)
        }
        AppContainer.shared.downloads.syncTestFlightKeepAlive()
        DownloadActivity.shared.scheduleRefresh()
    }

    var hasNetworkWarning: Bool {
        if session != nil && networkDiagnosis == nil { return false }
        return networkDiagnosis != nil || (probe != nil && probe?.reachable == false)
    }

    func setNetworkMode(_ mode: TFNetworkMode) {
        TFNet.mode = mode
        networkMode = mode
        proxyBypassed = TFNet.didBypassProxy
    }

    func runNetworkPreflight() async {
        let epoch = accountEpoch
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in
                guard self.accountEpoch == epoch else { return }
                self.push(line)
            }
        }
        async let gsaDNSFuture = TFDoh.probe("gsa.apple.com", log: append)
        async let tfDNSFuture = TFDoh.probe("testflight.apple.com", log: append)
        async let reachabilityFuture = TFGSA.probe(log: append)
        let (gsaDNS, tfDNS, reachability) = await (gsaDNSFuture, tfDNSFuture, reachabilityFuture)
        guard accountEpoch == epoch else { return }
        dnsPathSummary = gsaDNS == tfDNS ? gsaDNS : "GSA: \(gsaDNS) · TF: \(tfDNS)"
        probe = reachability
        if reachability.reachable {
            networkDiagnosis = nil
        }
        proxyBypassed = TFNet.didBypassProxy
    }

    // MARK: - Bootstrap & Silent Session Restoration (L3 -> L2 -> Single Auto-L1)

    func bootstrapIfNeeded(using accountStore: TFAccountStore) {
        networkMode = TFNet.mode
        let accountsSnapshot = accountStore.apple.accounts
        Task.detached(priority: .utility) {
            TFSessionStore.prune(keepingAccounts: accountsSnapshot)
        }

        if bootstrapped {
            if (pageState == .noAccount || email.isEmpty),
               let active = accountStore.apple.active ?? accountStore.apple.accounts.first {
                switchToAccount(email: active.id, password: active.password, storeAccountDsid: active.dsid)
                return
            }
            // Already alive in memory: 0ms re-entry with async background product check.
            if !apps.isEmpty { loadProducts() }
            return
        }
        bootstrapped = true
        lastObservedExternalActiveID = accountStore.apple.activeID.map { AppleAccount.normalizedIdentifier($0) }

        #if DEBUG
        let wanted = ProcessInfo.processInfo.arguments
            .first { $0.hasPrefix("--tf-account=") }
            .map { String($0.dropFirst("--tf-account=".count)) }
        let picked = wanted.flatMap { needle in
            accountStore.apple.accounts.first { account in
                let local = account.id.split(separator: "@").first.map(String.init) ?? account.id
                return local.localizedCaseInsensitiveContains(needle)
                    || account.id.localizedCaseInsensitiveContains(needle)
            }
        }
        #else
        let picked: AppleAccount? = nil
        #endif
        let remembered = TFSessionStore.lastAccountEmail.flatMap { accountStore.account(for: $0) }
        let roster = accountStore.apple.accounts
            .map { TFHomeModel.mask($0.id) }
            .joined(separator: " ")
        accountRosterSummary = "accounts: " + (roster.isEmpty ? "-" : roster)
        accountSummary = accountRosterSummary

        if let account = picked ?? remembered ?? accountStore.apple.active ?? accountStore.apple.accounts.first {
            email = account.id
            password = account.password
            TFSessionStore.lastAccountEmail = account.id
            accountSummary = accountRosterSummary + " | using " + TFHomeModel.mask(account.id)
                + (picked == nil ? " (active)" : " (--tf-account)")
            // Only attempt silent L3/L2 restoration on launch; never auto-fire GSA L1 (2FA)
            // unless explicitly driven by a DEBUG `--tf-account=` automation launch.
            hydrateAndRestore(email: account.id, storeAccountDsid: account.dsid, allowAutoSignIn: picked != nil)
        } else {
            pageState = .noAccount
        }
    }

    func enterCustomSignIn() {
        isUsingCustomSignIn = true
        pageState = .customSignIn
    }

    func handleExternalActiveAccountChange(newActiveID: String?, accountStore: TFAccountStore) {
        guard bootstrapped, let newActiveID, !newActiveID.isEmpty else { return }
        let normalizedNew = AppleAccount.normalizedIdentifier(newActiveID)
        // Ignore repeated `.onAppear` callbacks when the global Store active account
        // has not actually changed (e.g. popping back from a TestFlight detail screen
        // after switching accounts inside TestFlight).
        if lastObservedExternalActiveID == normalizedNew { return }
        lastObservedExternalActiveID = normalizedNew
        let normalizedCurrent = AppleAccount.normalizedIdentifier(email)
        guard normalizedNew != normalizedCurrent else {
            externalActiveSwitchEmail = nil
            return
        }
        if !hasActiveDownloads && phase == .idle {
            if let account = accountStore.account(for: newActiveID) {
                switchToAccount(email: account.id, password: account.password, storeAccountDsid: account.dsid)
            }
        } else {
            externalActiveSwitchEmail = newActiveID
        }
    }

    func switchToAccount(email newEmail: String, password newPassword: String,
                         storeAccountDsid: String, custom: Bool = false,
                         preserveRegionRescue: PendingRegionRescue? = nil) {
        let previousDsid = session?.dsid
        accountEpoch += 1
        pendingRegionRescue = preserveRegionRescue
        cancelAllDownloads()
        cancelSignIn()
        restoreTask?.cancel()
        restoreTask = nil
        isRestoringSilently = false
        detailTask?.cancel()
        hydrateTask?.cancel()
        productsScanTask?.cancel()
        progressStore.clearAll()

        session = nil
        context = nil
        if pendingTerms != nil { pendingTerms = nil }
        if termsContentText != nil { termsContentText = nil }
        if termsError != nil { termsError = nil }
        if !apps.isEmpty { apps = [] }
        if !details.isEmpty { details = [:] }
        if !screenshotsCache.isEmpty { screenshotsCache = [:] }
        if !loadingScreenshots.isEmpty { loadingScreenshots = [] }
        if !previousBuildsCache.isEmpty { previousBuildsCache = [:] }
        if !loadingPreviousBuilds.isEmpty { loadingPreviousBuilds = [] }
        if !previousBuildsError.isEmpty { previousBuildsError = [:] }
        if !regionRestrictions.isEmpty { regionRestrictions = [:] }
        if !rows.isEmpty { rows = [:] }
        if !iconFiles.isEmpty { iconFiles = [:] }
        if !iconColors.isEmpty { iconColors = [:] }
        if !iconRevisions.isEmpty { iconRevisions = [:] }
        if !installNotes.isEmpty { installNotes = [:] }
        if !installingAppIDs.isEmpty { installingAppIDs = [] }
        if !installedAppIDs.isEmpty { installedAppIDs = [] }
        if !installFailedAppIDs.isEmpty { installFailedAppIDs = [] }
        if !installNeedsChannelAppIDs.isEmpty { installNeedsChannelAppIDs = [] }
        if !dsidTail.isEmpty { dsidTail = "" }
        if dsidConflict { dsidConflict = false }
        if externalActiveSwitchEmail != nil { externalActiveSwitchEmail = nil }
        if networkDiagnosis != nil { networkDiagnosis = nil }
        if probe != nil { probe = nil }

        email = newEmail
        password = newPassword
        isUsingCustomSignIn = custom || newEmail.isEmpty
        if let previousDsid, !previousDsid.isEmpty {
            AccountScope.writeBack(dsid: previousDsid)
        }
        AccountScope.clearSharedCookies()
        TFStoreCapture.reset()
        if custom || newEmail.isEmpty {
            pageState = .customSignIn
            return
        }
        TFSessionStore.lastAccountEmail = newEmail
        // Switching accounts only restores silently via L3 (Keychain) / L2 (10-cookie jar);
        // GSA L1 sign-in always requires 2FA and must wait for explicit user confirmation.
        hydrateAndRestore(email: newEmail, storeAccountDsid: storeAccountDsid,
                          previousDsid: nil, allowAutoSignIn: false)
    }

    func clearPersistedSession(storeAccountDsid: String) {
        let closingSession = session
        let dsid = session?.dsid ?? storeAccountDsid
        accountEpoch += 1
        if let closingSession {
            Task.detached(priority: .utility) {
                await TFAPI.closeSession(closingSession) { line in
                    TFLog.append(line)
                }
            }
        }
        TFSessionStore.delete(dsid: dsid, email: email)
        AccountScope.clearSharedCookies()
        TFStoreCapture.reset()
        lastSyncedAt.removeValue(forKey: dsid)
        cancelAllDownloads()
        cancelSignIn()
        restoreTask?.cancel()
        restoreTask = nil
        isRestoringSilently = false
        detailTask?.cancel()
        hydrateTask?.cancel()
        session = nil
        context = nil
        pendingTerms = nil
        termsContentText = nil
        termsError = nil
        apps = []
        details = [:]
        screenshotsCache = [:]
        loadingScreenshots = []
        previousBuildsCache = [:]
        loadingPreviousBuilds = []
        previousBuildsError = [:]
        regionRestrictions = [:]
        pendingRegionRescue = nil
        rows = [:]
        dsidTail = ""
        dsidConflict = false
        pageState = .readyToSignIn
        append("已清除当前账号的 TestFlight 持久会话")
    }

    /// 0ms render from cache -> L3 (Keychain session) -> L2 (AccountScope 10-cookie snapshot)
    /// -> controlled single-attempt auto-L1 when credentials exist and no persisted session yet.
    private func hydrateAndRestore(email: String, storeAccountDsid: String,
                                   previousDsid: String? = nil, allowAutoSignIn: Bool) {
        let stored = TFSessionStore.load(dsid: storeAccountDsid, email: email)
        let targetDsid = stored?.dsid ?? storeAccountDsid
        let cachedCatalog: [TFBetaApp]? = targetDsid.isEmpty ? nil : TFSessionStore.loadCachedCatalog(dsid: targetDsid)

        if let cachedApps = cachedCatalog {
            apps = cachedApps
            dsidTail = String(targetDsid.suffix(4))
            if !cachedApps.isEmpty {
                loadProducts()
                hydrateCachedDetailsAndIcons(for: cachedApps)
            }
            if stored != nil {
                pageState = cachedApps.isEmpty ? .catalogEmpty : .catalogReady
            } else {
                pageState = cachedApps.isEmpty ? .readyToSignIn : .sessionExpired
            }
        } else if stored != nil {
            dsidTail = String(targetDsid.suffix(4))
            pageState = .authenticating(AppText.text("读取测试列表…"))
        } else {
            pageState = .readyToSignIn
        }

        // If we have a persisted Keychain session, restore silently.
        if let stored {
            let candidateSession = stored.tfSession
            var invariantViolation: Error?
            let rebuiltContext: TFContext? = {
                guard let amdm = stored.amdm, !amdm.isEmpty else { return nil }
                do {
                    return try TFLogin.restoreContextFromSnapshot(
                        dsid: stored.dsid,
                        currentDsid: previousDsid,
                        amdm: amdm,
                        storeFront: stored.storeFront,
                        log: { line in TFLog.append(line) }
                    )
                } catch let error as TFError {
                    if case .invariant = error { invariantViolation = error }
                    return nil
                } catch {
                    return nil
                }
            }()
            if let invariantViolation {
                append("restore: 不变量校验未通过（" + TFLogin.shortDescription(invariantViolation) + "）")
                session = nil
                context = nil
                pageState = .readyToSignIn
                return
            }

            // Within 5-minute sync cooldown and cached catalog (even empty) already known: skip redundant network hit!
            if cachedCatalog != nil,
               let syncedAt = lastSyncedAt[stored.dsid],
               Date().timeIntervalSince(syncedAt) < 300 {
                session = candidateSession
                context = rebuiltContext
                dsidConflict = TFAccountStore.hasDSIDConflict(storeDsid: storeAccountDsid, petDsid: candidateSession.dsid)
                pageState = apps.isEmpty ? .catalogEmpty : .catalogReady
                // Still backfill any legacy details missing localized/expanded fields.
                if !apps.isEmpty {
                    scheduleDetailAndIconFetch(for: apps, session: candidateSession, force: false,
                                               log: { line in TFLog.append(line) })
                }
                return
            }

            restoreTask?.cancel()
            isRestoringSilently = true
            let epoch = accountEpoch
            restoreTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    Task { @MainActor in
                        if self.accountEpoch == epoch { self.isRestoringSilently = false }
                    }
                }
                let append: @Sendable (String) -> Void = { line in
                    TFLog.append(line)
                    Task { @MainActor in
                        if self.accountEpoch == epoch { self.push(line) }
                    }
                }
                append("restore: 尝试恢复 dsid …" + String(stored.dsid.suffix(4)))

                // L3: Persisted Keychain TFSession directly.
                do {
                    let catalog = try await TFAPI.catalog(session: candidateSession, log: append)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard self.accountEpoch == epoch else { return }
                        self.applyCatalogSuccess(
                            catalog: catalog,
                            session: candidateSession,
                            context: rebuiltContext,
                            storeAccountDsid: storeAccountDsid,
                            log: append
                        )
                    }
                    append("restore: L3 钥匙串会话恢复成功（\(catalog.count) 个 App）")
                    return
                } catch {
                    if Task.isCancelled || error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                        return
                    }
                    append("restore: L3 未通过（" + TFLogin.shortDescription(error) + "）")
                    if !isSessionExpiredError(error) {
                        await MainActor.run {
                            guard self.accountEpoch == epoch else { return }
                            self.session = candidateSession
                            self.context = rebuiltContext
                            self.dsidConflict = TFAccountStore.hasDSIDConflict(storeDsid: storeAccountDsid, petDsid: candidateSession.dsid)
                            if case .authenticating = self.pageState {
                                self.pageState = self.apps.isEmpty ? .catalogEmpty : .catalogReady
                            }
                        }
                        return
                    }
                }

                // L2: Mint fresh session from AccountScope 10-cookie snapshot without 2FA.
                if let ctx = rebuiltContext {
                    do {
                        let freshSession = try await TFAPI.authenticate(context: ctx, log: append)
                        let catalog = try await TFAPI.catalog(session: freshSession, log: append)
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard self.accountEpoch == epoch else { return }
                            TFSessionStore.save(session: freshSession, context: ctx, email: email)
                            self.applyCatalogSuccess(
                                catalog: catalog,
                                session: freshSession,
                                context: ctx,
                                storeAccountDsid: storeAccountDsid,
                                log: append
                            )
                        }
                        append("restore: L2 10-cookie 无感续期成功（\(catalog.count) 个 App）")
                        return
                    } catch {
                        if Task.isCancelled || error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                            return
                        }
                        append("restore: L2 无感续期未通过（" + TFLogin.shortDescription(error) + "）")
                        if !isSessionExpiredError(error) {
                            await MainActor.run {
                                guard self.accountEpoch == epoch else { return }
                                self.session = candidateSession
                                self.context = ctx
                                self.dsidConflict = TFAccountStore.hasDSIDConflict(storeDsid: storeAccountDsid, petDsid: candidateSession.dsid)
                                if case .authenticating = self.pageState {
                                    self.pageState = self.apps.isEmpty ? .catalogEmpty : .catalogReady
                                }
                            }
                            return
                        }
                    }
                }

                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.accountEpoch == epoch else { return }
                    self.session = nil
                    self.context = nil
                    if allowAutoSignIn {
                        self.triggerControlledAutoSignInIfEligible(storeAccountDsid: storeAccountDsid)
                    } else {
                        self.pageState = self.apps.isEmpty ? .readyToSignIn : .sessionExpired
                    }
                }
            }
            return
        }

        // No persisted Keychain session yet -> automatically start login flow ONCE if credentials exist.
        if allowAutoSignIn {
            triggerControlledAutoSignInIfEligible(storeAccountDsid: storeAccountDsid)
        }
    }

    private func triggerControlledAutoSignInIfEligible(storeAccountDsid: String) {
        let normalized = AppleAccount.normalizedIdentifier(email)
        guard !normalized.isEmpty, !password.isEmpty,
              !attemptedAutoSignInEmails.contains(normalized) else {
            pageState = apps.isEmpty ? .readyToSignIn : .sessionExpired
            return
        }
        attemptedAutoSignInEmails.insert(normalized)
        start(storeAccountDsid: storeAccountDsid)
    }

    private func applyCatalogSuccess(catalog: [TFBetaApp], session: TFSession, context: TFContext?,
                                     storeAccountDsid: String, log: @escaping @Sendable (String) -> Void) {
        let sorted = catalog.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.session = session
        self.context = context
        self.pendingTerms = session.pendingTerms
        self.termsContentText = session.pendingTerms?.contentText
        self.termsError = nil
        self.apps = sorted
        self.dsidTail = String(session.dsid.suffix(4))
        self.dsidConflict = TFAccountStore.hasDSIDConflict(storeDsid: storeAccountDsid, petDsid: session.dsid)
        self.proxyBypassed = TFNet.didBypassProxy
        self.phase = .idle
        self.isUsingCustomSignIn = false
        self.pageState = sorted.isEmpty ? .catalogEmpty : .catalogReady
        self.lastSyncedAt[session.dsid] = Date()
        TFSessionStore.saveCatalog(sorted, dsid: session.dsid)
        self.loadProducts()
        self.hydrateCachedDetailsAndIcons(for: sorted)
        self.scheduleDetailAndIconFetch(for: sorted, session: session, force: false, log: log)
        self.executePendingRegionRescueIfNeeded()
    }

    private func executePendingRegionRescueIfNeeded() {
        guard let rescue = pendingRegionRescue,
              AppleAccount.normalizedIdentifier(rescue.targetEmail) == AppleAccount.normalizedIdentifier(email) else {
            return
        }
        pendingRegionRescue = nil
        if let existing = apps.first(where: { $0.id == rescue.appID }) {
            rescueNotice = AppText.text("已切换账号并开始下载「\(rescue.appName)」")
            start(existing)
            return
        }
        if let code = rescue.inviteCode, !code.isEmpty {
            let epoch = accountEpoch
            Task { [weak self] in
                guard let self else { return }
                let outcome = await self.acceptInvite(code: code)
                guard self.accountEpoch == epoch else { return }
                switch outcome {
                case .joined, .alreadyJoined:
                    await self.refreshCatalog(force: true)
                    guard self.accountEpoch == epoch else { return }
                    if let joinedApp = self.apps.first(where: { $0.id == rescue.appID }) {
                        self.rescueNotice = AppText.text("已用对应地区账号加入并开始下载「\(rescue.appName)」")
                        self.start(joinedApp)
                    } else {
                        self.rescueNotice = AppText.text("已加入「\(rescue.appName)」，可在列表点按下载")
                    }
                case .full:
                    self.rescueNotice = AppText.text("已切换至对应地区账号，但「\(rescue.appName)」公开测试名额已满")
                case .closed, .invalid:
                    self.rescueNotice = AppText.text("已切换至对应地区账号，请用该账号重新接受测试邀请后下载")
                case .sessionExpired:
                    self.rescueNotice = AppText.text("已切换账号，请先完成 TestFlight 验证后再下载")
                case .failed(_, let msg):
                    self.rescueNotice = AppText.text("已切换账号，自动加入失败：\(msg)")
                }
            }
            return
        }
        rescueNotice = AppText.text("已切换至对应地区账号，请用该账号重新接受「\(rescue.appName)」邀请后下载")
    }

    // MARK: - Sign-In (L1: GSA + 2FA)

    func start(storeAccountDsid: String = "") {
        guard phase == .idle else { return }
        restoreTask?.cancel()
        task?.cancel()
        detailTask?.cancel()
        phase = .working
        pageState = .authenticating(AppText.text("检查网络…"))
        needsPhoneSelection = false
        trustedPhones = []
        awaitingPhoneSelection = false
        needsCode = false
        awaitingCodeInput = false
        isSubmittingCode = false
        verificationChannel = .trustedDevice
        code = ""
        networkDiagnosis = nil
        dsidConflict = false
        externalActiveSwitchEmail = nil
        TFNet.didBypassProxy = false
        proxyBypassed = false
        logStore.reset()
        probe = nil
        TFLog.reset()
        let email = email.trimmingCharacters(in: .whitespaces)
        let password = password
        let runSummary: String
        if !accountRosterSummary.isEmpty {
            runSummary = accountRosterSummary + " | using " + TFHomeModel.mask(email)
        } else if !email.isEmpty {
            runSummary = "using " + TFHomeModel.mask(email)
        } else {
            runSummary = accountSummary
        }
        accountSummary = runSummary
        if !runSummary.isEmpty {
            TFLog.append(runSummary)
            logStore.reset(initialLine: runSummary)
        }

        let epoch = accountEpoch
        let relay = TFLogin.CodeRelay { [weak self] in
            Task { @MainActor in
                guard let self, self.accountEpoch == epoch, self.phase == .working else { return }
                self.awaitingCodeInput = true
                self.isSubmittingCode = false
                self.code = ""
                let elapsed = Date().timeIntervalSince(self.lastPhoneSheetDismissedAt)
                if elapsed < 0.45 {
                    let waitNs = UInt64((0.45 - elapsed) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: waitNs)
                    guard self.accountEpoch == epoch, self.phase == .working, self.awaitingCodeInput else { return }
                }
                self.needsCode = true
            }
        }
        let phoneRelay = TFLogin.PhoneRelay { [weak self] phones in
            Task { @MainActor in
                guard let self, self.accountEpoch == epoch, self.phase == .working else { return }
                self.trustedPhones = phones
                self.awaitingPhoneSelection = true
                self.needsPhoneSelection = true
            }
        }
        self.relay = relay
        self.phoneRelay = phoneRelay
        TFSessionStore.lastAccountEmail = email

        task = Task { [weak self] in
            let append: @Sendable (String) -> Void = { line in
                TFLog.append(line)
                Task { @MainActor in
                    guard let self, self.accountEpoch == epoch else { return }
                    self.push(line)
                }
            }
            async let gsaDNSFuture = TFDoh.probe("gsa.apple.com", log: append)
            async let tfDNSFuture = TFDoh.probe("testflight.apple.com", log: append)
            async let reachabilityFuture = TFGSA.probe(log: append)
            let (gsaDNS, tfDNS, reachability) = await (gsaDNSFuture, tfDNSFuture, reachabilityFuture)
            guard !Task.isCancelled else { return }
            let stillActive = await MainActor.run { () -> Bool in
                guard let self, self.accountEpoch == epoch else { return false }
                self.dnsPathSummary = gsaDNS == tfDNS ? gsaDNS : "GSA: \(gsaDNS) · TF: \(tfDNS)"
                self.probe = reachability
                self.pageState = .authenticating(AppText.text("登录 Apple 账号…"))
                return true
            }
            guard stillActive else { return }
            do {
                let context = try await TFLogin.signIn(
                    email: email,
                    password: password,
                    relay: relay,
                    phoneRelay: phoneRelay,
                    onChallenge: { [weak self] channel in
                        Task { @MainActor in
                            guard let self, self.accountEpoch == epoch else { return }
                            self.verificationChannel = channel
                        }
                    },
                    log: append
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    self.awaitingPhoneSelection = false
                    self.needsPhoneSelection = false
                    self.awaitingCodeInput = false
                    self.needsCode = false
                    self.isSubmittingCode = false
                    self.code = ""
                    self.pageState = .authenticating(AppText.text("建立 TestFlight 会话…"))
                }
                let session = try await TFAPI.authenticate(context: context, log: append)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    self.dsidTail = String(session.dsid.suffix(4))
                    self.dsidConflict = TFAccountStore.hasDSIDConflict(storeDsid: storeAccountDsid, petDsid: session.dsid)
                    self.proxyBypassed = TFNet.didBypassProxy
                    self.pageState = .authenticating(AppText.text("读取测试列表…"))
                }
                let catalog = try await TFAPI.catalog(session: session, log: append)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    TFSessionStore.save(session: session, context: context, email: email)
                    self.applyCatalogSuccess(
                        catalog: catalog,
                        session: session,
                        context: context,
                        storeAccountDsid: storeAccountDsid,
                        log: append
                    )
                    UX.success()
                    self.append("完成：\(catalog.count) 个 App（会话已持久化）")
                }

                #if DEBUG
                if let wanted = await MainActor.run(body: { self?.autoBundle }) {
                    await MainActor.run {
                        guard let self, self.accountEpoch == epoch else { return }
                        let match = self.apps.first { $0.name.localizedCaseInsensitiveContains(wanted) }
                            ?? self.apps.first { $0.id == wanted }
                        if let match { self.start(match) }
                    }
                }
                if let bundle = await MainActor.run(body: { self?.autoInstall }) {
                    await self?.installHook(bundle, append: append)
                }
                #endif
            } catch {
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    self.handleSignInError(error)
                }
            }
        }
    }

    func cancelSignIn() {
        let activeRelay = relay
        let activePhoneRelay = phoneRelay
        relay = nil
        phoneRelay = nil
        task?.cancel()
        task = nil
        Task {
            await activeRelay?.cancel()
            await activePhoneRelay?.cancel()
        }
        awaitingPhoneSelection = false
        needsPhoneSelection = false
        trustedPhones = []
        awaitingCodeInput = false
        needsCode = false
        isSubmittingCode = false
        code = ""
        phase = .idle
        if session != nil {
            pageState = apps.isEmpty ? .catalogEmpty : .catalogReady
        } else {
            pageState = apps.isEmpty ? .readyToSignIn : .sessionExpired
        }
    }

    func selectPhone(_ phone: TFLogin.TrustedPhone) {
        awaitingPhoneSelection = false
        lastPhoneSheetDismissedAt = Date()
        needsPhoneSelection = false
        verificationChannel = .sms(phoneDisplay: phone.displayNumber)
        UX.feedback()
        Task { await phoneRelay?.select(phone.id) }
    }

    func handlePhoneSheetDismissed() {
        if phase == .working && awaitingPhoneSelection {
            cancelSignIn()
        }
    }

    func submitCode() {
        let value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !isSubmittingCode else { return }
        awaitingCodeInput = false
        isSubmittingCode = true
        UX.feedback()
        Task { await relay?.submit(value) }
    }

    func handleCodeSheetDismissed() {
        if phase == .working && awaitingCodeInput {
            cancelSignIn()
        }
    }

    @discardableResult
    func refreshCatalog(force: Bool = true) async -> String? {
        guard let session, phase == .idle, !isRefreshingCatalog else { return nil }
        let epoch = accountEpoch
        isRefreshingCatalog = true
        defer { if accountEpoch == epoch { isRefreshingCatalog = false } }
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in
                if self.accountEpoch == epoch { self.push(line) }
            }
        }
        do {
            let catalog = try await TFAPI.catalog(session: session, log: append)
            guard !Task.isCancelled, accountEpoch == epoch else { return nil }
            let sorted = catalog.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            apps = sorted
            proxyBypassed = TFNet.didBypassProxy
            pageState = sorted.isEmpty ? .catalogEmpty : .catalogReady
            lastSyncedAt[session.dsid] = Date()
            TFSessionStore.saveCatalog(sorted, dsid: session.dsid)
            loadProducts()
            hydrateCachedDetailsAndIcons(for: sorted)
            scheduleDetailAndIconFetch(for: sorted, session: session, force: force, log: append)
            append("刷新完成：\(sorted.count) 个 App")
            return nil
        } catch {
            guard !Task.isCancelled, accountEpoch == epoch,
                  !(error is CancellationError), (error as NSError).code != NSURLErrorCancelled else { return nil }
            append("刷新失败：" + TFLogin.shortDescription(error))
            if isSessionExpiredError(error) {
                pageState = .sessionExpired
                return nil
            }
            return force ? AppText.text("刷新测试列表失败，请检查网络后重试") : nil
        }
    }

    // MARK: - v3 Details & Icons

    nonisolated private static func detailNeedsUpgrade(_ detail: TFAppDetail?, app: TFBetaApp? = nil, maxAge: TimeInterval = 600) -> Bool {
        guard let detail else { return true }
        // Refresh cached details created before 3-bucket availability classification, multi-platform builds, or developer fallback.
        if detail.availability == nil { return true }
        if detail.availability != .previouslyTested && detail.platformBuilds == nil { return true }
        if detail.availability == .previouslyTested && detail.developerName.isEmpty { return true }
        if detail.compatibilityStatement == "iPAD ONLY" { return true }
        // If a multi-platform removed app previously cached its macOS icon instead of its iOS icon, refresh once.
        if detail.availability == .previouslyTested,
           let tmpl = detail.iconAsset?.urlTemplate,
           !tmpl.contains("U007e") {
            return true
        }
        if let latest = app?.latestVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !latest.isEmpty,
           !detail.shortVersion.isEmpty,
           latest != detail.shortVersion {
            return true
        }
        return Date().timeIntervalSince(detail.cachedAt) >= maxAge
    }

    func ensureDetailLoaded(for app: TFBetaApp) async {
        if details[app.id] == nil, let cached = TFSessionStore.loadDetail(appID: app.id) {
            details[app.id] = cached
            if let colors = cached.iconAsset?.colors { iconColors[app.id] = colors }
        }
        guard let session else { return }
        if details[app.id]?.detailHydrated == true,
           !Self.detailNeedsUpgrade(details[app.id], app: app, maxAge: 300) {
            return
        }
        let epoch = accountEpoch
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in
                if self.accountEpoch == epoch { self.push(line) }
            }
        }
        if let fresh = await TFAPI.appDetailV3(
            appID: app.id,
            fallbackName: app.name,
            fallbackDeveloper: app.developerName,
            isPhone: isPhone,
            session: session,
            log: append
        ) {
            guard accountEpoch == epoch else { return }
            TFSessionStore.saveDetail(fresh)
            TFAppUpdateMonitor.shared.recordObservedDetail(fresh, notifyIfNewer: false)
            let file = await TFIcon.cache(appID: app.id, asset: fresh.iconAsset, force: false, log: append)
            guard accountEpoch == epoch else { return }
            details[app.id] = fresh
            if let colors = fresh.iconAsset?.colors { iconColors[app.id] = colors }
            if let file {
                iconFiles[app.id] = file
                iconRevisions[app.id, default: 0] += 1
            }
        }
    }

    private func hydrateCachedDetailsAndIcons(for list: [TFBetaApp]) {
        hydrateTask?.cancel()
        let productMap = products
        hydrateTask = Task { [weak self] in
            let hydrated = await Task.detached(priority: .userInitiated) {
                () -> (details: [String: TFAppDetail], icons: [String: URL], colors: [String: TFIconColors]) in
                var outDetails: [String: TFAppDetail] = [:]
                var outIcons: [String: URL] = [:]
                var outColors: [String: TFIconColors] = [:]
                for app in list {
                    if Task.isCancelled { break }
                    if var detail = TFSessionStore.loadDetail(appID: app.id) {
                        if Self.applyLocalDisplayOverrides(to: &detail, app: app, productMap: productMap) {
                            TFSessionStore.saveDetail(detail)
                        }
                        outDetails[app.id] = detail
                        if let colors = detail.iconAsset?.colors {
                            outColors[app.id] = colors
                        }
                    }
                    if let file = TFIcon.cached(appID: app.id) {
                        outIcons[app.id] = file
                    }
                    if outColors[app.id] == nil, let colors = TFIcon.cachedAsset(appID: app.id)?.colors {
                        outColors[app.id] = colors
                    }
                }
                return (outDetails, outIcons, outColors)
            }.value
            guard !Task.isCancelled, let self else { return }
            if !hydrated.details.isEmpty {
                var nextDetails = self.details
                for (id, detail) in hydrated.details { nextDetails[id] = detail }
                self.details = nextDetails
            }
            if !hydrated.icons.isEmpty {
                var nextIcons = self.iconFiles
                for (id, file) in hydrated.icons { nextIcons[id] = file }
                self.iconFiles = nextIcons
            }
            if !hydrated.colors.isEmpty {
                var nextColors = self.iconColors
                for (id, colors) in hydrated.colors { nextColors[id] = colors }
                self.iconColors = nextColors
            }
        }
    }

    /// Overlays localized `framework.displayName` / `framework.testNotes` from cached install metadata
    /// (and falls back to a downloaded IPA's localized `CFBundleDisplayName`) without touching storefront/session.
    @discardableResult
    private func applyLocalDisplayOverrides(to detail: inout TFAppDetail, app: TFBetaApp) -> Bool {
        Self.applyLocalDisplayOverrides(to: &detail, app: app, productMap: products)
    }

    @discardableResult
    nonisolated private static func applyLocalDisplayOverrides(to detail: inout TFAppDetail,
                                                               app: TFBetaApp,
                                                               productMap: [String: String]) -> Bool {
        let bundle = !detail.bundleID.isEmpty ? detail.bundleID : (productMap[app.id] ?? app.bundleID)
        guard !bundle.isEmpty else { return false }
        var changed = false
        if let meta = TFAPI.cachedInstallMetadata(bundle: bundle) {
            if let localizedName = meta.displayName, !localizedName.isEmpty, detail.name != localizedName {
                detail.name = localizedName
                changed = true
            }
            if let localizedNotes = meta.testNotes, !localizedNotes.isEmpty,
               (detail.whatsNew ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                detail.whatsNew = localizedNotes
                changed = true
            }
        } else if let ipa = TFProducts.newest(bundle: bundle)?.ipa,
                  let inspected = try? PackageService.inspect(ipa) {
            let candidate = inspected.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && candidate != bundle && detail.name != candidate {
                detail.name = candidate
                changed = true
            }
        }
        return changed
    }

    private func scheduleDetailAndIconFetch(for list: [TFBetaApp], session: TFSession, force: Bool,
                                            log: @escaping @Sendable (String) -> Void) {
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        let epoch = accountEpoch
        detailTask?.cancel()
        detailTask = Task { [weak self] in
            var resolvedDetails: [String: TFAppDetail] = [:]
            var needsBulkFetch = force
            for app in list {
                if let cached = TFSessionStore.loadDetail(appID: app.id) {
                    resolvedDetails[app.id] = cached
                    if TFHomeModel.detailNeedsUpgrade(cached, app: app) {
                        needsBulkFetch = true
                    }
                } else {
                    needsBulkFetch = true
                }
            }

            if needsBulkFetch {
                let bulk = await TFAPI.allAppDetailsV3(
                    for: list,
                    isPhone: isPhone,
                    session: session,
                    log: log
                )
                if !bulk.isEmpty {
                    var mergedBulk: [String: TFAppDetail] = [:]
                    mergedBulk.reserveCapacity(bulk.count)
                    for (appID, rawDetail) in bulk {
                        var detail = rawDetail
                        if detail.shareURL == nil,
                           let existing = resolvedDetails[appID] ?? TFSessionStore.loadDetail(appID: appID),
                           let existingShare = existing.shareURL, !existingShare.isEmpty {
                            detail = TFAppDetail(
                                appID: detail.appID, name: detail.name, bundleID: detail.bundleID,
                                developerName: detail.developerName, buildID: detail.buildID,
                                shortVersion: detail.shortVersion, buildVersion: detail.buildVersion,
                                expirationISO: detail.expirationISO, releaseDateISO: detail.releaseDateISO,
                                whatsNew: detail.whatsNew, description: detail.description,
                                fileSizeBytes: detail.fileSizeBytes,
                                fileSizeUncompressedBytes: detail.fileSizeUncompressedBytes,
                                compatibilityStatement: detail.compatibilityStatement,
                                supportEmail: detail.supportEmail,
                                shareURL: existingShare,
                                privacyPolicyURL: detail.privacyPolicyURL,
                                supportedDevices: detail.supportedDevices,
                                termsOfService: detail.termsOfService,
                                availability: detail.availability,
                                incompatiblePlatforms: detail.incompatiblePlatforms,
                                platformBuilds: detail.platformBuilds,
                                iconAsset: detail.iconAsset,
                                detailHydrated: false,
                                cachedAt: detail.cachedAt
                            )
                        }
                        TFSessionStore.saveDetail(detail)
                        resolvedDetails[appID] = detail
                        mergedBulk[appID] = detail
                    }
                    await MainActor.run {
                        guard let self, self.accountEpoch == epoch else { return }
                        var nextDetails = self.details
                        var nextColors = self.iconColors
                        var colorsChanged = false
                        for (appID, detail) in mergedBulk {
                            nextDetails[appID] = detail
                            if let colors = detail.iconAsset?.colors {
                                nextColors[appID] = colors
                                colorsChanged = true
                            }
                        }
                        self.details = nextDetails
                        if colorsChanged { self.iconColors = nextColors }
                    }
                }
            }

            guard !Task.isCancelled else { return }

            let maxConcurrent = 4
            var iterator = list.makeIterator()
            await withTaskGroup(of: (String, TFAppDetail?, URL?).self) { group in
                func enqueueNext() {
                    guard let app = iterator.next() else { return }
                    let currentDetail = resolvedDetails[app.id]
                    group.addTask {
                        var detail = currentDetail
                        if detail == nil || (needsBulkFetch && resolvedDetails.isEmpty) {
                            if let fresh = await TFAPI.appDetailV3(
                                appID: app.id,
                                fallbackName: app.name,
                                fallbackDeveloper: app.developerName,
                                isPhone: isPhone,
                                session: session,
                                log: log
                            ) {
                                TFSessionStore.saveDetail(fresh)
                                await TFAppUpdateMonitor.shared.recordObservedDetail(fresh, notifyIfNewer: true)
                                detail = fresh
                            }
                        }
                        guard let asset = detail?.iconAsset, asset.urlTemplate != nil else {
                            return (app.id, detail, TFIcon.cached(appID: app.id))
                        }
                        if !force, TFIcon.isCacheFresh(appID: app.id, buildID: detail?.buildID, template: asset.urlTemplate),
                           let existing = TFIcon.cached(appID: app.id) {
                            return (app.id, detail, existing)
                        }
                        let file = await TFIcon.cache(appID: app.id, asset: asset, force: false, log: log)
                        return (app.id, detail, file)
                    }
                }
                for _ in 0..<min(maxConcurrent, list.count) { enqueueNext() }
                var pendingBatch: [(String, TFAppDetail?, URL?)] = []
                var lastFlush = ProcessInfo.processInfo.systemUptime
                func flushBatch() async {
                    guard !pendingBatch.isEmpty else { return }
                    let batch = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    lastFlush = ProcessInfo.processInfo.systemUptime
                    await MainActor.run {
                        guard let self, self.accountEpoch == epoch else { return }
                        var nextDetails = self.details
                        var nextColors = self.iconColors
                        var nextFiles = self.iconFiles
                        var nextRevisions = self.iconRevisions
                        var detailsChanged = false
                        var colorsChanged = false
                        var filesChanged = false
                        for (appID, detail, file) in batch {
                            if let detail {
                                nextDetails[appID] = detail
                                detailsChanged = true
                                if let colors = detail.iconAsset?.colors {
                                    nextColors[appID] = colors
                                    colorsChanged = true
                                }
                            }
                            if let file {
                                nextFiles[appID] = file
                                nextRevisions[appID, default: 0] += 1
                                filesChanged = true
                            }
                        }
                        if detailsChanged { self.details = nextDetails }
                        if colorsChanged { self.iconColors = nextColors }
                        if filesChanged {
                            self.iconFiles = nextFiles
                            self.iconRevisions = nextRevisions
                        }
                    }
                }
                for await (appID, detail, file) in group {
                    if Task.isCancelled { break }
                    pendingBatch.append((appID, detail, file))
                    let now = ProcessInfo.processInfo.systemUptime
                    if pendingBatch.count >= 4 || now - lastFlush >= 0.25 {
                        await flushBatch()
                    }
                    enqueueNext()
                }
                if !Task.isCancelled {
                    await flushBatch()
                }
            }
        }
    }

    // MARK: - Error Classification

    private func handleSignInError(_ error: Error) {
        phase = .idle
        awaitingPhoneSelection = false
        needsPhoneSelection = false
        trustedPhones = []
        awaitingCodeInput = false
        needsCode = false
        isSubmittingCode = false
        code = ""
        proxyBypassed = TFNet.didBypassProxy

        if case TFError.cancelled = error {
            pageState = session == nil ? (apps.isEmpty ? .readyToSignIn : .sessionExpired) : (apps.isEmpty ? .catalogEmpty : .catalogReady)
            return
        }
        if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
            pageState = session == nil ? (apps.isEmpty ? .readyToSignIn : .sessionExpired) : (apps.isEmpty ? .catalogEmpty : .catalogReady)
            return
        }

        let raw = TFLogin.shortDescription(error)
        append("失败：\(raw)")

        let facts = transportFacts()
        if TFNet.looksBlocked(status: nil, error: error, hosts: ["gsa.apple.com", "testflight.apple.com"]),
           !facts.isEmpty {
            networkDiagnosis = TFNetDiagnosis.bothFailed(facts)
            pageState = .networkBlocked
            UX.warning()
            return
        }

        let vpnOrProxy = LocalHostRecord.proxyOrVPNActive || probe?.fakeIP != nil
        let (message, kind) = Self.classifySignInError(raw, vpnOrProxy: vpnOrProxy)
        pageState = .authFailed(message, kind)
        UX.warning()
    }

    nonisolated static func classifySignInError(_ raw: String, vpnOrProxy: Bool) -> (message: String, kind: AuthFailureKind) {
        let lower = raw.lowercased()

        if lower.contains("-20209") || lower.contains("account locked") || lower.contains("account is locked") {
            return (
                AppText.text("该 Apple 账号当前处于安全锁定状态，请先前往 account.apple.com 解锁后再试。"),
                .standard
            )
        }

        let isCodeRateLimited = lower.contains("http 423")
            || lower.contains("(423)")
            || lower.contains("toomanycodessent")
            || lower.contains("toomanycodesvalidated")
            || lower.contains("securitycodelocked")
            || lower.contains("securitycodecooldown")
            || lower.contains("-28248")
            || lower.contains("-22421")
        if isCodeRateLimited {
            return (
                AppText.text("Apple 已暂时限制该账号的验证码请求，通常是短时间内尝试次数过多所致。请暂停重试并等待一段时间后再试，也可前往 account.apple.com 检查账号状态。"),
                .rateLimited
            )
        }

        let isBadCode = lower.contains("did not confirm the sms code")
            || lower.contains("did not confirm the 2fa code")
            || lower.contains("2fa must contain six digits")
            || lower.contains("-21669")
            || (lower.contains("verify/phone/securitycode") && lower.contains("400"))
        if isBadCode {
            return (
                AppText.text("验证码未通过 Apple 验证（可能输入有误、已过期或填入了旧短信验证码）。请重试并等待最新验证码送达后再输入。"),
                .standard
            )
        }

        if lower.contains("no trusted sms phone") || lower.contains("no trusted phone") {
            return (
                AppText.text("该 Apple 账号没有可用于短信验证的受信任手机号，请先前往 account.apple.com 添加受信任电话号码后重试。"),
                .standard
            )
        }

        if Self.isMultiPhoneVerificationError(raw) {
            return (
                AppText.text("当前暂不支持选择多个受信任号码验证。请在已登录该 Apple 账号的设备上前往「设置 › Apple 账户 › 登录与安全 › 获取验证码」，然后重试。"),
                .standard
            )
        }

        if lower.contains("requested verification again after 2fa") {
            return (
                AppText.text("Apple 要求重新验证本次登录，请重试；若反复出现请稍等片刻再试。"),
                .standard
            )
        }

        let is503 = lower.contains("503") || lower.contains("rate") || lower.contains("too many")
        if is503 && vpnOrProxy {
            return (
                AppText.text("检测到代理或 VPN 正在运行，可能会拦截或导致 Apple 登录被拒。建议暂时关闭 VPN，或在代理中将以下 Apple 域名设为直连后重试。"),
                .vpnOrProxy503
            )
        }
        if is503 {
            return (
                AppText.text("Apple 暂时拒绝了本次登录请求。若开启了代理或 VPN 建议先关闭后重试；否则请稍等约 30 分钟后再试，避免连续重试。"),
                .rateLimited
            )
        }
        if lower.contains("password") || lower.contains("incorrect") || lower.contains("invalid")
            || lower.contains("bad credentials") || lower.contains("-20101") || lower.contains("-22406") {
            return (
                AppText.text("Apple 账号或密码验证未通过，请在右上角头像中检查或更新账号后重试。"),
                .standard
            )
        }
        if lower.contains("401") || lower.contains("403") {
            return (
                AppText.text("登录凭据未通过验证，请重新尝试；详细原因已记录在诊断日志中。"),
                .standard
            )
        }
        if vpnOrProxy {
            return (
                AppText.text("连接 Apple 服务时出现异常，可能与当前代理或 VPN 有关。建议关闭 VPN 或设为直连后重试，详情可在日志中查看。"),
                .vpnOrProxy503
            )
        }
        return (
            AppText.text("连接 Apple 登录服务失败，请检查网络后重试；详细错误已记录在诊断日志中。"),
            .standard
        )
    }

    private func isSessionExpiredError(_ error: Error) -> Bool {
        if case let TFError.http(status, _, _) = error, status == 401 || status == 403 {
            return true
        }
        let text = TFLogin.shortDescription(error)
        return text.contains("[401 ") || text.contains("[403 ")
    }

    /// Distinguishes genuine multi-trusted-phone selection errors from unrelated SMS / HTTP
    /// errors (such as HTTP 423 rate-limits, HTTP 400 wrong codes, or `"no usable iphone identity"`).
    nonisolated static func isMultiPhoneVerificationError(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        return lower.contains("multiple sms numbers")
            || lower.contains("multiple trusted phone")
            || lower.contains("provide a phone-selection callback")
            || lower.contains("select a trusted number")
            || lower.contains("missing phoneid")
            || lower.contains("missing phone_id")
            || (lower.contains("select") && lower.contains("trusted") && lower.contains("number"))
    }

    // MARK: - Unattended Automation Hooks (Debug Only)

    #if DEBUG
    var autoBundle: String? {
        ProcessInfo.processInfo.arguments
            .first { $0.hasPrefix("--tf-download=") }
            .map { String($0.dropFirst("--tf-download=".count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    var autoInstall: String? {
        ProcessInfo.processInfo.arguments
            .first { $0.hasPrefix("--tf-install=") }
            .map { String($0.dropFirst("--tf-install=".count)) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    var expectation: (members: Int, encrypted: Int)? {
        guard let value = ProcessInfo.processInfo.arguments
            .first(where: { $0.hasPrefix("--tf-expect=") })
            .map({ String($0.dropFirst("--tf-expect=".count)) }) else { return nil }
        let parts = value.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }

    func installHook(_ bundle: String, append: @escaping @Sendable (String) -> Void) async {
        guard let ipa = TFProducts.newest(bundle: bundle)?.ipa else { return }
        do {
            let outcome = try await NativeInstaller.install(package: ipa, bundleID: bundle) { phase in
                append("install: " + String(describing: phase))
            }
            append("install: ok upgraded=" + String(outcome.upgraded))
            let info = try await NativeInstaller.lookup(bundleID: bundle)
            append("lookup: installed=" + String(info.installed)
                   + " signer=" + (info.signer ?? "-")
                   + " storeItemID=" + (info.storeItemID ?? "-")
                   + " manifestInstall=" + String(describing: info.manifestInstall))
            if let schemeURL = URL(string: bundle + ":") {
                let opened = await MainActor.run {
                    UIApplication.shared.canOpenURL(schemeURL)
                }
                if opened {
                    _ = await MainActor.run { UIApplication.shared.open(schemeURL) }
                }
                append("launch: " + (opened ? "opened" : "no url scheme"))
            } else {
                append("launch: invalid bundle scheme")
            }
        } catch {
            append("install: failed " + TFLogin.shortDescription(error))
        }
    }
    #else
    var expectation: (members: Int, encrypted: Int)? { nil }
    #endif

    static func mask(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return "***" }
        let local = email[email.startIndex..<at]
        let head = String(local.prefix(3))
        return head + "***" + email[at...]
    }

    // MARK: - Row Actions (Download / Cancel / Install / Delete)

    enum LocalBuildStatus: Equatable {
        case none
        case current(TFProducts.Product)
        case outdated(latestLocal: TFProducts.Product)
    }

    /// Pure freshness decision comparing local downloaded TestFlight builds for one platform
    /// against the latest remote build metadata.
    nonisolated static func evaluateLocalBuildStatus(
        localProducts: [TFProducts.Product],
        remoteBuildID: String?,
        remoteShortVersion: String?
    ) -> LocalBuildStatus {
        guard let newest = localProducts.first else { return .none }
        let trimmedRemoteBuild = remoteBuildID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedRemoteBuild.isEmpty {
            if let exact = localProducts.first(where: { $0.buildID == trimmedRemoteBuild }) {
                return .current(exact)
            }
            return .outdated(latestLocal: newest)
        }
        let trimmedRemoteVersion = remoteShortVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedLocalVersion = newest.version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedRemoteVersion.isEmpty && !trimmedLocalVersion.isEmpty && trimmedRemoteVersion != trimmedLocalVersion {
            return .outdated(latestLocal: newest)
        }
        return .current(newest)
    }

    func latestRemoteBuildID(for app: TFBetaApp, build: TFPlatformBuild? = nil) -> String? {
        if let build {
            let trimmed = build.buildID.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let detail = details[app.id] else { return nil }
        if let nativeID = detail.downloadablePlatformBuilds.first(where: \.isNativeToPhone)?.buildID,
           !nativeID.isEmpty {
            return nativeID
        }
        if (detail.availability == nil || detail.availability == .testing), !detail.buildID.isEmpty {
            return detail.buildID
        }
        return nil
    }

    func localBuildStatus(for app: TFBetaApp, build: TFPlatformBuild? = nil) -> LocalBuildStatus {
        let platform = (build?.platform ?? "ios").lowercased()
        let bundle = products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID
        guard !bundle.isEmpty else { return .none }
        let local = matchingLocalProducts(bundle: bundle, platform: platform)
        let remoteBuildID = latestRemoteBuildID(for: app, build: build)
        let remoteVersion: String? = {
            if let v = build?.shortVersion, !v.isEmpty { return v }
            if let v = details[app.id]?.shortVersion, !v.isEmpty { return v }
            return app.latestVersion
        }()
        return Self.evaluateLocalBuildStatus(
            localProducts: local,
            remoteBuildID: remoteBuildID,
            remoteShortVersion: remoteVersion
        )
    }

    func hasUpdateAvailable(for app: TFBetaApp, build: TFPlatformBuild? = nil) -> Bool {
        if case .outdated = localBuildStatus(for: app, build: build) {
            return true
        }
        return isInstalledBetaOutdated(for: app, build: build)
    }

    func localFallbackProduct(for app: TFBetaApp, build: TFPlatformBuild? = nil) -> TFProducts.Product? {
        if case let .outdated(latestLocal) = localBuildStatus(for: app, build: build) {
            return latestLocal
        }
        return nil
    }

    func rowState(_ app: TFBetaApp) -> TFRowState {
        let remoteBuildID = latestRemoteBuildID(for: app)
        if let state = rows[app.id], state.stage != .idle {
            let activeBuild = activeDownloadBuilds[app.id]
            let isNative = (activeBuild == nil || activeBuild?.isNativeToPhone == true)
            if state.stage != .done {
                return state
            }
            if isNative {
                let stateBuildID = state.buildID
                    ?? state.output?.deletingLastPathComponent().lastPathComponent
                let matchesRemote = remoteBuildID == nil
                    || (stateBuildID != nil && stateBuildID == remoteBuildID)
                if matchesRemote, state.output != nil {
                    return state
                }
            }
        }
        if case let .current(product) = localBuildStatus(for: app) {
            var state = TFRowState()
            state.stage = .done
            state.output = product.ipa
            state.buildID = product.buildID
            return state
        }
        return TFRowState()
    }

    func rowState(_ app: TFBetaApp, build: TFPlatformBuild?) -> TFRowState {
        guard let build else { return rowState(app) }
        if let state = rows[app.id], state.stage != .idle {
            if let active = activeDownloadBuilds[app.id] {
                if active.id == build.id {
                    if state.stage != .done { return state }
                    if state.buildID == nil || state.buildID == build.buildID { return state }
                }
            } else if build.isNativeToPhone {
                let targetBuildID = state.buildID
                    ?? state.output?.deletingLastPathComponent().lastPathComponent
                    ?? latestRemoteBuildID(for: app)
                if let targetBuildID, targetBuildID == build.buildID {
                    return state
                }
            }
        }
        if case let .current(product) = localBuildStatus(for: app, build: build) {
            var state = TFRowState()
            state.stage = .done
            state.output = product.ipa
            state.buildID = product.buildID
            return state
        }
        return TFRowState()
    }

    func productURL(for app: TFBetaApp, buildID: String?) -> URL? {
        guard let buildID, !buildID.isEmpty else { return productURL(for: app) }
        let bundle = products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID
        guard !bundle.isEmpty else { return nil }
        return localProducts(for: bundle).first { $0.buildID == buildID }?.ipa
    }

    func productURL(for app: TFBetaApp) -> URL? {
        switch localBuildStatus(for: app) {
        case let .current(product):
            let bundle = products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID
            if !bundle.isEmpty { remember(appID: app.id, bundle: bundle) }
            return product.ipa
        case let .outdated(latestLocal):
            return latestLocal.ipa
        case .none:
            return nil
        }
    }

    func previousBuildsKey(appID: String, platform: String) -> String {
        "\(appID):\(platform.lowercased())"
    }

    func loadPreviousBuilds(for app: TFBetaApp, build: TFPlatformBuild?, force: Bool = false) async {
        let platform = build?.platform ?? "ios"
        let key = previousBuildsKey(appID: app.id, platform: platform)
        guard let session else {
            previousBuildsError[key] = AppText.text("TestFlight 登录状态已过期，请返回主页重新验证。")
            return
        }
        if !force, previousBuildsCache[key] != nil { return }
        guard !loadingPreviousBuilds.contains(key) else { return }
        loadingPreviousBuilds.insert(key)
        previousBuildsError.removeValue(forKey: key)
        let epoch = accountEpoch
        let isIPadOnly = build?.isIPadOnly ?? false
        let isWatchOnly = build?.isWatchOnly ?? false
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in self.push(line) }
        }
        do {
            let list = try await TFAPI.previousBuilds(
                appID: app.id,
                platform: platform,
                isIPadOnly: isIPadOnly,
                isWatchOnly: isWatchOnly,
                session: session,
                log: append
            )
            guard accountEpoch == epoch else { return }
            previousBuildsCache[key] = list
        } catch {
            guard accountEpoch == epoch else { return }
            let raw = TFLogin.shortDescription(error)
            append("历史版本加载失败：\(raw)")
            if isSessionExpiredError(error) {
                previousBuildsError[key] = AppText.text("TestFlight 登录状态已过期，请返回主页重新验证。")
            } else {
                previousBuildsError[key] = AppText.text("无法加载历史版本，请检查网络后重试。")
            }
        }
        loadingPreviousBuilds.remove(key)
    }

    func start(_ app: TFBetaApp, build targetBuild: TFPlatformBuild? = nil, exactBuildID: Bool = false) {
        guard !(rows[app.id]?.isBusy ?? false) else { return }
        guard let session else {
            rows[app.id] = failed(AppText.text("请先登录后再下载"))
            return
        }
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in self.push(line) }
        }

        let resolvedContext: TFContext
        if let existing = context {
            resolvedContext = existing
        } else if let amdm = session.baseHeaders["X-Apple-AMD-M"], !amdm.isEmpty,
                  let rebuilt = try? TFLogin.restoreContextFromSnapshot(
                    dsid: session.dsid,
                    amdm: amdm,
                    storeFront: session.baseHeaders["X-Apple-Store-Front"],
                    log: append
                  ) {
            context = rebuilt
            resolvedContext = rebuilt
        } else {
            pageState = .sessionExpired
            rows[app.id] = failed(AppText.text("会话已过期，请重新验证后再下载"))
            return
        }

        let handle = TFTransferHandle()
        let token = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        runs[app.id] = handle
        downloadTokens[app.id] = token
        if let targetBuild {
            activeDownloadBuilds[app.id] = targetBuild
        } else {
            activeDownloadBuilds.removeValue(forKey: app.id)
        }
        recentOutcomes.removeValue(forKey: app.id)
        foregroundFallbackAppIDs.remove(app.id)
        transferMetrics[app.id] = TransferMetrics(bytes: 0, sampledAt: startedAt)
        lastProgressPublish[app.id] = 0
        var state = TFRowState()
        state.stage = .resolving
        rows[app.id] = state
        installFailedAppIDs.remove(app.id)
        installNeedsChannelAppIDs.remove(app.id)
        updateTFBackgroundExecution()

        let progress: @Sendable (Int64, Int64) -> Void = { received, total in
            Task { @MainActor in
                guard self.downloadTokens[app.id] == token else { return }
                guard self.rows[app.id]?.stage == .downloading else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if var metric = self.transferMetrics[app.id] {
                    if now - metric.sampledAt >= 0.25 || (total > 0 && received >= total) {
                        metric.record(bytes: received, at: now)
                        self.transferMetrics[app.id] = metric
                    }
                } else {
                    self.transferMetrics[app.id] = TransferMetrics(bytes: received, sampledAt: now)
                }
                let lastPub = self.lastProgressPublish[app.id] ?? 0
                let finished = total > 0 && received >= total
                let existingTotal = self.progressStore.current(for: app.id)?.total ?? 0
                if !finished && now - lastPub < 0.25 && existingTotal > 0 {
                    return
                }
                self.lastProgressPublish[app.id] = now
                self.progressStore.update(appID: app.id, received: received, total: total)
                DownloadActivity.shared.noteProgressTick()
            }
        }

        tasks[app.id] = Task { [weak self] in
            guard let self else { return }
            do {
                var bundle = await MainActor.run { self.details[app.id]?.bundleID ?? app.bundleID }
                if bundle.isEmpty {
                    do {
                        bundle = try await TFAPI.publicBundleID(appID: app.id, log: append)
                    } catch {
                        if Task.isCancelled || handle.isCancelled { throw TFError.cancelled }
                        append("lookup 未命中（" + TFLogin.shortDescription(error) + "），改走账号端点")
                    }
                }
                if bundle.isEmpty {
                    bundle = await TFAPI.resolveBundle(appID: app.id, session: session, log: append)
                }
                if Task.isCancelled || handle.isCancelled { throw TFError.cancelled }
                guard !bundle.isEmpty else {
                    throw TFError.malformed("解析不到 \(app.name) 的 bundleId")
                }
                await MainActor.run {
                    guard self.downloadTokens[app.id] == token else { return }
                    self.mark(app.id, stage: .installing)
                    self.remember(appID: app.id, bundle: bundle)
                }

                let hardware = TFIdentity.hardware20()
                let udid = hardware.map { String(format: "%02x", $0) }.joined()
                let envelope = try TFDownload.envelope(dsid: resolvedContext.dsid, headers: resolvedContext.headers,
                                                       storeCookies: resolvedContext.storeCookies, udid: udid)
                let targetPlatform = targetBuild?.platform ?? "ios"
                let buildID: String
                if exactBuildID, let explicitID = targetBuild?.buildID, !explicitID.isEmpty {
                    buildID = explicitID
                } else if let explicitID = targetBuild?.buildID, !explicitID.isEmpty {
                    buildID = (try? await TFAPI.buildID(appID: app.id, platform: targetPlatform, session: session, log: append)) ?? explicitID
                } else {
                    buildID = try await TFAPI.buildID(appID: app.id, platform: targetPlatform, session: session, log: append)
                }
                let metadata = try await TFAPI.installMetadata(appID: app.id, buildID: buildID,
                                                               session: session, headers: resolvedContext.headers,
                                                               dsid: resolvedContext.dsid, hardware20: hardware,
                                                               storefront: resolvedContext.storefront, log: append)
                if Task.isCancelled || handle.isCancelled { throw TFError.cancelled }
                let refresh: @Sendable () async -> Data? = {
                    try? await TFAPI.installMetadata(appID: app.id, buildID: buildID,
                                                     session: session, headers: resolvedContext.headers,
                                                     dsid: resolvedContext.dsid, hardware20: hardware,
                                                     storefront: resolvedContext.storefront, log: append)
                }
                await MainActor.run {
                    guard self.downloadTokens[app.id] == token else { return }
                    self.transferMetrics[app.id] = TransferMetrics(bytes: 0, sampledAt: ProcessInfo.processInfo.systemUptime)
                    self.lastProgressPublish[app.id] = 0
                    if self.rows[app.id]?.stage != .paused {
                        self.mark(app.id, stage: .downloading)
                    }
                    // Appear in DownloadsView and tab badge only once metadata is ready
                    // and the actual package transfer begins, matching App Store downloads.
                    self.registerActiveDownload(app, bundleOverride: bundle, buildID: buildID)
                    self.syncActiveBadge()
                    self.updateTFBackgroundExecution()
                }
                let report = try await TFDownload.run(
                    bundle: bundle,
                    context: envelope,
                    hardware20: hardware,
                    identity: resolvedContext.headers,
                    metadata: metadata,
                    expect: self.expectation,
                    buildID: buildID,
                    versionLabel: targetBuild?.shortVersion.isEmpty == false ? targetBuild?.shortVersion : app.latestVersion,
                    platform: targetPlatform,
                    handle: handle,
                    progress: progress,
                    stage: { name in
                        Task { @MainActor in
                            guard self.downloadTokens[app.id] == token else { return }
                            if name == "verifying" {
                                self.mark(app.id, stage: .verifying)
                                self.syncActiveBadge()
                                self.updateTFBackgroundExecution()
                            } else if name == "downloading", self.rows[app.id]?.stage == .paused {
                                self.mark(app.id, stage: .downloading)
                                self.syncActiveBadge()
                                self.updateTFBackgroundExecution()
                            }
                        }
                    },
                    onForegroundFallback: {
                        Task { @MainActor in
                            guard self.downloadTokens[app.id] == token else { return }
                            self.foregroundFallbackAppIDs.insert(app.id)
                            self.updateTFBackgroundExecution()
                        }
                    },
                    refresh: refresh,
                    log: append
                )
                let existingDetail = await MainActor.run { self.details[app.id] }
                let productMapSnapshot = await MainActor.run { self.productsCache }
                let updatedDetail: TFAppDetail? = await Task.detached(priority: .utility) {
                    guard var detail = existingDetail else { return nil }
                    if Self.applyLocalDisplayOverrides(to: &detail, app: app, productMap: productMapSnapshot) {
                        TFSessionStore.saveDetail(detail)
                        return detail
                    }
                    return nil
                }.value
                await MainActor.run {
                    guard self.downloadTokens[app.id] == token else { return }
                    self.progressStore.clear(for: app.id)
                    var done = TFRowState()
                    done.stage = .done
                    done.output = report.output
                    done.buildID = buildID
                    done.total = Int64(report.outputBytes)
                    done.received = Int64(report.outputBytes)
                    self.rows[app.id] = done
                    let isNativePlatform = targetBuild?.isNativeToPhone ?? true
                    let key = bundle.lowercased()
                    self.checkedProductBundles.remove(key)
                    self.localProductsByBundle.removeValue(forKey: key)
                    self.productRevision &+= 1
                    if let updatedDetail {
                        self.details[app.id] = updatedDetail
                    }
                    let detail = self.details[app.id]
                    let completedItem = TFProductItem(
                        appID: app.id,
                        bundleID: bundle,
                        buildID: buildID,
                        displayName: detail?.name ?? app.name,
                        shortVersion: targetBuild?.shortVersion.isEmpty == false ? (targetBuild?.shortVersion ?? "") : (detail?.shortVersion ?? app.latestVersion ?? ""),
                        buildVersion: targetBuild?.buildVersion.isEmpty == false ? (targetBuild?.buildVersion ?? "") : (detail?.buildVersion ?? ""),
                        fileURL: report.output,
                        fileSize: Int64(report.outputBytes),
                        modifiedAt: Date(),
                        iconURL: self.iconFiles[app.id],
                        iconColors: self.iconColors[app.id] ?? detail?.iconAsset?.colors,
                        platform: targetPlatform
                    )
                    self.recentOutcomes[app.id] = TerminalOutcome(
                        name: completedItem.displayName,
                        completed: true,
                        bytes: Int64(report.outputBytes),
                        fileURL: report.output,
                        at: Date()
                    )
                    self.foregroundFallbackAppIDs.remove(app.id)
                    TFProductIndex.shared.registerCompleted(completedItem)
                    if isNativePlatform {
                        let autoTarget = DownloadManager.ExternalAutoInstallTarget(
                            id: UUID(),
                            job: completedItem.makeInstallJob(),
                            fileURL: report.output,
                            iconURL: completedItem.iconURL,
                            isTestFlight: true,
                            onInstalled: nil,
                            onCleanupAfterInstall: {
                                Task { @MainActor in
                                    await TFProductIndex.shared.deleteAsync(completedItem)
                                    FairPlayPresentation.shared.markFilesChanged()
                                }
                            }
                        )
                        AppContainer.shared.downloads.enqueueExternalAutoInstall(autoTarget)
                    }
                    if !isNativePlatform || !AppContainer.shared.downloads.isExternalSilentInstallPending(fileURL: report.output) {
                        AppContainer.shared.downloads.notifyDownloadCompleted(
                            name: completedItem.displayName,
                            version: completedItem.shortVersion
                        )
                    }
                    self.activeDownloads.removeAll { $0.id == app.id }
                    self.transferMetrics.removeValue(forKey: app.id)
                    self.lastProgressPublish.removeValue(forKey: app.id)
                    self.syncActiveBadge()
                    self.updateTFBackgroundExecution()
                    FairPlayPresentation.shared.markFilesChanged()
                    UX.success()
                    self.append("完成：\(report.output.lastPathComponent) \(report.outputBytes) B，成员 \(report.finalMembers)，加密 \(report.encryptedImages)")
                }
            } catch {
                let isCancelled: Bool = {
                    if case TFError.cancelled = error { return true }
                    if error is CancellationError || (error as NSError).code == NSURLErrorCancelled || handle.isCancelled { return true }
                    return false
                }()
                var probedRegionInfo: (currentCountry: String, regions: TFRegionAvailability)?
                if !isCancelled {
                    let rawErr = TFLogin.shortDescription(error)
                    let isRegionCandidate404 = rawErr.contains("[404 ") || rawErr.contains("不可用或不存在") || rawErr.lowercased().contains("not available")
                    if isRegionCandidate404,
                       let currentCountry = StoreService.country(forStorefront: resolvedContext.storefront)?.uppercased(),
                       !currentCountry.isEmpty {
                        let regions = await TFAPI.availableRegions(appID: app.id, currentCountry: currentCountry, log: append)
                        if regions.isRestricted(for: currentCountry) {
                            probedRegionInfo = (currentCountry, regions)
                        }
                    }
                }
                await MainActor.run {
                    guard self.downloadTokens[app.id] == token else { return }
                    self.foregroundFallbackAppIDs.remove(app.id)
                    self.transferMetrics.removeValue(forKey: app.id)
                    self.lastProgressPublish.removeValue(forKey: app.id)
                    if isCancelled {
                        self.cleanupTemps(appID: app.id)
                        self.rows[app.id] = TFRowState()
                        self.activeDownloadBuilds.removeValue(forKey: app.id)
                        self.activeDownloads.removeAll { $0.id == app.id }
                        self.append("已取消：\(app.name)")
                    } else {
                        self.cleanupTemps(appID: app.id)
                        if self.isSessionExpiredError(error) {
                            self.pageState = .sessionExpired
                        }
                        var resolvedMsg: String?
                        if let probedRegionInfo {
                            let shareCode = self.details[app.id]?.shareURL.flatMap { TFInviteLink.extractCode(from: $0) }
                            let info = RegionRestrictionInfo(
                                appID: app.id,
                                currentCountry: probedRegionInfo.currentCountry,
                                availableCountries: probedRegionInfo.regions.availableCountries,
                                inviteCode: shareCode
                            )
                            self.regionRestrictions[app.id] = info
                            resolvedMsg = AppText.text("当前 \(info.currentCountry) 账号不支持（仅限 \(info.regionsLabel)）")
                        }
                        let msg = resolvedMsg ?? self.message(for: error)
                        let displayName = self.details[app.id]?.name ?? app.name
                        self.recentOutcomes[app.id] = TerminalOutcome(
                            name: displayName,
                            completed: false,
                            bytes: 0,
                            fileURL: nil,
                            at: Date()
                        )
                        self.rows[app.id] = self.failed(msg)
                        if self.activeDownloads.contains(where: { $0.id == app.id }) {
                            self.registerActiveDownload(app)
                        }
                        AppContainer.shared.downloads.notifyExternalDownloadFailed(name: displayName, message: msg)
                        UX.warning()
                        self.append("失败：\(msg)")
                    }
                    self.syncActiveBadge()
                    self.updateTFBackgroundExecution()
                }
            }
            await MainActor.run {
                if self.downloadTokens[app.id] == token {
                    self.runs[app.id] = nil
                    self.tasks[app.id] = nil
                    self.downloadTokens[app.id] = nil
                }
            }
        }
    }

    func pause(_ app: TFBetaApp) {
        guard let handle = runs[app.id], var state = rows[app.id],
              state.stage == .resolving || state.stage == .installing || state.stage == .downloading else { return }
        handle.pause()
        if let live = progressStore.current(for: app.id) {
            state.received = live.received
            if live.total > 0 { state.total = live.total }
        }
        state.stage = .paused
        rows[app.id] = state
        transferMetrics.removeValue(forKey: app.id)
        lastProgressPublish.removeValue(forKey: app.id)
        syncActiveBadge()
        updateTFBackgroundExecution()
        append("已暂停：\(app.name)")
    }

    func resume(_ app: TFBetaApp) {
        guard let handle = runs[app.id], var state = rows[app.id], state.stage == .paused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        transferMetrics[app.id] = TransferMetrics(bytes: state.received, sampledAt: now)
        lastProgressPublish[app.id] = 0
        progressStore.update(appID: app.id, received: state.received, total: state.total)
        state.stage = (state.total > 0 || state.received > 0) ? .downloading : .installing
        rows[app.id] = state
        handle.resume()
        syncActiveBadge()
        updateTFBackgroundExecution()
        append("已继续：\(app.name)")
    }

    func pauseAllDownloads() {
        for item in activeDownloads {
            pause(item.app)
        }
    }

    func resumeAllDownloads() {
        for item in activeDownloads {
            resume(item.app)
        }
    }

    func cancel(_ app: TFBetaApp) {
        downloadTokens[app.id] = nil
        runs[app.id]?.cancel()
        tasks[app.id]?.cancel()
        runs[app.id] = nil
        tasks[app.id] = nil
        foregroundFallbackAppIDs.remove(app.id)
        recentOutcomes.removeValue(forKey: app.id)
        transferMetrics.removeValue(forKey: app.id)
        lastProgressPublish.removeValue(forKey: app.id)
        progressStore.clear(for: app.id)
        activeDownloads.removeAll { $0.id == app.id }
        cleanupTemps(appID: app.id)
        rows[app.id] = TFRowState()
        activeDownloadBuilds.removeValue(forKey: app.id)
        syncActiveBadge()
        updateTFBackgroundExecution()
        append("已取消：\(app.name)")
    }

    func dismissFailedDownload(_ appID: String) {
        activeDownloads.removeAll { $0.id == appID }
        recentOutcomes.removeValue(forKey: appID)
        transferMetrics.removeValue(forKey: appID)
        lastProgressPublish.removeValue(forKey: appID)
        progressStore.clear(for: appID)
        if rows[appID]?.stage == .failed {
            rows[appID] = TFRowState()
        }
        syncActiveBadge()
        updateTFBackgroundExecution()
    }

    func metrics(for appID: String) -> TransferMetrics? {
        transferMetrics[appID]
    }

    private func registerActiveDownload(_ app: TFBetaApp, bundleOverride: String? = nil, buildID: String? = nil) {
        let detail = details[app.id]
        let name = detail?.name ?? app.name
        let activeBuild = activeDownloadBuilds[app.id]
        let version: String = {
            if let activeBuild, !activeBuild.versionSummary.isEmpty {
                let full = "v\(activeBuild.versionSummary)"
                return full.count <= 10 ? full : (activeBuild.shortVersion.isEmpty ? full : "v\(activeBuild.shortVersion)")
            }
            if let detail, !detail.versionSummary.isEmpty {
                let full = "v\(detail.versionSummary)"
                return full.count <= 10 ? full : (detail.shortVersion.isEmpty ? full : "v\(detail.shortVersion)")
            }
            if let latest = app.latestVersion, !latest.isEmpty {
                return "v\(latest)"
            }
            return ""
        }()
        let bundle = (bundleOverride?.isEmpty == false ? bundleOverride : nil)
            ?? (detail?.bundleID.isEmpty == false ? detail?.bundleID : nil)
            ?? products[app.id]
            ?? app.bundleID
        let existingIndex = activeDownloads.firstIndex { $0.id == app.id }
        let startedAt = existingIndex.map { activeDownloads[$0].startedAt } ?? Date()
        let entry = TFActiveDownloadItem(
            app: app,
            displayName: name,
            versionLabel: version,
            bundleID: bundle,
            iconURL: iconFiles[app.id],
            iconColors: iconColors[app.id] ?? detail?.iconAsset?.colors,
            startedAt: startedAt,
            platform: activeBuild?.platform,
            buildID: buildID ?? activeBuild?.buildID
        )
        if let idx = existingIndex {
            activeDownloads[idx] = entry
        } else {
            activeDownloads.insert(entry, at: 0)
        }
    }

    private func syncActiveBadge() {
        let count = activeDownloads.filter { item in
            let stage = rows[item.id]?.stage ?? .idle
            return stage == .downloading || stage == .verifying
        }.count
        TFTransferBadge.shared.update(count)
    }

    func cancelAllDownloads() {
        downloadTokens.removeAll()
        for (appID, handle) in runs {
            handle.cancel()
            cleanupTemps(appID: appID)
        }
        for (_, t) in tasks { t.cancel() }
        runs.removeAll()
        tasks.removeAll()
        foregroundFallbackAppIDs.removeAll()
        recentOutcomes.removeAll()
        transferMetrics.removeAll()
        lastProgressPublish.removeAll()
        activeDownloads.removeAll()
        syncActiveBadge()
        updateTFBackgroundExecution()
    }

    func deleteLocalProduct(_ app: TFBetaApp) {
        if let url = productURL(for: app) {
            try? FileManager.default.removeItem(at: url)
        }
        let bundle = products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID
        if !bundle.isEmpty {
            for product in TFProducts.all(bundle: bundle) {
                try? FileManager.default.removeItem(at: product.ipa)
                try? FileManager.default.removeItem(at: product.directory)
            }
            let key = bundle.lowercased()
            localProductsByBundle.removeValue(forKey: key)
            checkedProductBundles.remove(key)
            productRevision &+= 1
        }
        cleanupTemps(appID: app.id)
        rows[app.id] = TFRowState()
        installedAppIDs.remove(app.id)
        installNotes[app.id] = nil
        installFailedAppIDs.remove(app.id)
        installNeedsChannelAppIDs.remove(app.id)
        TFProductIndex.shared.refresh()
        FairPlayPresentation.shared.markFilesChanged()
        append("已删除本地产物：\(app.name)")
    }

    struct StopTestingSummary {
        let succeeded: Int
        let failed: Int
        let firstError: String?
    }

    /// Stops testing one or more TestFlight apps on the active session, updating both
    /// in-memory lists and cached catalog immediately as each app succeeds.
    func stopTesting(apps targets: [TFBetaApp]) async -> StopTestingSummary {
        guard !targets.isEmpty else { return StopTestingSummary(succeeded: 0, failed: 0, firstError: nil) }
        guard let currentSession = session else {
            return StopTestingSummary(succeeded: 0, failed: targets.count, firstError: AppText.text("当前未登录 TestFlight，请先登录后重试。"))
        }
        let expectedEpoch = accountEpoch
        let isBatch = targets.count > 1
        if isBatch { bulkStopProgress = (0, targets.count) }
        defer {
            if isBatch { bulkStopProgress = nil }
            for item in targets { stoppingTestAppIDs.remove(item.id) }
        }

        var succeeded = 0
        var failed = 0
        var firstError: String?
        let log: @Sendable (String) -> Void = { [weak self] line in
            TFLog.append(line)
            Task { @MainActor [weak self] in self?.push(line) }
        }

        for (idx, target) in targets.enumerated() {
            if Task.isCancelled || accountEpoch != expectedEpoch { break }
            stoppingTestAppIDs.insert(target.id)
            do {
                try await TFAPI.stopTesting(appID: target.id, session: currentSession, log: log)
                guard accountEpoch == expectedEpoch else { break }
                succeeded += 1
                self.apps.removeAll { $0.id == target.id }
                self.details.removeValue(forKey: target.id)
                self.previousBuildsCache.removeValue(forKey: target.id)
                self.previousBuildsError.removeValue(forKey: target.id)
                self.rows.removeValue(forKey: target.id)
                TFSessionStore.saveCatalog(self.apps, dsid: currentSession.dsid)
            } catch {
                failed += 1
                if firstError == nil {
                    firstError = Self.friendlyStopTestingError(error)
                }
                append("退出测试失败（\(target.name)）：\(error.localizedDescription)")
                if case TFError.http(let status, _, _) = error, status == 401 {
                    // Session expired: abort remaining items instead of spamming 401s.
                    failed += max(0, targets.count - idx - 1)
                    break
                }
            }
            stoppingTestAppIDs.remove(target.id)
            if isBatch {
                bulkStopProgress = (idx + 1, targets.count)
                if idx + 1 < targets.count {
                    try? await compatSleep(milliseconds: Double(250))
                }
            }
        }
        return StopTestingSummary(succeeded: succeeded, failed: failed, firstError: firstError)
    }

    private static func friendlyStopTestingError(_ error: Error) -> String {
        if case TFError.http(let status, _, let body) = error {
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let messages = obj["messages"] as? [[String: Any]],
               let first = messages.first?["message"] as? String {
                let clean = first.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
            if status == 401 {
                return AppText.text("TestFlight 会话已过期，请刷新后重试。")
            }
            return AppText.text("退出测试失败（HTTP \(status)）")
        }
        return error.localizedDescription
    }

    /// Called by `TFProductIndex` when a TestFlight IPA is deleted from DownloadsView or PackagesView,
    /// immediately re-evaluating the corresponding TestFlight row/detail state without cancelling active downloads.
    func didDeleteProduct(appID: String, bundleID: String) {
        var matchedIDs: Set<String> = [appID]
        let lowerBundle = bundleID.lowercased()
        localProductsByBundle.removeValue(forKey: lowerBundle)
        checkedProductBundles.remove(lowerBundle)
        for app in apps {
            let b = (products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID).lowercased()
            if b == lowerBundle { matchedIDs.insert(app.id) }
        }
        for (id, b) in products where b.lowercased() == lowerBundle {
            matchedIDs.insert(id)
        }
        let remainingProducts = TFProducts.all(bundle: bundleID)
        if !remainingProducts.isEmpty {
            localProductsByBundle[lowerBundle] = remainingProducts
            checkedProductBundles.insert(lowerBundle)
        } else {
            for id in matchedIDs {
                if rows[id]?.isBusy != true && rows[id]?.stage != .paused {
                    rows[id] = TFRowState()
                }
                installedAppIDs.remove(id)
                installNotes[id] = nil
                installFailedAppIDs.remove(id)
                installNeedsChannelAppIDs.remove(id)
            }
        }
        productRevision &+= 1
    }

    /// Install through the single coordinator entry; `source: .testFlight` is display only.
    /// Note: `.save` share presentation is handled via SwiftUI `ShareSheet` inside `TFInstallSheet`.
    func install(_ app: TFBetaApp, method: InstallMethod, installation: InstallationService?) {
        guard let package = productURL(for: app) else { return }
        let bundle = products[app.id] ?? details[app.id]?.bundleID ?? app.bundleID
        guard !bundle.isEmpty else { return }
        let epoch = accountEpoch
        let append: @Sendable (String) -> Void = { line in
            TFLog.append(line)
            Task { @MainActor in
                if self.accountEpoch == epoch { self.push(line) }
            }
        }
        if method == .save {
            InstallCoordinator.shared.preferredMethod = .save
            installNotes[app.id] = AppText.text("已保存，可直接分享")
            append("install: save -> share")
            return
        }

        installingAppIDs.insert(app.id)
        installFailedAppIDs.remove(app.id)
        installNeedsChannelAppIDs.remove(app.id)
        installNotes[app.id] = AppText.text("准备安装…")

        Task { [weak self] in
            do {
                let outcome = try await InstallCoordinator.shared.accept(
                    package: package, bundleID: bundle, source: .testFlight,
                    method: method, installation: installation,
                    progress: { note in
                        Task { @MainActor in
                            guard let self, self.accountEpoch == epoch else { return }
                            self.installNotes[app.id] = note
                        }
                    })
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    self.installingAppIDs.remove(app.id)
                    if outcome.installed {
                        self.installNotes[app.id] = nil
                        UX.success()
                        self.refreshInstalledTestFlightSilently(force: true)
                    } else {
                        self.installNotes[app.id] = AppText.text("安装未完成")
                    }
                    append("install: " + method.rawValue + " -> " + (outcome.installed ? "ok" : "skipped"))
                }
            } catch {
                let installError = error as? InstallFailure
                let text = installError?.message ?? TFLogin.shortDescription(error)
                let needsChannel = installError?.needsNativeChannel ?? false
                await MainActor.run {
                    guard let self, self.accountEpoch == epoch else { return }
                    self.installingAppIDs.remove(app.id)
                    self.installFailedAppIDs.insert(app.id)
                    if needsChannel { self.installNeedsChannelAppIDs.insert(app.id) }
                    self.installNotes[app.id] = text
                    UX.warning()
                    append("install: " + method.rawValue + " failed: " + text)
                }
            }
        }
    }

    // MARK: - Helpers

    func transportFacts() -> [String] {
        var facts: [String] = []
        if let probe {
            facts.append("gsa.apple.com · " + (probe.status.map(String.init) ?? AppText.text("无响应"))
                         + " · " + (probe.bytes > 0 ? "\(probe.bytes) B" : "0 B"))
        }
        facts.append("testflight.apple.com · " + AppText.text("未取到响应"))
        return facts
    }

    private func mark(_ appID: String, stage: TFRowState.Stage) {
        var state = rows[appID] ?? TFRowState()
        state.stage = stage
        rows[appID] = state
    }

    private func failed(_ text: String) -> TFRowState {
        var state = TFRowState()
        state.stage = .failed
        state.message = text
        return state
    }

    /// Clean user-facing download errors only; raw technical details stay in `TFLog`.
    private func message(for error: Error) -> String {
        switch error {
        case TFError.cancelled: return AppText.text("已取消")
        case TFError.networkLost: return AppText.text("网络中断，请稍后重试")
        default: break
        }
        let text = TFLogin.shortDescription(error)
        TFLog.append("row-error: " + text)
        if text.contains("没有可用的 ") && text.contains(" build") {
            return AppText.text("此版本暂不支持当前设备")
        }
        if text.contains("解析不到") && text.contains("bundleId") {
            return AppText.text("该测试版本暂不可用，可能已被开发者移除")
        }
        if text.contains("[404 ") || text.contains("不可用或不存在") {
            return AppText.text("该测试版本已不可用或已从 TestFlight 移除")
        }
        if text.contains("install HTTP") || text.contains("元数据形态") {
            return AppText.text("该测试版本暂不可用，请稍后重试")
        }
        if text.contains("validate") || text.contains("成员数") || text.contains("校验")
            || text.contains("下载长度") || text.contains("bundle 与请求") || text.contains("加密 Mach-O") {
            return AppText.text("安装包校验失败，已自动清理")
        }
        if text.contains("-1005") || text.contains("网络连接已中断") || text.contains("timed out") {
            return AppText.text("网络中断，请稍后重试")
        }
        if text.contains("[401 ") || text.contains("[403 ") {
            return AppText.text("会话已过期，请重新验证")
        }
        return AppText.text("下载暂时失败，请重试")
    }

    func cleanupTemps(appID: String) {
        guard let bundle = products[appID] else { return }
        guard let root = TFDownload.directoryURL(bundle: bundle) else { return }
        let manager = FileManager.default
        try? manager.removeItem(at: root.appendingPathComponent(".work", isDirectory: true))
        for suffix in ["-transport.bin", "-base.ipa", "-applezip.ipa"] {
            try? manager.removeItem(at: root.appendingPathComponent(bundle + suffix))
        }
        if let subdirs = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in subdirs {
                try? manager.removeItem(at: dir.appendingPathComponent(".work", isDirectory: true))
            }
        }
    }

    func invalidateProductCache() {
        localProductsByBundle.removeAll(keepingCapacity: true)
        checkedProductBundles.removeAll(keepingCapacity: true)
    }

    func localProducts(for bundle: String) -> [TFProducts.Product] {
        let key = bundle.lowercased()
        if checkedProductBundles.contains(key) {
            return localProductsByBundle[key] ?? []
        }
        return []
    }

    func matchingLocalProducts(bundle: String, platform: String) -> [TFProducts.Product] {
        let target = platform.lowercased()
        return localProducts(for: bundle).filter { product in
            guard let recorded = product.platform?.lowercased(), !recorded.isEmpty else {
                return target == "ios"
            }
            return recorded == target
        }
    }

    func productURL(appID: String, bundle: String) -> URL? {
        matchingLocalProducts(bundle: bundle, platform: "ios").first?.ipa
    }

    private var products: [String: String] {
        get { productsCache }
        set {
            guard productsCache != newValue else { return }
            productsCache = newValue
            UserDefaults.standard.set(newValue, forKey: "tf.products")
        }
    }

    private func remember(appID: String, bundle: String) {
        guard productsCache[appID] != bundle else { return }
        var map = productsCache
        map[appID] = bundle
        products = map
    }

    func loadProducts() {
        let epoch = accountEpoch
        let currentApps = apps
        let currentDetails = details
        let currentProducts = productsCache
        productsScanTask?.cancel()
        productsScanTask = Task { [weak self] in
            let scanned = await Task.detached(priority: .utility) { () -> ([String: [TFProducts.Product]], Set<String>, [(TFBetaApp, String)]) in
                _ = TFProducts.migrateFlatLayout()
                var byBundle: [String: [TFProducts.Product]] = [:]
                var checked = Set<String>()
                var pairs: [(TFBetaApp, String)] = []
                for app in currentApps {
                    if Task.isCancelled { break }
                    let bundle = currentProducts[app.id] ?? currentDetails[app.id]?.bundleID ?? app.bundleID
                    guard !bundle.isEmpty else { continue }
                    pairs.append((app, bundle))
                    let key = bundle.lowercased()
                    if checked.insert(key).inserted {
                        byBundle[key] = TFProducts.all(bundle: bundle)
                    }
                }
                return (byBundle, checked, pairs)
            }.value
            guard !Task.isCancelled, let self, self.accountEpoch == epoch else { return }
            let previousMap = self.localProductsByBundle
            self.localProductsByBundle = scanned.0
            self.checkedProductBundles = scanned.1

            var nextProductsMap = self.productsCache
            var nextRows = self.rows
            var rowsChanged = false
            var nextInstalled = self.installedAppIDs
            var installedChanged = false
            var nextInstallNotes = self.installNotes
            var notesChanged = false
            var downloadedCount = 0

            for (app, bundle) in scanned.2 {
                switch self.localBuildStatus(for: app) {
                case .current:
                    nextProductsMap[app.id] = bundle
                    downloadedCount += 1
                case .outdated:
                    nextProductsMap[app.id] = bundle
                    if nextRows[app.id]?.stage == .done {
                        nextRows[app.id] = TFRowState()
                        rowsChanged = true
                    }
                case .none:
                    if nextRows[app.id]?.stage == .done {
                        nextRows[app.id] = TFRowState()
                        rowsChanged = true
                        if nextInstalled.remove(app.id) != nil { installedChanged = true }
                        if nextInstallNotes.removeValue(forKey: app.id) != nil { notesChanged = true }
                    }
                }
            }

            if nextProductsMap != self.productsCache { self.products = nextProductsMap }
            if rowsChanged { self.rows = nextRows }
            if installedChanged { self.installedAppIDs = nextInstalled }
            if notesChanged { self.installNotes = nextInstallNotes }

            let productPathsChanged = previousMap.keys != scanned.0.keys || previousMap.contains { key, oldList in
                oldList.map(\.ipa) != scanned.0[key]?.map(\.ipa)
            }
            if productPathsChanged || rowsChanged || previousMap.isEmpty {
                self.productRevision &+= 1
            }
            TFProductIndex.shared.refresh()
            if downloadedCount > 0 { self.append("已下载：\(downloadedCount) 个最新产物") }
        }
    }

    private func append(_ line: String) {
        TFLog.append(line)
        push(line)
    }

    private func push(_ line: String) {
        logStore.push(line)
    }
}

/// Route-pushed wrapper for `TFAccountSheet` so `TestFlightHomeView` never mixes
/// value-based `NavigationStack(path:)` with `.navigationDestination(isPresented:)` on iOS 16
/// and retains navigation state across Duo fold/unfold & iPad Split View resizes.
struct TestFlightAccountRouteView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @ObservedObject private var model = TFHomeModel.shared
    @State private var pendingSwitchTarget: SwitchTarget?

    private enum SwitchTarget: Equatable {
        case account(TFAccountIdentity)
        case custom
    }

    private var accountStore: TFAccountStore { TFAccountStore(apple: apple) }

    private var selectedAppleAccount: AppleAccount? {
        accountStore.account(for: model.email)
    }

    var body: some View {
        TFAccountSheet(
            model: model,
            accountStore: accountStore,
            selectedAppleAccount: selectedAppleAccount,
            onSelectAccount: { identity in
                if model.hasActiveDownloads {
                    pendingSwitchTarget = .account(identity)
                } else {
                    applySwitch(.account(identity))
                }
            },
            onSelectCustomAccount: {
                if model.hasActiveDownloads {
                    pendingSwitchTarget = .custom
                } else {
                    applySwitch(.custom)
                }
            },
            onOpenLogin: {
                store.accountNav.push(.login)
            },
            onOpenInstallSettings: {
                store.accountNav.push(.installation)
            }
        )
        .actionConfirmation(
            isPresented: Binding(get: { pendingSwitchTarget != nil }, set: { if !$0 { pendingSwitchTarget = nil } }),
            title: "有正在进行的 TestFlight 下载",
            message: "切换账号会取消当前下载进度，确定要切换吗？",
            confirmTitle: "仍要切换"
        ) {
            if let target = pendingSwitchTarget {
                pendingSwitchTarget = nil
                applySwitch(target)
            }
        }
    }

    private func applySwitch(_ target: SwitchTarget) {
        switch target {
        case let .account(identity):
            let account = accountStore.account(for: identity.email)
            model.switchToAccount(
                email: identity.email,
                password: account?.password ?? "",
                storeAccountDsid: account?.dsid ?? ""
            )
        case .custom:
            model.switchToAccount(email: "", password: "", storeAccountDsid: "", custom: true)
        }
        UX.feedback()
    }
}

private struct ConditionalCatalogSearchable: ViewModifier {
    let active: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if active {
            content.searchable(text: $text, prompt: "搜索")
        } else {
            content
        }
    }
}

private struct TFTermsAcceptanceSheet: View {
    @ObservedObject var model: TFHomeModel
    let onAccepted: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatStack {
            Group {
                if model.isLoadingTerms {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在加载新版条款…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let text = model.termsContentText, !text.isEmpty {
                    ScrollView {
                        Text(verbatim: text)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .padding(20)
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("Apple 已更新 TestFlight 服务条款")
                            .font(.headline)
                        if let err = model.termsError, !err.isEmpty {
                            Text(verbatim: err)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        } else {
                            Text("点击下方「同意条款」即表示同意 Apple 最新版 TestFlight 条款与条件。")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("TestFlight 服务条款")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") { dismiss() }
                        .disabled(model.isAcceptingTerms)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await model.acceptPendingTerms() {
                                onAccepted()
                            }
                        }
                    } label: {
                        if model.isAcceptingTerms {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("同意条款")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(model.isAcceptingTerms)
                }
            }
        }
    }
}

#endif
