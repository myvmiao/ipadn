import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(TestFlightKit)
import TestFlightKit

/// Native App Store-aligned TestFlight detail page sharing `CardSection`,
/// horizontal hero header with single persistent `AppStoreActionButton`,
/// integrated 3-column info strip, and scroll-driven principal toolbar icon.
struct TestFlightDetailView: View {
    let app: TFBetaApp
    @ObservedObject var model: TFHomeModel
    @ObservedObject private var updateMonitor = TFAppUpdateMonitor.shared
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var expandWhatsNew = false
    @State private var expandDescription = false
    @State private var showingInstallSheet = false
    @State private var confirmStopTesting = false
    @State private var stoppingTesting = false
    @State private var sharedFile: SharedFile?
    @State private var decryptTarget: TFDecryptTarget?
    @State private var decryptError: String?
    @State private var copiedBundleID = false
    @State private var copiedSupportEmail = false
    @State private var narrowHeader = false
    @State private var cachedPackageBytes: Int64 = 0
    @State private var quickBuildInfo: QuickBuildInfo?
    @State private var selectedPlatformID: String?
    @State private var showingPreviousBuilds = false
    @State private var openScreenshot: StoreService.Screenshot?
    @State private var loadingDetailMetadata = false
    @State private var openingStoreListing = false
    @State private var storeListingToOpen: StoreApp?
    @Namespace private var screenshotZoom
    @StateObject private var headerObserver = TFDetailHeaderScrollObserver()

    private var detail: TFAppDetail? { model.details[app.id] }
    private var downloadableBuilds: [TFPlatformBuild] {
        detail?.downloadablePlatformBuilds ?? []
    }
    private var selectedBuild: TFPlatformBuild? {
        if let id = selectedPlatformID,
           let match = downloadableBuilds.first(where: { $0.id == id }) {
            return match
        }
        return downloadableBuilds.first
    }
    private var isSelectedBuildNative: Bool {
        selectedBuild?.isNativeToPhone ?? (availability == .testing)
    }
    private var canDownloadSelected: Bool {
        if let selectedBuild { return selectedBuild.supportsIPADownload }
        return availability == .testing
    }
    private var rowState: TFRowState {
        let _ = model.productRevision
        return model.rowState(app, build: selectedBuild)
    }
    private var olderLocalProduct: TFProducts.Product? {
        let _ = model.productRevision
        return model.localFallbackProduct(for: app, build: selectedBuild)
    }
    private var hasUpdateAvailable: Bool {
        let _ = model.productRevision
        return model.hasUpdateAvailable(for: app, build: selectedBuild)
    }
    private var activePackageURL: URL? {
        rowState.output ?? model.productURL(for: app, buildID: selectedBuild?.buildID)
    }
    private var displayedLocalPackageURL: URL? {
        if rowState.stage == .done { return activePackageURL }
        return olderLocalProduct?.ipa
    }
    private var isInstalling: Bool { model.installingAppIDs.contains(app.id) }
    private var iconColors: TFIconColors? { model.iconColors[app.id] ?? detail?.iconAsset?.colors }

    private var displayName: String {
        if let name = detail?.name, !name.isEmpty { return name }
        return app.name
    }

    private var availability: TFAppAvailability {
        detail?.availability ?? .testing
    }

    private var developerName: String {
        if let dev = detail?.developerName, !dev.isEmpty { return TFAppDetail.cleanDeveloperName(dev) }
        if let dev = app.developerName, !dev.isEmpty { return TFAppDetail.cleanDeveloperName(dev) }
        return "—"
    }

    private var shortVersion: String {
        if let v = selectedBuild?.shortVersion, !v.isEmpty { return v }
        if let v = detail?.shortVersion, !v.isEmpty { return v }
        if let v = app.latestVersion, !v.isEmpty { return v }
        return "—"
    }

    private var incompatibleNoticeText: String {
        if let build = selectedBuild, !build.isNativeToPhone {
            return store.settings.proMode
                ? AppText.text("“\(displayName)”的 \(build.displayName) 测试版可下载 IPA 后分享、导出或解密，无法在当前设备上直接安装。")
                : AppText.text("“\(displayName)”的 \(build.displayName) 测试版可下载 IPA 后分享或导出，无法在当前设备上直接安装。")
        }
        let platforms = (detail?.incompatiblePlatforms ?? []).joined(separator: " / ")
        if platforms.isEmpty {
            return AppText.text("“\(displayName)”暂不支持在当前设备上测试。")
        }
        return AppText.text("“\(displayName)”只可在 \(platforms) 设备上测试。")
    }

    private var buildSubtitle: String {
        if let b = selectedBuild?.buildVersion, !b.isEmpty { return "Build \(b)" }
        if let id = selectedBuild?.buildID, !id.isEmpty { return "Build \(id)" }
        if let b = detail?.buildVersion, !b.isEmpty { return "Build \(b)" }
        if let id = detail?.buildID, !id.isEmpty { return "Build \(id)" }
        return "TestFlight"
    }

