import SwiftUI
import UniformTypeIdentifiers

struct InstallationSettingsView: View {
    // Encode the fragment explicitly because iOS 16 URL parsing requires it.
    static let helpURL = URL(string: "https://github.com/mengangs/ipadn#%E5%AE%89%E8%A3%85%E4%B8%8B%E8%BD%BD%E7%9A%84%E5%BA%94%E7%94%A8")

    @EnvironmentObject private var store: ToolStore
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var deferredCertificateData: Data?
    @State private var deferredImportIssue: String?
    @State private var hasLocalProfile = false
    @State private var replacingCertificate = false
    @State private var password = ""
    @State private var certificateName = Self.notImported
    /// Stored value, not display text: the certificate is either present or not.
    nonisolated private static let notImported = "未导入"
    @State private var issue: String?
    @State private var busy = false
    /// Which action is running, shown with a spinner on its own row.
    @State private var working: Action?
    @State private var checkTask: Task<Void, Never>?
    private enum Action { case create, profile, check, connection }
    /// What the file picker is importing.
    private enum ImportKind { case certificate, pairingFile }
    private enum ActiveSheet: Identifiable {
        case pairingGuide
        case installHelp
        case importFile(ImportKind)
        case certificatePassword(Data)

        var id: String {
            switch self {
            case .pairingGuide: return "pairing-guide"
            case .installHelp: return "install-help"
            case .importFile(.certificate): return "import-certificate"
            case .importFile(.pairingFile): return "import-pairing-file"
            case .certificatePassword: return "certificate-password"
            }
        }
    }
    @State private var activeSheet: ActiveSheet?
    @State private var hasRemotePairingFile = NativeInstaller.hasRemotePairingFile
    @State private var hasClassicPairingFile = NativeInstaller.hasClassicPairingFile
    @State private var pairingExpanded = false
    @State private var removingPairingTarget: NativeInstaller.PairingKind?
    @State private var removingPairingFile = false
    private var hasPairingFile: Bool { hasRemotePairingFile || hasClassicPairingFile }
    private func refreshPairingState() {
        hasRemotePairingFile = NativeInstaller.hasRemotePairingFile
        hasClassicPairingFile = NativeInstaller.hasClassicPairingFile
    }
    @State private var isNarrowWidth = false
    @State private var connectionDiagnostic: NativeInstaller.ConnectionDiagnostic?
    @StateObject private var pairing = OnDevicePairing()
    @ObservedObject private var loopback = BuiltInLoopbackManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var showingPairingGuide: Bool {
        if case .pairingGuide = activeSheet { return true }
        return false
    }
    private var showingCertificatePassword: Bool {
        if case .certificatePassword = activeSheet { return true }
        return false
    }
    private enum Method: Hashable { case native, automatic, localCertificate, proxy }
    private var method: Binding<Method> {
        Binding(get: {
            store.settings.usesNativeInstallation ? .native
                : store.settings.automaticInstallation ? .automatic
                : store.settings.localInstallation ? .localCertificate : .proxy
        }, set: { value in
            UX.feedback()
            // The other choices are kept, so leaving native returns to them.
            store.settings.nativeInstallation = value == .native
            guard value != .native else { return }
            store.settings.automaticInstallation = value == .automatic
            if value != .automatic { store.settings.localInstallation = value == .localCertificate }
        })
    }
    var body: some View {
        Form {
            // Segments use short names so four of them fit in every
            // language; the section below each one gives the full name.
            Section {
                if dynamicTypeSize.isAccessibilitySize || isNarrowWidth {
                    Picker("安装方式", selection: method) {
                        Text("一键安装").tag(Method.automatic)
                        if NativeInstaller.isAvailable { Text("原生安装").tag(Method.native) }
                        Text("本机证书").tag(Method.localCertificate)
                        Text("代理服务").tag(Method.proxy)
                    }
                    .pickerStyle(.menu)
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous))
                    .accessibilityIdentifier("installation.method")
                } else {
                    Picker("安装方式", selection: method) {
                        Text("安装方式·一键").tag(Method.automatic)
                        if NativeInstaller.isAvailable { Text("安装方式·原生").tag(Method.native) }
                        Text("安装方式·证书").tag(Method.localCertificate)
                        Text("安装方式·代理").tag(Method.proxy)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("installation.method")
                }
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            if store.settings.usesNativeInstallation {
                if !NativeInstaller.isSystemVersionSupported {
                    Section {
                        InlineIssue(message: AppText.text("原生安装需要 iOS 16.0 及以上系统。当前系统请改用「一键安装」或「本机证书」。"))
                    }
                }

                // Card 1: Local channel (live Wi-Fi direct / loopback status + built-in toggle)
                if NativeInstaller.isSystemVersionSupported || hasClassicPairingFile {
                    Section {
                        LabeledContent {
                            liveLoopbackBadge
                        } label: {
                            flatRowLabel(hasClassicPairingFile ? "本机通道" : "本机回环", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityIdentifier("installation.loopback-live-status")
                        if NativeInstaller.isSystemVersionSupported {
                            if BuiltInLoopbackManager.isSupported {
                                Toggle(isOn: builtInLoopbackBinding) {
                                    HStack(spacing: 12) {
                                        Image(systemName: "network")
                                            .font(.body)
                                            .foregroundStyle(.primary)
                                            .frame(width: 24, alignment: .center)
                                            .accessibilityHidden(true)
                                        HStack(spacing: 8) {
                                            Text("内置回环")
                                            if loopback.busy || loopback.isTransitioning {
                                                ProgressView().controlSize(.small)
                                            }
                                        }
                                    }
                                }
                                .disabled(loopback.busy || loopback.isTransitioning || busy)
                                .microHintPopover(
                                    id: .installBuiltInLoopback,
                                    message: "开启内置回环会断开当前 VPN；无 Wi‑Fi 时先开回环再临时关闭蜂窝数据即可免飞行模式安装",
                                    symbol: "network",
                                    arrowEdge: .top,
                                    when: hasRemotePairingFile && !hasClassicPairingFile && BuiltInLoopbackManager.isSupported && store.settings.usesNativeInstallation
                                )
                                .accessibilityIdentifier("installation.builtin-loopback-toggle")
                                if let error = loopback.lastError, !error.isEmpty {
                                    Text(verbatim: error)
                                        .font(.footnote)
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else {
                                LabeledContent {
                                    TagBadge(text: "不可用", tint: .secondary)
                                } label: {
                                    flatRowLabel("内置回环", systemImage: "network")
                                }
                                .accessibilityIdentifier("installation.builtin-loopback-unavailable")
                            }
                        }
                    } footer: {
                        if hasClassicPairingFile {
                            Text("已导入经典配对文件：连接 Wi-Fi 或在蜂窝网络下开启「个人热点」时均可走免回环直连，无需开启 VPN 或回环，也不会中断当前代理。无 Wi-Fi 且未开热点时可按需开启内置回环搭配远程配对。")
                        } else if BuiltInLoopbackManager.isSupported {
                            Text("开启内置回环会断开当前 VPN。已用其他工具连接 10.7.0.1 时，请保持关闭。")
                        } else {
                            Text("当前签名未包含网络扩展权限，无法开启内置回环。可导入经典配对文件在 Wi-Fi 或个人热点下免回环直连，或使用代理工具回环 / LocalDevVPN 连接 10.7.0.1。")
                        }
                    }
                }

                // Card 2: Pairing (status + native flat expandable sibling rows)
                Section {
                    if hasPairingFile {
                        Button {
                            UX.feedback()
                            withAnimation(UX.Motion.layout(reduceMotion)) {
                                pairingExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                flatRowLabel("本机配对", systemImage: "iphone")
                                Spacer(minLength: 8)
                                pairingStatusBadge
                                DisclosureChevron(rotated: pairingExpanded)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("installation.pairing-status")
                        .accessibilityValue(pairingExpanded ? AppText.text("已展开") : AppText.text("已收起"))
                        if pairingExpanded {
                            pairingActions
                        }
                    } else {
                        HStack(spacing: 10) {
                            flatRowLabel("本机配对", systemImage: "iphone")
                            Spacer(minLength: 8)
                            pairingStatusBadge
                        }
                        .microHintPopover(
                            id: .installPairingRequired,
                            message: "首次原生安装需完成一次本机配对，点按下方可开始配对或导入配对文件",
                            symbol: "iphone",
                            arrowEdge: .top,
                            when: !hasPairingFile && store.settings.usesNativeInstallation
                        )
                        .accessibilityIdentifier("installation.pairing-status")
                        pairingActions
                    }
                    if pairing.phase != .idle, !showingPairingGuide {
                        PairingStatusRow(phase: pairing.phase)
                        if pairing.phase.isActive {
                            Button("取消配对", role: .destructive) { pairing.cancel() }
                                .frame(maxWidth: .infinity)
                                .accessibilityIdentifier("installation.pairing-cancel")
                        }
                    }
                } footer: {
                    if !hasClassicPairingFile {
                        Text("免回环直连（Wi-Fi / 个人热点）需用电脑 USB 导出一次经典配对文件（如 JitterbugPair、idevicepair 或 pymobiledevice3）并点「导入配对文件」；本机 6 位码配对生成的是远程配对，仅用于 10.7.0.1 回环。两种配对可同时保留。")
                    } else if hasRemotePairingFile {
                        Text("已同时具备免回环直连与 10.7.0.1 回环双通道：连接 Wi-Fi 或开启个人热点时优先免回环直连，否则自动回退至本机回环。")
                    } else if NativeInstaller.usesRemotePairing {
                        Text("已具备免回环直连能力（Wi-Fi / 个人热点）。如需在无 Wi-Fi 且未开热点时使用 10.7.0.1 回环，可再补充一次本机配对或导入远程配对文件。")
                    }
                }

                // Card 3: Helper actions (diagnostics + help)
                Section {
                    Button { checkConnection(manual: true) } label: {
                        actionLabel(hasPairingFile ? "检查通道与连接" : "前置检查回环",
                                    systemImage: "checkmark.shield",
                                    action: .connection)
                    }
                    .foregroundStyle(.primary)
                    .disabled(busy || loopback.busy || loopback.isTransitioning || (!NativeInstaller.isSystemVersionSupported && !hasClassicPairingFile))
                    .accessibilityIdentifier("installation.native-check")
                    if let diag = connectionDiagnostic {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: diag.isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(diag.isHealthy ? UX.Semantic.positiveText : UX.Semantic.warningText)
                                Text(verbatim: diag.title)
                                    .font(.subheadline.weight(.semibold))
                            }
                            diagnosticChecklistView(for: diag)
                            if !diag.summary.isEmpty {
                                Text(verbatim: diag.summary)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !diag.advice.isEmpty {
                                Text(verbatim: diag.advice)
                                    .font(.footnote)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if case .loopbackUnreachable = diag.status,
                               BuiltInLoopbackManager.isSupported,
                               !loopback.isConnected {
                                Button("开启内置回环并重测") {
                                    UX.tapLight()
                                    Task {
                                        if await loopback.startAndWait() {
                                            UX.success()
                                            checkConnection(manual: true)
                                        } else {
                                            UX.warning()
                                        }
                                    }
                                }
                                .buttonStyle(CapsuleButtonStyle(filled: true))
                                .disabled(loopback.busy || loopback.isTransitioning || busy)
                                .padding(.top, 2)
                                .accessibilityIdentifier("installation.builtin-loopback-quick-start")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    Button { activeSheet = .installHelp } label: {
                        HStack(spacing: 10) {
                            flatRowLabel("安装帮助", systemImage: "questionmark.circle")
                            Spacer()
                            DisclosureChevron()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("installation.help")
                } footer: {
                    Text("通过系统自带的安装服务直接安装，效果与用电脑安装相同：App Store 可识别并正常更新，可直接覆盖同应用且保留数据，安装包不会离开这台设备。")
                        .padding(.bottom, 16)
                }
            } else if store.settings.automaticInstallation {
                Section {
                    Label("无需描述文件或证书", systemImage: "checkmark.seal")
                    Label("安装包不会离开这台设备", systemImage: "iphone")
                } header: { Text("一键安装（推荐）") } footer: {
                    Text("安装时需要联网。安装完成前请勿退出 iPadn。使用代理工具时，请为 api.palera.in 添加直连（DIRECT）规则。")
                }
            } else if store.settings.localInstallation {
                Section {
                    TextField("服务器地址", text: $store.settings.localInstallHost)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    LabeledContent("证书", value: certificateName == Self.notImported ? AppText.text("未导入") : certificateName)
                    Button {
                        if certificateName == Self.notImported { createLocalCertificate() }
                        else { replacingCertificate = true }
                    } label: { actionLabel("创建证书", systemImage: "lock.shield", action: .create) }
                    .disabled(busy).accessibilityIdentifier("installation.create-certificate")
                    if hasLocalProfile {
                        Button { installProfile() } label: {
                            actionLabel("安装描述文件", systemImage: "doc.badge.gearshape", action: .profile)
                        }
                        .disabled(busy).accessibilityIdentifier("installation.local-profile")
                    }
                    Button("导入证书", systemImage: "square.and.arrow.down") { activeSheet = .importFile(.certificate) }
                        .accessibilityIdentifier("installation.certificate")
                    Button { checkCertificate() } label: { actionLabel("检查证书", systemImage: "checkmark.shield", action: .check) }
                        .disabled(busy)
                } header: { Text("本机证书") } footer: {
                    Text("此证书仅用于本机 HTTPS 安装清单服务，并非企业签名或个人自签的 .p12 签名证书。首次使用直接点「创建证书」并安装描述文件，然后在「设置 › 通用 › 关于本机 › 证书信任设置」中开启信任即可。使用代理工具时，请为 ipadn.localtest.me 添加直连（DIRECT）规则。")
                }
            } else {
                Section {
                    TextField("清单服务地址", text: $store.settings.plistServer)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: { Text("代理服务") } footer: {
                    Text("适用于已配置 Surge、Loon 等代理规则的用户。")
                }
            }
            if !store.settings.usesNativeInstallation, let helpURL = Self.helpURL {
                Section {
                    Link("安装帮助", destination: helpURL)
                        .accessibilityIdentifier("installation.help")
                }
            }
        }
        .toolPage()
        .navigationTitle("安装设置").navigationBarTitleDisplayMode(.inline)
            .task {
                let tryImportPairing = store.settings.usesNativeInstallation && !hasPairingFile
                async let certLoad = refreshCertificate()
                if store.settings.usesNativeInstallation { loopback.startLiveMonitoring() }
                async let pairingImported = Task.detached(priority: .userInitiated) { () -> Result<NativeInstaller.PairingKind?, Error> in
                    guard tryImportPairing else { return .success(nil) }
                    return Result { try NativeInstaller.importPairingFileFromDocuments() }
                }.value
                await certLoad
                guard !Task.isCancelled else { return }
                if case .success(let kind?) = await pairingImported {
                    refreshPairingState()
                    loopback.scheduleLiveLoopbackRefresh(delayNanoseconds: 100_000_000)
                    store.infoMessage = kind == .classic
                        ? AppText.text("已从 iPadn 文件夹导入经典配对文件（Wi-Fi 或个人热点免回环直连可用），可点按「检查通道与连接」。")
                        : AppText.text("已从 iPadn 文件夹导入远程配对文件。请先开启内置回环或连接本机回环，再点按「检查通道与连接」。")
                }
            }
            .onDisappear {
                checkTask?.cancel(); checkTask = nil
                loopback.stopLiveMonitoring()
            }
            .compatibleOnChange(of: loopback.isConnected) { connected in
                connectionDiagnostic = nil
                if !connected && working == .connection { checkTask?.cancel() }
            }
            .compatibleOnChange(of: loopback.liveState) { state in
                guard let result = connectionDiagnostic else { return }
                switch (state, result.status) {
                case (.disconnected, .loopbackUnreachable), (.disconnected, .systemUnsupported): break
                case (.checking, _), (.disconnected, _), (_, .loopbackUnreachable): connectionDiagnostic = nil
                default: break
                }
            }
            .compatibleOnChange(of: store.settings.usesNativeInstallation) { enabled in
                connectionDiagnostic = nil
                if working == .connection { checkTask?.cancel() }
                if enabled {
                    loopback.startLiveMonitoring()
                } else {
                    loopback.stopLiveMonitoring()
                }
            }
            .compatibleOnChange(of: scenePhase) { phase in
                if phase != .active, working == .profile { working = nil }
                if phase == .active {
                    refreshPairingState()
                    if store.settings.usesNativeInstallation {
                        loopback.scheduleLiveLoopbackRefresh(delayNanoseconds: 200_000_000)
                    } else {
                        Task { await loopback.refreshStatus() }
                    }
                    if store.settings.usesNativeInstallation && !hasPairingFile {
                        Task {
                            let imported = (try? await Task.detached(priority: .userInitiated) {
                                try NativeInstaller.importPairingFileFromDocuments()
                            }.value) ?? nil
                            if let kind = imported {
                                refreshPairingState()
                                store.pairingFileRevision &+= 1
                                loopback.scheduleLiveLoopbackRefresh(delayNanoseconds: 100_000_000)
                                store.infoMessage = kind == .classic
                                    ? AppText.text("已从 iPadn 文件夹导入经典配对文件（Wi-Fi 或个人热点免回环直连可用），可点按「检查通道与连接」。")
                                    : AppText.text("已从 iPadn 文件夹导入远程配对文件。请先开启内置回环或连接本机回环，再点按「检查通道与连接」。")
                            }
                        }
                    }
                }
            }
            .compatibleOnChange(of: store.pairingFileRevision) { _ in
                connectionDiagnostic = nil
                if working == .connection { checkTask?.cancel() }
                refreshPairingState()
                if store.settings.usesNativeInstallation {
                    loopback.scheduleLiveLoopbackRefresh(delayNanoseconds: 100_000_000)
                }
            }
            .compatibleOnChange(of: pairing.phase) { phase in
                if phase == .finished {
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    store.infoMessage = AppText.text("配对完成。安装前请先开启内置回环或连接本机回环，可点按「检查通道与连接」确认。")
                }
            }
            .sheet(item: $activeSheet, onDismiss: {
                if !showingCertificatePassword { password = "" }
                scheduleImportPresentation()
            }) { sheet in
                switch sheet {
                case .pairingGuide:
                    PairingGuideView(pairing: pairing)
                        .compatPresentationDetents([.medium, .large])
                        .compatibleFormSheetSizing()
                        .interactiveDismissDisabled(pairing.phase.isActive)
                case .installHelp:
                    NativeInstallHelpSheet(helpURL: Self.helpURL)
                        .compatPresentationDetents([.large])
                        .compatibleFormSheetSizing()
                case .importFile(let kind):
                    // Pairing files come as .plist, .mobiledevicepairing, .rppairing or no extension at all.
                    // UIKit UIDocumentPickerViewController(asCopy: true) works reliably in self-signed & LiveContainer environments.
                    DocumentImportPicker(
                        contentTypes: kind == .pairingFile
                            ? [.propertyList, .xml, .data, .item]
                            : [.pkcs12, .data, .item]
                    ) { urls in
                        handlePickedFile(urls.first, kind: kind)
                    }
                    .ignoresSafeArea()
                case .certificatePassword(let data):
                    CompatStack {
                        Form {
                            Section { SecureField("证书密码（可留空）", text: $password) } footer: {
                                Text("仅用于本机 HTTPS 安装清单服务（并非企业/个人签名证书），仅保存在这台设备上。")
                            }
                            if let issue { Section { Text(issue).foregroundStyle(.secondary) } }
                        }
                        .toolPage()
                        .navigationTitle("导入证书").navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("取消") { activeSheet = nil; password = ""; issue = nil } }
                                ToolbarItem(placement: .confirmationAction) { Button("导入") { saveCertificate(data) } }
                            }
                    }
                    .compatPresentationDetents([.large])
                    .compatibleFormSheetSizing()
                }
            }
            .compatibleOnGeometryChange(for: Bool.self) { $0.size.width > 1 && $0.size.width < 360 } action: { narrow in
                if isNarrowWidth != narrow { isNarrowWidth = narrow }
            }
            .actionConfirmation(
                isPresented: $removingPairingFile,
                title: removingPairingTarget == .classic ? "移除经典配对文件？" : removingPairingTarget == .remote ? "移除远程配对文件？" : "移除配对文件？",
                message: "之后使用对应原生安装通道需要重新导入。",
                confirmTitle: "移除",
                destructive: true
            ) {
                let target = removingPairingTarget
                removingPairingTarget = nil
                do {
                    try NativeInstaller.removePairingFile(target)
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    store.infoMessage = AppText.text("配对文件已移除。")
                } catch { issue = error.localizedDescription }
            }
            .actionConfirmation(isPresented: $replacingCertificate, title: "重新创建证书？", message: "需要重新安装并信任新的描述文件。", confirmTitle: "重新创建", destructive: false) { createLocalCertificate() }
            .alert("安装设置", isPresented: Binding(get: { issue != nil && !showingCertificatePassword }, set: { if !$0 { issue = nil } })) {
                Button("知道了", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
    }
    private func handlePickedFile(_ url: URL?, kind: ImportKind) {
        activeSheet = nil
        guard let url else { return }
        Task {
            do {
                if kind == .pairingFile {
                    let data = try await Task.detached(priority: .userInitiated) {
                        try DocumentImportReader.readData(
                            from: url,
                            maxBytes: 64 * 1024,
                            tooLargeError: ToolError.message(AppText.text("这不是有效的配对文件。"))
                        )
                    }.value
                    let kind = try NativeInstaller.importPairingFile(data)
                    refreshPairingState()
                    pairingExpanded = false
                    MicroHintStore.shared.complete(.installPairingRequired)
                    store.pairingFileRevision &+= 1
                    store.infoMessage = kind == .classic
                        ? AppText.text("已导入经典配对文件（Wi-Fi 或个人热点免回环直连可用），可点按「检查通道与连接」。")
                        : AppText.text("已导入远程配对文件。请先开启内置回环或连接本机回环，再点按「检查通道与连接」。")
                    return
                }
                let data = try await Task.detached(priority: .userInitiated) {
                    try DocumentImportReader.readData(
                        from: url,
                        maxBytes: 2 * 1024 * 1024,
                        tooLargeError: ToolError.message(AppText.text("请选择 .p12 或 .pfx 证书文件"))
                    )
                }.value
                deferredCertificateData = data
                scheduleImportPresentation()
            } catch {
                deferredImportIssue = error.localizedDescription
                scheduleImportPresentation()
            }
        }
    }
    private func scheduleImportPresentation() {
        guard activeSheet == nil, (deferredCertificateData != nil || deferredImportIssue != nil) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard activeSheet == nil else { return }
            if let data = deferredCertificateData {
                deferredCertificateData = nil
                deferredImportIssue = nil
                password = ""
                issue = nil
                activeSheet = .certificatePassword(data)
            } else if let pendingIssue = deferredImportIssue {
                deferredImportIssue = nil
                issue = pendingIssue
            }
        }
    }
    private enum DiagnosticStepState {
        case pass, warn, fail, skipped
        var symbol: String {
            switch self {
            case .pass: return "checkmark.circle.fill"
            case .warn: return "exclamationmark.circle.fill"
            case .fail: return "xmark.circle.fill"
            case .skipped: return "minus.circle"
            }
        }
        var color: Color {
            switch self {
            case .pass: return UX.Semantic.positiveText
            case .warn: return UX.Semantic.warningText
            case .fail: return UX.Semantic.dangerText
            case .skipped: return .secondary
            }
        }
    }

    private struct DiagnosticStepRow: Identifiable {
        let id: String
        let title: String
        let detail: String
        let state: DiagnosticStepState
    }

    private func diagnosticSteps(for diag: NativeInstaller.ConnectionDiagnostic) -> [DiagnosticStepRow] {
        switch diag.status {
        case .systemUnsupported:
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("需 iOS 16.0+"), state: .fail),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: hasPairingFile ? AppText.text("已导入") : AppText.text("未配对"), state: .skipped),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: AppText.text("未检测"), state: .skipped),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("未检测"), state: .skipped)
            ]
        case .readyDirect(let viaHotspot):
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("经典配对"), detail: AppText.text("已就绪"), state: .pass),
                .init(id: "loopback", title: viaHotspot ? AppText.text("热点免回环直连") : AppText.text("Wi-Fi 免回环直连"), detail: AppText.text("已连通"), state: .pass),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("已连通"), state: .pass)
            ]
        case .directNeedsWiFi:
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("经典配对"), detail: AppText.text("已导入"), state: .pass),
                .init(id: "loopback", title: AppText.text("免回环直连"), detail: AppText.text("未连接 Wi-Fi 或热点"), state: .fail),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("待连接 Wi-Fi 或热点"), state: .skipped)
            ]
        case .directPairingInvalid:
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("经典配对"), detail: AppText.text("凭证失效或不匹配"), state: .fail),
                .init(id: "loopback", title: AppText.text("免回环直连"), detail: AppText.text("已响应"), state: .pass),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("鉴权失败"), state: .fail)
            ]
        case .ready(let port, let discovered):
            let portText = discovered ? AppText.text("端口 \(String(port))") : AppText.text("默认端口 \(String(port))")
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: AppText.text("已就绪"), state: .pass),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: portText, state: .pass),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("已连通"), state: .pass)
            ]
        case .loopbackReadyNeedsPairing(let port, let discovered):
            let portText = discovered ? AppText.text("端口 \(String(port))") : AppText.text("默认端口 \(String(port))")
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: AppText.text("待完成配对"), state: .warn),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: portText, state: .pass),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("待配对后验证"), state: .skipped)
            ]
        case .loopbackUnreachable(let port, let sawRemotePeersOnly):
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: hasPairingFile ? AppText.text("已就绪") : AppText.text("尚未配对"), state: hasPairingFile ? .pass : .warn),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: sawRemotePeersOnly ? AppText.text("仅发现局域网其他设备") : AppText.text("端口 \(String(port)) 不可达"), state: .fail),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("待回环连通"), state: .skipped)
            ]
        case .pairingInvalid:
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: AppText.text("凭证失效或不匹配"), state: .fail),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: AppText.text("已响应"), state: .pass),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("鉴权失败"), state: .fail)
            ]
        case .tunnelFailed:
            return [
                .init(id: "os", title: AppText.text("系统版本"), detail: AppText.text("支持原生安装"), state: .pass),
                .init(id: "pairing", title: AppText.text("本机配对"), detail: hasPairingFile ? AppText.text("已导入") : AppText.text("未配对"), state: hasPairingFile ? .pass : .warn),
                .init(id: "loopback", title: AppText.text("10.7.0.1 回环"), detail: AppText.text("握手超时或中断"), state: .fail),
                .init(id: "handshake", title: AppText.text("安装通道握手"), detail: AppText.text("通道未建立"), state: .fail)
            ]
        }
    }

    @ViewBuilder
    private func diagnosticChecklistView(for diag: NativeInstaller.ConnectionDiagnostic) -> some View {
        let steps = diagnosticSteps(for: diag)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(steps) { step in
                HStack(spacing: 8) {
                    Image(systemName: step.state.symbol)
                        .font(.footnote)
                        .foregroundStyle(step.state.color)
                        .frame(width: 16)
                    Text(verbatim: step.title)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 8)
                    Text(verbatim: step.detail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: UX.Radius.inset, style: .continuous))
        .accessibilityIdentifier("installation.diagnostic-checklist")
    }

    private func flatRowLabel(_ title: LocalizedStringKey, systemImage: String, color: Color = .primary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(color)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(color)
        }
    }

    @ViewBuilder
    private var pairingActions: some View {
        LabeledContent {
            TagBadge(text: hasClassicPairingFile ? "已导入" : "未导入",
                     tint: hasClassicPairingFile ? .green : .secondary)
        } label: {
            flatRowLabel("经典配对（免回环直连）", systemImage: "wifi")
        }
        .accessibilityIdentifier("installation.pairing-classic-status")
        if NativeInstaller.usesRemotePairing || hasRemotePairingFile {
            LabeledContent {
                TagBadge(text: hasRemotePairingFile ? "已导入" : "未导入",
                         tint: hasRemotePairingFile ? .green : .secondary)
            } label: {
                flatRowLabel("远程配对（10.7.0.1 回环）", systemImage: "link")
            }
            .accessibilityIdentifier("installation.pairing-remote-status")
        }
        if OnDevicePairing.isSupported {
            Button {
                MicroHintStore.shared.complete(.installPairingRequired)
                pairing.start()
                activeSheet = .pairingGuide
            } label: {
                actionLabel(hasRemotePairingFile ? "重新本机配对（回环）" : "本机配对（10.7.0.1 回环）",
                            systemImage: "iphone.radiowaves.left.and.right",
                            running: pairing.phase.isActive)
            }
            .foregroundStyle(.primary)
            .disabled(pairing.phase.isActive)
            .accessibilityIdentifier("installation.pair-on-device")
        }
        Button {
            MicroHintStore.shared.complete(.installPairingRequired)
            importPairingFile()
        } label: {
            flatRowLabel("导入配对文件（经典 / 远程）", systemImage: "square.and.arrow.down")
        }
        .foregroundStyle(.primary)
        .disabled(busy)
        .accessibilityIdentifier("installation.pairing-file")
        if hasClassicPairingFile && hasRemotePairingFile {
            Button(role: .destructive) {
                removingPairingTarget = .classic
                removingPairingFile = true
            } label: {
                flatRowLabel("移除经典配对文件", systemImage: "trash", color: .red)
            }
            .tint(.red)
            .accessibilityIdentifier("installation.remove-classic-pairing-file")
            Button(role: .destructive) {
                removingPairingTarget = .remote
                removingPairingFile = true
            } label: {
                flatRowLabel("移除远程配对文件", systemImage: "trash", color: .red)
            }
            .tint(.red)
            .accessibilityIdentifier("installation.remove-remote-pairing-file")
        } else if hasPairingFile {
            Button(role: .destructive) {
                removingPairingTarget = nil
                removingPairingFile = true
            } label: {
                flatRowLabel("移除配对文件", systemImage: "trash", color: .red)
            }
            .tint(.red)
            .accessibilityIdentifier("installation.remove-pairing-file")
        }
    }

    private var builtInLoopbackBinding: Binding<Bool> {
        Binding(
            get: { loopback.busy || loopback.isConnected || loopback.status == .connecting || loopback.status == .reasserting },
            set: { enable in
                UX.feedback()
                MicroHintStore.shared.complete(.installBuiltInLoopback)
                connectionDiagnostic = nil
                Task {
                    if enable {
                        if await loopback.startAndWait() {
                            UX.success()
                            checkConnection(manual: false)
                        } else {
                            UX.warning()
                        }
                    } else {
                        loopback.stop()
                    }
                }
            }
        )
    }

    @ViewBuilder
    private var pairingStatusBadge: some View {
        if hasClassicPairingFile && hasRemotePairingFile {
            TagBadge(text: "双通道已配对", tint: .green, symbol: "checkmark.circle.fill")
        } else if hasClassicPairingFile {
            TagBadge(text: "免回环已配对", tint: .green, symbol: "checkmark.circle.fill")
        } else if hasRemotePairingFile {
            TagBadge(text: "仅回环已配对", tint: .green, symbol: "checkmark.circle.fill")
        } else {
            TagBadge(text: "未配对", tint: .orange, symbol: "exclamationmark.triangle.fill")
        }
    }

    @ViewBuilder
    private var liveLoopbackBadge: some View {
        switch loopback.liveState {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("检测中…").font(.footnote).foregroundStyle(.secondary)
            }
        case .connectedDirect(let viaHotspot):
            TagBadge(text: viaHotspot ? "已连通（热点直连）" : "已连通（Wi-Fi 直连）", tint: .green, symbol: "checkmark.circle.fill")
        case .connectedBuiltIn:
            TagBadge(text: "已连通（内置）", tint: .green, symbol: "checkmark.circle.fill")
        case .connectedExternal:
            TagBadge(text: "已连通（外部工具）", tint: .green, symbol: "checkmark.circle.fill")
        case .disconnected:
            TagBadge(text: "未连通", tint: .orange, symbol: "exclamationmark.triangle.fill")
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String, action: Action) -> some View {
        actionLabel(title, systemImage: systemImage, running: working == action)
    }
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String, running: Bool) -> some View {
        HStack(spacing: 10) {
            flatRowLabel(title, systemImage: systemImage)
            Spacer()
            if running { ProgressView().transition(.opacity) }
        }
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.15), value: running)
    }
    private func refreshCertificate() async {
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                (try InstallationCertificate.load()?.name ?? Self.notImported,
                 try InstallationCertificate.localProfile() != nil)
            }.value
            certificateName = loaded.0
            hasLocalProfile = loaded.1
        }
        catch { issue = error.localizedDescription }
    }
    private func createLocalCertificate() {
        guard !busy else { return }; busy = true; working = .create
        UX.feedback()
        Task {
            defer { busy = false; working = nil }
            do {
                let material = try await Task.detached(priority: .userInitiated) { try LocalInstallationIdentityFactory.create() }.value
                try await Task.detached(priority: .userInitiated) {
                    try InstallationCertificate.save(data: material.pkcs12, password: material.password,
                        localRoot: material.rootCertificate, localIdentifier: material.identifier)
                }.value
                store.installation.stopHosting(); store.settings.localInstallation = true; store.settings.localInstallHost = ManifestBuilder.defaultLocalHost
                ManifestBuilder.invalidateLoopbackHostCache()
                await refreshCertificate()
                store.infoMessage = AppText.text("证书已创建，请安装描述文件。")
            } catch { issue = error.localizedDescription }
        }
    }
    private func installProfile() {
        guard !busy else { return }; busy = true; working = .profile
        UX.feedback()
        Task {
            // The spinner stays until Settings opens with the profile (the app
            // leaves the screen) or a few seconds pass.
            defer { busy = false; Task { try? await compatSleep(seconds: Double(8)); if working == .profile { working = nil } } }
            do {
                guard let profile = try await Task.detached(priority: .userInitiated, operation: {
                    try InstallationCertificate.localProfile()
                }).value else { throw ToolError.message(AppText.text("请先创建证书")) }
                let url = try await store.installation.profileURL(data: profile)
                openURL(url) { accepted in
                    if accepted { store.infoMessage = AppText.text("请在「设置」中安装描述文件，然后在「通用 › 关于本机 › 证书信任设置」中开启信任。") }
                    else { issue = AppText.text("无法打开描述文件，请稍后重试。"); working = nil }
                }
            } catch { issue = error.localizedDescription; working = nil }
        }
    }
    private func saveCertificate(_ data: Data) {
        guard !busy else { return }
        let password = self.password
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try InstallationCertificate.save(data: data, password: password)
                }.value
                store.installation.stopHosting()
                ManifestBuilder.invalidateLoopbackHostCache()
                activeSheet = nil; self.password = ""; issue = nil
                await refreshCertificate(); store.infoMessage = AppText.text("证书已导入。")
            } catch { issue = error.localizedDescription }
        }
    }
    /// Takes a pairing file from iPadn's own folder first; the system file
    /// picker is the fallback for files kept elsewhere.
    private func importPairingFile() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let imported = try await Task.detached(priority: .userInitiated) {
                    try NativeInstaller.importPairingFileFromDocuments()
                }.value
                if let kind = imported {
                    refreshPairingState()
                    store.pairingFileRevision &+= 1
                    store.infoMessage = kind == .classic
                        ? AppText.text("已从 iPadn 文件夹导入经典配对文件（Wi-Fi 或个人热点免回环直连可用），可点按「检查通道与连接」。")
                        : AppText.text("已从 iPadn 文件夹导入远程配对文件。请先开启内置回环或连接本机回环，再点按「检查通道与连接」。")
                    return
                }
            } catch {
                issue = error.localizedDescription
                return
            }
            activeSheet = .importFile(.pairingFile)
        }
    }
    /// Goes through the VPN, the pairing and the tunnel, then asks the system
    /// about iPadn itself: a full rehearsal without installing anything.
    private func checkConnection(manual: Bool = true) {
        guard !busy else { return }; busy = true; working = .connection
        if manual { UX.feedback() }
        checkTask?.cancel()
        connectionDiagnostic = nil
        checkTask = Task {
            defer { busy = false; working = nil; checkTask = nil }
            let diagnostic = await NativeInstaller.diagnoseConnection()
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                connectionDiagnostic = diagnostic
            }
            loopback.applyDiagnosticResult(diagnostic)
            if diagnostic.isHealthy {
                if manual { UX.success() }
            }
        }
    }
    private func checkCertificate() {
        guard !busy else { return }; busy = true; working = .check
        UX.feedback()
        checkTask?.cancel()
        let rawHost = store.settings.localInstallHost
        checkTask = Task {
            defer { busy = false; working = nil; checkTask = nil }
            do {
                let host = try ManifestBuilder.localHost(rawHost)
                guard let certificate = try await Task.detached(priority: .userInitiated, operation: {
                    try InstallationCertificate.load()
                }).value else { throw ToolError.message(AppText.text("请先创建或导入证书")) }
                try await certificate.validateAsync(host: host)
                store.infoMessage = AppText.text("证书有效。")
            } catch is CancellationError {
            } catch { issue = error.localizedDescription }
        }
    }
}

