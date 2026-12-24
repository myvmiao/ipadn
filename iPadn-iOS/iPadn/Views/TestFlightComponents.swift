import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(TestFlightKit)
import TestFlightKit

// MARK: - Local Icon Image Cache (revision-keyed; zero main-thread disk stat in body)

enum TFIconImageCache {
    private actor Requests {
        var pending: [String: Task<UIImage?, Never>] = [:]
        func load(url: URL, key: String, pixels: CGFloat) async -> UIImage? {
            if let hit = cache.object(forKey: key as NSString) { return hit }
            if let task = pending[key] { return await task.value }
            let task = Task.detached(priority: .utility) { () -> UIImage? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                guard let decoded = ImageDownsampler.decode(data: data, maxPixelSize: pixels) else { return nil }
                let trimmed = ImageDownsampler.trimTransparentIconPadding(decoded)
                return ImageDownsampler.prepareForDisplay(trimmed)
            }
            pending[key] = task
            let image = await task.value
            if let image {
                let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
                cache.setObject(image, forKey: key as NSString, cost: cost)
            }
            pending.removeValue(forKey: key)
            return image
        }
    }

    private static let requests = Requests()
    private static let cache: NSCache<NSString, UIImage> = {
        let store = NSCache<NSString, UIImage>()
        store.totalCostLimit = 24 * 1024 * 1024
        return store
    }()

    static func cacheKey(url: URL, side: CGFloat, revision: Int) -> NSString {
        "\(revision)|\(Int(side))|\(url.path)" as NSString
    }

    static func cached(url: URL, side: CGFloat, revision: Int) -> UIImage? {
        cache.object(forKey: cacheKey(url: url, side: side, revision: revision))
    }

    static func cachedBest(url: URL, side: CGFloat, revision: Int) -> (image: UIImage, isExact: Bool)? {
        if let exact = cached(url: url, side: side, revision: revision) {
            return (exact, true)
        }
        // Reuse the standard 64pt list thumbnail on frame 0 when opening the 118pt/88pt detail view.
        if side > 64, let thumb = cached(url: url, side: 64, revision: revision) {
            return (thumb, false)
        }
        return nil
    }

    static func removeAll() {
        cache.removeAllObjects()
    }

    static func load(url: URL, side: CGFloat, revision: Int) async -> UIImage? {
        let key = cacheKey(url: url, side: side, revision: revision)
        if let hit = cache.object(forKey: key) { return hit }
        return await requests.load(url: url, key: key as String, pixels: side * 3)
    }
}

// MARK: - App Icon with `iconAsset.colors` Gradient Placeholder

struct TFAppIconView: View {
    let fileURL: URL?
    let colors: TFIconColors?
    let appName: String
    var size: CGFloat = 64
    var revision: Int = 0

    @State private var loaded: (key: String, image: UIImage, isExact: Bool)?

    private var currentKey: String {
        guard let fileURL else { return "" }
        return TFIconImageCache.cacheKey(url: fileURL, side: size, revision: revision) as String
    }

    private var currentMatch: (image: UIImage, isExact: Bool)? {
        guard let fileURL else { return nil }
        if let mem = TFIconImageCache.cachedBest(url: fileURL, side: size, revision: revision), mem.isExact {
            return mem
        }
        if let loaded, loaded.key == currentKey, loaded.isExact {
            return (loaded.image, true)
        }
        if let mem = TFIconImageCache.cachedBest(url: fileURL, side: size, revision: revision) {
            return mem
        }
        if let loaded, loaded.key == currentKey {
            return (loaded.image, loaded.isExact)
        }
        return nil
    }

    private struct LoadKey: Equatable {
        let key: String
        let hasExact: Bool
    }

