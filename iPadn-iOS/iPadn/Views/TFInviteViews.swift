import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(TestFlightKit)
import TestFlightKit

// MARK: - TF Invite & Public Sources Hub

struct TFInviteHubView: View {
    private enum Segment: String, CaseIterable, Identifiable {
        case watch
        case sources
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .watch: return "邀请与监测"
            case .sources: return "公开源"
            }
        }
    }

    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var manager = TFInviteManager.shared
    @ObservedObject private var tfModel = TFHomeModel.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var segment: Segment = .watch
    @State private var inputLink = ""
    @State private var inspecting = false
    @State private var redeeming = false
    @State private var inspectedProbe: TFInviteProbeResult?
    @State private var inspectError: String?
    @State private var showingAddSource = false
    @State private var addingPresetID: String?
    @State private var deletingSource: TFSourceFeed?
    @State private var browsingSource: TFSourceFeed?
    @State private var joinFeedback: String?
    @State private var joinError: String?
    @FocusState private var linkFieldFocused: Bool

    private var unaddedPresets: [TFSourcePreset] {
        TFInviteManager.presets.filter { preset in
            !manager.sources.contains { $0.url.caseInsensitiveCompare(preset.url) == .orderedSame }
        }
    }

    var body: some View {
        List {
            Section {
                Picker("", selection: Binding(
                    get: { segment },
                    set: { newValue in
                        guard segment != newValue else { return }
                        UX.feedback()
                        withAnimation(UX.Motion.interactive(reduceMotion)) {
                            segment = newValue
                        }
                    }
                )) {
                    ForEach(Segment.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }

            if let joinFeedback {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(joinFeedback)
                            .font(.subheadline)
                        Spacer(minLength: 4)
                        Button {
                            withAnimation(UX.motion(reduceMotion)) { self.joinFeedback = nil }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let joinError {
                Section {
                    InlineIssue(message: joinError)
                }
            }

            if segment == .watch {
                quickJoinSection
                if !manager.watched.isEmpty {
                    monitorControlSection
                    watchedListSection
                } else if inspectedProbe == nil {
                    watchEmptyHintSection
                }
            } else {
                sourcesListSection
                if !unaddedPresets.isEmpty {
                    presetSourcesSection
                }
            }
        }
        .toolPage()
        .navigationTitle("接受邀请与公开源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatibleTopBarTrailing) {
                if segment == .sources {
                    Button {
                        UX.feedback()
                        showingAddSource = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .symbolRenderingMode(.monochrome)
                    }
                    .accessibilityLabel("添加公开源")
                    .accessibilityIdentifier("tf.sources.add")
                } else if manager.hasActiveMonitors {
                    Button {
                        UX.feedback()
                        Task { await manager.checkAllActive(background: false) }
                    } label: {
                        if manager.isCheckingAll {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(manager.isCheckingAll)
                    .accessibilityLabel("立即全部检测")
                }
            }
        }
        .compatibleOnChange(of: segment) { _ in
            joinFeedback = nil
            joinError = nil
            linkFieldFocused = false
        }
        .sheet(isPresented: $showingAddSource) {
            TFAddSourceSheet()
        }
        .compatibleNavigationDestination(item: $browsingSource) { source in
            TFSourceBrowseView(source: source)
        }
        .actionConfirmation(
            isPresented: Binding(get: { deletingSource != nil }, set: { if !$0 { deletingSource = nil } }),
            title: "移除公开源？",
            message: "\(deletingSource?.name ?? "")\n移除后已加入监测的邀请链接仍会保留。",
            confirmTitle: "移除"
        ) {
            if let source = deletingSource {
                manager.removeSource(source.id)
                UX.feedback()
            }
            deletingSource = nil
        }
        .onAppear {
            manager.setHubVisible(true)
            consumePendingInviteCode()
        }
        .compatibleOnChange(of: store.pendingTFInviteCode) { _ in
            consumePendingInviteCode()
        }
        .onDisappear {
            manager.setHubVisible(false)
        }
    }

    private func consumePendingInviteCode() {
        guard let code = store.pendingTFInviteCode, !code.isEmpty else { return }
        store.pendingTFInviteCode = nil
        segment = .watch
        inputLink = "https://testflight.apple.com/join/\(code)"
        inspectInput()
    }

    // MARK: - Quick Join / Probe Section

    private var activeInviteAccountRow: some View {
        let currentNorm = AppleAccount.normalizedIdentifier(tfModel.email)
        let currentAcct = store.apple.accounts.first {
            AppleAccount.normalizedIdentifier($0.id) == currentNorm
        }
        let currentRawName = currentAcct?.displayName(order: store.settings.accountNameOrder)
            ?? (tfModel.email.isEmpty ? AppText.text("未选择账号") : TFHomeModel.mask(tfModel.email))
        let currentName = PrivacyMask.displayName(currentRawName, enabled: store.settings.privacyMode)
        let currentRegion = tfModel.currentStorefrontCountry
            ?? currentAcct.flatMap { StoreService.country(forStorefront: $0.storeFront) }
            ?? ""
        let currentBadge = currentRegion.isEmpty ? currentName : "\(currentName) · \(currentRegion)"

        return HStack(spacing: 8) {
            Text("加入账号")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            if store.apple.accounts.count > 1 {
                Menu {
                    ForEach(store.apple.accounts) { acct in
                        let isCurrent = AppleAccount.normalizedIdentifier(acct.id) == currentNorm
                        let name = PrivacyMask.displayName(acct.displayName(order: store.settings.accountNameOrder), enabled: store.settings.privacyMode)
                        let cc = StoreService.country(forStorefront: acct.storeFront) ?? ""
                        let regionPart = cc.isEmpty ? name : "\(name) (\(cc))"
                        let label = acct.trimmedNote.map { "\(regionPart) · \($0)" } ?? regionPart
                        Button {
                            guard !isCurrent else { return }
                            UX.feedback()
                            tfModel.switchToAccount(
                                email: acct.id,
                                password: acct.password,
                                storeAccountDsid: acct.dsid
                            )
                        } label: {
                            Label {
                                Text(verbatim: label)
                            } icon: {
                                Image(systemName: isCurrent ? "checkmark" : "person.crop.circle")
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: currentBadge)
                            .font(.footnote.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(UX.tint)
                }
                .accessibilityIdentifier("tf.invite.account-switcher")
            } else {
                Text(verbatim: currentBadge)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var quickJoinSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "link")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("粘贴邀请链接、8 位兑换码或公开码", text: $inputLink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($linkFieldFocused)
                    .onSubmit { handlePrimaryInputAction() }
                    .accessibilityIdentifier("tf.invite.input")

                if inputLink.isEmpty {
                    Button {
                        #if canImport(UIKit)
                        if let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !clip.isEmpty {
                            inputLink = clip
                            UX.feedback()
                            handlePrimaryInputAction()
                        }
                        #endif
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("粘贴")
                } else {
                    Button {
                        withAnimation(UX.motion(reduceMotion)) {
                            inputLink = ""
                            inspectedProbe = nil
                            inspectError = nil
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("清除")
                }
            }

            if !store.apple.accounts.isEmpty {
                activeInviteAccountRow
            }

            let trimmedInput = inputLink.trimmingCharacters(in: .whitespacesAndNewlines)
            let privateToken = TFInviteLink.extractPrivateInviteToken(from: trimmedInput)
            let redeemCandidate = TFInviteLink.extractRedeemCode(from: trimmedInput)
            let isExplicitRedeemURL = trimmedInput.lowercased().contains("/v1/redeem/")
            let currentCode = TFInviteLink.extractCode(from: trimmedInput)
            let probeMatchesInput = inspectedProbe != nil
                && currentCode != nil
                && inspectedProbe?.code.caseInsensitiveCompare(currentCode!) == .orderedSame
                && privateToken == nil
                && !isExplicitRedeemURL

            if (!trimmedInput.isEmpty && !probeMatchesInput) || inspecting || redeeming {
                Group {
                    if let privateToken {
                        Button {
                            performPrivateInviteAccept(token: privateToken)
                        } label: {
                            HStack(spacing: 6) {
                                if redeeming { ProgressView().controlSize(.small).tint(UX.onAccent) }
                                Text("接受邮件邀请")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(UX.buttonTint, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.82))
                        .disabled(redeeming || inspecting)
                        .accessibilityIdentifier("tf.invite.accept-private")
                    } else if let redeemCandidate, isExplicitRedeemURL {
                        Button {
                            performRedeemCode(redeemCandidate)
                        } label: {
                            HStack(spacing: 6) {
                                if redeeming { ProgressView().controlSize(.small).tint(UX.onAccent) }
                                Text("兑换并加入")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(UX.buttonTint, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.82))
                        .disabled(redeeming || inspecting)
                        .accessibilityIdentifier("tf.invite.redeem")
                    } else if let redeemCandidate {
                        HStack(spacing: 10) {
                            Button {
                                inspectInput()
                            } label: {
                                HStack(spacing: 6) {
                                    if inspecting { ProgressView().controlSize(.small).tint(UX.onAccent) }
                                    Text("检测")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(UX.onAccent)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(UX.buttonTint, in: Capsule(style: .continuous))
                            }
                            .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.82))
                            .disabled(inspecting || redeeming || trimmedInput.isEmpty)
                            .accessibilityIdentifier("tf.invite.inspect")

                            Button {
                                performRedeemCode(redeemCandidate)
                            } label: {
                                HStack(spacing: 6) {
                                    if redeeming { ProgressView().controlSize(.small) }
                                    Text("作为兑换码兑换")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(Color(.tertiarySystemFill), in: Capsule(style: .continuous))
                            }
                            .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.78))
                            .disabled(redeeming || inspecting)
                            .accessibilityIdentifier("tf.invite.redeem")
                        }
                    } else {
                        Button {
                            inspectInput()
                        } label: {
                            HStack(spacing: 6) {
                                if inspecting { ProgressView().controlSize(.small).tint(UX.onAccent) }
                                Text("检测")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(UX.buttonTint, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.82))
                        .disabled(inspecting || redeeming || trimmedInput.isEmpty)
                        .accessibilityIdentifier("tf.invite.inspect")
                    }
                }
                .padding(.vertical, 2)
            }

            if let inspectError {
                Label(inspectError, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if let probe = inspectedProbe {
                inspectedProbeCard(probe)
            }
        } header: {
            Text("邀请链接与兑换码")
        } footer: {
            Text("支持公开链接（/join/…）、邮件邀请链接（/v1/invite/…）、8 位私密兑换码及 Departures 链接。公开名额检测不发送 Apple ID 凭据。")
        }
    }

    @ViewBuilder
    private func inspectedProbeCard(_ probe: TFInviteProbeResult) -> some View {
        let isJoining = manager.joiningCodes.contains(probe.code)
        let alreadyWatched = manager.watched.contains { $0.code == probe.code }

        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                TFRemoteIcon(urlString: probe.iconURL, size: 50)
                VStack(alignment: .leading, spacing: 4) {
                    Text(probe.appName ?? "TestFlight \(probe.code)")
                        .font(.headline)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        TFAvailabilityBadge(availability: probe.availability)
                        Text(verbatim: probe.code)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    Button {
                        inspectInput()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color(.tertiarySystemFill), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(PillButtonPressStyle(scale: 0.92, opacity: 0.72))
                    .disabled(inspecting || isJoining)
                    .accessibilityLabel("重新检测")

                    Button {
                        UX.tapLight()
                        openURL(TFInviteLink.appSchemeURL(for: probe.code))
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.tint)
                            .frame(width: 34, height: 34)
                            .background(Color(.tertiarySystemFill), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(PillButtonPressStyle(scale: 0.92, opacity: 0.72))
                    .accessibilityLabel("在 TestFlight 中打开")
                }
            }

            if let msg = probe.statusMessage, !msg.isEmpty, probe.availability != .open {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if probe.availability != .invalid {
                HStack(spacing: 10) {
                    if probe.availability == .open {
                        Button {
                            performJoin(code: probe.code, appName: probe.appName, iconURL: probe.iconURL, probe: probe)
                        } label: {
                            HStack(spacing: 6) {
                                if isJoining { ProgressView().controlSize(.small).tint(UX.onAccent) }
                                Text("接受邀请加入")
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(UX.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(UX.buttonTint, in: Capsule(style: .continuous))
                        }
                        .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.82))
                        .disabled(isJoining)
                    }

                    Button {
                        UX.feedback()
                        let shouldMonitor = probe.availability != .joined && probe.availability != .alreadyJoined
                        manager.upsertWatch(
                            code: probe.code,
                            appName: probe.appName,
                            iconURL: probe.iconURL,
                            probe: probe,
                            autoJoin: true,
                            isMonitoring: shouldMonitor
                        )
                        if shouldMonitor && !manager.isForegroundMonitoring {
                            manager.startForegroundMonitor()
                        }
                        withAnimation(UX.Motion.layout(reduceMotion)) {
                            inspectedProbe = nil
                            inputLink = ""
                            joinError = nil
                            joinFeedback = shouldMonitor
                                ? AppText.text("已加入名额监测并开启前台监测")
                                : AppText.text("已添加到名额监测列表")
                        }
                    } label: {
                        let isPrimary = probe.availability != .open
                        Text(alreadyWatched ? "更新监测" : "加入自动监测")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isPrimary ? UX.onAccent : Color.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(
                                isPrimary ? AnyShapeStyle(UX.buttonTint) : AnyShapeStyle(Color(.tertiarySystemFill)),
                                in: Capsule(style: .continuous)
                            )
                    }
                    .buttonStyle(PillButtonPressStyle(scale: 0.97, opacity: 0.80))
                }
            }

            if probe.availability == .open && tfModel.activeSession == nil {
                Text("当前未激活 TestFlight 会话：点「接受邀请加入」需先在上一页完成登录验证，或点右侧按钮直接跳转官方 TestFlight 加入。")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - Monitoring Controls

    private var monitorControlSection: some View {
        let running = manager.isForegroundMonitoring && manager.hasActiveMonitors
        let finished = !manager.watched.isEmpty && manager.watched.allSatisfy(\.hasJoined)
        return Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(running || finished ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 8, height: 8)
                        Text(finished ? "已加入，监测已结束" : (running ? "前台监测运行中" : "前台自动监测"))
                            .font(.subheadline.weight(.semibold))
                    }
                    if let tick = manager.lastMonitorTick {
                        HStack(spacing: 4) {
                            Text("最近检测")
                            if running {
                                Text(tick, style: .relative)
                            } else {
                                Text(tick, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    } else if !tfModel.email.isEmpty {
                        let currentNorm = AppleAccount.normalizedIdentifier(tfModel.email)
                        let currentAcct = store.apple.accounts.first {
                            AppleAccount.normalizedIdentifier($0.id) == currentNorm
                        }
                        let accountLabel: String = {
                            if let acct = currentAcct {
                                let name = PrivacyMask.displayName(acct.displayName(order: store.settings.accountNameOrder), enabled: store.settings.privacyMode)
                                let region = tfModel.currentStorefrontCountry ?? StoreService.country(forStorefront: acct.storeFront) ?? ""
                                return region.isEmpty ? name : "\(name) · \(region)"
                            }
                            return TFHomeModel.mask(tfModel.email)
                        }()
                        Text("自动加入账号：\(accountLabel)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                if manager.hasActiveMonitors {
                    Button {
                        UX.feedback()
                        if running {
                            manager.stopForegroundMonitor()
                        } else {
                            manager.startForegroundMonitor()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: running ? "stop.fill" : "play.fill")
                                .font(.caption2)
                            Text(running ? "停止" : "开始")
                        }
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: !running))
                } else if finished {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text("已暂停").foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            Picker("检测间隔", selection: $manager.pollIntervalSeconds) {
                Text("30 秒").monospacedDigit().tag(30)
                Text("60 秒").monospacedDigit().tag(60)
                Text("2 分钟").monospacedDigit().tag(120)
                Text("5 分钟").monospacedDigit().tag(300)
            }

            Toggle("前台监测时保持亮屏", isOn: $manager.keepScreenAwake)

            if let notice = manager.backoffNotice {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("自动检测与加入")
        } footer: {
            Text("检测到空位时将自动尝试加入。切到后台后受系统限制会转为低频后台刷新并推送提醒，建议优先使用备用账号。")
        }
    }

    // MARK: - Watched List

    private var watchedListSection: some View {
        Section {
            ForEach(manager.watched) { item in
                watchedRow(item)
            }
        } header: {
            HStack(spacing: 8) {
                Text("监测列表（\(manager.watched.count)）")
                    .monospacedDigit()
                    .microHintPopover(
                        id: .tfInviteMonitor,
                        message: "支持公开链接与 8 位兑换码；公开检测不消耗登录态，切后台会转为低频刷新并推送提醒",
                        symbol: "bell.badge",
                        arrowEdge: .top,
                        when: !manager.watched.isEmpty
                    )
                Spacer(minLength: 8)
                if manager.watched.contains(where: \.hasJoined) {
                    Button {
                        UX.feedback()
                        withAnimation(UX.Motion.layout(reduceMotion)) {
                            manager.removeJoinedWatches()
                        }
                    } label: {
                        Text("清理已加入")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(UX.tint)
                    }
                    .buttonStyle(.borderless)
                    .textCase(nil)
                    .accessibilityIdentifier("tf.watched.clear-joined")
                }
            }
        }
    }

    private func watchedRow(_ item: TFWatchedInvite) -> some View {
        let isChecking = manager.checkingCodes.contains(item.code)
        let isJoining = manager.joiningCodes.contains(item.code)
        let isDone = item.hasJoined

        return HStack(spacing: 12) {
            TFRemoteIcon(urlString: item.iconURL, size: 48)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    TFAvailabilityBadge(availability: item.availability)
                    Text(verbatim: item.code)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if let err = item.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(UX.Semantic.warningText)
                        .lineLimit(2)
                } else {
                    HStack(spacing: 4) {
                        if let checked = item.lastCheckedAt {
                            Text("最近检测")
                            if manager.isForegroundMonitoring && item.shouldCheck {
                                Text(checked, style: .relative)
                            } else {
                                Text(checked, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        if !isDone {
                            if item.lastCheckedAt != nil {
                                Text(verbatim: "·")
                            }
                            Image(systemName: item.autoJoin ? "bolt.fill" : "bell")
                                .imageScale(.small)
                                .accessibilityHidden(true)
                            if !item.isMonitoring {
                                Text("已暂停")
                            }
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if isChecking || isJoining {
                ProgressView().controlSize(.small)
            } else if isDone {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
            } else if item.availability == .open {
                Button("加入") {
                    performJoin(code: item.code, appName: item.appName, iconURL: item.iconURL, probe: nil)
                }
                .buttonStyle(CapsuleButtonStyle(filled: true))
            } else {
                Button("检测") {
                    UX.feedback()
                    Task {
                        _ = try? await manager.probeSingle(code: item.code, triggerAutoJoin: item.autoJoin)
                    }
                }
                .buttonStyle(CapsuleButtonStyle(filled: false))
            }
        }
        .revealDelete(id: "tfwatch." + item.code, title: "删除", fills: true, cardSpacing: 10) {
            UX.tapLight()
            withAnimation(UX.Motion.layout(reduceMotion)) {
                manager.removeWatch(code: item.code)
            }
        }
        .contextMenu {
            Button {
                UX.feedback()
                Task { _ = try? await manager.probeSingle(code: item.code, triggerAutoJoin: false) }
            } label: {
                Label("立即检测名额", systemImage: "arrow.clockwise")
            }
            if !isDone {
                Button {
                    performJoin(code: item.code, appName: item.appName, iconURL: item.iconURL, probe: nil)
                } label: {
                    Label("尝试接受邀请加入", systemImage: "checkmark.circle")
                }
                Button {
                    UX.feedback()
                    manager.setAutoJoin(!item.autoJoin, for: item.code)
                } label: {
                    Label(item.autoJoin ? "改为仅通知提醒" : "开启有空位自动加入",
                          systemImage: item.autoJoin ? "bell" : "bolt.fill")
                }
                Button {
                    UX.feedback()
                    manager.setMonitoring(!item.isMonitoring, for: item.code)
                } label: {
                    Label(item.isMonitoring ? "暂停监测此项" : "恢复监测此项",
                          systemImage: item.isMonitoring ? "pause.circle" : "play.circle")
                }
            }
            Button {
                UX.tapLight()
                openURL(item.appSchemeURL)
            } label: {
                Label("在 TestFlight 中打开", systemImage: "arrow.up.forward.app")
            }
            Button {
                #if canImport(UIKit)
                UIPasteboard.general.string = item.joinURL.absoluteString
                UX.feedback()
                store.infoMessage = AppText.text("已复制到剪贴板")
                #endif
            } label: {
                Label("复制邀请链接", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                UX.tapLight()
                manager.removeWatch(code: item.code)
            } label: {
                Label("移除监测", systemImage: "trash")
            }
        }
    }

    private var watchEmptyHintSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label("暂无监测中的测试链接", systemImage: "bell.badge.fill")
                    .font(.subheadline.weight(.semibold))
                Text("在上方粘贴任意 TestFlight 公开链接即可检测名额并一键加入；满员应用可加入自动监测，也可切换到「公开源」像软件源一样浏览公开测试应用。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button {
                    UX.feedback()
                    withAnimation(UX.motion(reduceMotion)) { segment = .sources }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "safari.fill")
                            .font(.caption.weight(.semibold))
                        Text("浏览公开源")
                    }
                }
                .buttonStyle(CapsuleButtonStyle(filled: false))
                .padding(.top, 2)
            }
            .padding(.vertical, 6)
        }
    }

    // MARK: - Public Sources List

    private var sourcesListSection: some View {
        Section {
            if manager.sources.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("尚未添加 TestFlight 公开源")
                        .font(.subheadline.weight(.semibold))
                    Text("添加公开测试网站、GitHub 清单或自定义 JSON 源后，即可像软件源一样直接浏览、筛选并一键加入测试。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(manager.sources) { source in
                    Button {
                        UX.tapLight()
                        browsingSource = source
                    } label: {
                        HStack(spacing: 12) {
                            sourceBadgeIcon(for: source)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(verbatim: source.hostDisplay)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if source.itemCount > 0 {
                                        Text(verbatim: "·")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("\(source.itemCount) 个应用")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }
                                if let err = source.lastError, !err.isEmpty {
                                    Text(err)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                            if manager.loadingSourceIDs.contains(source.id) {
                                ProgressView().controlSize(.small)
                            }
                            DisclosureChevron()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RevealRowButtonStyle())
                    .revealDelete(
                        id: "tfsource." + source.id.uuidString,
                        grouping: source.id == manager.sources.first?.id ? .first : .middle,
                        separatorInset: 68,
                        title: "移除"
                    ) {
                        UX.feedback()
                        deletingSource = source
                    }
                    .contextMenu {
                        Button {
                            Task { _ = try? await manager.refreshSource(source.id) }
                        } label: {
                            Label("刷新公开源", systemImage: "arrow.clockwise")
                        }
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = source.url
                            store.infoMessage = AppText.text("已复制源地址")
                            #endif
                        } label: {
                            Label("复制源地址", systemImage: "doc.on.doc")
                        }
                        Divider()
                        Button(role: .destructive) {
                            deletingSource = source
                        } label: {
                            Label("移除公开源", systemImage: "trash")
                        }
                    }
                }
            }

            Button {
                UX.feedback()
                showingAddSource = true
            } label: {
                Label("添加自定义公开源", systemImage: "plus.circle")
            }
        } header: {
            Text("已添加的公开源")
        } footer: {
            Text("支持 Departures.to、含 testflight.apple.com/join/… 链接的网页或 Markdown 清单，以及标准 JSON 源。")
        }
    }

    private func sourceBadgeIcon(for source: TFSourceFeed) -> some View {
        let host = source.hostDisplay.lowercased()
        let symbol = host.contains("departures.to") ? "paperplane.fill"
            : (host.contains("github") ? "doc.text.fill" : "safari.fill")
        return Image(systemName: symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: 36, height: 36)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 36 * UX.iconCorner, style: .continuous))
    }

    private var presetSourcesSection: some View {
        Section {
            ForEach(unaddedPresets) { preset in
                HStack(spacing: 12) {
                    Image(systemName: preset.id == "departures" ? "paperplane.fill" : "doc.text.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .background(Color(.tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 36 * UX.iconCorner, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        Text(preset.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button {
                        addPreset(preset)
                    } label: {
                        if addingPresetID == preset.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("添加")
                        }
                    }
                    .buttonStyle(CapsuleButtonStyle(filled: false))
                    .disabled(addingPresetID != nil)
                }
                .padding(.vertical, 3)
            }
        } header: {
            Text("常用公开源")
        }
    }

    // MARK: - Actions

    private func handlePrimaryInputAction() {
        let trimmed = inputLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let token = TFInviteLink.extractPrivateInviteToken(from: trimmed) {
            performPrivateInviteAccept(token: token)
            return
        }
        if trimmed.lowercased().contains("/v1/redeem/"),
           let code = TFInviteLink.extractRedeemCode(from: trimmed) {
            performRedeemCode(code)
            return
        }
        inspectInput()
    }

    private func performRedeemCode(_ code: String) {
        guard !redeeming else { return }
        linkFieldFocused = false
        guard tfModel.activeSession != nil else {
            UX.warning()
            joinError = AppText.text("请先返回 TestFlight 页完成账号登录验证，再兑换私密邀请码。")
            return
        }
        redeeming = true
        inspectError = nil
        joinFeedback = nil
        joinError = nil
        UX.feedback()

        Task {
            defer { redeeming = false }
            let outcome = await tfModel.redeemCode(code)
            applyDirectInviteOutcome(outcome, clearInputOnSuccess: true)
        }
    }

    private func performPrivateInviteAccept(token: String) {
        guard !redeeming else { return }
        linkFieldFocused = false
        guard tfModel.activeSession != nil else {
            UX.warning()
            joinError = AppText.text("请先返回 TestFlight 页完成账号登录验证，再接受邮件邀请。")
            return
        }
        redeeming = true
        inspectError = nil
        joinFeedback = nil
        joinError = nil
        UX.feedback()

        Task {
            defer { redeeming = false }
            let outcome = await tfModel.acceptPrivateInvite(token: token)
            applyDirectInviteOutcome(outcome, clearInputOnSuccess: true)
        }
    }

    private func applyDirectInviteOutcome(_ outcome: TFInviteAcceptResult, clearInputOnSuccess: Bool) {
        withAnimation(UX.motion(reduceMotion)) {
            switch outcome {
            case .joined(let name):
                UX.success()
                if clearInputOnSuccess {
                    inputLink = ""
                    inspectedProbe = nil
                }
                joinFeedback = AppText.text("已成功加入「\(name ?? "TestFlight")」，列表已自动刷新")
            case .alreadyJoined(let name):
                UX.success()
                if clearInputOnSuccess {
                    inputLink = ""
                    inspectedProbe = nil
                }
                joinFeedback = AppText.text("当前账号已加入「\(name ?? "TestFlight")」")
            case .full(let msg):
                UX.warning()
                joinError = msg ?? AppText.text("此 Beta 版本的测试员已满")
            case .closed(let msg):
                UX.warning()
                joinError = msg ?? AppText.text("此邀请已关闭或过期")
            case .invalid(let msg):
                UX.error()
                joinError = msg ?? AppText.text("兑换码或邀请链接无效")
            case .sessionExpired:
                UX.warning()
                joinError = AppText.text("TestFlight 会话已过期，请返回上一页重新验证后再试")
            case .failed(_, let msg):
                UX.error()
                joinError = msg
            }
        }
    }

    private func inspectInput() {
        let trimmed = inputLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !inspecting else { return }
        linkFieldFocused = false
        inspecting = true
        inspectError = nil
        joinFeedback = nil
        joinError = nil
        UX.feedback()

        Task {
            defer { inspecting = false }
            do {
                let probe = try await manager.resolveAndInspect(input: trimmed)
                withAnimation(UX.motion(reduceMotion)) {
                    inspectedProbe = probe
                }
            } catch {
                withAnimation(UX.motion(reduceMotion)) {
                    inspectedProbe = nil
                    inspectError = error.localizedDescription
                }
            }
        }
    }

    private func performJoin(code: String, appName: String?, iconURL: String?, probe: TFInviteProbeResult?) {
        joinFeedback = nil
        joinError = nil
        UX.feedback()

        guard tfModel.activeSession != nil else {
            joinError = AppText.text("当前未激活 TestFlight 会话，请先在 TestFlight 主页登录验证后再接受邀请，或点按钮跳转官方 TestFlight 加入。")
            return
        }

        Task {
            let outcome = await manager.joinNow(code: code, appNameHint: appName, saveToList: true,
                                                iconURL: iconURL ?? probe?.iconURL)
            switch outcome {
            case .joined(let resolvedName):
                UX.success()
                let title = resolvedName ?? appName ?? code
                withAnimation(UX.motion(reduceMotion)) {
                    joinFeedback = AppText.text("已成功接受「\(title)」的 TestFlight 测试邀请，列表正在刷新。")
                    if inspectedProbe?.code == code {
                        inspectedProbe = nil
                        inputLink = ""
                    }
                }
            case .alreadyJoined(let resolvedName):
                UX.success()
                let title = resolvedName ?? appName ?? code
                withAnimation(UX.motion(reduceMotion)) {
                    joinFeedback = AppText.text("当前账号已加入「\(title)」的 TestFlight 测试。")
                    if inspectedProbe?.code == code {
                        inspectedProbe = nil
                        inputLink = ""
                    }
                }
            case .full(let msg):
                joinError = msg ?? AppText.text("此 Beta 版本的测试员已满，可加入自动监测等待空位。")
            case .closed(let msg):
                joinError = msg ?? AppText.text("此 Beta 版本目前不接受新测试员。")
            case .invalid(let msg):
                joinError = msg ?? AppText.text("邀请链接不存在或已失效。")
            case .sessionExpired:
                joinError = AppText.text("TestFlight 会话已过期，请返回上一页重新验证后再试。")
            case .failed(_, let msg):
                joinError = AppText.text("接受邀请失败：\(msg)。你也可以点右侧按钮在官方 TestFlight 中直接打开。")
            }
        }
    }

    private func addPreset(_ preset: TFSourcePreset) {
        guard addingPresetID == nil else { return }
        addingPresetID = preset.id
        joinError = nil
        joinFeedback = nil
        UX.feedback()
        Task {
            defer { addingPresetID = nil }
            do {
                let feed = try await manager.addSource(url: preset.url, customName: preset.name)
                UX.success()
                withAnimation(UX.motion(reduceMotion)) {
                    joinFeedback = AppText.text("已添加「\(feed.name)」，共解析到 \(feed.itemCount) 个应用。")
                }
            } catch {
                joinError = error.localizedDescription
            }
        }
    }
}

// MARK: - Add Custom TF Source Sheet

private struct TFAddSourceSheet: View {
    @ObservedObject private var manager = TFInviteManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var urlText = ""
    @State private var nameText = ""
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        CompatStack {
            Form {
                Section {
                    TextField("https://departures.to/ 或其他网址", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("源名称（可选，默认自动识别）", text: $nameText)
                } header: {
                    Text("公开源地址")
                } footer: {
                    Text("支持 Departures.to、任意包含 testflight.apple.com/join/… 链接的网页或 Markdown 清单，以及 JSON 格式公开源。")
                }

                if let errorMessage {
                    Section {
                        InlineIssue(message: errorMessage)
                    }
                }
            }
            .toolPage()
            .navigationTitle("添加 TF 公开源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("添加") { submit() }
                            .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .compatPresentationDetents([.large])
        .compatibleFormSheetSizing()
    }

    private func submit() {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                _ = try await manager.addSource(url: urlText, customName: nameText)
                UX.success()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Browse Apps Inside a TF Source

struct TFSourceBrowseView: View {
    let source: TFSourceFeed
    @ObservedObject private var manager = TFInviteManager.shared
    @State private var searchText = ""
    @State private var onlyPossiblyOpen = false
    @State private var selectedItem: TFSourceItem?
    @State private var refreshError: String?

    private var items: [TFSourceItem] {
        manager.sourceItems[source.id] ?? []
    }

    private var hasStatusHints: Bool {
        items.contains { $0.statusHint != nil }
    }

    private var filteredItems: [TFSourceItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            if onlyPossiblyOpen && item.statusHint == "full" {
                return false
            }
            if query.isEmpty { return true }
            if item.name.localizedCaseInsensitiveContains(query) { return true }
            if let summary = item.summary, summary.localizedCaseInsensitiveContains(query) { return true }
            if let code = item.code, code.localizedCaseInsensitiveContains(query) { return true }
            if item.tags.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
            return false
        }
    }

    var body: some View {
        List {
            if let refreshError {
                Section {
                    InlineIssue(message: refreshError) {
                        UX.feedback()
                        Task { await reload() }
                    }
                }
            }

            Section {
                if filteredItems.isEmpty && manager.loadingSourceIDs.contains(source.id) {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在加载公开源…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                } else if filteredItems.isEmpty {
                    Text(searchText.isEmpty ? "该公开源暂无可显示的 TestFlight 应用" : "未找到匹配的应用")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredItems) { item in
                        Button {
                            UX.feedback()
                            selectedItem = item
                        } label: {
                            sourceItemRow(item)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                HStack {
                    Text("\(filteredItems.count) 个应用")
                        .monospacedDigit()
                        .compatibleNumericTransition()
                    if onlyPossiblyOpen {
                        Spacer()
                        Text("已隐藏已满")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .toolPage()
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索应用、分类或邀请码")
        .toolbar {
            if hasStatusHints {
                ToolbarItem(placement: .compatibleTopBarTrailing) {
                    Button {
                        UX.feedback()
                        onlyPossiblyOpen.toggle()
                    } label: {
                        Image(systemName: onlyPossiblyOpen ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .compatibleSymbolBounce(value: onlyPossiblyOpen)
                    }
                    .accessibilityLabel("隐藏源标记为已满的应用")
                }
            }
        }
        .refreshable {
            await reload()
        }
        .task {
            if items.isEmpty {
                await reload()
            }
        }
        .sheet(item: $selectedItem) { item in
            TFSourceAppDetailSheet(item: item, sourceName: source.name)
        }
    }

    private func sourceItemRow(_ item: TFSourceItem) -> some View {
        let watchedItem = item.code.flatMap { code in manager.watched.first { $0.code == code } }
        let iconURL = item.iconURL ?? watchedItem?.iconURL ?? manager.resolvedIconURL(for: item.code)
        return HStack(spacing: 12) {
            TFRemoteIcon(urlString: iconURL, size: 48)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let summary = item.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let watchedItem {
                        TFAvailabilityBadge(availability: watchedItem.availability)
                    } else if item.statusHint == "full" {
                        TagBadge(text: "可能已满", tint: .orange)
                    } else if item.statusHint == "open" {
                        TagBadge(text: "可能有名额", tint: .green)
                    }
                    if !item.tags.isEmpty {
                        Text(item.tags.joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let code = item.code {
                        Text(verbatim: code)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            DisclosureChevron()
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onAppear {
            if iconURL == nil, let code = item.code {
                manager.requestIconResolution(for: code)
            }
        }
    }

    private func reload() async {
        refreshError = nil
        do {
            try await manager.refreshSource(source.id)
        } catch {
            guard !isCancellation(error) else { return }
            refreshError = error.localizedDescription
        }
    }
}

// MARK: - Source Item Live Inspection & Join Sheet

private struct TFSourceAppDetailSheet: View {
    let item: TFSourceItem
    let sourceName: String

    @EnvironmentObject private var store: ToolStore
    @ObservedObject private var manager = TFInviteManager.shared
    @ObservedObject private var tfModel = TFHomeModel.shared
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    @State private var loading = true
    @State private var probe: TFInviteProbeResult?
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var joining = false

    private var activeAccountMask: String? {
        guard tfModel.activeSession != nil, !tfModel.email.isEmpty else { return nil }
        return TFHomeModel.mask(tfModel.email)
    }

    var body: some View {
        CompatStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        TFRemoteIcon(urlString: probe?.iconURL ?? item.iconURL, size: 64)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(probe?.appName ?? item.name)
                                .font(.title3.weight(.semibold))
                                .lineLimit(2)
                            if let probe {
                                HStack(spacing: 6) {
                                    TFAvailabilityBadge(availability: probe.availability)
                                    Text(verbatim: probe.code)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            } else if loading {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("正在解析邀请链接并实时检测名额…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    if let summary = item.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if !item.tags.isEmpty {
                        Text(item.tags.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    if let statusMsg = probe?.statusMessage, !statusMsg.isEmpty, probe?.availability != .open {
                        Text(statusMsg)
                    }
                }

                if let successMessage {
                    Section {
                        Label(successMessage, systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                }

                if let errorMessage {
                    Section {
                        InlineIssue(message: errorMessage) {
                            Task { await loadLiveStatus() }
                        }
                    }
                }

                if let probe {
                    let hasActiveSession = tfModel.activeSession != nil
                    // Dedicated primary CTA section with clean vertical separation.
                    if probe.availability == .open {
                        Section {
                            if hasActiveSession {
                                Button {
                                    accept(probe: probe)
                                } label: {
                                    HStack {
                                        Spacer()
                                        if joining {
                                            ProgressView().tint(UX.onAccent)
                                        } else {
                                            Text("接受邀请加入 TestFlight")
                                        }
                                        Spacer()
                                    }
                                }
                                .buttonStyle(PrimaryButtonStyle(isLoading: joining))
                                .disabled(joining)
                                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                                .listRowBackground(Color.clear)
                            } else {
                                Button {
                                    UX.tapLight()
                                    openURL(TFInviteLink.appSchemeURL(for: probe.code))
                                } label: {
                                    HStack {
                                        Spacer()
                                        Text("在官方 TestFlight 中打开")
                                        Spacer()
                                    }
                                }
                                .buttonStyle(PrimaryButtonStyle())
                                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                                .listRowBackground(Color.clear)
                            }
                        } footer: {
                            if let masked = activeAccountMask {
                                Text("将使用当前 TestFlight 账号（\(masked)）接受邀请。")
                            } else {
                                Text("当前未登录 TestFlight，请先返回 TestFlight 主页验证一次即可在应用内直接加入，或点上方在官方 TestFlight 中打开。")
                            }
                        }
                    } else if probe.availability == .full || probe.availability == .closed {
                        let watched = manager.watched.contains { $0.code == probe.code }
                        Section {
                            Button {
                                addToWatch(probe: probe)
                            } label: {
                                HStack {
                                    Spacer()
                                    Text(watched ? "更新自动监测" : "加入自动监测")
                                    Spacer()
                                }
                            }
                            .buttonStyle(PrimaryButtonStyle())
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                        }
                    }

                    // Secondary actions in their own crisp rounded card.
                    Section {
                        if probe.availability == .open {
                            let watched = manager.watched.contains { $0.code == probe.code }
                            Button {
                                addToWatch(probe: probe)
                            } label: {
                                Label(watched ? "更新自动监测" : "加入自动监测",
                                      systemImage: "bell.badge")
                            }
                        }

                        if probe.availability != .open || hasActiveSession {
                            Button {
                                UX.tapLight()
                                openURL(TFInviteLink.appSchemeURL(for: probe.code))
                            } label: {
                                Label("在官方 TestFlight 中打开", systemImage: "arrow.up.forward.app")
                            }
                        }

                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = TFInviteLink.joinURL(for: probe.code).absoluteString
                            UX.feedback()
                            successMessage = AppText.text("已复制到剪贴板")
                            #endif
                        } label: {
                            Label("复制邀请链接", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
            .toolPage()
            .navigationTitle("测试详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await loadLiveStatus()
            }
        }
        .compatPresentationDetents([.medium, .large])
        .compatPresentationDragIndicator(.visible)
        .compatibleFormSheetSizing()
    }

    private func addToWatch(probe: TFInviteProbeResult) {
        UX.feedback()
        let shouldMonitor = probe.availability != .joined && probe.availability != .alreadyJoined
        manager.upsertWatch(
            code: probe.code,
            appName: probe.appName ?? item.name,
            iconURL: probe.iconURL ?? item.iconURL,
            sourceName: sourceName,
            probe: probe,
            autoJoin: true,
            isMonitoring: shouldMonitor
        )
        if shouldMonitor && !manager.isForegroundMonitoring {
            manager.startForegroundMonitor()
        }
        successMessage = shouldMonitor
            ? AppText.text("已加入名额监测并开启前台监测")
            : AppText.text("已添加到名额监测列表（有空位时自动加入）")
    }

    private func loadLiveStatus() async {
        loading = true
        errorMessage = nil
        defer { loading = false }

        do {
            let input = item.code ?? item.detailURL ?? ""
            probe = try await manager.resolveAndInspect(input: input)
        } catch {
            guard !isCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func accept(probe: TFInviteProbeResult) {
        guard !joining else { return }
        errorMessage = nil
        successMessage = nil

        guard tfModel.activeSession != nil else {
            errorMessage = AppText.text("当前未激活 TestFlight 会话，请先返回 TestFlight 主页完成登录验证，或点「在官方 TestFlight 中打开」。")
            return
        }

        joining = true
        Task {
            defer { joining = false }
            let outcome = await manager.joinNow(code: probe.code, appNameHint: probe.appName ?? item.name)
            switch outcome {
            case .joined(let name):
                UX.success()
                let title = name ?? probe.appName ?? item.name
                successMessage = AppText.text("已成功接受「\(title)」测试邀请，返回 TestFlight 列表即可查看。")
                self.probe = TFInviteProbeResult(
                    code: probe.code, availability: .joined, appName: title,
                    iconURL: probe.iconURL ?? item.iconURL, statusMessage: nil, checkedAt: Date()
                )
            case .alreadyJoined(let name):
                UX.success()
                let title = name ?? probe.appName ?? item.name
                successMessage = AppText.text("当前账号已加入「\(title)」的 TestFlight 测试。")
                self.probe = TFInviteProbeResult(
                    code: probe.code, availability: .alreadyJoined, appName: title,
                    iconURL: probe.iconURL ?? item.iconURL, statusMessage: nil, checkedAt: Date()
                )
            case .full(let msg):
                UX.warning()
                errorMessage = msg ?? AppText.text("此 Beta 版本的测试员已满，可点击下方加入自动监测。")
            case .closed(let msg):
                UX.warning()
                errorMessage = msg ?? AppText.text("此 Beta 版本目前不接受新测试员。")
            case .invalid(let msg):
                UX.warning()
                errorMessage = msg ?? AppText.text("邀请链接不存在或已失效。")
            case .sessionExpired:
                UX.warning()
                errorMessage = AppText.text("TestFlight 会话已过期，请返回 TestFlight 主页重新验证后再试。")
            case .failed(_, let msg):
                UX.warning()
                errorMessage = AppText.text("接受邀请失败：\(msg)")
            }
        }
    }
}

// MARK: - Shared Small Components

private struct TFAvailabilityBadge: View {
    let availability: TFInviteAvailability

    var body: some View {
        switch availability {
        case .open:
            TagBadge(text: "有名额", tint: .green)
        case .full:
            TagBadge(text: "已满员", tint: .orange)
        case .closed:
            TagBadge(text: "未开放", tint: .secondary)
        case .invalid:
            TagBadge(text: "已失效", tint: .red)
        case .rateLimited:
            TagBadge(text: "稍后重试", tint: .orange)
        case .joined:
            TagBadge(text: "已加入", tint: UX.tint)
        case .alreadyJoined:
            TagBadge(text: "测试中", tint: UX.tint)
        case .unknown:
            TagBadge(text: "待检测", tint: .secondary)
        }
    }
}

private struct TFRemoteIcon: View {
    let urlString: String?
    let size: CGFloat

    var body: some View {
        AppIcon(url: urlString.flatMap(URL.init(string:)), size: size, isTestFlight: true)
    }
}

#endif