extension OnDevicePairing.Phase {
    var isActive: Bool {
        switch self {
        case .waiting, .connected, .code: return true
        default: return false
        }
    }
}

/// Where on-device pairing is, with the code to type once there is one.
private struct PairingStatusRow: View {
    let phase: OnDevicePairing.Phase
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch phase {
            case .waiting:
                Label("请打开「设置 › 隐私与安全性 › 开发者模式」，点按「与 iPadn 配对」（注意不是设置首页的「开发者」）。", systemImage: "gear")
                    .fixedSize(horizontal: false, vertical: true)
            case .connected:
                Label("设备已连接，正在开始配对…", systemImage: "iphone.radiowaves.left.and.right")
                    .fixedSize(horizontal: false, vertical: true)
            case .code(let code):
                Text("在「设置」中输入配对码").font(.subheadline).foregroundStyle(.secondary)
                Text(code).font(.system(size: 40, weight: .bold, design: .rounded)).monospacedDigit().tracking(6)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .textSelection(.enabled).frame(maxWidth: .infinity)
                    .accessibilityIdentifier("installation.pairing-code")
            case .finished:
                Label {
                    Text("配对完成")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            case .failed(let message):
                Label {
                    Text(message)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            case .idle:
                EmptyView()
            }
        }
        .font(.subheadline)
        .padding(.vertical, 4)
        .accessibilityIdentifier("installation.pairing-phase")
    }
}