    var body: some View {
        let radius = size * UX.iconCorner
        let match = currentMatch
        let image = match?.image
        let hasExact = match?.isExact ?? false
        ZStack {
            if let image {
                iconBackdropColor
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                placeholderView
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
        .task(id: LoadKey(key: currentKey, hasExact: hasExact)) {
            guard !hasExact, let fileURL else { return }
            if let hit = TFIconImageCache.cached(url: fileURL, side: size, revision: revision) {
                loaded = (currentKey, hit, true)
                return
            }
            guard let decoded = await TFIconImageCache.load(url: fileURL, side: size, revision: revision), !Task.isCancelled else { return }
            if image != nil {
                loaded = (currentKey, decoded, true)
            } else {
                withAnimation(.easeOut(duration: 0.16)) {
                    loaded = (currentKey, decoded, true)
                }
            }
        }
    }

    private var placeholderView: some View {
        ZStack {
            Color(.tertiarySystemFill)
            Image(systemName: "app.fill")
                .font(.system(size: size * 0.4))
                .foregroundStyle(.quaternary)
        }
    }

    private var iconBackdropColor: Color {
        if let bg = colors?.bgHex, let parsed = Self.parseHexColor(bg)?.0 {
            return parsed
        }
        return Color(.secondarySystemGroupedBackground)
    }

    private static func parseHexColor(_ hex: String) -> (Color, Double)? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8, let raw = UInt64(cleaned, radix: 16) else { return nil }
        let r, g, b, a: Double
        if cleaned.count == 6 {
            r = Double((raw >> 16) & 0xFF) / 255.0
            g = Double((raw >> 8) & 0xFF) / 255.0
            b = Double(raw & 0xFF) / 255.0
            a = 1.0
        } else {
            r = Double((raw >> 24) & 0xFF) / 255.0
            g = Double((raw >> 16) & 0xFF) / 255.0
            b = Double((raw >> 8) & 0xFF) / 255.0
            a = Double(raw & 0xFF) / 255.0
        }
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return (Color(.sRGB, red: r, green: g, blue: b, opacity: a), luminance)
    }
}

// MARK: - 2FA Verification Sheet

struct TFVerificationSheet: View {
    let accountDisplay: String
    let channel: TFLogin.VerificationChannel
    @Binding var code: String
    let isSubmitting: Bool
    let onSubmit: () -> Void
    let onCancel: () -> Void

    private var isSMS: Bool {
        if case .sms = channel { return true }
        return false
    }

    private var promptText: String {
        switch channel {
        case .trustedDevice:
            return AppText.text("Apple 已向 \(accountDisplay) 的受信任设备发送登录请求，请在设备上点按「允许」并输入 6 位验证码。")
        case let .sms(phoneDisplay):
            if let phoneDisplay, !phoneDisplay.isEmpty {
                return AppText.text("Apple 已向 \(phoneDisplay) 发送 6 位短信验证码，请等待本次最新短信送达后输入。")
            }
            return AppText.text("Apple 已向 \(accountDisplay) 的受信任手机号发送 6 位短信验证码，请等待本次最新短信送达后输入。")
        }
    }

    private var tipText: String {
        if isSMS {
            return AppText.text("请输入本次最新收到的 6 位短信验证码；若暂未收到，可稍等片刻或取消重试。")
        }
        return AppText.text("若未收到受信任设备弹窗，请在已登录该账号的设备上前往「设置 › Apple 账户 › 登录与安全 › 获取验证码」，输入显示的 6 位验证码即可。")
    }

    var body: some View {
        CompatStack {
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: isSMS ? "message.badge.filled.fill" : "lock.shield.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                        .padding(.top, 8)
                        .accessibilityHidden(true)

                    Text("双重认证")
                        .font(.title2.weight(.bold))

                    Text(verbatim: promptText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    VerificationCodeField(code: $code, disabled: isSubmitting) { _ in
                        onSubmit()
                    }
                    .padding(.vertical, 6)

                    if isSubmitting {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在验证…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        onSubmit()
                    } label: {
                        Text("提交验证码")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(PrimaryButtonStyle(isLoading: isSubmitting))
                    .disabled(isSubmitting || code.count != 6)
                    .accessibilityLabel(Text("提交验证码"))
                    .accessibilityIdentifier("tf.verification.submit")

                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: tipText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.control, style: .continuous))
                }
                .readablePageWidth(460)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
            .compatInteractiveKeyboardDismissal()
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .accessibilityLabel(Text("取消"))
                }
            }
        }
        .interactiveDismissDisabled()
        .compatPresentationDetents([.large])
        .compatibleFormSheetSizing()
    }
}

// MARK: - Multi-Phone SMS Selection Sheet

struct TFPhoneSelectionSheet: View {
    let accountDisplay: String
    let phones: [TFLogin.TrustedPhone]
    let onSelect: (TFLogin.TrustedPhone) -> Void
    let onCancel: () -> Void

    var body: some View {
        CompatStack {
            List {
                Section {
                    ForEach(phones) { phone in
                        Button {
                            onSelect(phone)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "message")
                                    .foregroundStyle(.tint)
                                    .frame(width: 24)
                                Text(verbatim: phone.displayNumber.isEmpty ? "#\(phone.id)" : phone.displayNumber)
                                    .font(.body.monospacedDigit())
                                    .foregroundStyle(.primary)
                                Spacer()
                                DisclosureChevron()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("选择受信任手机号")
                } footer: {
                    Text("Apple 将向所选号码为 \(accountDisplay) 发送 6 位短信验证码。")
                }
            }
            .toolPage()
            .navigationTitle("短信验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .accessibilityLabel(Text("取消"))
                }
            }
        }
        .interactiveDismissDisabled()
        .compatPresentationDetents([.medium, .large])
        .compatibleFormSheetSizing()
    }
}

