import SwiftUI
import UniformTypeIdentifiers

/// App Store-style account page: profile header, accounts, settings.
struct AccountsView: View {
    @EnvironmentObject private var store: ToolStore

    var body: some View {
        AccountsListContent(store: store)
            .overlay { AccountRemovingOverlay(store: store) }
    }
}

/// Isolated from `ToolStore`'s broad `@Published` updates (owned list, search, settings)
/// so switching accounts or background syncing never forces the entire `List` to rebuild.
private struct AccountsListContent: View {
    private enum ActiveSheet: Identifiable {
        case photoPicker(String)
        case filePicker(String)
        case redeemGiftCard(AppleAccount)
        var id: String {
            switch self {
            case .photoPicker(let id): return "photo:\(id)"
            case .filePicker(let id): return "file:\(id)"
            case .redeemGiftCard(let account): return "redeem:\(account.id)"
            }
        }
    }

    private struct PendingAvatarCrop: Identifiable {
        let id = UUID()
        let accountID: String
        let image: UIImage
        let hasTransparency: Bool
    }

    let store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @ObservedObject private var avatarStore = AccountAvatarStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var deleting: AppleAccount?
    @State private var signingOut = false
    @State private var headerAway = false
    @State private var activeSheet: ActiveSheet?
    @State private var croppingAvatar: PendingAvatarCrop?
    @State private var loadingAvatarImage = false
    @State private var avatarLoadGeneration = 0
    @State private var avatarLoadTask: Task<Void, Never>?
    private struct StatusCheckAlertContent {
        let title: String
        let message: String
        var reauthenticateID: String? = nil
    }

    @State private var checkingAccountID: String?
    @State private var checkingAllAccounts = false
    @State private var balanceCheckProgress: (done: Int, total: Int)?
    @State private var balanceCheckTask: Task<Void, Never>?
    @State private var statusCheckAlert: StatusCheckAlertContent?
    @State private var editingNoteAccount: AppleAccount?
    @State private var noteDraft = ""
    @State private var nameOrder: AccountNameOrder
    @State private var privacyMode: Bool
    @AppStorage("accounts.listExpanded") private var accountsExpanded = false

    init(store: ToolStore) {
        self.store = store
        _nameOrder = State(initialValue: store.settings.accountNameOrder)
        _privacyMode = State(initialValue: store.settings.privacyMode)
    }

    private var otherAccounts: [AppleAccount] {
        guard let activeID = apple.activeID else { return apple.accounts }
        return apple.accounts.filter { $0.id != activeID }
    }

    private var avatarStyleBinding: Binding<AccountAvatarStyle> {
        Binding(
            get: { avatarStore.defaultStyle },
            set: { newStyle in
                if avatarStore.defaultStyle != newStyle {
                    avatarStore.defaultStyle = newStyle
                }
                if store.settings.accountAvatarStyle != newStyle {
                    store.settings.accountAvatarStyle = newStyle
                }
            }
        )
    }

    private var nameOrderBinding: Binding<AccountNameOrder> {
        Binding(
            get: { nameOrder },
            set: { newOrder in
                nameOrder = newOrder
                if store.settings.accountNameOrder != newOrder {
                    store.settings.accountNameOrder = newOrder
                }
            }
        )
    }

