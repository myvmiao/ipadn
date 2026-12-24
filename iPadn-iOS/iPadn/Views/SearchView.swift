import SwiftUI
import CryptoKit
import ImageIO
import UIKit

/// App Store-style search: title with the account avatar on one line, a
/// capsule search bar under it, filter chips, recent
/// searches as suggestions, and result rows with a "获取" capsule.
struct SearchView: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var searchState: SearchState
    @EnvironmentObject private var apple: AppleService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmClear = false
    @State private var viewingFavorite: StoreApp?
    @State private var headerAway = false
    @State private var searchHints: [String] = []
    private var displayedRegions: [String] {
        var list = store.settings.searchRegions
        let active = store.settings.store.country.uppercased()
        if !active.isEmpty && !list.contains(active) {
            list.insert(active, at: 0)
        }
        return list.isEmpty ? StoreRegions.defaultSearchRegions : list
    }
    var body: some View {
        List {
            Section {
                PageHeader(title: "搜索") { AccountMenuButton() }
                    .onScrolledUnderBar { headerAway = $0 }
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
                SearchInput(text: $searchState.searchText, placeholder: "名称、App ID、Bundle ID 或链接", capsule: true,
                            submit: { searchHints = []; store.search() }, clear: { searchHints = []; store.clearSearch() })
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                HStack(spacing: 8) {
                    regionPicker
                    platformPicker
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
            }
            .listRowBackground(Color.clear).listRowSeparator(.hidden)

            // Official App Store autocomplete hints while typing before submitting.
            let typedTerm = searchState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !searchHints.isEmpty && !store.searching && !typedTerm.isEmpty && typedTerm != store.lastSearchTerm {
                Section {
                    ForEach(searchHints, id: \.self) { hint in
                        Button {
                            searchHints = []
                            UX.tapLight()
                            store.search(hint)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "magnifyingglass")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(verbatim: hint)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.up.left")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("搜索建议")
                }
            }

            // Placeholders where the results will appear, so they replace the
            // loading rows instead of pushing everything down.
            if store.searching {
                Section {
                    HStack {
                        ProgressView()
                        Text("正在搜索…").font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Button("取消") { store.cancelSearch() }
                            .buttonStyle(.borderless)
                    }
                    if store.results.isEmpty { AppSkeleton(); AppSkeleton() }
                }
            }
            if let error = store.searchError {
                Section { InlineIssue(message: error) { store.search(store.lastSearchTerm) } }
            }
            if !store.results.isEmpty {
                Section {
                    ForEach(store.results) { app in resultRow(app, note: app.tvOSCandidate == true ? AppText.text("可能支持 Apple TV") : nil) }
                } header: { Text("\(store.results.count) 个结果").monospacedDigit() }
            }
            if !store.localResults.isEmpty {
                Section {
                    ForEach(store.localResults.map(LocalSearchResultRow.init)) { item in
                        resultRow(item.app, note: nil)
                    }
                } header: { Text("更多结果") }
            }
            if store.results.isEmpty && store.localResults.isEmpty && store.hasSearched && !store.searching && store.searchError == nil {
                Section {
                    EmptyState(title: "无结果", message: "“\(store.lastSearchTerm)”没有匹配的应用。试试 App ID、App Store 链接或其他地区。",
                               symbol: "magnifyingglass", actionTitle: "清除搜索", action: { store.clearSearch() })
                }.listRowBackground(Color.clear)
            }
            if !store.hasSearched && !store.searching {
                suggestions
            }
        }
        .compatibleOnChange(of: store.settings.store.country) { _ in UX.dismissKeyboard(); UX.feedback() }
        .compatibleOnChange(of: store.settings.store.platform) { _ in
            MicroHintStore.shared.complete(.searchPlatformPicker)
            UX.dismissKeyboard()
            UX.feedback()
        }
        .dismissKeyboardOnBackgroundTap()
        .onDisappear { UX.dismissKeyboard() }
        .toolPage()
        .rootTabBar("搜索", headerScrolledAway: headerAway)
        .compatibleNavigationDestination(item: $viewingFavorite) { app in AppDetailView(app: app) }
        .task { await store.loadNameCatalog() }
        .task { await store.checkWatched() }
        .task { await store.ensureOwnedLoaded() }
        .task(id: "\(searchState.searchText)|\(store.settings.store.country)") {
            let trimmed = searchState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !store.searching,
                  trimmed != store.lastSearchTerm,
                  !trimmed.lowercased().hasPrefix("http"),
                  !trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !SearchQuery.isLikelyBundleID(trimmed) else {
                if !searchHints.isEmpty { searchHints = [] }
                return
            }
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            let fetched = await StoreService.searchHints(term: trimmed, country: store.settings.store.country)
            guard !Task.isCancelled else { return }
            let current = searchState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            if current == trimmed && current != store.lastSearchTerm && !store.searching {
                searchHints = fetched
            }
        }
    }

    /// Distinct section-scoped row identity prevents UICollectionView diffing
    /// from ghosting duplicate cells when an app moves from local to remote results.
    private struct LocalSearchResultRow: Identifiable {
        let app: StoreApp
        var id: String { "local:" + app.id }
    }

    private func resultRow(_ app: StoreApp, note: String?) -> some View {
        NavigationLink { AppDetailView(app: app) } label: {
            AppRow(app: app, subtitle: note.map { [app.displayCategory, $0].filter { !$0.isEmpty }.joined(separator: " · ") }) {
                StoreDownloadActionButton(
                    app: app,
                    idleTitle: store.settings.store.platform.supportsIPA ? "获取" : "获取 PKG",
                    filled: false,
                    insideNavigationLink: true,
                    alignment: .center,
                    idleAccessibilityLabel: AppText.text("获取 \(app.name)")
                )
            }
        }
        .contextMenu {
            Button(store.isFavorite(app) ? "取消关注" : "关注", systemImage: store.isFavorite(app) ? "bell.slash" : "bell") {
                store.toggleFavorite(app); UX.feedback()
            }
        }
    }

    @ViewBuilder private var suggestions: some View {
        if !store.searchHistory.isEmpty {
            // Short terms as chips that wrap, rather than one wide row each.
            Section {
                CompatChipFlow(spacing: 8) {
                    let firstHistoryID = store.searchHistory.first?.id
                    ForEach(Array(store.searchHistory.prefix(12))) { item in
                        // Tap searches; a long press lifts just this chip with a Delete menu.
                        CompatMenuChip(title: item.term, symbol: "magnifyingglass", identifier: "history.\(item.id)",
                                 deleteTitle: AppText.text("删除")) {
                            store.search(item.term)
                        } onDelete: {
                            UX.tapLight()
                            MicroHintStore.shared.complete(.searchChipDelete)
                            withAnimation(UX.Motion.layout(reduceMotion)) { store.removeHistory(item.term) }
                        }
                        .microHintPopover(
                            id: .searchChipDelete,
                            message: "长按搜索词可单独删除",
                            symbol: "hand.tap",
                            arrowEdge: .top,
                            when: item.id == firstHistoryID && !store.hasSearched && !store.searching
                        )
                    }
                }
                .listRowBackground(Color.clear)
                // Flush with the SearchInput outer edges (leading/trailing = 0).
                // Vertical 7pt margin keeps every 38pt capsule (r = 19pt) inside
                // the transparent cell's corner mask without clipping its ends.
                .listRowInsets(EdgeInsets(top: 7, leading: 0, bottom: 7, trailing: 0))
            } header: {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("最近搜索").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("清除") { confirmClear = true }
                        .font(.body.weight(.semibold))
                        .textCase(nil)
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .actionConfirmation(isPresented: $confirmClear, title: "清除最近搜索？", confirmTitle: "清除") {
                            withAnimation(UX.motion(reduceMotion)) { store.clearHistory() }
                        }
                }
            }
        }
        if !store.favorites.isEmpty {
            Section {
                ForEach(store.favorites) { app in
                    Button { viewingFavorite = app } label: {
                        HStack {
                            WatchRow(app: app)
                            DisclosureChevron()
                        }.contentShape(Rectangle())
                    }
                        .buttonStyle(RevealRowButtonStyle())
                        .accessibilityIdentifier("favorite." + app.id)
                        .revealDelete(id: "favorite." + app.id, title: "取消关注", fills: true) { withAnimation { store.toggleFavorite(app) } }
                }
            } header: {
                HStack {
                    Text("关注").font(.title3.weight(.bold)).foregroundStyle(.primary).textCase(nil)
                    Spacer()
                    if store.watchChecking { ProgressView().controlSize(.small) }
                }
            }
        }
        // The charts come after what the user searched and follows.
        DiscoverSection()
    }

    private func chip(_ title: String, symbol: String, highlighted: Bool = false) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.caption.weight(.semibold))
            Text(title).font(.subheadline.weight(.medium)).lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.bold))
        }
        .foregroundStyle(highlighted ? UX.onAccent : .primary)
        .padding(.horizontal, 12).frame(minHeight: 36)
        .background(highlighted ? UX.tint : Color(.secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().strokeBorder(highlighted ? Color.clear : Color(.separator), lineWidth: 0.5))
        .contentShape(Capsule())
    }
    private var regionPicker: some View {
        Menu {
            Picker("商店地区", selection: $store.settings.store.country) {
                ForEach(displayedRegions, id: \.self) { code in Text(StoreRegions.name(code)).tag(code) }
            }
        } label: { chip(StoreRegions.name(store.settings.store.country), symbol: "globe") }
        .menuIndicator(.hidden)
        .accessibilityLabel("商店地区")
    }
    private var platformPicker: some View {
        Menu {
            Picker("应用平台", selection: $store.settings.store.platform) {
                ForEach(AppPlatform.allCases) { platform in Label(platform.title, systemImage: platform.symbol).tag(platform) }
            }
        } label: {
            chip(
                store.settings.store.platform.title,
                symbol: store.settings.store.platform.symbol,
                highlighted: store.settings.store.platform != .iOS
            )
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("应用平台：\(store.settings.store.platform.title)")
        .microHintPopover(
            id: .searchPlatformPicker,
            message: "点按可切换 iOS、iPadOS、macOS 或 tvOS 平台搜索与下载",
            symbol: "square.stack.3d.up",
            arrowEdge: .top,
            when: !store.hasSearched && !store.searching
        )
    }
}