    private var currentBuildLogHeader: String? {
        if let summary = selectedBuild?.versionSummary, !summary.isEmpty {
            return summary
        }
        let ver = (detail?.shortVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bld = (detail?.buildVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !ver.isEmpty && !bld.isEmpty { return "\(ver) (\(bld))" }
        if !ver.isEmpty { return ver }
        if !bld.isEmpty { return "Build \(bld)" }
        return nil
    }

    private var daysRemaining: Int? {
        selectedBuild?.daysRemaining() ?? detail?.daysRemaining()
    }

    private var effectiveWhatsNew: String? {
        if let notes = selectedBuild?.whatsNew, !notes.isEmpty { return notes }
        return detail?.whatsNew
    }

    private var effectiveFileSizeBytes: Int64? {
        selectedBuild?.fileSizeBytes ?? detail?.fileSizeBytes
    }

    private var effectiveUncompressedBytes: Int64? {
        selectedBuild?.fileSizeUncompressedBytes ?? detail?.fileSizeUncompressedBytes
    }

    private var effectiveCompatibility: String? {
        selectedBuild?.compatibilityStatement ?? detail?.compatibilityStatement
    }

    private var effectiveReleaseDate: Date? {
        selectedBuild?.releaseDate ?? detail?.releaseDate
    }

    private var inviteLinkURL: URL? {
        guard let raw = detail?.shareURL, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private var privacyURL: URL? {
        guard let raw = detail?.privacyPolicyURL, !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private var showsPreviousBuilds: Bool {
        availability != .previouslyTested && canDownloadSelected
    }

    private var platformSelectionBinding: Binding<String> {
        Binding(
            get: { selectedBuild?.id ?? "" },
            set: { nextID in
                guard selectedPlatformID != nextID else { return }
                UX.feedback()
                withAnimation(UX.Motion.interactive(reduceMotion)) {
                    selectedPlatformID = nextID
                }
            }
        )
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                CardSection {
                    header
                        .onScrolledUnderBar { headerObserver.scrolledAway = $0 }
                        .cardRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))

                    if downloadableBuilds.count > 1 {
                        Picker("", selection: platformSelectionBinding) {
                            ForEach(downloadableBuilds) { build in
                                Text(verbatim: build.displayName).tag(build.id)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .cardRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20))
                    }

                    if availability != .previouslyTested {
                        infoStrip
                            .cardRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
                    }
                }
                .padding(.bottom, 24)

                if let restriction = model.regionRestrictions[app.id] {
                    regionRestrictionSection(restriction)
                        .padding(.bottom, 24)
                }

                if availability == .incompatible || (!isSelectedBuildNative && canDownloadSelected) {
                    availabilityNoticeSection(incompatibleNoticeText)
                        .padding(.bottom, 24)
                } else if availability == .previouslyTested {
                    availabilityNoticeSection(AppText.text("开发者已移除此测试版本。"))
                        .padding(.bottom, 24)
                }

                if let whatsNew = effectiveWhatsNew, !whatsNew.isEmpty {
                    CardSection {
                        if let buildHeader = currentBuildLogHeader {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: buildHeader)
                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                if let date = effectiveReleaseDate {
                                    Text(date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        TFExpandableCardText(text: whatsNew, expanded: $expandWhatsNew, allowTranslation: true)
                        if showsPreviousBuilds {
                            previousBuildsRow
                        }
                    } header: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            sectionTitle("测试内容")
                            Spacer(minLength: 8)
                            if showsPreviousBuilds {
                                Button {
                                    UX.tapLight()
                                    showingPreviousBuilds = true
                                } label: {
                                    Text("版本记录")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(UX.tint)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("tf.detail.whatsnew.history")
                            }
                        }
                    }
                    .padding(.bottom, 24)
                } else if showsPreviousBuilds {
                    CardSection {
                        if let buildHeader = currentBuildLogHeader {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: buildHeader)
                                    .font(.subheadline.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                if let date = effectiveReleaseDate {
                                    Text(date.formatted(date: .abbreviated, time: .omitted))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Text("此测试版本未提供更新日志。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        previousBuildsRow
                    } header: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            sectionTitle("测试内容")
                            Spacer(minLength: 8)
                            Button {
                                UX.tapLight()
                                showingPreviousBuilds = true
                            } label: {
                                Text("版本记录")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(UX.tint)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("tf.detail.whatsnew.history")
                        }
                    }
                    .padding(.bottom, 24)
                }

                if let packageURL = displayedLocalPackageURL {
                    localPackageSection(packageURL: packageURL, isOlderBuild: rowState.stage != .done)
                        .padding(.bottom, 24)
                }

                if store.settings.showAppScreenshots,
                   availability != .previouslyTested,
                   !storeScreenshots.isEmpty {
                    screenshotsSection
                        .padding(.bottom, 24)
                }

                if let description = detail?.description, !description.isEmpty {
                    CardSection {
                        TFExpandableCardText(text: description, expanded: $expandDescription)
                    } header: {
                        sectionTitle("App 描述")
                    }
                    .padding(.bottom, 24)
                }

                appInfoSection
                    .padding(.bottom, (detail?.termsOfService?.isEmpty == false) ? 16 : 24)

                if let terms = detail?.termsOfService, !terms.isEmpty {
                    Text(verbatim: terms)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, CardSection<EmptyView, EmptyView>.pageMargin + 20)
                        .padding(.bottom, 24)
                }

                CardSection {
                    Button(role: .destructive) {
                        UX.feedback()
                        confirmStopTesting = true
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if stoppingTesting || model.stoppingTestAppIDs.contains(app.id) {
                                ProgressView().controlSize(.small)
                                Text("正在退出测试…")
                            } else {
                                Text("停止测试")
                                    .fontWeight(.medium)
                            }
                            Spacer()
                        }
                        .padding(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .cardRowInsets(EdgeInsets())
                    .buttonStyle(CardRowButtonStyle())
                    .foregroundStyle(.red)
                    .disabled(stoppingTesting || model.isStoppingTests)
                    .accessibilityIdentifier("tf.detail.stop-testing")
                }
            }
            .readablePageWidth(720)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .actionConfirmation(
            isPresented: $confirmStopTesting,
            title: "停止测试「\(displayName)」？",
            message: "退出后将从当前 TestFlight 账号的测试列表中移除此应用，且不再接收该应用的测试版更新。",
            confirmTitle: "停止测试"
        ) {
            Task {
                stoppingTesting = true
                let summary = await model.stopTesting(apps: [app])
                stoppingTesting = false
                if summary.succeeded > 0 {
                    UX.success()
                    store.infoMessage = AppText.text("已退出 TestFlight 测试")
                    dismiss()
                } else if let err = summary.firstError, !err.isEmpty {
                    UX.error()
                    store.errorMessage = err
                }
            }
        }
        .toolPage()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                TFDetailToolbarPrincipalIcon(
                    observer: headerObserver,
                    fileURL: model.iconFiles[app.id],
                    colors: iconColors,
                    appName: displayName,
                    revision: model.iconRevisions[app.id] ?? 0
                )
            }
            ToolbarItemGroup(placement: .compatibleTopBarTrailing) {
                if availability != .previouslyTested {
                    let watching = updateMonitor.isWatched(app.id)
                    Button {
                        let enabled = updateMonitor.toggleWatch(
                            appID: app.id,
                            appName: displayName,
                            accountDsid: model.activeSession?.dsid ?? "",
                            shortVersion: shortVersion == "—" ? "" : shortVersion,
                            buildVersion: selectedBuild?.buildVersion ?? detail?.buildVersion ?? "",
                            buildID: selectedBuild?.buildID ?? detail?.buildID ?? ""
                        )
                        UX.feedback()
                        store.infoMessage = enabled
                            ? AppText.text("已开启该 TestFlight 应用的新版本提醒")
                            : AppText.text("已关闭该 TestFlight 应用的新版本提醒")
                    } label: {
                        Image(systemName: watching ? "bell.fill" : "bell")
                            .compatibleSymbolReplacement()
                            .compatibleSymbolBounce(value: watching)
                    }
                    .accessibilityLabel(watching ? AppText.text("关闭新版本提醒") : AppText.text("开启新版本提醒"))
                    .accessibilityIdentifier("tf.detail.watch-update")
                }
                if availability != .previouslyTested {
                    if let inviteLinkURL {
                        CompatShareLink(item: inviteLinkURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(Text("分享测试链接"))
                        .accessibilityIdentifier("tf.detail.share-link")
                    } else {
                        Button {} label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .disabled(true)
                        .accessibilityLabel(Text("暂无公开测试链接"))
                        .accessibilityIdentifier("tf.detail.share-link.disabled")
                    }
                }
            }
        }
        .task(id: app.id) {
            model.refreshInstalledTestFlightSilently(force: false)
            loadingDetailMetadata = detail?.detailHydrated != true
            await model.ensureDetailLoaded(for: app)
            loadingDetailMetadata = false
            if store.settings.showAppScreenshots && availability != .previouslyTested {
                model.loadScreenshotsIfNeeded(for: app.id)
            }
        }
        .task(id: displayedLocalPackageURL) {
            guard let url = displayedLocalPackageURL else {
                cachedPackageBytes = 0
                quickBuildInfo = nil
                return
            }
            let (size, build) = await Task.detached(priority: .utility) {
                (Int64(url.fileSizeBytes), PackageInfoService.quickBuildInfo(url))
            }.value
            if !Task.isCancelled {
                cachedPackageBytes = size
                quickBuildInfo = build
            }
        }
        .sheet(isPresented: $showingInstallSheet, onDismiss: {
            model.refreshInstalledTestFlightSilently(force: true)
        }) {
            if let packageURL = displayedLocalPackageURL {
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
        .sheet(item: $sharedFile) { item in
            ShareSheet(items: [item.url])
        }
        .sheet(isPresented: $showingPreviousBuilds) {
            TestFlightPreviousBuildsView(
                app: app,
                displayName: displayName,
                currentBuild: selectedBuild,
                model: model
            )
            .compatibleFormSheetSizing()
            .environmentObject(store)
            .environmentObject(store.downloads)
        }
        .sheet(item: $decryptTarget) { target in
            TFDecryptModalSheet(recordID: target.id)
        }
        .fullScreenCover(item: $openScreenshot) { selected in
            ScreenshotViewer(screenshots: storeScreenshots, selection: selected)
        }
        .compatibleNavigationDestination(item: $storeListingToOpen) { listing in
            AppDetailView(app: listing)
        }
        .alert("无法启动解密", isPresented: Binding(get: { decryptError != nil }, set: { if !$0 { decryptError = nil } })) {
            Button("知道了", role: .cancel) { decryptError = nil }
        } message: {
            Text(verbatim: decryptError ?? "")
        }
    }

    private func sectionTitle(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.title3.weight(.bold))
            .foregroundStyle(.primary)
            .textCase(nil)
    }

    // MARK: - Native Horizontal Header

    private var header: some View {
        let iconSize: CGFloat = narrowHeader ? 88 : 118
        return CompatDetailHeaderLayout(spacing: narrowHeader ? 12 : 16, minVerticalGap: 8) {
            TFAppIconView(
                fileURL: model.iconFiles[app.id],
                colors: iconColors,
                appName: displayName,
                size: iconSize,
                revision: model.iconRevisions[app.id] ?? 0
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: displayName)
                    .font(.title3.weight(.bold))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 5) {
                    TestFlightIcon(size: 13)
                    if let build = selectedBuild, !build.isNativeToPhone {
                        PlatformGlyph(platform: build.platform, size: 13)
                    }
                    Text(verbatim: developerName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                // Only show version inline when the info strip below is hidden (previously tested).
                if !canDownloadSelected && availability == .previouslyTested && shortVersion != "—" {
                    Text(verbatim: "v\(shortVersion) · \(buildSubtitle)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            if canDownloadSelected {
                HStack(alignment: .center, spacing: 8) {
                    heroPrimaryAction
                    if let statusLine = heroStatusLine {
                        Text(verbatim: statusLine)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.85)
                            .id(statusLine)
                            .transition(.statusSwap(reduceMotion: reduceMotion))
                    }
                    Spacer(minLength: 0)
                }
                .animation(UX.Motion.layout(reduceMotion), value: heroStatusLine)
            }
        }
        .compatibleOnGeometryChange(for: Bool.self) { $0.size.width > 1 && $0.size.width < 320 } action: { isNarrow in
            if narrowHeader != isNarrow { narrowHeader = isNarrow }
        }
    }

    private var heroStatusLine: String? {
        switch rowState.stage {
        case .idle:
            if let older = olderLocalProduct {
                if let v = older.version?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                    return "v\(v) · \(AppText.text("已有新版本"))"
                }
                return AppText.text("已有新版本 · 可直接更新")
            }
            return nil
        case .resolving, .installing, .downloading, .verifying:
            return nil
        case .paused:
            return AppText.text("已暂停")
        case .done:
            if isInstalling, let note = model.installNotes[app.id] { return note }
            let size = cachedPackageBytes > 0 ? cachedPackageBytes : (effectiveFileSizeBytes ?? 0)
            if size > 0 {
                return "\(byteText(size)) · \(AppText.text("已下载"))"
            }
            return AppText.text("已下载")
        case .failed:
            return rowState.message ?? AppText.text("下载失败")
        }
    }

    @ViewBuilder
    private var heroPrimaryAction: some View {
        let idleTitle: String = hasUpdateAvailable
            ? AppText.text("更新")
            : AppText.text("获取")
        let doneTitle: String = {
            if !isSelectedBuildNative {
                return AppText.text("分享安装包")
            }
            return AppText.text("安装")
        }()
        TFHeroPrimaryActionHost(
            rowState: rowState,
            progressState: model.progressStore.state(for: app.id),
            idleTitle: idleTitle,
            doneTitle: doneTitle,
            isSelectedBuildNative: isSelectedBuildNative,
            isInstalling: isInstalling,
            isSignedIn: model.isSignedIn
        ) {
            switch rowState.stage {
            case .idle, .failed:
                model.start(app, build: selectedBuild)
            case .resolving, .installing:
                model.cancel(app)
            case .downloading:
                model.pause(app)
            case .paused:
                model.resume(app)
            case .verifying:
                break
            case .done:
                if isSelectedBuildNative {
                    showingInstallSheet = true
                } else if let packageURL = activePackageURL {
                    sharedFile = SharedFile(url: packageURL)
                }
            }
        }
    }

    // MARK: - Integrated 3-Column Info Strip

    private var infoStrip: some View {
        HStack(spacing: 0) {
            InfoStripItem(
                caption: "版本",
                value: shortVersion,
                detail: buildSubtitle
            )
            Divider().frame(height: 40)
            expirationStripItem
            Divider().frame(height: 40)
            sizeOrPlatformStripItem
        }
        .padding(.horizontal, 8)
    }

    private var expirationStripItem: InfoStripItem {
        guard let days = daysRemaining else {
            return InfoStripItem(caption: "过期时间", value: "—")
        }
        if days <= 0 {
            return InfoStripItem(
                caption: "过期时间",
                value: AppText.text("已过期"),
                detail: nil,
                valueColor: UX.Semantic.warningText
            )
        }
        return InfoStripItem(
            caption: "过期时间",
            value: String(days),
            detail: AppText.text("天"),
            valueColor: days <= 7 ? UX.Semantic.warningText : .primary
        )
    }

    private var sizeOrPlatformStripItem: InfoStripItem {
        let size = cachedPackageBytes > 0 ? cachedPackageBytes : (effectiveFileSizeBytes ?? 0)
        if size > 0 {
            let formatted = byteText(size)
            let parts = formatted.components(separatedBy: " ")
            return InfoStripItem(
                caption: "大小",
                value: parts.first ?? formatted,
                detail: parts.count > 1 ? parts.last : nil
            )
        }
        if let build = selectedBuild {
            return InfoStripItem(
                caption: "平台",
                value: build.displayName,
                symbol: PlatformGlyph.symbol(for: build.platform)
            )
        }
        return InfoStripItem(
            caption: "平台",
            value: "iOS",
            symbol: "iphone"
        )
    }

    // MARK: - Availability Notice

    private func regionRestrictionSection(_ info: TFHomeModel.RegionRestrictionInfo) -> some View {
        let eligibleAccounts = eligibleRescueAccounts(for: info)
        let cachedOtherIDs = Set(
            model.cachedOtherAccountApps
                .filter { $0.app.id == app.id }
                .map { AppleAccount.normalizedIdentifier($0.accountEmail) }
        )
        return CardSection {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "globe")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("当前账号地区不支持下载")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("此测试版仅限 \(info.regionsLabel) 商店地区，当前 \(info.currentCountry) 账号无法通过苹果服务端校验。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !eligibleAccounts.isEmpty {
                    CompatChipFlow(spacing: 8) {
                        ForEach(eligibleAccounts.prefix(3)) { acct in
                            let alreadyInAccount = cachedOtherIDs.contains(AppleAccount.normalizedIdentifier(acct.id))
                            let region = StoreService.country(forStorefront: acct.storeFront) ?? ""
                            let name = acct.displayName(order: store.settings.accountNameOrder)
                            let labelWithRegion = region.isEmpty ? name : "\(name) (\(region))"
                            let title: String = {
                                if alreadyInAccount {
                                    return AppText.text("用「\(labelWithRegion)」下载")
                                } else if info.inviteCode != nil {
                                    return AppText.text("用「\(labelWithRegion)」加入并下载")
                                } else {
                                    return AppText.text("切换到「\(labelWithRegion)」")
                                }
                            }()
                            Button {
                                UX.feedback()
                                model.switchAccountAndRescue(
                                    account: acct,
                                    appID: app.id,
                                    appName: displayName,
                                    inviteCode: alreadyInAccount ? nil : info.inviteCode
                                )
                                dismiss()
                            } label: {
                                Text(verbatim: title)
                                    .lineLimit(1)
                            }
                            .buttonStyle(CapsuleButtonStyle(filled: alreadyInAccount || info.inviteCode != nil))
                            .accessibilityIdentifier("tf.detail.region-rescue.\(acct.id)")
                        }
                    }
                    if eligibleAccounts.allSatisfy({ !cachedOtherIDs.contains(AppleAccount.normalizedIdentifier($0.id)) }) && info.inviteCode == nil {
                        Text("切换至对应地区账号后，用该账号重新接受测试邀请即可下载。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("请先在「账号」页登录 \(info.regionsLabel) 地区的 Apple ID，再重新加入此测试版并下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .cardRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
        }
    }

    private func eligibleRescueAccounts(for info: TFHomeModel.RegionRestrictionInfo) -> [AppleAccount] {
        let allowed = Set(info.availableCountries.map { $0.uppercased() })
        let currentNorm = AppleAccount.normalizedIdentifier(model.email)
        let cachedOtherIDs = Set(
            model.cachedOtherAccountApps
                .filter { $0.app.id == app.id }
                .map { AppleAccount.normalizedIdentifier($0.accountEmail) }
        )
        let matches = store.apple.accounts.filter { acct in
            guard AppleAccount.normalizedIdentifier(acct.id) != currentNorm else { return false }
            guard let cc = StoreService.country(forStorefront: acct.storeFront)?.uppercased() else { return false }
            return allowed.contains(cc)
        }
        return matches.sorted { lhs, rhs in
            let lHas = cachedOtherIDs.contains(AppleAccount.normalizedIdentifier(lhs.id))
            let rHas = cachedOtherIDs.contains(AppleAccount.normalizedIdentifier(rhs.id))
            if lHas != rHas { return lHas }
            return lhs.id < rhs.id
        }
    }

    private func availabilityNoticeSection(_ text: String) -> some View {
        CardSection {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.body)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(verbatim: text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Previous Builds Row (Integrated in What's New Card)

    private var previousBuildsRow: some View {
        Button {
            UX.tapLight()
            showingPreviousBuilds = true
        } label: {
            HStack(spacing: 10) {
                Label("历史版本与更新日志", systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if let platform = selectedBuild?.platform {
                    let count = model.previousBuildsCache[model.previousBuildsKey(appID: app.id, platform: platform)]?.count
                    if let count, count > 0 {
                        Text("\(count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                DisclosureChevron()
            }
            .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .cardRowInsets(EdgeInsets())
        .buttonStyle(CardRowButtonStyle())
    }

    // MARK: - Local Package Quick Actions

    private func localPackageSection(packageURL: URL, isOlderBuild: Bool) -> some View {
        CardSection {
            if isSelectedBuildNative {
                Button {
                    UX.tapLight()
                    showingInstallSheet = true
                } label: {
                    HStack(spacing: 10) {
                        Label("安装与导出", systemImage: "arrow.down.app")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(verbatim: byteText(cachedPackageBytes > 0 ? cachedPackageBytes : (effectiveFileSizeBytes ?? 0)))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                        DisclosureChevron()
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
            }

            NavigationLink {
                PackageInfoView(file: packageURL)
            } label: {
                HStack(spacing: 10) {
                    Label("安装包信息", systemImage: "info.circle")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    if let summary = quickBuildInfo?.compactLabel, !summary.isEmpty {
                        Text(verbatim: summary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    DisclosureChevron()
                }
                .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .cardRowInsets(EdgeInsets())
            .buttonStyle(CardRowButtonStyle())

            Button {
                UX.tapLight()
                sharedFile = SharedFile(url: packageURL)
            } label: {
                HStack(spacing: 10) {
                    Label("分享安装包", systemImage: "square.and.arrow.up")
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    DisclosureChevron()
                }
                .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .cardRowInsets(EdgeInsets())
            .buttonStyle(CardRowButtonStyle())

            if store.settings.proMode {
                Button {
                    UX.tapLight()
                    switch FairPlayPresentation.shared.startStandaloneDecrypt(url: packageURL, displayName: displayName) {
                    case let .started(recordID):
                        decryptTarget = TFDecryptTarget(id: recordID)
                    case let .unavailable(reason):
                        decryptError = reason
                        UX.warning()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Label("解密导出", systemImage: "lock.open")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        DisclosureChevron()
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
            }
        } header: {
            sectionTitle(isOlderBuild ? "本地安装包（旧版本）" : "本地安装包")
        }
    }

    // MARK: - App Preview Screenshots

    private var storeScreenshots: [StoreService.Screenshot] {
        (model.screenshotsCache[app.id] ?? []).compactMap { shot in
            guard let url = URL(string: shot.urlString) else { return nil }
            return StoreService.Screenshot(url: url, aspect: shot.aspect)
        }
    }

    private var screenshotDisplayPlatform: AppPlatform {
        let p = selectedBuild?.platform.lowercased() ?? ""
        if p == "osx" { return .macOS }
        if p == "appletvos" { return .tvOS }
        return UIDevice.current.userInterfaceIdiom == .pad ? .iPadOS : .iOS
    }

    private var screenshotsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("预览")
                .padding(.horizontal, CardSection<EmptyView, EmptyView>.pageMargin + 20)
            ScreenshotStrip(
                screenshots: storeScreenshots,
                platform: screenshotDisplayPlatform,
                zoom: screenshotZoom
            ) { selected in
                UX.tapLight()
                openScreenshot = selected
            }
        }
        .accessibilityIdentifier("tf.detail.screenshots")
    }

    // MARK: - App Information Card

    private var appInfoSection: some View {
        CardSection {
            LabeledContent("开发者", value: developerName)

            if let installed = model.installedBeta(for: app) {
                LabeledContent("本机已装") {
                    Text(verbatim: "v\(installed.displayVersion)")
                        .monospacedDigit()
                }
            }

            if let bundleID = effectiveBundleID {
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = bundleID
                    #endif
                    copiedBundleID = true
                    UX.feedback()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copiedBundleID = false
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("Bundle ID")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        Text(verbatim: bundleID)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                        CopyFeedbackIcon(copied: copiedBundleID, font: .caption, idleColor: .secondary)
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
            }

            if let devices = detail?.supportedDevices, !devices.isEmpty {
                LabeledContent("支持设备", value: ListFormatter.localizedString(byJoining: devices))
            }
            if let size = effectiveFileSizeBytes, size > 0 {
                LabeledContent("下载大小") {
                    Text(verbatim: byteText(size)).monospacedDigit()
                }
            }
            if let uncompressed = effectiveUncompressedBytes,
               uncompressed > 0, uncompressed != effectiveFileSizeBytes {
                LabeledContent("安装大小") {
                    Text(verbatim: byteText(uncompressed)).monospacedDigit()
                }
            }
            if availability != .previouslyTested,
               let compat = effectiveCompatibility, !compat.isEmpty {
                LabeledContent("兼容性") {
                    Text(verbatim: compat).monospacedDigit()
                }
            }
            if let date = effectiveReleaseDate {
                LabeledContent("发布日期") {
                    Text(verbatim: Self.dateFormatter.string(from: date)).monospacedDigit()
                }
            }
            if let supportEmail = detail?.supportEmail, !supportEmail.isEmpty {
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = supportEmail
                    #endif
                    copiedSupportEmail = true
                    UX.feedback()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_400_000_000)
                        copiedSupportEmail = false
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("开发者邮箱")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        Text(verbatim: supportEmail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                        CopyFeedbackIcon(copied: copiedSupportEmail, font: .caption, idleColor: .secondary)
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
            }
            if UInt64(app.id) != nil {
                Button {
                    openInAppStoreDetail()
                } label: {
                    HStack(spacing: 10) {
                        Label("在 App Store 中查看", systemImage: "bag")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        if openingStoreListing {
                            ProgressView().controlSize(.small)
                        } else {
                            DisclosureChevron()
                        }
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
                .disabled(openingStoreListing)
                .accessibilityIdentifier("tf.detail.open-store")
            }
            if availability != .previouslyTested {
                if let inviteLinkURL {
                    CompatShareLink(item: inviteLinkURL) {
                        HStack(spacing: 10) {
                            Label("分享 TestFlight 链接", systemImage: "square.and.arrow.up")
                                .foregroundStyle(.primary)
                            Spacer(minLength: 12)
                            Text("分享")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .cardRowInsets(EdgeInsets())
                    .buttonStyle(CardRowButtonStyle())
                    .accessibilityIdentifier("tf.detail.row.share-link")
                } else {
                    HStack(spacing: 10) {
                        Label("分享 TestFlight 链接", systemImage: "square.and.arrow.up")
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 12)
                        if loadingDetailMetadata {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("私密 / 不可加入")
                                .font(.subheadline)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .cardRowInsets(EdgeInsets())
                    .accessibilityIdentifier("tf.detail.row.share-link.disabled")
                }
            }
            if let privacyURL {
                Link(destination: privacyURL) {
                    HStack(spacing: 10) {
                        Label("隐私政策", systemImage: "arrow.up.forward.square")
                            .foregroundStyle(.primary)
                        Spacer(minLength: 12)
                        Text("查看")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .cardRowInsets(EdgeInsets())
                .buttonStyle(CardRowButtonStyle())
            }
        } header: {
            sectionTitle("App 信息")
        }
    }

    private var effectiveBundleID: String? {
        if let b = detail?.bundleID, !b.isEmpty { return b }
        if !app.bundleID.isEmpty { return app.bundleID }
        return nil
    }

    private func openInAppStoreDetail() {
        guard !openingStoreListing else { return }
        openingStoreListing = true
        UX.feedback()
        let country = store.watchCountry
        let appID = app.id
        Task {
            defer { openingStoreListing = false }
            let primary = try? await StoreService.lookup(ids: [appID], country: country)
            if let hit = primary?.apps[appID] {
                storeListingToOpen = hit
                return
            }
            if country.lowercased() != "us",
               let fallback = try? await StoreService.lookup(ids: [appID], country: "us"),
               let hit = fallback.apps[appID] {
                storeListingToOpen = hit
                return
            }
            UX.warning()
            store.infoMessage = AppText.text("此应用暂未上架正式 App Store")
        }
    }

    @MainActor
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
}

// MARK: - Scroll-Driven Toolbar Icon & Real-Height Expandable Text

@MainActor
private final class TFDetailHeaderScrollObserver: ObservableObject {
    @Published var scrolledAway = false
}

private struct TFDetailToolbarPrincipalIcon: View {
    @ObservedObject var observer: TFDetailHeaderScrollObserver
    let fileURL: URL?
    let colors: TFIconColors?
    let appName: String
    let revision: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TFAppIconView(fileURL: fileURL, colors: colors, appName: appName, size: 30, revision: revision)
            .opacity(observer.scrolledAway ? 1 : 0)
            .animation(UX.Motion.gentle(reduceMotion), value: observer.scrolledAway)
            .accessibilityHidden(true)
    }
}

/// Measures actual rendered line truncation (matching `AppDetailView`) instead of `text.count > 90`.
private struct TFExpandableCardText: View {
    let text: String
    @Binding var expanded: Bool
    var collapsedLineLimit = 4
    var allowTranslation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @State private var translatedText: String?

    private var isTruncated: Bool {
        fullHeight - collapsedHeight > 2
    }

    var body: some View {
        let displayed = translatedText ?? text
        let translates = allowTranslation && TranslateButton.offered(for: text, translation: translatedText)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: displayed)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(expanded ? nil : collapsedLineLimit)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    if abs(collapsedHeight - height) > 0.5 { collapsedHeight = height }
                }
                .background {
                    Text(verbatim: displayed)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .accessibilityHidden(true)
                        .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                            if abs(fullHeight - height) > 0.5 { fullHeight = height }
                        }
                }

            if isTruncated || expanded || translates {
                HStack {
                    if isTruncated || expanded {
                        Button(expanded ? "收起" : "更多") {
                            withAnimation(UX.Motion.layout(reduceMotion)) {
                                expanded.toggle()
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                    Spacer()
                    if translates {
                        TranslateButton(text: text, translation: $translatedText)
                            .font(.subheadline)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .compatibleOnChange(of: translatedText) { value in
            if value != nil, isTruncated {
                withAnimation(UX.Motion.layout(reduceMotion)) { expanded = true }
            }
        }
    }
}

/// Measures actual rendered truncation for a previous TestFlight build's changelog,
/// showing "展开完整日志" / "收起更新日志" only when the text genuinely exceeds 4 lines.
private struct TFBuildReleaseNotesBlock: View {
    let notes: String
    let isExpanded: Bool
    @Binding var translation: String?
    let onToggleExpand: () -> Void
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var displayed: String { translation ?? notes }
    private var isTruncated: Bool { collapsedHeight > 0 && fullHeight - collapsedHeight > 2 }

    var body: some View {
        let translates = TranslateButton.offered(for: notes, translation: translation)
        let showToggle = isTruncated || isExpanded
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: displayed)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(isExpanded ? nil : 4)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    ZStack(alignment: .topLeading) {
                        Text(verbatim: displayed)
                            .font(.footnote)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .accessibilityHidden(true)
                            .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if abs(collapsedHeight - height) > 0.5 { collapsedHeight = height }
                            }
                        Text(verbatim: displayed)
                            .font(.footnote)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .accessibilityHidden(true)
                            .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                if abs(fullHeight - height) > 0.5 { fullHeight = height }
                            }
                    }
                }
            if showToggle || translates {
                HStack(spacing: 12) {
                    if showToggle {
                        Button(isExpanded ? "收起更新日志" : "展开完整日志") {
                            onToggleExpand()
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.borderless)
                    }
                    Spacer()
                    if translates {
                        TranslateButton(text: notes, translation: $translation)
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .compatibleOnChange(of: translation) { value in
            if value != nil, isTruncated, !isExpanded {
                onToggleExpand()
            }
        }
    }
}

/// Sheet listing active (non-expired) previous builds for a TestFlight app & platform.
private struct TestFlightPreviousBuildsView: View {
    let app: TFBetaApp
    let displayName: String
    let currentBuild: TFPlatformBuild?
    @ObservedObject var model: TFHomeModel
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss

    @State private var installTargetURL: URL?
    @State private var sharedFile: SharedFile?
    @State private var expandedBuildNotes = Set<String>()
    @State private var translatedBuildNotes: [String: String] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var platform: String { currentBuild?.platform ?? "ios" }
    private var cacheKey: String { model.previousBuildsKey(appID: app.id, platform: platform) }
    private var builds: [TFPlatformBuild] { model.previousBuildsCache[cacheKey] ?? [] }
    private var isLoading: Bool { model.loadingPreviousBuilds.contains(cacheKey) }
    private var errorText: String? { model.previousBuildsError[cacheKey] }
    private var isAnyBuildBusyForApp: Bool { model.rows[app.id]?.isBusy ?? false }

    var body: some View {
        CompatStack {
            Group {
                if isLoading && builds.isEmpty {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在查询可用的历史版本…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorText, builds.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("无法加载历史版本")
                            .font(.headline)
                        Text(verbatim: errorText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("重试") {
                            UX.feedback()
                            Task { await model.loadPreviousBuilds(for: app, build: currentBuild, force: true) }
                        }
                        .buttonStyle(CapsuleButtonStyle(filled: true))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if builds.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("暂无可用的历史版本")
                            .font(.headline)
                        Text("Apple TestFlight 仅提供仍在测试有效期内的历史版本，已过期版本无法下载。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(builds) { build in
                                buildRow(build)
                            }
                        } footer: {
                            Text("仅列出仍在有效期内的有效版本；不同版本会自动并存，不会覆盖已下载的其他版本。")
                        }
                    }
                    .refreshable {
                        await model.loadPreviousBuilds(for: app, build: currentBuild, force: true)
                    }
                }
            }
            .toolPage()
            .navigationTitle("历史版本与更新日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: cacheKey) {
                await model.loadPreviousBuilds(for: app, build: currentBuild)
            }
            .sheet(isPresented: Binding(
                get: { installTargetURL != nil },
                set: { if !$0 { installTargetURL = nil } }
            )) {
                if let url = installTargetURL {
                    PackageInstallationView(
                        job: model.makeInstallJob(for: app, packageURL: url),
                        packageFileURL: url,
                        packageIconURL: model.iconFiles[app.id],
                        isTestFlight: true
                    )
                    .sheetNotice()
                    .environmentObject(store)
                    .environmentObject(store.downloads)
                }
            }
            .sheet(item: $sharedFile) { item in
                ShareSheet(items: [item.url])
            }
        }
    }

    private func buildRow(_ build: TFPlatformBuild) -> some View {
        let _ = model.productRevision
        let state = model.rowState(app, build: build)
        let isCurrent = build.buildID == currentBuild?.buildID
        let days = build.daysRemaining()
        let sizeText = build.fileSizeBytes.flatMap { $0 > 0 ? $0.byteLabel : nil }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: build.versionSummary.isEmpty ? "Build \(build.buildID)" : build.versionSummary)
                            .font(.body.weight(.semibold).monospacedDigit())
                            .lineLimit(1)
                        if isCurrent {
                            TagBadge(text: "最新", tint: UX.tint)
                        }
                    }

                    let metaParts: [String] = [
                        days.map { $0 == 0 ? AppText.text("已过期") : AppText.text("剩余 \($0) 天") }
                            ?? build.releaseDate.map { $0.formatted(date: .abbreviated, time: .omitted) },
                        sizeText
                    ].compactMap { $0 }
                    if !metaParts.isEmpty {
                        HStack(spacing: 5) {
                            TestFlightIcon(size: 13)
                            Text(verbatim: metaParts.joined(separator: " · "))
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if state.stage == .failed, let err = state.message, !err.isEmpty {
                        Text(verbatim: err)
                            .font(.caption)
                            .foregroundStyle(UX.Semantic.dangerText)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                actionAccessory(for: build, state: state)
            }

            if let notes = build.whatsNew?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                TFBuildReleaseNotesBlock(
                    notes: notes,
                    isExpanded: expandedBuildNotes.contains(build.buildID),
                    translation: Binding(
                        get: { translatedBuildNotes[build.buildID] },
                        set: { translatedBuildNotes[build.buildID] = $0 }
                    ),
                    onToggleExpand: {
                        UX.tapLight()
                        withAnimation(UX.Motion.layout(reduceMotion)) {
                            if expandedBuildNotes.contains(build.buildID) {
                                expandedBuildNotes.remove(build.buildID)
                            } else {
                                expandedBuildNotes.insert(build.buildID)
                            }
                        }
                    }
                )
            } else {
                Text("无更新日志")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private func actionAccessory(for build: TFPlatformBuild, state: TFRowState) -> some View {
        let canInstallNatively = build.isNativeToPhone
        let idleEnabled = model.isSignedIn && !isAnyBuildBusyForApp
        return TFPreviousBuildActionHost(
            build: build,
            state: state,
            progressState: model.progressStore.state(for: app.id),
            canInstallNatively: canInstallNatively,
            idleEnabled: idleEnabled
        ) {
            switch state.stage {
            case .idle, .failed:
                model.start(app, build: build, exactBuildID: true)
            case .resolving, .installing:
                model.cancel(app)
            case .downloading:
                model.pause(app)
            case .paused:
                model.resume(app)
            case .verifying:
                break
            case .done:
                if let url = state.output ?? model.productURL(for: app, buildID: build.buildID) {
                    if canInstallNatively {
                        installTargetURL = url
                    } else {
                        sharedFile = SharedFile(url: url)
                    }
                }
            }
        }
    }
}

/// Leaf host observing only one app's `TFRowProgressState` so 4Hz download progress
/// never re-renders the enclosing `TestFlightDetailView`, driving a single persistent
/// `AppStoreActionButton` morphing between capsule and ring.
private struct TFHeroPrimaryActionHost: View {
    let rowState: TFRowState
    @ObservedObject var progressState: TFRowProgressState
    let idleTitle: String
    let doneTitle: String
    let isSelectedBuildNative: Bool
    let isInstalling: Bool
    let isSignedIn: Bool
    let action: () -> Void

    private var effectiveTotal: Int64 {
        progressState.total > 0 ? progressState.total : rowState.total
    }

    private var effectiveFraction: Double {
        progressState.total > 0 ? progressState.fraction : rowState.fraction
    }

    var body: some View {
        let phase: AppStoreActionPhase = {
            switch rowState.stage {
            case .idle:
                return .capsule(title: idleTitle, filled: true, enabled: isSignedIn)
            case .resolving, .installing:
                return .loading
            case .downloading:
                return effectiveTotal > 0 ? .downloading(effectiveFraction) : .loading
            case .paused:
                return .capsule(title: AppText.text("继续"), filled: true, enabled: true)
            case .verifying:
                return .processing
            case .done:
                if isSelectedBuildNative && isInstalling {
                    return .loading
                }
                return .capsule(title: doneTitle, filled: true, enabled: true)
            case .failed:
                return .capsule(title: AppText.text("重试"), filled: true, enabled: isSignedIn)
            }
        }()
        let label: String = {
            switch rowState.stage {
            case .idle: return idleTitle
            case .resolving, .installing: return AppText.text("取消")
            case .downloading: return AppText.text("暂停")
            case .paused: return AppText.text("继续")
            case .verifying: return AppText.text("正在校验")
            case .done: return doneTitle
            case .failed: return AppText.text("重试")
            }
        }()
        let valueText: String = {
            if rowState.stage == .downloading, effectiveTotal > 0 {
                return "\(Int((effectiveFraction * 100).rounded()))%"
            }
            return ""
        }()
        AppStoreActionButton(
            phase: phase,
            alignment: .leading,
            minSlotHeight: 30,
            insideNavigationLink: false,
            accessibilityLabelText: label,
            accessibilityValueText: valueText,
            action: action
        )
    }
}

private struct TFPreviousBuildActionHost: View {
    let build: TFPlatformBuild
    let state: TFRowState
    @ObservedObject var progressState: TFRowProgressState
    let canInstallNatively: Bool
    let idleEnabled: Bool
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
                return .capsule(title: AppText.text("下载"), filled: false, enabled: idleEnabled)
            case .resolving, .installing:
                return .loading
            case .downloading:
                return effectiveTotal > 0 ? .downloading(effectiveFraction) : .loading
            case .paused:
                return .capsule(title: AppText.text("继续"), filled: false, enabled: true)
            case .verifying:
                return .processing
            case .done:
                return .capsule(
                    title: canInstallNatively ? AppText.text("安装") : AppText.text("导出"),
                    filled: true,
                    enabled: true
                )
            case .failed:
                return .capsule(title: AppText.text("重试"), filled: false, enabled: idleEnabled)
            }
        }()
        let label: String = {
            switch state.stage {
            case .idle: return AppText.text("下载 \(build.versionSummary)")
            case .resolving, .installing: return AppText.text("取消")
            case .downloading: return AppText.text("暂停")
            case .paused: return AppText.text("继续")
            case .verifying: return AppText.text("正在校验")
            case .done: return canInstallNatively ? AppText.text("安装") : AppText.text("导出")
            case .failed: return AppText.text("重试")
            }
        }()
        let valueText: String = {
            if state.stage == .downloading, effectiveTotal > 0 {
                return "\(Int((effectiveFraction * 100).rounded()))%"
            }
            return ""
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

#endif