/// Shown as soon as pairing starts: what to do next, where pairing is, and
/// the code once the device asks for it.
private struct PairingGuideView: View {
    @ObservedObject var pairing: OnDevicePairing
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    private var step: Int {
        switch pairing.phase {
        case .waiting: return 1
        case .connected: return 2
        case .code: return 3
        case .finished: return 4
        default: return 0
        }
    }
    var body: some View {
        CompatStack {
            Form {
                Section {
                    guideRow(1, "打开「设置」前往开发者模式", "点右上角「打开设置」会打开本应用设置页，请点左上角「< 设置」返回首页 ›「隐私与安全性」›「开发者模式」› 选「iPadn」（注意：不是设置首页里的「开发者」）")
                    guideRow(2, "输入锁屏密码并等待连接", "点击 iPadn 后，如有验证弹窗请先输入锁屏密码并稍候建立连接")
                    guideRow(3, "输入 6 位配对码", "配对码会在灵动岛、锁屏或此处显示，填入系统弹窗即可")
                } footer: {
                    Text("看不到「开发者模式」时，需要先在该页面开启并按提示重启设备。配对期间 iPadn 会在后台保持运行，完成后自动停止。")
                }
                // Nothing to show once pairing is cancelled; an empty card would remain.
                if pairing.phase != .idle {
                    Section { PairingStatusRow(phase: pairing.phase) }
                }
            }
            .toolPage()
            .navigationTitle("在本机配对").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if pairing.phase.isActive {
                        Button("取消配对", role: .destructive) {
                            pairing.cancel()
                            dismiss()
                        }
                        .accessibilityIdentifier("installation.pairing-cancel")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if pairing.phase.isActive {
                        Button("打开设置") { openSettings() }.accessibilityIdentifier("installation.pairing-open-settings")
                    } else {
                        Button("完成") { dismiss() }
                    }
                }
            }
        }
    }
    // Keys, not Strings: Text(String) is shown verbatim and never translated.
    private func guideRow(_ number: Int, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        let done = step > number && step != 0
        let current = step == number
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done || current ? UX.tint : Color(.tertiarySystemFill))
                if done {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(UX.onAccent)
                } else {
                    Text("\(number)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(current ? UX.onAccent : Color(.label).opacity(0.75))
                }
            }
            .frame(minWidth: 26, minHeight: 26)
            .fixedSize()
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(current ? .semibold : .regular))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("installation.pairing-step.\(number)")
    }
    /// The Developer Mode page when the system allows it, else Settings.
    private func openSettings() {
        pairing.notifyHandoffIfWaiting()
        let candidates = ["App-prefs:Privacy&path=DEVELOPER_MODE", "App-prefs:Privacy", UIApplication.openSettingsURLString]
        func attempt(_ index: Int) {
            guard index < candidates.count, let url = URL(string: candidates[index]) else { return }
            openURL(url) { accepted in if !accepted { attempt(index + 1) } }
        }
        attempt(0)
    }
}