// MARK: - Decrypt Modal Sheet (Reuses Existing DecryptDetailView Without Touching Decrypt Page)

struct TFDecryptTarget: Identifiable {
    let id: UUID
}

struct TFDecryptModalSheet: View {
    let recordID: UUID
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatStack {
            DecryptDetailView(recordID: recordID)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
                .compatNavigationDestination(for: PackageRoute.self) { route in
                    switch route {
                    case let .log(id):
                        DecryptLogView(recordID: id)
                    case .help:
                        DecryptHelpView()
                    default:
                        EmptyView()
                    }
                }
        }
    }
}

// MARK: - Top-Right Avatar Account & Settings Sheet (Official TF Store Style)

struct TFAccountSheet: View {
    @ObservedObject var model: TFHomeModel
    let accountStore: TFAccountStore
    let selectedAppleAccount: AppleAccount?
    let onSelectAccount: (TFAccountIdentity) -> Void
    let onSelectCustomAccount: () -> Void
    let onOpenLogin: () -> Void
    let onOpenInstallSettings: () -> Void

    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var confirmingSignOut = false
    @State private var hasPersistedSession = false

    private var statusDotColor: Color {
        if model.isSignedIn { return .green }
        if model.pageState == .sessionExpired || model.dsidConflict { return .orange }
        return Color.secondary.opacity(0.45)
    }

    private var statusDotAccessibilityLabel: Text {
        if model.isSignedIn { return Text("已连接") }
        if model.pageState == .sessionExpired { return Text("会话已过期") }
        return Text("待验证")
    }