    var body: some View {
        List {
            Section {
                PageHeader(title: "账号")
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
            if let error = apple.accountStorageError { Section { InlineIssue(message: error) } }
            if let progress = balanceCheckProgress {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在检查账号余额（\(progress.done)/\(progress.total)）…")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("取消") {
                            UX.feedback()
                            balanceCheckTask?.cancel()
                            balanceCheckTask = nil
                        }
                        .font(.footnote.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                }
                .transition(.opacity)
            }
            Section {
                if let account = apple.active {
                    let hasOthers = !otherAccounts.isEmpty
                    HStack(spacing: 14) {
                        // Keep `AccountAvatar` outside `Menu`'s label with `isEnabled = true` so
                        // `.revealDelete`'s disabled state never dims/masks the avatar while swiping.
                        ZStack {
                            AccountAvatar(account: account, size: 60, nameOrder: nameOrder)
                                .environment(\.isEnabled, true)
                            Menu {
                                accountCustomizationMenu(for: account)
                            } label: {
                                Circle()
                                    .fill(Color.clear)
                                    .frame(width: 60, height: 60)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("账号菜单：检查余额、自定义头像与姓名顺序")
                            .accessibilityIdentifier("account.avatar-menu")
                        }
                        .frame(width: 60, height: 60)
                        .microHintPopover(
                            id: .accountsRowGestures,
                            message: "点按头像或长按账号可查余额、加备注、换头像，左滑移除",
                            symbol: "person.crop.circle",
                            arrowEdge: .top,
                            when: apple.active != nil
                        )

                        if hasOthers {
                            Button {
                                UX.feedback()
                                withAnimation(UX.Motion.layout(reduceMotion)) {
                                    accountsExpanded.toggle()
                                }
                            } label: {
                                ActiveAccountHeaderDetails(account: account, nameOrder: nameOrder,
                                                           privacyMode: privacyMode,
                                                           isChecking: checkingAccountID == account.id)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(AccountRowButtonStyle())
                            .accessibilityIdentifier("account." + account.id)
                            .accessibilityHint(AppText.text("当前下载账号，点按展开或收起其他账号，侧滑移除"))
                        } else {
                            ActiveAccountHeaderDetails(account: account, nameOrder: nameOrder,
                                                       privacyMode: privacyMode,
                                                       isChecking: checkingAccountID == account.id)
                                .environment(\.isEnabled, true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("account." + account.id)
                                .accessibilityHint(AppText.text("当前下载账号，侧滑移除"))
                        }
                    }
                    .padding(.vertical, 6)
                    .revealDelete(id: "account." + account.id, enabled: true,
                                  grouping: .first,
                                  separatorInset: 74, title: "移除") {
                        MicroHintStore.shared.complete(.accountsRowGestures)
                        deleting = account
                    }
                    .compatContextMenu {
                        accountCustomizationMenu(for: account)
                    } preview: {
                        AccountContextPreview(account: account, nameOrder: nameOrder, privacyMode: privacyMode, isActive: true)
                    }

                    if hasOthers {
                        let reauthCount = otherAccounts.filter(\.needsReauthentication).count
                        Button {
                            UX.feedback()
                            withAnimation(UX.Motion.layout(reduceMotion)) {
                                accountsExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Label("切换其他账号", systemImage: "person.2")
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                if reauthCount > 0 {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 7, height: 7)
                                        .accessibilityHidden(true)
                                }
                                Text("\(otherAccounts.count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                DisclosureChevron(rotated: accountsExpanded)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AccountRowButtonStyle())
                        .accessibilityIdentifier("accounts.toggle-others")
                        .accessibilityValue(accountsExpanded ? AppText.text("已展开") : AppText.text("已收起"))

                        if accountsExpanded {
                            ForEach(otherAccounts) { account in
                                accountListRow(account, isFirst: false)
                            }
                        }
                    }

                    CompatNavigationLink(value: AccountRoute.login) { Label("添加账号", systemImage: "plus") }
                } else {
                    CompatNavigationLink(value: AccountRoute.login) {
                        HStack(spacing: 14) {
                            AccountAvatar(account: nil, size: 60)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("登录 Apple 账号").font(.title3.weight(.semibold))
                                Text("同步已购项目并下载你拥有许可的应用").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 6)
                    }
                }
            }
            if apple.active == nil && !apple.accounts.isEmpty {
                Section {
                    if apple.accounts.count > 3 {
                        Button {
                            UX.feedback()
                            withAnimation(UX.Motion.layout(reduceMotion)) {
                                accountsExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Label("已保存的账号", systemImage: "person.2")
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Text("\(apple.accounts.count)")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                DisclosureChevron(rotated: accountsExpanded)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(AccountRowButtonStyle())
                        .accessibilityIdentifier("accounts.toggle-others")
                    }
                    if apple.accounts.count <= 3 || accountsExpanded {
                        ForEach(apple.accounts) { account in
                            accountListRow(account, isFirst: account.id == apple.accounts.first?.id)
                                .microHintPopover(
                                    id: .accountsRowGestures,
                                    message: "点按可切换或重新登录账号，长按可加备注或换头像，左滑移除",
                                    symbol: "hand.tap",
                                    arrowEdge: .top,
                                    when: account.id == apple.accounts.first?.id
                                )
                        }
                    }
                    CompatNavigationLink(value: AccountRoute.login) { Label("添加账号", systemImage: "plus") }
                } header: { Text("账号") }
            }
            Section {
                if InstalledAppsView.isSupported {
                    CompatNavigationLink(value: AccountRoute.installedApps) { Label("本机应用", systemImage: "iphone") }
                        .accessibilityIdentifier("accounts.installed-apps")
                    CompatNavigationLink(value: AccountRoute.wifiTransfer) { Label("Wi‑Fi 传输", systemImage: "laptopcomputer.and.arrow.down") }
                        .accessibilityIdentifier("account.wifi-transfer")
                }
                CompatNavigationLink(value: AccountRoute.testFlight) { Label("TestFlight", systemImage: "airplane") }
                    .accessibilityIdentifier("account.testflight")
                CompatNavigationLink(value: AccountRoute.settings(.root)) {
                    AccountSettingsRow(chrome: store.chrome)
                }
                .accessibilityIdentifier("accounts.settings")
            }
            if apple.active != nil {
                Section {
                    Button("退出登录", role: .destructive) { signingOut = true }
                        .frame(maxWidth: .infinity)
                        .actionConfirmation(isPresented: $signingOut, title: "退出当前账号？", message: "账号仍会保留，可随时切换回来。", confirmTitle: "退出登录") {
                            apple.select(nil)
                        }
                }
            }
        }
        .animation(UX.motion(reduceMotion), value: apple.accounts.map(\.id))
        .onReceive(store.$settings.map(\.accountNameOrder).removeDuplicates()) { updated in
            if nameOrder != updated { nameOrder = updated }
        }
        .onReceive(store.$settings.map(\.privacyMode).removeDuplicates()) { updated in
            if privacyMode != updated { privacyMode = updated }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .photoPicker(let accountID):
                PhotoLibraryImagePicker { provider in
                    if activeSheet?.id == sheet.id { activeSheet = nil }
                    guard let provider else { return }
                    preparePickedPhoto(provider, for: accountID)
                }
                .ignoresSafeArea()
            case .filePicker(let accountID):
                DocumentImportPicker(contentTypes: [.image]) { urls in
                    if activeSheet?.id == sheet.id { activeSheet = nil }
                    guard let picked = urls.first else { return }
                    preparePickedAvatarFile(picked, for: accountID)
                }
                .ignoresSafeArea()
            case .redeemGiftCard(let targetAccount):
                GiftCardRedeemSheet(
                    account: targetAccount,
                    nameOrder: nameOrder,
                    privacyMode: privacyMode,
                    useCache: store.settings.useSignerCache,
                    onReauthenticate: { accountID in
                        activeSheet = nil
                        store.accountNav.push(.reauthenticate(accountID))
                    }
                )
            }
        }
        .fullScreenCover(item: $croppingAvatar) { pending in
            AvatarCropView(
                image: pending.image,
                hasTransparency: pending.hasTransparency,
                onCancel: {
                    if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                },
                onConfirm: { cropRect in
                    do {
                        try await avatarStore.saveCropped(image: pending.image, cropRect: cropRect, for: pending.accountID)
                        UX.success()
                        if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                        store.infoMessage = AppText.text("已更新账号头像")
                    } catch {
                        if croppingAvatar?.id == pending.id { croppingAvatar = nil }
                        await presentDeferredError(error.localizedDescription)
                    }
                }
            )
            .ignoresSafeArea()
        }
        .overlay {
            if loadingAvatarImage {
                BlockingHUD(title: "正在加载图片…") { cancelAvatarLoad() }
            }
        }
        .onDisappear {
            cancelAvatarLoad()
            balanceCheckTask?.cancel()
            balanceCheckTask = nil
        }
        .animation(UX.Motion.layout(reduceMotion), value: balanceCheckProgress?.done)
        .toolPage().rootTabBar("账号", headerScrolledAway: headerAway)
        .actionConfirmation(isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), title: "移除账号？", message: removalMessage, confirmTitle: "移除账号") {
            guard let id = deleting?.id else { return }
            Task {
                do { try await store.deleteAccount(id); UX.success(); store.infoMessage = AppText.text("已移除账号") } catch { store.errorMessage = error.localizedDescription }
            }
            deleting = nil
        }
        .alert(statusCheckAlert?.title ?? AppText.text("账号状态"),
               isPresented: Binding(get: { statusCheckAlert != nil }, set: { if !$0 { statusCheckAlert = nil } })) {
            if let reauthID = statusCheckAlert?.reauthenticateID {
                Button("重新登录") {
                    UX.tapLight()
                    statusCheckAlert = nil
                    store.accountNav.push(.reauthenticate(reauthID))
                }
            }
            Button("知道了", role: .cancel) { statusCheckAlert = nil }
        } message: {
            if let alert = statusCheckAlert {
                Text(verbatim: alert.message)
            }
        }
        .alert("设置账号备注",
               isPresented: Binding(get: { editingNoteAccount != nil }, set: { if !$0 { editingNoteAccount = nil } })) {
            TextField("例如：美区主号 / TF 专用", text: $noteDraft)
            Button("取消", role: .cancel) { editingNoteAccount = nil }
            Button("保存") {
                if let target = editingNoteAccount {
                    let cleaned = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    apple.setNote(cleaned, for: target.id)
                    UX.success()
                    store.infoMessage = cleaned.isEmpty
                        ? AppText.text("已清除账号备注")
                        : AppText.text("已更新账号备注")
                }
                editingNoteAccount = nil
            }
        } message: {
            if let target = editingNoteAccount {
                Text("为 \(PrivacyMask.email(target.id, enabled: privacyMode)) 添加自定义备注，留空可清除。")
            }
        }
    }

    @ViewBuilder
    private func accountListRow(_ account: AppleAccount, isFirst: Bool) -> some View {
        let isActive = !account.needsReauthentication && account.id == apple.activeID
        Button {
            if account.needsReauthentication {
                store.accountNav.push(.reauthenticate(account.id))
                UX.feedback()
            } else {
                guard apple.activeID != account.id else { return }
                apple.select(account.id)
                UX.feedback()
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatar(account: account, size: 36, nameOrder: nameOrder)
                VStack(alignment: .leading, spacing: 2) {
                    let rawDisplayName = account.displayName(order: nameOrder)
                    let displayName = PrivacyMask.displayName(rawDisplayName, enabled: privacyMode)
                    let textLimit = dynamicTypeSize.isAccessibilitySize ? 2 : 1
                    HStack(spacing: 6) {
                        Text(displayName)
                            .foregroundStyle(.primary)
                            .lineLimit(textLimit)
                            .layoutPriority(1)
                        if let note = account.trimmedNote {
                            Text(verbatim: note)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                    }
                    if rawDisplayName.caseInsensitiveCompare(account.id) != .orderedSame {
                        Text(verbatim: PrivacyMask.email(account.id, enabled: privacyMode))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(textLimit)
                    }
                    if let country = StoreService.country(forStorefront: account.storeFront) {
                        let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !credit.isEmpty {
                            let shownCredit = PrivacyMask.balance(credit, enabled: privacyMode)
                            Text("商店地区：\(country) · 余额：\(shownCredit)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(textLimit)
                        } else {
                            Text("商店地区：\(country)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(textLimit)
                        }
                    }
                }
                Spacer(minLength: 8)
                if checkingAccountID == account.id {
                    ProgressView().controlSize(.small)
                } else if account.needsReauthentication {
                    TagBadge(text: "重新登录", tint: .orange)
                    DisclosureChevron()
                } else if isActive {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityLabel("当前账号")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(AccountRowButtonStyle())
        .accessibilityHint(account.needsReauthentication
                           ? AppText.text("点按输入密码重新登录此账号")
                           : (isActive ? AppText.text("当前下载账号") : AppText.text("切换到此账号")))
        .accessibilityIdentifier("account." + account.id)
        .revealDelete(id: "account." + account.id, enabled: true,
                      grouping: isFirst ? .first : .middle,
                      // Text starts after the 20pt margin, 36pt avatar and 12pt gap.
                      separatorInset: 68, title: "移除") { deleting = account }
        .compatContextMenu {
            accountCustomizationMenu(for: account)
        } preview: {
            AccountContextPreview(account: account, nameOrder: nameOrder, privacyMode: privacyMode, isActive: isActive)
        }
    }

    @ViewBuilder
    private func accountCustomizationMenu(for account: AppleAccount) -> some View {
        Button {
            UX.tapLight()
            noteDraft = account.trimmedNote ?? ""
            editingNoteAccount = account
        } label: {
            Label(account.trimmedNote == nil ? "设置备注" : "编辑备注", systemImage: "note.text")
        }
        Divider()
        if !account.needsReauthentication {
            Button {
                checkStatusAndBalance(for: account)
            } label: {
                Label("检查状态与余额", systemImage: "checkmark.shield")
            }
            .disabled(checkingAccountID != nil || checkingAllAccounts)
            Button {
                UX.tapLight()
                MicroHintStore.shared.complete(.accountsRowGestures)
                activeSheet = .redeemGiftCard(account)
            } label: {
                Label("兑换礼品卡或代码", systemImage: "giftcard")
            }
            .disabled(checkingAccountID != nil || checkingAllAccounts)
            if apple.accounts.filter({ !$0.needsReauthentication }).count > 1 {
                Button {
                    checkAllAccountBalances()
                } label: {
                    Label("检查全部账号余额", systemImage: "arrow.clockwise")
                }
                .disabled(checkingAccountID != nil || checkingAllAccounts)
            }
            Button {
                UX.tapLight()
                store.accountNav.push(.reauthenticate(account.id))
            } label: {
                Label("重新验证登录", systemImage: "person.badge.key")
            }
            Divider()
        }
        Button {
            activeSheet = .photoPicker(account.id)
        } label: {
            Label("从相册选择头像", systemImage: "photo.on.rectangle")
        }
        Button {
            activeSheet = .filePicker(account.id)
        } label: {
            Label("从文件选择头像", systemImage: "folder")
        }
        if avatarStore.hasCustomAvatar(for: account.id) {
            Button(role: .destructive) {
                avatarStore.remove(for: account.id)
                UX.feedback()
                store.infoMessage = AppText.text("已移除自定义头像")
            } label: {
                Label("移除自定义头像", systemImage: "trash")
            }
        }
        Divider()
        Menu {
            Picker("默认头像样式", selection: avatarStyleBinding) {
                ForEach(AccountAvatarStyle.allCases) { option in
                    Text(verbatim: option.title).tag(option)
                }
            }
        } label: {
            Label("默认头像样式", systemImage: "globe")
        }
        Menu {
            Picker("账号姓名顺序", selection: nameOrderBinding) {
                ForEach(AccountNameOrder.allCases) { option in
                    Text(verbatim: option.title).tag(option)
                }
            }
        } label: {
            Label("姓名显示顺序", systemImage: "textformat")
        }
    }

    private func checkStatusAndBalance(for account: AppleAccount) {
        guard checkingAccountID == nil, !checkingAllAccounts else { return }
        MicroHintStore.shared.complete(.accountsRowGestures)
        checkingAccountID = account.id
        UX.feedback()
        Task {
            defer {
                if checkingAccountID == account.id { checkingAccountID = nil }
            }
            do {
                let result = try await apple.checkAccountStatus(account, useCache: store.settings.useSignerCache)
                UX.success()
                await ModalPresentationGate.waitUntilDismissed()
                statusCheckAlert = StatusCheckAlertContent(
                    title: AppText.text("账号状态"),
                    message: statusAlertMessage(for: result)
                )
            } catch AppleLoginError.verificationRequired {
                await presentDeferredError(AppText.text("Apple 要求对此账号进行双重认证，请先切换到此账号或重新登录验证。"))
            } catch AppleAuthError.reauthenticationRequired {
                UX.warning()
                await ModalPresentationGate.waitUntilDismissed()
                statusCheckAlert = StatusCheckAlertContent(
                    title: AppText.text("需要重新登录"),
                    message: AppText.text("登录状态已失效，请重新输入密码登录。"),
                    reauthenticateID: account.id
                )
            } catch is CancellationError {
            } catch {
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    private func checkAllAccountBalances() {
        guard checkingAccountID == nil, !checkingAllAccounts else { return }
        MicroHintStore.shared.complete(.accountsRowGestures)
        var targets: [AppleAccount] = []
        if let active = apple.active, !active.needsReauthentication {
            targets.append(active)
        }
        targets.append(contentsOf: otherAccounts.filter { !$0.needsReauthentication })
        guard !targets.isEmpty else { return }

        checkingAllAccounts = true
        balanceCheckProgress = (0, targets.count)
        UX.feedback()
        balanceCheckTask?.cancel()
        balanceCheckTask = Task {
            defer {
                checkingAccountID = nil
                checkingAllAccounts = false
                balanceCheckProgress = nil
                balanceCheckTask = nil
            }
            var lines: [String] = []
            for (index, target) in targets.enumerated() {
                if Task.isCancelled { return }
                checkingAccountID = target.id
                balanceCheckProgress = (index + 1, targets.count)
                let label = PrivacyMask.displayName(target.displayName(order: nameOrder), enabled: privacyMode)
                do {
                    let result = try await apple.checkAccountStatus(target, useCache: store.settings.useSignerCache)
                    let regionPrefix = result.storeCountry.map { "[\($0)] " } ?? ""
                    let balanceLabel: String
                    switch result.balance {
                    case .amount(let formatted):
                        balanceLabel = PrivacyMask.balance(formatted, enabled: privacyMode)
                    case .none:
                        balanceLabel = AppText.text("暂无余额")
                    case .unavailable:
                        balanceLabel = AppText.text("暂不可用")
                    }
                    lines.append("\(regionPrefix)\(label)：\(balanceLabel)")
                } catch AppleLoginError.verificationRequired {
                    lines.append("\(label)：\(AppText.text("需双重认证"))")
                } catch AppleAuthError.reauthenticationRequired {
                    lines.append("\(label)：\(AppText.text("需重新登录"))")
                } catch is CancellationError {
                    return
                } catch {
                    lines.append("\(label)：\(AppText.text("检查失败"))")
                }
                if index + 1 < targets.count {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            guard !Task.isCancelled, !lines.isEmpty else { return }
            UX.success()
            await ModalPresentationGate.waitUntilDismissed()
            statusCheckAlert = StatusCheckAlertContent(
                title: AppText.text("全部账号余额"),
                message: lines.joined(separator: "\n")
            )
        }
    }

    private func statusAlertMessage(for result: AppleService.AccountStatusCheckResult) -> String {
        var lines: [String] = []
        lines.append(PrivacyMask.email(result.accountID, enabled: privacyMode))
        lines.append(AppText.text("状态：正常"))
        if let country = result.storeCountry {
            lines.append(AppText.text("商店地区：\(country)"))
        }
        switch result.balance {
        case .amount(let formatted):
            let shown = PrivacyMask.balance(formatted, enabled: privacyMode)
            lines.append(AppText.text("账户余额：\(shown)"))
        case .none:
            lines.append(AppText.text("账户余额：暂无余额"))
        case .unavailable:
            lines.append(AppText.text("账户余额：暂不可用"))
        }
        return lines.joined(separator: "\n")
    }

    private func cancelAvatarLoad() {
        avatarLoadGeneration &+= 1
        avatarLoadTask?.cancel()
        avatarLoadTask = nil
        loadingAvatarImage = false
    }

    private func presentDeferredError(_ message: String) async {
        await ModalPresentationGate.waitUntilDismissed()
        guard !Task.isCancelled else { return }
        store.errorMessage = message
    }

    private func preparePickedPhoto(_ provider: NSItemProvider, for accountID: String) {
        avatarLoadTask?.cancel()
        avatarLoadGeneration &+= 1
        let generation = avatarLoadGeneration
        loadingAvatarImage = true
        let tooLarge = ToolError.message(AppText.text("图片文件过大，请选择 25 MB 以内的图片"))
        let unreadable = ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        avatarLoadTask = Task {
            defer {
                if avatarLoadGeneration == generation {
                    loadingAvatarImage = false
                    avatarLoadTask = nil
                }
            }
            do {
                let data = try await PhotoLibraryImagePicker.loadImageData(
                    from: provider,
                    maxBytes: AccountAvatarStore.maxImportBytes,
                    tooLargeError: tooLarge,
                    unreadableError: unreadable
                )
                try Task.checkCancellation()
                let preview = try await Task.detached(priority: .userInitiated) {
                    try AccountAvatarStore.prepareCropPreview(from: data)
                }.value
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                croppingAvatar = PendingAvatarCrop(
                    accountID: accountID,
                    image: preview.image,
                    hasTransparency: preview.hasTransparency
                )
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    private func preparePickedAvatarFile(_ url: URL, for accountID: String) {
        avatarLoadTask?.cancel()
        avatarLoadGeneration &+= 1
        let generation = avatarLoadGeneration
        loadingAvatarImage = true
        let tooLarge = ToolError.message(AppText.text("图片文件过大，请选择 25 MB 以内的图片"))
        avatarLoadTask = Task {
            defer {
                if avatarLoadGeneration == generation {
                    loadingAvatarImage = false
                    avatarLoadTask = nil
                }
            }
            do {
                let preview = try await Task.detached(priority: .userInitiated) {
                    let data = try DocumentImportReader.readData(
                        from: url,
                        maxBytes: AccountAvatarStore.maxImportBytes,
                        tooLargeError: tooLarge
                    )
                    return try AccountAvatarStore.prepareCropPreview(from: data)
                }.value
                await ModalPresentationGate.waitUntilDismissed()
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                croppingAvatar = PendingAvatarCrop(
                    accountID: accountID,
                    image: preview.image,
                    hasTransparency: preview.hasTransparency
                )
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, avatarLoadGeneration == generation else { return }
                await presentDeferredError(error.localizedDescription)
            }
        }
    }

    /// The account ID, then what removing it means for this device.
    private var removalMessage: LocalizedStringKey {
        let id = PrivacyMask.email(deleting?.id ?? "", enabled: privacyMode)
        return deleting?.id == apple.activeID
            ? "\(id)\n这是当前下载账号，移除后将退出登录。\n已下载的安装包会保留。"
            : "\(id)\n已下载的安装包会保留。"
    }
}

/// Dedicated long-press context menu preview card so UIKit lifts a clean,
/// uniformly rounded surface matching the inset-grouped list row width
/// instead of shrinking or flashing the `.revealDelete` backing & separator.
private struct AccountContextPreview: View {
    let account: AppleAccount
    let nameOrder: AccountNameOrder
    let privacyMode: Bool
    let isActive: Bool

    private static var preferredCardWidth: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let sceneWidth = scenes
            .first(where: { $0.activationState == .foregroundActive })?
            .coordinateSpace.bounds.width
            ?? scenes.first?.coordinateSpace.bounds.width
            ?? 390
        // Match the inset-grouped card width on iPhone/Slide Over (~width - 36pt)
        // while keeping a natural max width on iPad.
        return min(max(sceneWidth - 36, 260), 420)
    }

    var body: some View {
        let rawDisplayName = account.displayName(order: nameOrder)
        let displayName = PrivacyMask.displayName(rawDisplayName, enabled: privacyMode)
        let country = StoreService.country(forStorefront: account.storeFront)
        let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: isActive ? 14 : 12) {
            AccountAvatar(account: account, size: isActive ? 60 : 44, nameOrder: nameOrder)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(isActive ? .title3.weight(.semibold) : .headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if let note = account.trimmedNote {
                        Text(verbatim: note)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    if isActive {
                        TagBadge(text: "当前账号", tint: UX.tint, flexibleWidth: true)
                    }
                }
                if rawDisplayName.caseInsensitiveCompare(account.id) != .orderedSame {
                    Text(verbatim: PrivacyMask.email(account.id, enabled: privacyMode))
                        .font(isActive ? .subheadline : .footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let country {
                    if !credit.isEmpty {
                        let shownCredit = PrivacyMask.balance(credit, enabled: privacyMode)
                        Text("商店地区：\(country) · 余额：\(shownCredit)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("商店地区：\(country)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, isActive ? 20 : 18)
        .padding(.vertical, isActive ? 16 : 14)
        .frame(width: Self.preferredCardWidth, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(.secondarySystemGroupedBackground))
    }
}

private struct ActiveAccountHeaderDetails: View {
    let account: AppleAccount
    let nameOrder: AccountNameOrder
    let privacyMode: Bool
    var isChecking: Bool = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let rawDisplayName = account.displayName(order: nameOrder)
        let displayName = PrivacyMask.displayName(rawDisplayName, enabled: privacyMode)
        let textLimit = dynamicTypeSize.isAccessibilitySize ? 2 : 1
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.title3.weight(.semibold))
                        .lineLimit(textLimit)
                        .layoutPriority(1)
                    if let note = account.trimmedNote {
                        Text(verbatim: note)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
                if rawDisplayName.caseInsensitiveCompare(account.id) != .orderedSame {
                    Text(verbatim: PrivacyMask.email(account.id, enabled: privacyMode))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(textLimit)
                }
                if let country = StoreService.country(forStorefront: account.storeFront) {
                    let credit = (account.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !credit.isEmpty {
                        let shownCredit = PrivacyMask.balance(credit, enabled: privacyMode)
                        Text("商店地区：\(country) · 余额：\(shownCredit)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(textLimit)
                    } else {
                        Text("商店地区：\(country)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(textLimit)
                    }
                }
            }
            if isChecking {
                Spacer(minLength: 4)
                ProgressView().controlSize(.small)
            }
        }
    }
}

/// Keeps the row avatar and text crisp on tap instead of dimming the whole row,
/// preventing the circular avatar from flashing during account switches.
private struct AccountRowButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.revealSuppressesPress) private var suppressesPress
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .environment(\.isEnabled, enabled || suppressesPress)
            .opacity(enabled || suppressesPress ? 1 : 0.4)
            .scaleEffect(pressed && !reduceMotion ? 0.988 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: pressed ? 0.08 : 0.16), value: pressed)
    }
}

private struct AccountSettingsRow: View {
    @ObservedObject var chrome: AppChromeState

    var body: some View {
        HStack {
            Label("设置", systemImage: "gearshape")
            if let update = chrome.appUpdate {
                Spacer()
                Text("可更新 v\(update.version)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(UX.onAccent)
                    .background(UX.tint, in: Capsule())
            }
        }
    }
}

private struct AccountRemovingOverlay: View {
    @ObservedObject var store: ToolStore

    var body: some View {
        if store.accountRemoving != nil {
            BlockingHUD(title: "正在移除账号…")
        }
    }
}

/// Step 2 of Apple sign-in: a dedicated two-factor page with six digit boxes.
/// Submits automatically once six digits are entered.
struct VerificationStep: View {
    let account: String
    @Binding var code: String
    let busy: Bool
    let issue: String?
    var submitTitle = AppText.text("验证")
    /// False while iPadn is still asking Apple to send a code.
    var sent = true
    /// True once verification succeeded and the sheet is dismissing; prevents
    /// re-focusing the code field (and bouncing the keyboard) during dismissal.
    var dismissPending = false
    /// Asks Apple to send a new code; nil hides the button.
    var resend: (() -> Void)? = nil
    let submit: () -> Void
    var changeAccount: (() -> Void)? = nil
    @State private var showingHelp = false
    @State private var resendAvailableAt = Date().addingTimeInterval(30)
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "lock.shield.fill").font(.system(size: 56)).foregroundStyle(.tint)
                .padding(.top, 12).accessibilityHidden(true)
            Text("双重认证").font(.title.weight(.bold))
            Text(sent ? "如“\(account)”的账号和密码正确，受信任设备会收到登录请求；在设备上点按「允许」后请输入显示的 6 位验证码。若未收到提示，请核对账号密码或在系统设置中手动获取验证码。"
                 : "正在请求 Apple 向“\(account)”的受信任设备发送验证码…")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VerificationCodeField(code: $code, disabled: busy || dismissPending || !sent) { _ in submit() }
                .padding(.vertical, 6)
            if busy {
                HStack(spacing: 8) { ProgressView(); Text("正在验证…").font(.subheadline).foregroundStyle(.secondary) }
            } else if let issue {
                Text(issue).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: submit) { Text(submitTitle).frame(maxWidth: .infinity) }
                .buttonStyle(PrimaryButtonStyle(isLoading: busy))
                .disabled(busy || code.count != 6)
                .accessibilityIdentifier("apple.verification.submit")
            if let resend {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let wait = Int(resendAvailableAt.timeIntervalSince(context.date).rounded(.up))
                    Button(wait > 0 ? "重新发送验证码（\(wait) 秒）" : "重新发送验证码") {
                        resendAvailableAt = Date().addingTimeInterval(30)
                        resend()
                    }
                    .font(.subheadline.monospacedDigit())
                    .frame(minHeight: 44)
                    .disabled(busy || !sent || wait > 0)
                    .accessibilityIdentifier("apple.verification.resend")
                }
            }
            Button("没有收到验证码？") { showingHelp = true }
                .font(.subheadline)
                .frame(minHeight: 44)
            if let changeAccount {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                            .accessibilityHidden(true)
                        Text("未收到验证码？Apple 不会在此前提示密码错误，请确认该账号的邮箱拼写与密码无误。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("修改账号或密码", action: changeAccount)
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .disabled(busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.control, style: .continuous))
            }
        }
        .alert("获取验证码", isPresented: $showingHelp) {
            Button("知道了", role: .cancel) { }
        } message: {
            Text("验证码只会发到登录了这个 Apple 账户的 iPhone、iPad 或 Mac，不会发短信。\n1. 请先确认账号邮箱与密码无误（Apple 防枚举机制不会在验证前提示密码错误）。\n2. 在受信任设备上出现「Apple 账户登录请求」时点按「允许」。\n3. 没有出现时，可以在那台设备的「设置 › [你的姓名] › 登录与安全 › 获取验证码」中获取，同样可以用来验证。\n4. 仍然没有收到，点按「重新发送验证码」。频繁请求时 Apple 可能会暂时不发送，请稍候再试。\n\n获取免费应用时也需要验证，是因为 Apple 账户要求免费下载输入密码。可以在登录了该账户的设备上打开「设置 › 媒体与购买项目 › 密码设置」，关闭「免费下载」的「需要密码」（使用面容 ID 购买时没有这个选项）。")
        }
    }
}

/// Step 1 of Apple sign-in, App Store style.
struct LoginView: View {
    let initialAccountID: String?
    let onSignedIn: (() -> Void)?
    init(initialAccountID: String? = nil, onSignedIn: (() -> Void)? = nil) {
        self.initialAccountID = initialAccountID
        self.onSignedIn = onSignedIn
        _email = State(initialValue: initialAccountID ?? "")
    }
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var showPassword = false
    @State private var code = ""
    @State private var busy = false
    @State private var verifying = false
    @State private var dismissPending = false
    @State private var failure: String?
    @State private var loginTask: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case email, password }
    private var canSubmit: Bool {
        !busy && !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && (!verifying || code.count == 6)
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                if verifying {
                    VerificationStep(account: email.trimmingCharacters(in: .whitespacesAndNewlines), code: $code,
                                     busy: busy, issue: failure, submitTitle: AppText.text("验证并登录"),
                                     dismissPending: dismissPending, resend: resendCode, submit: submit,
                                     changeAccount: { verifying = false; code = ""; failure = nil; focus = .password })
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                } else {
                    credentials.transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .animation(.compatibleSnappy, value: verifying)
            .frame(maxWidth: 460).padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .compatInteractiveKeyboardDismissal()
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                if busy {
                    Button("取消") { loginTask?.cancel() }
                }
            }
        }
        .onDisappear { loginTask?.cancel() }
    }

    private var credentials: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "person.crop.circle.fill").font(.system(size: 56)).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(initialAccountID == nil ? "登录 Apple 账号" : "重新登录").font(.title.weight(.bold))
                Text(initialAccountID == nil ? "用于同步已购项目和下载你拥有许可的应用。"
                     : "当前登录已失效，请输入此账号现在使用的密码。")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }.padding(.top, 12)
            VStack(spacing: 0) {
                TextField("邮箱或电话号码", text: $email)
                    .textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focus, equals: .email).submitLabel(.next).onSubmit { focus = .password }
                    .padding(.horizontal, 16).frame(minHeight: 50)
                Divider().padding(.leading, 16)
                HStack(spacing: 8) {
                    Group {
                        if showPassword {
                            TextField("密码", text: $password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("密码", text: $password)
                        }
                    }
                    .textContentType(.password)
                    .focused($focus, equals: .password).submitLabel(.go)
                    .onSubmit { if canSubmit { submit() } }
                    Button {
                        UX.tapSoft()
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showPassword ? AppText.text("隐藏密码") : AppText.text("显示密码"))
                }
                .padding(.leading, 16).padding(.trailing, 4).frame(minHeight: 50)
            }
            .disabled(busy)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.control, style: .continuous))
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle.fill").font(.footnote).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button(action: submit) {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(UX.onAccent) }
                    Text(busy ? "正在登录…" : "继续")
                }.frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryButtonStyle(isLoading: busy)).disabled(!canSubmit)
            Label("你的账号信息仅保存在这台设备上。", systemImage: "lock.fill")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .onAppear { if email.isEmpty { focus = .email } else if password.isEmpty { focus = .password } }
    }

    /// Signing in again without a code makes Apple send a new one.
    private func resendCode() {
        guard !busy else { return }
        busy = true; failure = nil; code = ""
        loginTask = Task {
            defer { busy = false; loginTask = nil }
            do {
                try await apple.login(email: email, password: password, code: "", useCache: store.settings.useSignerCache)
                // Signed in without a code this time.
                dismissPending = true; showPassword = false; password = ""; UX.success(); onSignedIn?(); dismiss()
            } catch AppleLoginError.verificationRequired {
                failure = nil
            } catch is CancellationError {
            } catch { failure = error.localizedDescription }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        focus = nil; busy = true; failure = nil
        loginTask = Task {
            defer { busy = false; loginTask = nil }
            do {
                try await apple.login(email: email, password: password, code: verifying ? code : "", useCache: store.settings.useSignerCache)
                dismissPending = true; showPassword = false; password = ""; code = ""; UX.success(); onSignedIn?(); dismiss()
            } catch AppleLoginError.verificationRequired {
                verifying = true; code = ""
            } catch is CancellationError {
                failure = AppText.text("登录已取消，可以重新尝试。")
            } catch {
                failure = error.localizedDescription
                code = ""
            }
        }
    }
}

/// Re-verification of the current account (no password), same two-factor page.
struct ExistingAccountVerificationView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    @Environment(\.dismiss) private var dismiss
    let accountID: String
    let codeAlreadySent: Bool
    let onVerified: () -> Void
    @State private var code = ""
    @State private var busy = false
    @State private var dismissPending = false
    @State private var issue: String?
    @State private var sent: Bool

    init(
        accountID: String,
        codeAlreadySent: Bool = false,
        initialIssue: String? = nil,
        onVerified: @escaping () -> Void
    ) {
        self.accountID = accountID
        self.codeAlreadySent = codeAlreadySent
        self.onVerified = onVerified
        _sent = State(initialValue: codeAlreadySent)
        _issue = State(initialValue: initialIssue)
    }

    var body: some View {
        CompatStack {
            ScrollView {
                VerificationStep(account: accountID, code: $code, busy: busy, issue: issue,
                                 submitTitle: AppText.text("验证并继续"), sent: sent,
                                 dismissPending: dismissPending, resend: requestCode, submit: verify)
                    .frame(maxWidth: 460).padding(24).frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismissPending = true; dismiss() }.disabled(busy) }
            }
            .task {
                if !codeAlreadySent { requestCode() }
            }
        }
    }

    /// Makes Apple send the code this page asks for. If Apple signs in without
    /// one, the action that needed verification simply continues.
    private func requestCode() {
        guard !busy else { return }
        busy = true; issue = nil; sent = false
        Task {
            defer { busy = false }
            do {
                if try await apple.requestVerificationCode(expectedID: accountID, useCache: store.settings.useSignerCache) {
                    sent = true
                } else if store.hasRecentSilentVerification(for: accountID) {
                    // Signed in, yet the store still wants verification: only a code helps.
                    store.clearRecentSilentVerification(for: accountID)
                    sent = true
                    issue = AppText.text("Apple 仍要求验证此账号。请在登录了该账户的设备上打开「设置 › [你的姓名] › 登录与安全 › 获取验证码」，输入显示的验证码。")
                } else {
                    store.recordSilentVerification(for: accountID)
                    dismissPending = true
                    UX.success(); onVerified(); dismiss()
                }
            } catch is CancellationError {
                issue = AppText.text("请求已取消，可以点按「重新发送验证码」"); sent = true
            } catch {
                issue = error.localizedDescription; sent = true
            }
        }
    }

    private func verify() {
        guard !busy, code.count == 6 else { return }
        busy = true; issue = nil
        Task {
            defer { busy = false }
            do {
                try await apple.verifyCurrentAccount(code: code, expectedID: accountID, useCache: store.settings.useSignerCache)
                dismissPending = true
                code = ""; UX.success()
                onVerified()
                dismiss()
            } catch is CancellationError {
                issue = AppText.text("验证已取消，请重试")
            } catch {
                issue = error.localizedDescription
                code = ""
            }
        }
    }
}

/// Redeems an App Store gift card or promo code directly into a chosen account
/// without switching the device's system Apple ID.
private struct GiftCardRedeemSheet: View {
    let account: AppleAccount
    let nameOrder: AccountNameOrder
    let privacyMode: Bool
    let useCache: Bool
    var onReauthenticate: (String) -> Void

    @EnvironmentObject private var apple: AppleService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var codeInput = ""
    @State private var submitting = false
    @State private var result: AppleService.GiftCardRedeemResult?
    @State private var errorMessage: String?
    @State private var requiresOfficialAppStore = false
    @State private var needsReauth = false
    @FocusState private var codeFocused: Bool

    private var liveAccount: AppleAccount {
        apple.accounts.first(where: { $0.id == account.id }) ?? account
    }

    private var normalizedCode: String {
        AppleService.normalizeGiftCardCode(codeInput)
    }

    private var canSubmit: Bool {
        !submitting && normalizedCode.count >= 8 && normalizedCode.count <= 32
            && normalizedCode.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private var officialRedeemURL: URL? {
        if normalizedCode.isEmpty {
            return URL(string: "https://apps.apple.com/redeem")
        }
        var comps = URLComponents(string: "https://apps.apple.com/redeem")
        comps?.queryItems = [URLQueryItem(name: "code", value: normalizedCode)]
        return comps?.url
    }

    var body: some View {
        CompatStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        AccountAvatar(account: liveAccount, size: 42, nameOrder: nameOrder)
                        VStack(alignment: .leading, spacing: 2) {
                            let rawName = liveAccount.displayName(order: nameOrder)
                            Text(verbatim: PrivacyMask.displayName(rawName, enabled: privacyMode))
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                            Text(verbatim: PrivacyMask.email(liveAccount.id, enabled: privacyMode))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let country = StoreService.country(forStorefront: liveAccount.storeFront) {
                                let credit = (liveAccount.creditDisplay ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                if !credit.isEmpty {
                                    Text("商店地区：\(country) · 余额：\(PrivacyMask.balance(credit, enabled: privacyMode))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text("商店地区：\(country)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("目标账号")
                } footer: {
                    Text("礼品卡或代码将直接兑换到该账号，无需在系统设置中切换 Apple ID；兑换码须与账号商店地区一致。")
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("输入 16 位礼品卡或兑换码", text: $codeInput)
                            .font(.body.monospaced())
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .focused($codeFocused)
                            .disabled(submitting)
                            .accessibilityIdentifier("redeem.code-input")
                            .onSubmit {
                                if canSubmit { submit() }
                            }
                        if !codeInput.isEmpty && !submitting {
                            Button {
                                UX.tapLight()
                                codeInput = ""
                                errorMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("清除")
                        } else if !submitting {
                            Button {
                                UX.tapLight()
                                if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !pasted.isEmpty {
                                    codeInput = AppleService.normalizeGiftCardCode(pasted)
                                    errorMessage = nil
                                }
                            } label: {
                                Text("粘贴")
                            }
                            .buttonStyle(.borderless)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .tint(UX.tint)
                            .accessibilityIdentifier("redeem.paste")
                        }
                    }

                    Button {
                        submit()
                    } label: {
                        Text(submitting ? "正在兑换…" : "立即兑换")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle(isLoading: submitting))
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("redeem.submit")
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                } header: {
                    Text("礼品卡或兑换码")
                }

                if let result {
                    Section {
                        Label("兑换成功", systemImage: "checkmark.seal.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.Semantic.positiveText)
                        if !result.message.isEmpty {
                            Text(verbatim: result.message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if let credit = result.creditDisplay, !credit.isEmpty {
                            LabeledContent("当前余额") {
                                Text(verbatim: PrivacyMask.balance(credit, enabled: privacyMode))
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                            }
                        }
                        Button("继续兑换下一张") {
                            UX.tapLight()
                            self.result = nil
                            self.errorMessage = nil
                            self.codeInput = ""
                            self.codeFocused = true
                        }
                    } header: {
                        Text("兑换结果")
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(UX.Semantic.warningText)
                        if needsReauth {
                            Button {
                                UX.tapLight()
                                onReauthenticate(liveAccount.id)
                            } label: {
                                Label("重新验证登录", systemImage: "person.badge.key")
                            }
                        }
                        if requiresOfficialAppStore, let url = officialRedeemURL {
                            Button {
                                UX.tapLight()
                                openURL(url)
                            } label: {
                                Label("在系统 App Store 中完成兑换", systemImage: "arrow.up.forward.app")
                            }
                        }
                    }
                }

                if let url = officialRedeemURL, !requiresOfficialAppStore {
                    Section {
                        Button {
                            UX.tapLight()
                            openURL(url)
                        } label: {
                            Label("在系统 App Store 中兑换", systemImage: "arrow.up.forward.app")
                        }
                    } footer: {
                        Text("如遇地区实名验证、新账号首次补全账单地址或风控拦截，可改用系统 App Store 页面完成兑换。")
                    }
                }
            }
            .navigationTitle("兑换礼品卡")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(submitting)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    codeFocused = true
                }
            }
        }
        .compatibleFormSheetSizing()
    }

    private func submit() {
        guard canSubmit else { return }
        codeFocused = false
        submitting = true
        errorMessage = nil
        requiresOfficialAppStore = false
        needsReauth = false
        result = nil
        UX.tapLight()
        let codeToRedeem = normalizedCode
        Task {
            defer { submitting = false }
            do {
                let outcome = try await apple.redeemGiftCard(code: codeToRedeem, for: liveAccount, useCache: useCache)
                result = outcome
                codeInput = ""
                UX.success()
            } catch let redeemError as AppleService.GiftCardRedeemError {
                UX.error()
                errorMessage = redeemError.localizedDescription
                if case .requiresNationalID = redeemError {
                    requiresOfficialAppStore = true
                }
            } catch AppleAuthError.reauthenticationRequired {
                UX.error()
                needsReauth = true
                errorMessage = AppText.text("此账号登录状态已过期，请重新验证登录后再兑换。")
            } catch AppleLoginError.verificationRequired {
                UX.error()
                needsReauth = true
                errorMessage = AppText.text("Apple 要求对此账号进行双重认证，请先重新验证登录。")
            } catch is CancellationError {
            } catch {
                UX.error()
                errorMessage = error.localizedDescription
            }
        }
    }
}