private struct NativeInstallHelpSheet: View {
    let helpURL: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatStack {
            List {
                Section("免回环直连") {
                    helpTopic("经典配对文件", detail: "在电脑通过 USB 信任本机后导出经典配对文件（.plist / .mobiledevicepairing），导入 iPadn 即可在 Wi-Fi 下或蜂窝开启「个人热点」时免 VPN / 免回环直连安装，不中断代理工具，也不需要网络扩展权限。")
                    helpTopic("如何导出经典配对文件", detail: "Windows / macOS 连接 USB 并点击「信任此电脑」后，使用 JitterbugPair、idevicepair 或 pymobiledevice3（lockdown save-pair-record）导出一次即可；如手机「文件」中已保存过 SideStore / Jitterbug 的经典配对文件，直接导入即可复用。本机 6 位码配对生成的是远程配对，仅用于 10.7.0.1 回环。")
                    helpTopic("自动回退", detail: "可同时保留经典配对与远程配对：连接 Wi-Fi 或开启个人热点时优先走免回环直连；纯蜂窝且未开热点或直连不可用时自动切换至 10.7.0.1 本机回环。")
                }
                Section("10.7.0.1 本机回环") {
                    helpTopic("网络条件", detail: "需要连接 Wi-Fi；无 Wi-Fi 时无需开飞行模式，下完安装包后先开启回环，再下拉控制中心临时关闭「蜂窝数据」即可原生安装（通话与蓝牙不受影响），装完再打开即可。")
                    if BuiltInLoopbackManager.isSupported {
                        helpTopic("内置回环", detail: "仅路由 10.7.0.1 本机回环地址，不接管网络流量或 DNS；仅在原生安装时按需开启即可。")
                        helpTopic("快捷指令自动化", detail: "可在系统「快捷指令」中按顺序组合「设定内置回环（开启）」与「设定蜂窝数据（关闭）」，一键完成无 Wi-Fi 原生安装准备与恢复。")
                    }
                    helpTopic("外部代理", detail: "使用 LocalDevVPN，或在代理工具中设置回环地址 10.7.0.1。Egern 在「设置 › 虚拟接口 › 回流地址」，Stash 在「设置 › 隧道」。")
                }
                Section("本机配对") {
                    if OnDevicePairing.isSupported {
                        helpTopic("本机配对（10.7.0.1 回环）", detail: "无需电脑即可生成 10.7.0.1 回环专用的远程配对文件。点按「本机配对（10.7.0.1 回环）」后，前往「设置 › 隐私与安全性 › 开发者模式」（不是设置首页里的「开发者」），选择「与 iPadn 配对」并输入配对码。修改锁屏密码或系统还原后需要重新配对。")
                    }
                    helpTopic("导入配对文件", detail: NativeInstaller.usesRemotePairing
                              ? "在电脑上使用 idevice_pair 为这台设备生成远程配对（RPPairing）文件，放进「文件 › 我的 iPhone › iPadn」后点按「导入配对文件」即可。系统更新、修改锁屏密码或还原后可能需要重新生成。"
                              : "当前系统（iOS 16–17.3）使用经典 10.7.0.1 回环通道：请用电脑端 idevicepair、JitterbugPair 或 SideStore 导出这台设备的传统配对文件（.mobiledevicepairing / .plist），确保已信任此电脑并开启 Wi-Fi 同步，放进「文件 › 我的 iPhone › iPadn」后点按「导入配对文件」即可。")
                }
                Section("原生安装说明") {
                    Text("通过系统自带的安装服务直接安装，效果与用电脑安装相同：App Store 可识别并正常更新，可直接覆盖同应用且保留数据，安装包不会离开这台设备。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let helpURL {
                    Section {
                        Link(destination: helpURL) {
                            HStack {
                                Text("在线安装文档")
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
            .toolPage()
            .navigationTitle("安装帮助")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func helpTopic(_ title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