/// App Store's top-right account button: avatar with a quick account switcher.
struct AccountMenuButton: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var apple: AppleService
    var body: some View {
        if apple.accounts.isEmpty {
            Button {
                UX.tapLight()
                store.chrome.loginPrompt = ToolStore.LoginPrompt(accountID: nil, retry: nil)
            } label: {
                AccountAvatar(account: nil, size: 32, nameOrder: store.settings.accountNameOrder)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("登录 Apple 账号")
        } else {
            Menu {
                Section("切换账号") {
                    ForEach(apple.accounts) { account in
                        Button {
                            MicroHintStore.shared.complete(.searchAvatarQuickSwitch)
                            if account.needsReauthentication {
                                store.selectTab(.accounts)
                                UX.feedback()
                            } else {
                                apple.select(account.id)
                                UX.feedback()
                            }
                        } label: {
                            let item = account.switcherMenuDisplay(
                                nameOrder: store.settings.accountNameOrder,
                                privacyMode: store.settings.privacyMode
                            )
                            let isCurrent = !account.needsReauthentication && account.id == apple.activeID
                            let useRegionBadge = store.settings.accountAvatarStyle == .regionCode
                            Label {
                                Text(verbatim: item.title)
                            } icon: {
                                if account.needsReauthentication {
                                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                                } else if useRegionBadge, let code = item.regionCode, !code.isEmpty {
                                    Image(uiImage: MenuRegionBadge.image(for: code, filled: isCurrent))
                                } else {
                                    Image(systemName: isCurrent ? "checkmark" : "person.crop.circle")
                                }
                            }
                            if let subtitle = item.subtitle {
                                Text(verbatim: subtitle)
                            }
                        }
                    }
                }
                Button("账号与设置", systemImage: "person.crop.circle") { UX.feedback(); store.selectTab(.accounts) }
            } label: {
                AccountAvatar(account: apple.active, size: 32, nameOrder: store.settings.accountNameOrder)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("切换或管理账号")
            .microHintPopover(
                id: .searchAvatarQuickSwitch,
                message: "点按头像可随时快速切换 Apple 账号",
                symbol: "person.2",
                arrowEdge: .top,
                inToolbar: true,
                when: apple.accounts.count > 1
            )
            .onAppear {
                if store.settings.accountAvatarStyle == .regionCode {
                    MenuRegionBadge.prewarm(codes: apple.accounts.compactMap { StoreService.country(forStorefront: $0.storeFront) })
                }
            }
        }
    }
}

/// Persists optional user-picked account avatars in `Application Support/AccountAvatars/`.
/// Stored as 512x512 square PNG (when alpha transparency is present) or JPEG (when opaque),
/// keyed by SHA-256 of the normalized account identifier. All disk I/O runs asynchronously on
/// a dedicated serial queue so SwiftUI `body` never blocks on filesystem reads.
@MainActor
final class AccountAvatarStore: ObservableObject {
    static let shared = AccountAvatarStore()
    nonisolated static let maxImportBytes = 25 * 1024 * 1024
    private nonisolated static let outputSide: CGFloat = 512
    private nonisolated static let previewMaxPixelSize = 1536
    private nonisolated static let maxSourceDimension = 24_000
    private nonisolated static let maxSourcePixels: Int64 = 100_000_000

    private final class GenerationTable: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Int] = [:]

        func current(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return values[key] ?? 0
        }

        @discardableResult
        func bump(for key: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            let next = (values[key] ?? 0) &+ 1
            values[key] = next
            return next
        }
    }

    struct CropPreview {
        let image: UIImage
        let hasTransparency: Bool
    }

    @Published private(set) var revision = 0
    @Published var defaultStyle: AccountAvatarStyle = .initials
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 32
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    private var missing = Set<String>()
    private var loading = Set<String>()
    private let generations = GenerationTable()
    private let diskQueue = DispatchQueue(label: "iPadn.avatar-disk", qos: .userInitiated)

    private init() {}

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    private nonisolated static var directory: URL {
        LocalResources.support.appendingPathComponent("AccountAvatars", isDirectory: true)
    }

    private nonisolated static func normalizedKey(for accountID: String) -> String {
        AppleAccount.normalizedIdentifier(accountID)
    }

    private nonisolated static func fileURLs(forKey key: String) -> (png: URL, jpg: URL) {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let dir = directory
        return (
            png: dir.appendingPathComponent(digest + ".png"),
            jpg: dir.appendingPathComponent(digest + ".jpg")
        )
    }

    private nonisolated static func imageCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        return max(1, Int(image.size.width * image.size.height * image.scale * image.scale * 4))
    }

    func image(for accountID: String) -> UIImage? {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if missing.contains(key) { return nil }
        if loading.insert(key).inserted {
            let expectedGen = generations.current(for: key)
            let urls = Self.fileURLs(forKey: key)
            let queue = diskQueue
            Task { @MainActor [weak self] in
                let loaded: (UIImage, Int)? = await withCheckedContinuation { continuation in
                    queue.async {
                        let fm = FileManager()
                        for candidate in [urls.png, urls.jpg] {
                            guard fm.fileExists(atPath: candidate.path),
                                  let data = try? Data(contentsOf: candidate),
                                  let img = UIImage(data: data) else { continue }
                            continuation.resume(returning: (img, Self.imageCost(img)))
                            return
                        }
                        continuation.resume(returning: nil)
                    }
                }
                guard let self else { return }
                self.loading.remove(key)
                guard self.generations.current(for: key) == expectedGen else { return }
                if let (img, cost) = loaded {
                    self.cache.setObject(img, forKey: key as NSString, cost: cost)
                    self.missing.remove(key)
                    self.revision &+= 1
                } else {
                    self.missing.insert(key)
                }
            }
        }
        return nil
    }

    func hasCustomAvatar(for accountID: String) -> Bool {
        image(for: accountID) != nil
    }

    /// Safely decodes and orientation-normalizes a picked image off `@MainActor` with
    /// pixel-dimension bomb guards (never falls back to unbounded full-resolution decode).
    nonisolated static func prepareCropPreview(from data: Data, maxBytes: Int = AccountAvatarStore.maxImportBytes) throws -> CropPreview {
        guard !data.isEmpty, data.count <= maxBytes else {
            throw ToolError.message(
                data.count > maxBytes
                    ? AppText.text("图片文件过大，请选择 25 MB 以内的图片")
                    : AppText.text("无法读取所选图片，请换一张重试")
            )
        }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int {
            guard width > 0, height > 0,
                  width <= maxSourceDimension, height <= maxSourceDimension,
                  Int64(width) * Int64(height) <= maxSourcePixels else {
                throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
            }
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: previewMaxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOptions as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        let image = UIImage(cgImage: cg, scale: 1, orientation: .up)
        return CropPreview(image: image, hasTransparency: cgImageHasTransparency(cg))
    }

    /// Renders the user-selected square crop region to 512×512 PNG (if alpha present) or JPEG
    /// and writes it on the serialized disk queue guarded by a per-account generation counter.
    func saveCropped(image: UIImage, cropRect: CGRect, for accountID: String) async throws {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty, let cgSource = image.cgImage else {
            throw ToolError.message(AppText.text("无法读取所选图片，请换一张重试"))
        }
        let targetGen = generations.bump(for: key)
        let genTable = generations
        let urls = Self.fileURLs(forKey: key)
        let queue = diskQueue
        let side = Self.outputSide
        let imgSize = image.size

        let saved: (UIImage, Int)? = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard genTable.current(for: key) == targetGen else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let encoded = Self.renderCroppedAvatar(cgSource: cgSource, logicalSize: imgSize, cropRect: cropRect, side: side),
                      let decoded = UIImage(data: encoded.data) else {
                    continuation.resume(throwing: ToolError.message(AppText.text("无法读取所选图片，请换一张重试")))
                    return
                }
                guard genTable.current(for: key) == targetGen else {
                    continuation.resume(returning: nil)
                    return
                }
                do {
                    let fm = FileManager()
                    let primary = encoded.isPNG ? urls.png : urls.jpg
                    let stale = encoded.isPNG ? urls.jpg : urls.png
                    try fm.createDirectory(at: primary.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoded.data.write(to: primary, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try? fm.removeItem(at: stale)
                    continuation.resume(returning: (decoded, Self.imageCost(decoded)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        guard let (decoded, cost) = saved, generations.current(for: key) == targetGen else { return }
        cache.setObject(decoded, forKey: key as NSString, cost: cost)
        missing.remove(key)
        loading.remove(key)
        revision &+= 1
    }

    func save(imageData: Data, for accountID: String) async throws {
        let preview = try await Task.detached(priority: .userInitiated) {
            try Self.prepareCropPreview(from: imageData)
        }.value
        let side = min(preview.image.size.width, preview.image.size.height)
        let rect = CGRect(
            x: (preview.image.size.width - side) * 0.5,
            y: (preview.image.size.height - side) * 0.5,
            width: side,
            height: side
        )
        try await saveCropped(image: preview.image, cropRect: rect, for: accountID)
    }

    func remove(for accountID: String) {
        let key = Self.normalizedKey(for: accountID)
        guard !key.isEmpty else { return }
        let targetGen = generations.bump(for: key)
        let genTable = generations
        let urls = Self.fileURLs(forKey: key)
        cache.removeObject(forKey: key as NSString)
        loading.remove(key)
        missing.insert(key)
        revision &+= 1
        diskQueue.async {
            guard genTable.current(for: key) == targetGen else { return }
            let fm = FileManager()
            try? fm.removeItem(at: urls.png)
            try? fm.removeItem(at: urls.jpg)
        }
    }

    private nonisolated static let maxBackupAvatarBytes = 1 * 1024 * 1024
    private nonisolated static let maxBackupTotalBytes = 8 * 1024 * 1024
    private nonisolated static let maxBackupAvatarCount = 24

    /// Exports existing on-disk custom avatars as base64 strings keyed by normalized account ID.
    func exportEncodedAvatars(for accountIDs: [String]) -> [String: String] {
        var uniqueKeys: [String] = []
        var seen = Set<String>()
        for id in accountIDs {
            let key = Self.normalizedKey(for: id)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            uniqueKeys.append(key)
            if uniqueKeys.count >= Self.maxBackupAvatarCount { break }
        }
        guard !uniqueKeys.isEmpty else { return [:] }
        return diskQueue.sync {
            let fm = FileManager()
            var encoded: [String: String] = [:]
            var totalBytes = 0
            for key in uniqueKeys {
                let urls = Self.fileURLs(forKey: key)
                for candidate in [urls.png, urls.jpg] {
                    guard fm.fileExists(atPath: candidate.path),
                          let data = try? Data(contentsOf: candidate),
                          !data.isEmpty,
                          data.count <= Self.maxBackupAvatarBytes,
                          totalBytes + data.count <= Self.maxBackupTotalBytes else { continue }
                    encoded[key] = data.base64EncodedString()
                    totalBytes += data.count
                    break
                }
            }
            return encoded
        }
    }

    /// Restores base64-encoded custom avatars from a backup through full image validation and re-encoding.
    func importEncodedAvatars(_ map: [String: String], overwriteExisting: Bool) async {
        guard !map.isEmpty else { return }
        let entries = Array(map.prefix(Self.maxBackupAvatarCount))
        for (rawKey, base64) in entries {
            let key = Self.normalizedKey(for: rawKey)
            guard !key.isEmpty,
                  base64.utf8.count <= (Self.maxBackupAvatarBytes * 4) / 3 + 64,
                  let data = Data(base64Encoded: base64),
                  !data.isEmpty,
                  data.count <= Self.maxBackupAvatarBytes else { continue }
            if !overwriteExisting {
                let urls = Self.fileURLs(forKey: key)
                let exists: Bool = await withCheckedContinuation { continuation in
                    diskQueue.async {
                        let fm = FileManager()
                        continuation.resume(returning: fm.fileExists(atPath: urls.png.path) || fm.fileExists(atPath: urls.jpg.path))
                    }
                }
                if exists { continue }
            }
            try? await save(imageData: data, for: key)
        }
    }

    private nonisolated static func cgImageHasTransparency(_ cgImage: CGImage) -> Bool {
        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        let sampleSide = 32
        var alpha = [UInt8](repeating: 255, count: sampleSide * sampleSide)
        guard let ctx = CGContext(
            data: &alpha,
            width: sampleSide,
            height: sampleSide,
            bitsPerComponent: 8,
            bytesPerRow: sampleSide,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.clear(CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSide, height: sampleSide))
        return alpha.contains { $0 < 250 }
    }

    private nonisolated static func renderCroppedAvatar(
        cgSource: CGImage,
        logicalSize: CGSize,
        cropRect: CGRect,
        side: CGFloat
    ) -> (data: Data, isPNG: Bool)? {
        guard logicalSize.width > 0, logicalSize.height > 0, cropRect.width > 0, cropRect.height > 0 else { return nil }
        let pxW = CGFloat(cgSource.width)
        let pxH = CGFloat(cgSource.height)
        let scaleX = pxW / logicalSize.width
        let scaleY = pxH / logicalSize.height
        let cropSidePx = max(1, min(cropRect.width * scaleX, cropRect.height * scaleY, pxW, pxH))
        let originX = min(max(0, (cropRect.midX * scaleX - cropSidePx * 0.5).rounded(.toNearestOrAwayFromZero)), max(0, pxW - cropSidePx))
        let originY = min(max(0, (cropRect.midY * scaleY - cropSidePx * 0.5).rounded(.toNearestOrAwayFromZero)), max(0, pxH - cropSidePx))
        let pixelRect = CGRect(x: originX, y: originY, width: cropSidePx, height: cropSidePx).integral
        guard let croppedCG = cgSource.cropping(to: pixelRect), croppedCG.width > 0, croppedCG.height > 0 else { return nil }

        let keepAlpha = cgImageHasTransparency(croppedCG)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !keepAlpha
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let rendered = renderer.image { ctx in
            if !keepAlpha {
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            ctx.cgContext.interpolationQuality = .high
            UIImage(cgImage: croppedCG, scale: 1, orientation: .up)
                .draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        if keepAlpha, let png = rendered.pngData() {
            return (png, true)
        }
        if let jpg = rendered.jpegData(compressionQuality: 0.88) {
            return (jpg, false)
        }
        return nil
    }
}

struct AccountAvatar: View {
    let account: AppleAccount?
    var size: CGFloat = 32
    var nameOrder: AccountNameOrder = .givenFirst
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var avatarStore = AccountAvatarStore.shared
    private var initials: String {
        guard let account else { return "" }
        let trimmed = account.displayName(order: nameOrder).trimmingCharacters(in: .whitespacesAndNewlines)
        if let meaningful = trimmed.first(where: { $0.isLetter || $0.isNumber }) {
            return String(meaningful).uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }
    private var regionBadge: String? {
        guard avatarStore.defaultStyle == .regionCode, let account else { return nil }
        if let mapped = StoreService.country(forStorefront: account.storeFront)?
            .trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           mapped.count == 2, mapped.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return mapped
        }
        let raw = account.storeFront.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if raw.count == 2, raw.allSatisfy({ $0.isASCII && $0.isLetter }) {
            return raw
        }
        return nil
    }
    private var badgeText: String {
        regionBadge ?? initials
    }
    private var usesRegionBadge: Bool {
        regionBadge != nil
    }
    private var customImage: UIImage? {
        _ = avatarStore.revision
        guard let account else { return nil }
        return avatarStore.image(for: account.id)
    }
    private var gradientColors: [Color] {
        colorScheme == .dark
            ? [Color(red: 0.53, green: 0.55, blue: 0.59), Color(red: 0.41, green: 0.43, blue: 0.47)]
            : [Color(red: 0.73, green: 0.75, blue: 0.79), Color(red: 0.61, green: 0.63, blue: 0.68)]
    }
    var body: some View {
        ZStack {
            if account == nil {
                Circle().fill(Color(.tertiarySystemFill))
                Image(systemName: "person.fill").font(.system(size: size * 0.5)).foregroundStyle(.secondary)
            } else if let customImage {
                Image(uiImage: customImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            } else {
                Circle().fill(LinearGradient(colors: gradientColors,
                                             startPoint: .top, endPoint: .bottom))
                Text(badgeText)
                    .font(.system(size: size * (usesRegionBadge ? 0.36 : 0.45), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, usesRegionBadge ? size * 0.08 : 0)
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                    .compatContentTransitionOpacity()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