    var body: some View {
        List {
            // Current TestFlight Account Summary (clean minimal dot, no raw DSID/tag clutter)
            Section {
                HStack(spacing: 14) {
                    AccountAvatar(account: selectedAppleAccount, size: 52, nameOrder: store.settings.accountNameOrder)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(verbatim: selectedAppleAccount.map { $0.displayName(order: store.settings.accountNameOrder) }
                                 ?? (model.email.isEmpty ? "TestFlight" : model.email))
                                .font(.headline)
                                .lineLimit(1)
                            Circle()
                                .fill(statusDotColor)
                                .frame(width: 8, height: 8)
                                .accessibilityLabel(statusDotAccessibilityLabel)
                        }
                        if !model.email.isEmpty {
                            Text(verbatim: model.email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 4)

                if model.dsidConflict {
                    InlineIssue(message: AppText.text("检测到账号标识与商店记录不一致，本次 TestFlight 会话已隔离运行，原有账号记录未修改。"))
                }
            }

            // Switch Account (clean Apple-native rows, no "已保存会话" badge clutter)
            Section {
                ForEach(accountStore.accountSummaries) { item in
                    let isCurrent = AppleAccount.normalizedIdentifier(item.email)
                        == AppleAccount.normalizedIdentifier(model.email)
                    let linkedAccount = accountStore.account(for: item.email)
                    let shownName = linkedAccount?.displayName(order: store.settings.accountNameOrder) ?? item.label
                    Button {
                        dismiss()
                        onSelectAccount(item)
                    } label: {
                        HStack(spacing: 12) {
                            AccountAvatar(account: linkedAccount, size: 36, nameOrder: store.settings.accountNameOrder)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: shownName)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if shownName.caseInsensitiveCompare(item.email) != .orderedSame {
                                    Text(verbatim: item.email)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            if isCurrent {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: shownName))
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }

                NavigationLink {
                    LoginView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus")
                            .foregroundStyle(.tint)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("添加 Apple 账号")
                            Text("保存到 iPadn 商店与 TestFlight 账号列表")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    UX.feedback()
                    dismiss()
                    onSelectCustomAccount()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "person.badge.key")
                            .foregroundStyle(.tint)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("使用其他 Apple 账号")
                                .foregroundStyle(.primary)
                            Text("仅临时用于本次 TestFlight 登录")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("切换账号")
            } footer: {
                Text("共用 iPadn 账号密码；已授权过的账号切换时会自动恢复 TestFlight 会话，无需每次手动登录。")
            }

            // Settings & Diagnostics
            Section {
                NavigationLink {
                    InstallationSettingsView()
                } label: {
                    Label("安装设置", systemImage: "square.and.arrow.down")
                }

                NavigationLink {
                    TFDiagnosticsContent(model: model, dismissSheet: { dismiss() })
                } label: {
                    HStack {
                        Label("网络与诊断", systemImage: "antenna.radiowaves.left.and.right")
                        Spacer()
                        if model.hasNetworkWarning {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }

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
                    HStack {
                        Label("临时切换系统商店区", systemImage: "globe")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("美 / 港 / 日 / 国")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("tf.account.storefront-switcher")

                if model.isSignedIn {
                    Button {
                        UX.feedback()
                        dismiss()
                        Task { await model.refreshCatalog() }
                    } label: {
                        Label("刷新列表", systemImage: "arrow.clockwise")
                    }
                }

                if !model.email.isEmpty && !model.password.isEmpty {
                    Button {
                        UX.tapLight()
                        dismiss()
                        model.start(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
                    } label: {
                        Label("重新验证当前账号", systemImage: "lock.rotation")
                    }
                }
            } header: {
                Text("设置与诊断")
            } footer: {
                Text("「临时切换系统商店区」仅用于刷新本机 App Store 地区缓存（不影响账号国家与订阅）。苹果服务端在下载 TestFlight 时会按 Apple ID 真实注册地区校验，仅限特定地区上架的测试版需改用对应地区的 Apple ID 加入并下载。")
            }

            if model.isSignedIn || hasPersistedSession {
                Section {
                    Button("清除当前 TestFlight 会话", role: .destructive) {
                        confirmingSignOut = true
                    }
                    .frame(maxWidth: .infinity)
                } footer: {
                    Text("仅清除本账号保存的 TestFlight 会话，不会退出 iPadn 商店账号。")
                }
            }
        }
        .toolPage()
        .navigationTitle("账号与设置")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(selectedAppleAccount?.dsid ?? "")|\(model.email)|\(model.isSignedIn)") {
            let dsid = selectedAppleAccount?.dsid ?? ""
            let email = model.email
            hasPersistedSession = await Task.detached(priority: .utility) {
                TFSessionStore.hasSession(dsid: dsid, email: email)
            }.value
        }
        .actionConfirmation(isPresented: $confirmingSignOut, title: "清除当前 TestFlight 会话？", message: "下次使用此账号访问 TestFlight 时需要重新验证；已下载的安装包会保留。", confirmTitle: "清除会话") {
            model.clearPersistedSession(storeAccountDsid: selectedAppleAccount?.dsid ?? "")
            dismiss()
        }
    }
}

// MARK: - Network & Diagnostics Embedded Content (Native Push)

struct TFDiagnosticsContent: View {
    @ObservedObject var model: TFHomeModel
    let dismissSheet: () -> Void
    @State private var copied = false
    @State private var probingNetwork = false

    var body: some View {
        List {
            Section {
                Picker("TF 网络模式", selection: Binding(
                    get: { model.networkMode },
                    set: {
                        UX.feedback()
                        model.setNetworkMode($0)
                    }
                )) {
                    ForEach(TFNetworkMode.allCases) { mode in
                        Text(verbatim: Self.localizedModeLabel(mode)).tag(mode)
                    }
                }
                if model.proxyBypassed {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .foregroundStyle(.secondary)
                        Text("本次会话已自动改用直连")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("网络")
            } footer: {
                Text("默认跟随系统；代理不可用时自动尝试直连一次。")
            }

            if let diagnosis = model.networkDiagnosis {
                Section("网络异常说明") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(verbatim: AppText.text("无法连接 Apple TestFlight 服务。请检查代理规则是否拦截 *.apple.com，或点按下方切换为「强制直连」。"))
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !diagnosis.facts.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(diagnosis.facts, id: \.self) { fact in
                                    Text(verbatim: fact)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("切换为强制直连并重试") {
                            UX.tapLight()
                            model.setNetworkMode(.direct)
                            dismissSheet()
                            model.start()
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: true))
                        .padding(.top, 2)
                    }
                    .padding(.vertical, 4)
                }
            }

            Section("网络预检") {
                if !model.dsidTail.isEmpty {
                    LabeledContent("DSID") {
                        Text(verbatim: "…" + model.dsidTail)
                            .font(.footnote.monospaced())
                    }
                }
                if model.activeSession != nil {
                    LabeledContent("会话状态", value: AppText.text("已连接"))
                }
                if let probe = model.probe {
                    LabeledContent("DNS 路径", value: Self.localizedDNSPath(model.dnsPathSummary))
                    LabeledContent("Apple 连通性") {
                        Text(verbatim: Self.localizedConnectivity(probe))
                            .monospacedDigit()
                    }
                    LabeledContent("fake-IP", value: probe.fakeIP != nil ? AppText.text("命中代理假地址") : AppText.text("未命中"))
                    LabeledContent("判定", value: Self.localizedVerdict(probe, hasActiveSession: model.activeSession != nil))
                    if !probe.reachable && model.activeSession == nil {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .accessibilityHidden(true)
                            Text(verbatim: AppText.text("Apple 服务连通性异常：疑似代理/VPN 拦截，请关闭手机上的 VPN 或在代理里放行 *.apple.com。"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Button {
                    guard !probingNetwork else { return }
                    UX.feedback()
                    probingNetwork = true
                    Task {
                        await model.runNetworkPreflight()
                        probingNetwork = false
                    }
                } label: {
                    HStack(spacing: 8) {
                        if probingNetwork {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(probingNetwork ? "正在检测网络…" : "重新检测网络")
                    }
                }
                .disabled(probingNetwork)
            }

            TFDiagnosticsLogSection(logStore: model.logStore, copied: $copied)
        }
        .toolPage()
        .navigationTitle("网络与诊断")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func localizedModeLabel(_ mode: TFNetworkMode) -> String {
        switch mode {
        case .auto: return AppText.text("跟随系统")
        case .direct: return AppText.text("强制直连")
        case .proxy: return AppText.text("强制代理")
        }
    }

    private static func localizedDNSPath(_ raw: String) -> String {
        raw.replacingOccurrences(of: "系统 DNS", with: AppText.text("系统 DNS"))
    }

    private static func localizedConnectivity(_ probe: TFGSAProbe) -> String {
        if let sanity = probe.sanityStatus {
            return sanity == 200 ? AppText.text("200 · 正常") : "HTTP \(sanity)"
        }
        return probe.failure ?? AppText.text("无响应")
    }

    private static func localizedVerdict(_ probe: TFGSAProbe, hasActiveSession: Bool) -> String {
        if probe.reachable || hasActiveSession {
            return probe.fakeIP != nil
                ? AppText.text("网络正常（代理 fake-IP 模式）")
                : AppText.text("网络正常")
        }
        if probe.fakeIP != nil {
            return AppText.text("网络异常（命中代理 fake-IP）")
        }
        if probe.sanityStatus == nil && probe.status == nil {
            let reason = probe.failure ?? AppText.text("连接失败")
            return AppText.text("无 HTTP 响应（\(reason)）")
        }
        return AppText.text("网络异常")
    }
}

private struct TFDiagnosticsLogSection: View {
    @ObservedObject var logStore: TFDiagnosticLogStore
    @Binding var copied: Bool

    var body: some View {
        if !logStore.lines.isEmpty {
            Section {
                NavigationLink {
                    TFDiagnosticsLogView(logStore: logStore)
                } label: {
                    HStack {
                        Label("查看日志", systemImage: "doc.text")
                        Spacer()
                        Text("\(logStore.lines.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    #if canImport(UIKit)
                    let text = logStore.lines.joined(separator: "\n")
                    UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
                    #endif
                    copied = true
                    UX.feedback()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copied = false
                    }
                } label: {
                    HStack(spacing: 10) {
                        CopyFeedbackIcon(copied: copied, font: .body, idleColor: .accentColor)
                            .frame(width: 24)
                        Text(copied ? "已复制脱敏日志" : "复制脱敏日志")
                    }
                }
            } header: {
                Text("诊断日志")
            } footer: {
                Text("日志已脱敏，不含密码、Cookie、会话 ID 或代理信息。")
            }
        }
    }
}

private struct TFDiagnosticsLogView: View {
    @ObservedObject var logStore: TFDiagnosticLogStore
    @State private var copied = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(logStore.lines.suffix(100).enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 2)
            } footer: {
                Text("日志已脱敏，不含密码、cookie、会话 ID 或代理凭据。")
            }
        }
        .toolPage()
        .navigationTitle("诊断日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                Button {
                    #if canImport(UIKit)
                    let text = logStore.lines.joined(separator: "\n")
                    UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
                    #endif
                    copied = true
                    UX.feedback()
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .compatibleSymbolReplacement()
                }
                .accessibilityLabel(copied ? Text("已复制脱敏日志") : Text("复制脱敏日志"))
            }
        }
    }
}

#endif
