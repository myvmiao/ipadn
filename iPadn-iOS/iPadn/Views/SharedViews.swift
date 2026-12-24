import SwiftUI
import WebKit
import UIKit
import ImageIO
import CryptoKit
#if DEBUG
import os
#endif

/// ImageIO thumbnail downsampler that decodes directly at target pixel size without
/// first materializing full-resolution bitmaps in RAM.
enum ImageDownsampler {
    static func decode(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let clamped = max(1, Int(maxPixelSize.rounded(.up)))
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: clamped,
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cg)
        }
        return UIImage(data: data)
    }

    /// Trims uniform transparent outer canvas padding found on macOS Big Sur+ App Store
    /// icon PNGs (~10% transparent margin + drop shadow around an 824x824 squircle inside
    /// a 1024x1024 canvas) so Mac icons fill iOS's squircle frame edge-to-edge without
    /// looking shrunk inside a double border. Opaque images bail out in O(1).
    static func trimTransparentIconPadding(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return image
        default:
            break
        }
        let width = cg.width
        let height = cg.height
        guard width >= 32, height >= 32, abs(width - height) <= max(2, width / 20) else { return image }

        let bytesPerRow = width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)
        let rendered: Bool = rgba.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return image }

        // Threshold at 200/255 ignores soft macOS outer drop shadows and finds the true icon squircle.
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1
        for y in 0..<height {
            let rowStart = y * bytesPerRow
            for x in 0..<width where rgba[rowStart + x * 4 + 3] >= 200 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX > minX, maxY > minY else { return image }

        let left = minX
        let right = width - 1 - maxX
        let top = minY
        let bottom = height - 1 - maxY
        let minPad = max(2, Int((Double(width) * 0.04).rounded(.down)))
        let maxPad = Int((Double(width) * 0.18).rounded(.up))
        guard left >= minPad, right >= minPad, top >= minPad, bottom >= minPad,
              left <= maxPad, right <= maxPad, top <= maxPad, bottom <= maxPad else {
            return image
        }

        let boxW = maxX - minX + 1
        let boxH = maxY - minY + 1
        guard abs(boxW - boxH) <= max(4, width / 12) else { return image }

        // Shave 1px inward to eliminate any dark drop-shadow antialiasing rim along the squircle edge.
        let side = min(boxW, boxH) - 2
        guard side >= 24 else { return image }
        let originX = minX + (boxW - side) / 2
        let originY = minY + (boxH - side) / 2
        let cropRect = CGRect(x: originX, y: originY, width: side, height: side)
        guard let cropped = cg.cropping(to: cropRect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    /// Pre-decompresses bitmap pixels off the main thread so CoreAnimation displays
    /// newly loaded icons on frame 0 without main-thread decode hitches at 120 Hz.
    static func prepareForDisplay(_ image: UIImage) -> UIImage {
        image.preparingForDisplay() ?? image
    }
}

/// Centralized memory-pressure & background eviction coordinator across all image caches.
@MainActor
final class ImageCacheMemoryCoordinator {
    static let shared = ImageCacheMemoryCoordinator()
    private var memoryObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    private init() {
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                Self.clearAll()
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                ScreenshotCache.removeAll()
            }
        }
    }

    func install() {}

    static func clearAll() {
        IconCache.removeAll()
        ScreenshotCache.removeAll()
        VersionIconCache.removeAll()
        AccountAvatarStore.shared.clearMemoryCache()
        #if canImport(TestFlightKit)
        TFIconImageCache.removeAll()
        #endif
    }
}

struct AppIcon: View {
    var url: URL?
    var size: CGFloat = 56
    var isTestFlight: Bool = false
    /// The image last loaded, with the address it came from and whether it matches target resolution.
    @State private var loaded: (url: URL, image: UIImage, isExact: Bool)?
    private var source: URL? { url.map { $0.isFileURL ? $0 : StoreService.sharpArtwork($0) } }
    private struct LoadKey: Equatable {
        let source: URL?
        let hasExact: Bool
    }
    private func resolvedImage(for source: URL?) -> (image: UIImage?, hasExact: Bool) {
        let bestMemory = source.flatMap { IconCache.cachedBest($0, size: size) }
        let stateMatch: (image: UIImage, isExact: Bool)? = loaded.flatMap {
            $0.url == source ? ($0.image, $0.isExact) : nil
        }
        if let bestMemory, bestMemory.isExact { return (bestMemory.image, true) }
        if let stateMatch, stateMatch.isExact { return (stateMatch.image, true) }
        if let bestMemory { return (bestMemory.image, false) }
        if let stateMatch { return (stateMatch.image, false) }
        return (nil, false)
    }
    var body: some View {
        let source = source
        // Exact match in memory wins; otherwise reuse a list-sized thumbnail synchronously
        // on frame 0 (instant low-res -> hi-res promotion) so detail headers never flash grey.
        let resolved = resolvedImage(for: source)
        let displayed = resolved.image
        let hasExact = resolved.hasExact
        ZStack {
            if let displayed {
                Image(uiImage: displayed).resizable().interpolation(.medium).scaledToFill().transition(.opacity)
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * UX.iconCorner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * UX.iconCorner, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
        .task(id: LoadKey(source: source, hasExact: hasExact)) {
            guard !hasExact, let source else { return }
            if let hit = IconCache.cached(source, size: size) {
                loaded = (source, hit, true)
                return
            }
            let priority: TaskPriority = size > 64 ? .userInitiated : .utility
            guard let decoded = await IconCache.load(source, size: size, priority: priority), !Task.isCancelled else { return }
            if displayed != nil {
                // Already displaying a sharp thumbnail: upgrade seamlessly without opacity flash.
                loaded = (source, decoded, true)
            } else {
                withAnimation(.easeOut(duration: 0.16)) { loaded = (source, decoded, true) }
            }
        }
    }
    private var placeholder: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if isTestFlight {
                TestFlightIcon(size: size * 0.44)
                    .foregroundStyle(.secondary.opacity(0.68))
            } else {
                Image(systemName: "app.fill").font(.system(size: size * 0.4)).foregroundStyle(.quaternary)
            }
        }
    }
}

/// Crisp template-rendered mini region tag (e.g. `TW`, `US`) for native `UIMenu` items.
/// Uses a delicate outline tag for inactive accounts and a solid punched-out pill
/// (SF Symbols `.fill` style) for the currently active account. Supports background pre-warming
/// so switching accounts never draws bitmaps on the main thread during animations.
@MainActor
enum MenuRegionBadge {
    private static var cache: [String: UIImage] = [:]

    static func image(for code: String, filled: Bool = false) -> UIImage {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cacheKey = "\(normalized)|\(filled ? "1" : "0")"
        if let cached = cache[cacheKey] { return cached }
        let rendered = render(code: normalized, filled: filled)
        cache[cacheKey] = rendered
        return rendered
    }

    static func prewarm(codes: [String]) {
        let missing = Array(Set(codes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }.filter { !$0.isEmpty }))
            .flatMap { code -> [(String, Bool)] in
                var pairs: [(String, Bool)] = []
                if cache["\(code)|0"] == nil { pairs.append((code, false)) }
                if cache["\(code)|1"] == nil { pairs.append((code, true)) }
                return pairs
            }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) {
            let built = missing.map { ("\($0.0)|\($0.1 ? "1" : "0")", render(code: $0.0, filled: $0.1)) }
            await MainActor.run {
                for (key, img) in built where cache[key] == nil {
                    cache[key] = img
                }
            }
        }
    }

    private nonisolated static func render(code: String, filled: Bool) -> UIImage {
        let size = CGSize(width: 22, height: 14)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        format.scale = 3
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let font = UIFont.systemFont(ofSize: code.count > 2 ? 6.8 : 8.0, weight: filled ? .bold : .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.black,
                .kern: 0.2,
            ]
            let attr = NSAttributedString(string: code, attributes: attrs)
            let textSize = attr.size()
            let drawOrigin = CGPoint(
                x: (size.width - textSize.width) / 2,
                y: (size.height - textSize.height) / 2 - 0.15
            )
            if filled {
                let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 3.8)
                UIColor.black.setFill()
                path.fill()
                ctx.cgContext.setBlendMode(.clear)
                attr.draw(at: drawOrigin)
                ctx.cgContext.setBlendMode(.normal)
            } else {
                let strokeWidth: CGFloat = 1.0
                let insetRect = CGRect(origin: .zero, size: size).insetBy(dx: strokeWidth / 2, dy: strokeWidth / 2)
                let path = UIBezierPath(roundedRect: insetRect, cornerRadius: 3.8)
                path.lineWidth = strokeWidth
                UIColor.black.setStroke()
                path.stroke()
                attr.draw(at: drawOrigin)
            }
        }
        return rendered.withRenderingMode(.alwaysTemplate)
    }
}

/// Two-tier (L1 decoded memory + L2 compressed disk LRU) shared app icon engine.
/// Negotiates compact Apple CDN WebP renditions with transparent PNG fallback,
/// supports instant low-res -> hi-res promotion across list/detail screens, and
/// pre-decompresses pixels off the main thread for hitch-free 120 Hz scrolling.
enum IconCache {
    /// Dedicated lightweight image session isolated from API requests & shared 10 MiB URLCache.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Persistent L2 disk cache storing compact original compressed bytes (WebP/PNG) in Caches.
    private actor DiskStore {
        static let shared = DiskStore()
        private static let maxBytes: Int64 = 80 * 1024 * 1024
        private static let targetBytes: Int64 = 64 * 1024 * 1024
        private var writeCount = 0
        private var directoryReady = false

        private nonisolated static var directory: URL {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base.appendingPathComponent("IconDiskCache", isDirectory: true)
        }

        private nonisolated static func fileURL(for key: String) -> URL {
            let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
            return directory.appendingPathComponent(digest + ".img")
        }

        private func ensureDirectory() {
            guard !directoryReady else { return }
            let dir = Self.directory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = dir
            try? mutable.setResourceValues(values)
            directoryReady = true
        }

        func read(for key: String) -> Data? {
            let url = Self.fileURL(for: key)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            // Refresh mtime occasionally (every >6h) for LRU ordering without thrashing flash.
            if let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
               let modified = vals.contentModificationDate,
               Date().timeIntervalSince(modified) > 6 * 3600 {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            }
            return data
        }

        func write(_ data: Data, for key: String) {
            guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else { return }
            ensureDirectory()
            let url = Self.fileURL(for: key)
            try? data.write(to: url, options: .atomic)
            writeCount += 1
            if writeCount >= 64 {
                writeCount = 0
                pruneIfNeeded()
            }
        }

        func remove(for key: String) {
            try? FileManager.default.removeItem(at: Self.fileURL(for: key))
        }

        func clear() {
            writeCount = 0
            directoryReady = false
            try? FileManager.default.removeItem(at: Self.directory)
        }

        func pruneIfNeeded() {
            let fm = FileManager.default
            let dir = Self.directory
            guard let files = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ), !files.isEmpty else { return }
            var total: Int64 = 0
            var entries: [(url: URL, size: Int64, mtime: TimeInterval)] = []
            entries.reserveCapacity(files.count)
            for file in files {
                guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                let size = Int64(vals.fileSize ?? 0)
                let mtime = vals.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                total += size
                entries.append((file, size, mtime))
            }
            guard total > Self.maxBytes else { return }
            // Evict oldest-accessed entries down to targetBytes.
            entries.sort { $0.mtime < $1.mtime }
            for entry in entries where total > Self.targetBytes {
                try? fm.removeItem(at: entry.url)
                total -= entry.size
            }
        }
    }

    private actor Requests {
        var pending: [String: Task<UIImage?, Never>] = [:]
        var prefetchScopes: [String: Task<Void, Never>] = [:]

        func load(_ url: URL, side: CGFloat, priority: TaskPriority) async -> UIImage? {
            let key = "\(Int(side))|\(url.absoluteString)"
            if let hit = IconCache.cache.object(forKey: key as NSString) { return hit }
            if let task = pending[key] { return await task.value }
            let task = Task.detached(priority: priority) { () -> UIImage? in
                if url.isFileURL {
                    guard let data = try? Data(contentsOf: url),
                          let decoded = ImageDownsampler.decode(data: data, maxPixelSize: side) else { return nil }
                    let trimmed = ImageDownsampler.trimTransparentIconPadding(decoded)
                    return ImageDownsampler.prepareForDisplay(trimmed)
                }

                // 1. Check L2 compressed disk cache (prefer target bucket; for list bucket also reuse cached hi-res bytes).
                let hiKey = "448|\(url.absoluteString)"
                var diskData = await DiskStore.shared.read(for: key)
                if diskData == nil, Int(side) <= 224 {
                    diskData = await DiskStore.shared.read(for: hiKey)
                }
                if let diskData,
                   let decoded = ImageDownsampler.decode(data: diskData, maxPixelSize: side) {
                    let trimmed = ImageDownsampler.trimTransparentIconPadding(decoded)
                    return ImageDownsampler.prepareForDisplay(trimmed)
                }

                // 2. Fetch from network: prefer compact Apple CDN WebP, auto-fallback to PNG/original URL.
                let targetPx = Int(side) <= 224 ? 256 : 512
                let webpURL = StoreService.optimizedArtwork(url, targetPixels: targetPx, preferWebP: true)
                var candidates: [URL] = []
                if webpURL != url { candidates.append(webpURL) }
                candidates.append(url)

                for candidate in candidates {
                    if Task.isCancelled { return nil }
                    guard let (data, response) = try? await IconCache.session.data(from: candidate),
                          let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          !data.isEmpty,
                          let decoded = ImageDownsampler.decode(data: data, maxPixelSize: side) else {
                        continue
                    }
                    await DiskStore.shared.write(data, for: key)
                    let trimmed = ImageDownsampler.trimTransparentIconPadding(decoded)
                    return ImageDownsampler.prepareForDisplay(trimmed)
                }
                return nil
            }
            pending[key] = task
            let image = await task.value
            if let image { cache.setObject(image, forKey: key as NSString, cost: cost(of: image)) }
            pending.removeValue(forKey: key)
            return image
        }

        func startPrefetch(urls: [URL], side: CGFloat, scope: String) {
            prefetchScopes[scope]?.cancel()
            guard !urls.isEmpty else {
                prefetchScopes.removeValue(forKey: scope)
                return
            }
            let normalized: [URL] = {
                var seen = Set<String>()
                var out: [URL] = []
                out.reserveCapacity(min(urls.count, 16))
                for raw in urls {
                    let source = raw.isFileURL ? raw : StoreService.sharpArtwork(raw)
                    let key = "\(Int(side))|\(source.absoluteString)"
                    if IconCache.cache.object(forKey: key as NSString) != nil { continue }
                    if seen.insert(source.absoluteString).inserted {
                        out.append(source)
                        if out.count >= 16 { break }
                    }
                }
                return out
            }()
            guard !normalized.isEmpty else {
                prefetchScopes.removeValue(forKey: scope)
                return
            }
            let task = Task.detached(priority: .background) { [weak self] in
                await withTaskGroup(of: Void.self) { group in
                    var iterator = normalized.makeIterator()
                    for _ in 0..<4 {
                        if let next = iterator.next() {
                            group.addTask { _ = await self?.load(next, side: side, priority: .background) }
                        }
                    }
                    while await group.next() != nil {
                        if Task.isCancelled { break }
                        if let next = iterator.next() {
                            group.addTask { _ = await self?.load(next, side: side, priority: .background) }
                        }
                    }
                }
            }
            prefetchScopes[scope] = task
        }

        func cancelAllPrefetches() {
            for task in prefetchScopes.values { task.cancel() }
            prefetchScopes.removeAll()
        }
    }

    private static let requests = Requests()
    /// Bounded by memory, not count: hundreds of list icons fit within 40 MiB.
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>(); cache.totalCostLimit = 40 * 1024 * 1024; return cache
    }()
    /// Clears L1 decoded memory only (keeps L2 disk cache intact for instant foreground recovery).
    static func removeAll() { cache.removeAllObjects() }
    /// Clears both L1 memory and L2 persistent disk cache (called from Settings -> Clear Cache).
    static func clearAllCaches() async {
        cache.removeAllObjects()
        await requests.cancelAllPrefetches()
        await DiskStore.shared.clear()
    }
    static func remove(_ url: URL) {
        let key224 = "224|\(url.absoluteString)"
        let key448 = "448|\(url.absoluteString)"
        cache.removeObject(forKey: key224 as NSString)
        cache.removeObject(forKey: key448 as NSString)
        Task.detached(priority: .utility) {
            await DiskStore.shared.remove(for: key224)
            await DiskStore.shared.remove(for: key448)
        }
    }
    /// List rows and the large detail icon keep separate, right-sized copies.
    private static func pixels(for size: CGFloat) -> CGFloat { size <= 64 ? 224 : 448 }
    private static func key(_ url: URL, _ size: CGFloat) -> NSString { "\(Int(pixels(for: size)))|\(url.absoluteString)" as NSString }
    static func cost(of image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }
    static func cached(_ url: URL, size: CGFloat) -> UIImage? { cache.object(forKey: key(url, size)) }
    /// Returns an exact memory hit when present, or falls back to the sibling resolution
    /// (224px list thumbnail for a 118pt detail header, or 448px detail icon for a list row)
    /// so cross-screen transitions display the real icon on frame 0 with zero grey flash.
    static func cachedBest(_ url: URL, size: CGFloat) -> (image: UIImage, isExact: Bool)? {
        let side = Int(pixels(for: size))
        if let exact = cache.object(forKey: "\(side)|\(url.absoluteString)" as NSString) {
            return (exact, true)
        }
        if side <= 224 {
            if let larger = cache.object(forKey: "448|\(url.absoluteString)" as NSString) {
                return (larger, true)
            }
        } else {
            if let thumb = cache.object(forKey: "224|\(url.absoluteString)" as NSString) {
                return (thumb, false)
            }
        }
        return nil
    }
    static func load(_ url: URL, size: CGFloat, priority: TaskPriority = .utility) async -> UIImage? {
        if let image = cached(url, size: size) { return image }
        return await requests.load(url, side: pixels(for: size), priority: priority)
    }
    static func prefetch(_ urls: [URL], size: CGFloat = 64, scope: String) {
        let side = pixels(for: size)
        Task.detached(priority: .background) {
            await requests.startPrefetch(urls: urls, side: side, scope: scope)
        }
    }
}

/// App Store list row: icon, name, subtitle and an optional trailing action.
struct AppRow<Accessory: View>: View {
    let app: StoreApp
    var subtitle: String? = nil
    /// A short state shown next to the size, e.g. 已下载.
    var badge: (text: LocalizedStringKey, tint: Color)? = nil
    /// Optional extra tag badge (e.g. "其他区（中国大陆）") shown alongside `badge`.
    var extraBadge: (text: String, tint: Color)? = nil
    /// Optional footer note displayed directly under the metadata line, aligned with text.
    var footerNote: String? = nil
    @ViewBuilder var accessory: () -> Accessory
    var body: some View {
        HStack(spacing: 14) {
            AppIcon(url: app.iconURL, size: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name.isEmpty ? app.bundleID : app.name).font(.body.weight(.medium)).lineLimit(2)
                // The category gets its own line so a long name in another
                // language doesn't push the version out of view.
                let detail = subtitle ?? app.displayCategory
                if !detail.isEmpty {
                    // Scrolls once in place when the row is too narrow, like download cards.
                    MarqueeText(text: detail).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    // Limit to one prominent pill per row so facts stay legible on compact screens.
                    if app.isDelisted {
                        TagBadge(text: "已下架", tint: .orange, flexibleWidth: true)
                            .layoutPriority(1)
                    } else if let extraBadge {
                        TagBadge(text: LocalizedStringKey(stringLiteral: extraBadge.text), tint: extraBadge.tint, flexibleWidth: true)
                            .layoutPriority(1)
                    } else if let badge {
                        TagBadge(text: badge.text, tint: badge.tint, flexibleWidth: true)
                            .layoutPriority(1)
                    }
                    let facts = [subtitle == nil && !app.version.isEmpty ? "v\(app.version)" : "", app.size > 0 ? app.size.byteLabel : ""]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                    if !facts.isEmpty {
                        Text(facts)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if let footerNote, !footerNote.isEmpty {
                    Text(verbatim: footerNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory()
        }
        .padding(.vertical, 4)
    }
}
extension AppRow where Accessory == EmptyView {
    init(app: StoreApp, subtitle: String? = nil, badge: (text: LocalizedStringKey, tint: Color)? = nil,
         extraBadge: (text: String, tint: Color)? = nil, footerNote: String? = nil) {
        self.init(app: app, subtitle: subtitle, badge: badge, extraBadge: extraBadge, footerNote: footerNote) { EmptyView() }
    }
}

/// Binds an App Store morphing pill/ring button to live preparation and `DownloadManager` job state.
struct StoreDownloadActionButton: View {
    @EnvironmentObject private var store: ToolStore
    @EnvironmentObject private var downloadPrep: DownloadPrepState
    @EnvironmentObject private var downloads: DownloadManager
    let app: StoreApp
    var platformOverride: AppPlatform? = nil
    var versionID: String? = nil
    var marketingVersion: String? = nil
    var idleTitle: String = "获取"
    var filled = false
    var enabled = true
    var cloudWhenIdle = false
    var insideNavigationLink = false
    var alignment: Alignment = .center
    var minSlotHeight: CGFloat = 36
    var idleAccessibilityLabel: String? = nil
    var onEnqueued: (() -> Void)? = nil
    var onRequireVerification: (() -> Void)? = nil
    var onRequireReauthentication: ((String?) -> Void)? = nil

    private var platform: AppPlatform { platformOverride ?? store.settings.store.platform }

    var body: some View {
        let preparing = store.isPreparingDownload(appID: app.id, platform: platform, versionID: versionID)
        let job = preparing ? nil : store.matchingDownloadJob(for: app, platform: platform, versionID: versionID)
        StoreActionPhaseHost(
            preparing: preparing,
            job: job,
            progressState: job.map { downloads.progress(for: $0.id) } ?? StoreActionIdleState.progress,
            autoInstalling: job.flatMap { downloads.autoInstalling?.id == $0.id ? downloads.autoInstalling : nil },
            idlePhase: cloudWhenIdle ? .cloud(enabled: enabled) : .capsule(title: idleTitle, filled: filled, enabled: enabled),
            idleAccessibilityLabel: idleAccessibilityLabel,
            filled: filled,
            insideNavigationLink: insideNavigationLink,
            alignment: alignment,
            minSlotHeight: minSlotHeight,
            action: triggerAction
        )
    }

    private func triggerAction() {
        store.triggerAppStoreAction(
            for: app,
            platform: platform,
            versionID: versionID,
            marketingVersion: marketingVersion,
            onEnqueued: onEnqueued,
            onRequireVerification: onRequireVerification,
            onRequireReauthentication: onRequireReauthentication
        )
    }
}

@MainActor
private enum StoreActionIdleState {
    static let progress = DownloadProgressState()
}

private struct StoreActionPhaseHost: View {
    let preparing: Bool
    let job: DownloadJob?
    @ObservedObject var progressState: DownloadProgressState
    let autoInstalling: DownloadManager.AutoInstallProgress?
    let idlePhase: AppStoreActionPhase
    let idleAccessibilityLabel: String?
    let filled: Bool
    let insideNavigationLink: Bool
    let alignment: Alignment
    let minSlotHeight: CGFloat
    let action: () -> Void

    private var phase: AppStoreActionPhase {
        if preparing { return .loading }
        guard let job else { return idlePhase }
        let liveJob = progressState.applying(to: job)
        if let autoInstalling {
            return autoInstalling.hasProgress ? .downloading(autoInstalling.fraction) : .processing
        }
        switch liveJob.status {
        case .queued:
            return .loading
        case .running:
            return liveJob.expected > 0 ? .downloading(liveJob.progress) : .loading
        case .pausing, .processing:
            return .processing
        case .paused:
            return .capsule(title: "继续", filled: false, enabled: true)
        case .failed:
            return .capsule(title: "重试", filled: false, enabled: true)
        case .completed:
            if job.canInstallOnCurrentDevice {
                return .capsule(title: "安装", filled: filled, enabled: true)
            }
            return .capsule(title: "已完成", filled: false, enabled: true)
        }
    }

    private var accessibilityLabelText: String? {
        if preparing { return AppText.text("取消准备下载") }
        guard let job else { return idleAccessibilityLabel }
        if let autoInstalling {
            return AppText.text("正在安装") + " " + autoInstalling.name
        }
        switch progressState.applying(to: job).status {
        case .queued: return AppText.text("等待下载，点按暂停")
        case .running: return AppText.text("暂停")
        case .pausing, .processing: return AppText.text("正在处理")
        case .paused: return AppText.text("继续")
        case .failed: return AppText.text("重试")
        case .completed: return job.canInstallOnCurrentDevice ? AppText.text("安装") : AppText.text("已完成")
        }
    }

    private var accessibilityValueText: String? {
        if case .downloading(let fraction) = phase {
            return "\(Int((fraction * 100).rounded()))%"
        }
        return nil
    }

    var body: some View {
        AppStoreActionButton(
            phase: phase,
            alignment: alignment,
            minSlotHeight: minSlotHeight,
            insideNavigationLink: insideNavigationLink,
            showsStopSquare: autoInstalling.map(\.canCancel) ?? true,
            ringSymbol: autoInstalling != nil ? "" : "pause.fill",
            accessibilityLabelText: accessibilityLabelText,
            accessibilityValueText: accessibilityValueText,
            action: action
        )
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}

struct SharedFile: Identifiable { let id = UUID(); let url: URL }

struct SignerWebView: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ uiView: WKWebView, context: Context) { }
}

/// Isolated 1×1 host for `SAPSigner`'s hidden `WKWebView` so `RootView` does not
/// subscribe to `SAPSigner`'s 6 `@Published` properties and re-render all 5 tabs
/// during signing stages.
private struct SAPSignerWebHost: View {
    @ObservedObject var signer: SAPSigner
    var body: some View {
        if let web = signer.webView {
            SignerWebView(web: web)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Isolated FairPlay coordinator host so `RootView`'s 5-tab hierarchy does not
/// subscribe to `FairPlayPresentation.shared` or `DownloadManager` high-frequency updates.
private struct RootFairPlayCoordinatorHost: View {
    let store: ToolStore
    @ObservedObject var chrome: AppChromeState
    @ObservedObject var tabs: TabState
    let tabOrder: [TabID]
    @ObservedObject private var packages = FairPlayPresentation.shared
    @EnvironmentObject private var downloads: DownloadManager
    @State private var completedPackageIDs: Set<UUID> = []
    @State private var seededCompletedPackages = false
    @State private var handledPackageProbe = false

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                packages.adoptLegacyOutputIdentities()
                if downloads.isLoaded {
                    completedPackageIDs = Set(downloads.jobs.filter { $0.status == .completed }.map(\.id))
                    seededCompletedPackages = true
                }
            }
            .compatibleOnChange(of: downloads.isLoaded) { loaded in
                guard loaded, !seededCompletedPackages else { return }
                completedPackageIDs = Set(downloads.jobs.filter { $0.status == .completed }.map(\.id))
                seededCompletedPackages = true
            }
            .task {
                #if DEBUG
                guard !handledPackageProbe, CommandLine.arguments.contains("--fp-ux") else { return }
                handledPackageProbe = true
                if let value = CommandLine.arguments.first(where: { $0.hasPrefix("--ux-record=") }),
                   let id = UUID(uuidString: String(value.dropFirst("--ux-record=".count))) {
                    packages.navigate(.record(id))
                } else if let value = CommandLine.arguments.first(where: { $0.hasPrefix("--ux-source=") }) {
                    let name = String(value.dropFirst("--ux-source=".count))
                    if !name.contains("/"), !name.contains("\\") {
                        packages.navigate(.file(FairPlayEnvironment.documentsDirectory.appendingPathComponent(name)))
                    }
                }
                #endif
            }
            .compatibleOnChange(of: packages.navigationRevision) { _ in
                guard chrome.proMode else { packages.clearPath(); return }
                tabs.select(.packages, in: tabOrder)
            }
            .onReceive(packages.service.$phase.removeDuplicates()) { phase in
                guard phase != .running && phase != .idle else { return }
                Task { @MainActor in
                    packages.captureOutputIdentity()
                    switch phase {
                    case .finished: UX.success()
                    case .failed, .cancelled: UX.warning()
                    case .idle, .running: break
                    }
                }
            }
            .compatibleOnChange(of: downloads.jobs.filter { $0.status == .completed }.map(\.id)) { ids in
                let current = Set(ids)
                guard downloads.isLoaded else { return }
                if !seededCompletedPackages {
                    completedPackageIDs = current
                    seededCompletedPackages = true
                    return
                }
                let added = current.subtracting(completedPackageIDs)
                completedPackageIDs = current
                guard chrome.proMode, packages.service.autoDecryptOnComplete else { return }
                for job in downloads.jobs where added.contains(job.id) && job.rawFormat == nil && (job.asset != nil || job.sourceURL != nil) {
                    if let url = downloads.fileURL(job), packages.attempts(url: url, jobID: job.id).isEmpty {
                        packages.requestStart(url: url, job: job, automatic: true)
                    }
                }
            }
            .actionConfirmation(
                isPresented: Binding(get: { packages.replacement != nil }, set: { if !$0 { packages.replacement = nil } }),
                title: "替换已有解密产物？",
                message: "重新解密可能替换以下文件。请先保存需要保留的产物；原始 IPA 不受影响。",
                detail: packages.replacement?.collisions.map(\.lastPathComponent).joined(separator: "\n"),
                confirmTitle: "替换并重新解密"
            ) {
                if let request = packages.replacement { packages.confirmReplacement(request) }
            }
            .alert("已有任务正在运行", isPresented: $packages.busy) {
                Button("查看当前任务") { if let id = packages.service.activeRecordID { packages.navigate(.record(id)) } }
                Button("稍后再试", role: .cancel) {}
            } message: { Text("同一时间只能处理一份 IPA。当前操作没有加入队列。") }
            .compatibleOnChange(of: packages.message) { message in
                if let message { store.infoMessage = message; packages.message = nil }
            }
            .compatibleOnChange(of: chrome.proMode) { enabled in
                if !enabled {
                    packages.replacement = nil
                    packages.clearPath()
                    store.accountNav.removeRoutes { $0 == .credentials }
                }
            }
    }
}

private struct PackagesTabStack: View {
    @ObservedObject private var packages = FairPlayPresentation.shared
    var body: some View {
        CompatPathStack(path: $packages.path) {
            PackagesView()
        } destination: { route in
            Group {
                switch route {
                case .source(let id): PackageSourceDetailView(jobID: id)
                case .record(let id): DecryptDetailView(recordID: id)
                case .file(let url): PackageSourceDetailView(file: url)
                case .unlinked(let url): UnlinkedPackageView(url: url)
                case .history: DecryptHistoryView()
                case .options: DecryptOptionsView()
                case .help: DecryptHelpView()
                case .log(let id): DecryptLogView(recordID: id)
                case .storage: StorageView()
                }
            }
            .onAppear { packages.notePresented(route) }
        }
    }
}

struct RootView: View {
    private var store: ToolStore { AppContainer.shared }
    @EnvironmentObject private var chrome: AppChromeState
    @EnvironmentObject private var tabs: TabState
    @EnvironmentObject private var downloadsBadgeState: DownloadsBadgeState
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var vectorTabBarUnavailable = false
    private enum SplitVisibility { case detailOnly, all }
    @State private var splitVisibility: SplitVisibility = .detailOnly
    @AppStorage("ui.hasRegularCanvas") private var hasRegularCanvas = false
    private struct Destination {
        let id: TabID
        let title: LocalizedStringKey
        let symbol: String
        let kind: RevealAnimationKind
    }

    private let searchDestination = Destination(id: .search, title: "搜索", symbol: "magnifyingglass", kind: .tabSearch)
    private let downloadsDestination = Destination(id: .downloads, title: "下载", symbol: "arrow.down.circle.fill", kind: .tabDownloads)
    private let packagesDestination = Destination(id: .packages, title: "应用包", symbol: "shippingbox.fill", kind: .tabPackages)
    private let purchasedDestination = Destination(id: .purchased, title: "已购", symbol: "bag.fill", kind: .tabPurchased)
    private let accountsDestination = Destination(id: .accounts, title: "账号", symbol: "person.crop.circle.fill", kind: .tabAccount)

    /// 应用包 sits between 下载 and 已购, and only exists while 专业模式 is on.
    private var destinations: [Destination] {
        var list: [Destination] = [searchDestination, downloadsDestination]
        if chrome.proMode {
            list.append(packagesDestination)
        }
        list.append(contentsOf: [purchasedDestination, accountsDestination])
        return list
    }

    private var tabOrder: [TabID] { destinations.map(\.id) }

    private var downloadsBadge: Int { downloadsBadgeState.count }

    private var tabSelectionBinding: Binding<TabID> {
        Binding(
            get: { tabs.id },
            set: { store.selectTab($0) }
        )
    }

    private var sidebarSelectionBinding: Binding<TabID?> {
        Binding<TabID?>(
            get: { tabs.id },
            set: { value in
                guard let value else { return }
                store.selectTab(value)
            }
        )
    }

    var body: some View {
        let isRegularCanvas = sizeClass == .regular && verticalSizeClass == .regular
        let isPadDevice = UIDevice.current.userInterfaceIdiom == .pad
        // On iPadOS 18+ in `.topAndSidebar` mode, keep a single persistent `iPadAdaptableTabView`
        // across Split View / 320pt Slide Over compact<->regular transitions so Apple's native
        // `.sidebarAdaptable` morphs without tearing down NavigationStacks or sheet state.
        let useUnifiedAdaptableTabs: Bool = {
            guard chrome.iPadNavigationStyle == .topAndSidebar else { return false }
            if #available(iOS 18.0, *) {
                return isPadDevice || isRegularCanvas
            }
            return false
        }()
        Group {
            if #available(iOS 18.0, *), useUnifiedAdaptableTabs {
                iPadAdaptableTabView
            } else if #available(iOS 16.0, *), isRegularCanvas {
                iPadSplitNavigationView
            } else {
                TabView(selection: tabSelectionBinding) {
                    pageStack(.search)
                        .tabItem { tabLabel(searchDestination) }
                        .tag(TabID.search)
                    pageStack(.downloads)
                        .tabItem { tabLabel(downloadsDestination) }
                        .badge(downloadsBadge)
                        .tag(TabID.downloads)
                    if chrome.proMode {
                        pageStack(.packages)
                            .tabItem { tabLabel(packagesDestination) }
                            .tag(TabID.packages)
                    }
                    pageStack(.purchased)
                        .tabItem { tabLabel(purchasedDestination) }
                        .tag(TabID.purchased)
                    pageStack(.accounts)
                        .tabItem { tabLabel(accountsDestination) }
                        .badge(chrome.appUpdate != nil ? 1 : 0)
                        .tag(TabID.accounts)
                }
                .background {
                    TabReselectScroll(
                        selected: tabs.selection,
                        selectedID: tabs.id,
                        reduceMotion: reduceMotion,
                        kinds: destinations.map(\.kind),
                        enableVectorIcons: !vectorTabBarUnavailable,
                        onVectorFallback: { vectorTabBarUnavailable = true }
                    )
                }
            }
        }
        .preferredColorScheme(chrome.appearance == "system" ? nil : chrome.appearance == "dark" ? .dark : .light)
        .compatibleSelectionFeedback(trigger: tabs.id)
        .onAppear {
            tabs.reconcile(with: tabOrder)
            if isRegularCanvas && !hasRegularCanvas { hasRegularCanvas = true }
        }
        .compatibleOnChange(of: isRegularCanvas) { regular in
            if regular && !hasRegularCanvas { hasRegularCanvas = true }
        }
        .compatibleOnChange(of: chrome.proMode) { _ in
            // 专业模式 toggled: keep the current page identity without animating
            // UITabBarController child insertion, and fall back to 下载 when 应用包 disappears.
            tabs.reconcile(with: tabOrder)
        }
        .alert("确认通过外部链接下载？", isPresented: Binding(
            get: { chrome.externalDownloadPrompt != nil },
            set: { if !$0 { chrome.externalDownloadPrompt = nil } }
        )) {
            Button("加入下载") {
                if let prompt = chrome.externalDownloadPrompt {
                    store.confirmExternalDownload(prompt)
                }
            }
            Button("取消", role: .cancel) {
                chrome.externalDownloadPrompt = nil
            }
        } message: {
            if let prompt = chrome.externalDownloadPrompt {
                Text("来源：\(prompt.url.host ?? "")\n\(prompt.displayURL)\n\n外部直链下载完成后不会自动安装，可在「下载」页手动检查或安装。")
            }
        }
        .alert("导入外部配对文件？", isPresented: Binding(
            get: { chrome.externalPairingPrompt != nil },
            set: { if !$0 { chrome.externalPairingPrompt = nil } }
        )) {
            Button("导入配对文件") {
                UX.tapLight()
                if let prompt = chrome.externalPairingPrompt {
                    store.confirmExternalPairing(prompt)
                }
            }
            Button("取消", role: .cancel) {
                chrome.externalPairingPrompt = nil
            }
        } message: {
            if let prompt = chrome.externalPairingPrompt {
                Text("将导入「\(prompt.filename)」，如本机已有配对文件将被替换。")
            }
        }
        .fullScreenCover(isPresented: $chrome.showingWelcome) {
            WelcomeSheet(
                isReplay: chrome.welcomeIsReplay,
                onSignIn: {
                    chrome.showingWelcome = false
                    Task { @MainActor in
                        await ModalPresentationGate.waitUntilDismissed()
                        chrome.loginPrompt = ToolStore.LoginPrompt(accountID: nil, retry: nil)
                    }
                },
                onDismiss: {
                    chrome.showingWelcome = false
                }
            )
            .environmentObject(store)
        }
        .sheet(item: $chrome.verificationRequest) { request in
            ExistingAccountVerificationView(
                accountID: request.accountID,
                codeAlreadySent: request.codeAlreadySent,
                initialIssue: request.initialIssue
            ) {
                // Runs after the sheet has closed, so a retry can present again.
                let expectedID = request.accountID
                let retry = request.retry
                Task { @MainActor in
                    try? await compatSleep(milliseconds: Double(400))
                    guard store.apple.activeID == expectedID else { return }
                    retry?()
                }
            }
        }
        .sheet(item: $chrome.installingJob) { job in
            PackageInstallationView(job: job).sheetNotice()
                .environmentObject(store)
                .environmentObject(store.downloads)
                .compatibleFormSheetSizing()
        }
        .sheet(item: $chrome.loginPrompt) { prompt in
            CompatStack {
                LoginView(initialAccountID: prompt.accountID) {
                    let expectedID = prompt.accountID
                    let retry = prompt.retry
                    chrome.loginPrompt = nil
                    Task { @MainActor in
                        try? await compatSleep(milliseconds: Double(350))
                        if let expectedID, store.apple.activeID != expectedID { return }
                        retry?()
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { chrome.loginPrompt = nil }
                    }
                }
            }
            .compatibleFormSheetSizing()
        }
        .background {
            SAPSignerWebHost(signer: store.signer)
            RootFairPlayCoordinatorHost(store: store, chrome: chrome, tabs: tabs, tabOrder: tabOrder)
        }
        // Global success notices belong above the page, never on top of
        // AppDetailView's fixed download CTA or the tab bar.
        // Isolating the overlay view keeps notice spring animations from
        // re-evaluating RootView's entire TabView / split hierarchy.
        .overlay(alignment: .top) {
            RootNoticeOverlay(notices: store.notices, onUndo: { store.undoLastAction() })
        }
        .alert("操作未完成", isPresented: Binding(get: { chrome.errorMessage != nil }, set: { if !$0 { store.clearError() } })) {
            if let action = chrome.errorAction {
                Button(action.title) {
                    let perform = action.perform
                    store.clearError()
                    perform()
                }
            }
            Button("知道了", role: .cancel) { store.clearError() }
        } message: { Text(chrome.errorMessage ?? "") }
        .dismissRevealsWhenTabChanges(tabs.id)
        .transaction { transaction in
            if reduceMotion { transaction.animation = nil; transaction.disablesAnimations = true }
        }
    }

    @available(iOS 18.0, *)
    @ViewBuilder private var iPadAdaptableTabView: some View {
        TabView(selection: tabSelectionBinding) {
            Tab(searchDestination.title, systemImage: searchDestination.symbol, value: TabID.search) {
                pageStack(.search)
            }
            Tab(downloadsDestination.title, systemImage: downloadsDestination.symbol, value: TabID.downloads) {
                pageStack(.downloads)
            }
            .badge(downloadsBadge)
            if chrome.proMode {
                Tab(packagesDestination.title, systemImage: packagesDestination.symbol, value: TabID.packages) {
                    pageStack(.packages)
                }
            }
            Tab(purchasedDestination.title, systemImage: purchasedDestination.symbol, value: TabID.purchased) {
                pageStack(.purchased)
            }
            Tab(accountsDestination.title, systemImage: accountsDestination.symbol, value: TabID.accounts) {
                pageStack(.accounts)
            }
            .badge(chrome.appUpdate != nil ? 1 : 0)
        }
        .tabViewStyle(.sidebarAdaptable)
        .environment(\.iPadTopBarActive, false)
        .environment(\.iPadNativeTopTabBar, true)
    }

    @available(iOS 16.0, *)
    @ViewBuilder private var iPadSplitNavigationView: some View {
        let showsTopBar = chrome.iPadNavigationStyle == .topAndSidebar && splitVisibility == .detailOnly
        NavigationSplitView(columnVisibility: Binding<NavigationSplitViewVisibility>(
            get: { splitVisibility == .all ? .all : .detailOnly },
            set: { splitVisibility = $0 == .all ? .all : .detailOnly }
        )) {
            List(selection: sidebarSelectionBinding) {
                Section {
                    ForEach(destinations, id: \.id) { item in
                        Label(item.title, systemImage: item.symbol)
                            .badge(item.id == .downloads ? downloadsBadge : (item.id == .accounts && chrome.appUpdate != nil ? 1 : 0))
                            .tag(item.id)
                    }
                }
            }
            .navigationTitle("iPadn")
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 300)
        } detail: {
            // Mount only the active section's NavigationStack inside NavigationSplitView's
            // detail column. Stacking sibling NavigationStacks in a ZStack causes SwiftUI
            // to coalesce their navigation bars and path bindings—leaking hidden-tab toolbar
            // buttons and blocking Account sub-page pushes when Pro Mode adds PackagesView.
            let activeTab: TabID = (tabs.id == .packages && !chrome.proMode) ? .search : tabs.id
            Group {
                switch activeTab {
                case .search: pageStack(.search)
                case .downloads: pageStack(.downloads)
                case .packages: pageStack(.packages)
                case .purchased: pageStack(.purchased)
                case .accounts: pageStack(.accounts)
                }
            }
            .id(activeTab)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .environment(\.iPadTopBarActive, showsTopBar)
        }
        .onAppear {
            splitVisibility = chrome.iPadNavigationStyle == .sidebarOnly ? .all : .detailOnly
        }
        .compatibleOnChange(of: chrome.iPadNavigationStyle) { style in
            withAnimation(UX.motion(reduceMotion)) {
                splitVisibility = style == .sidebarOnly ? .all : .detailOnly
            }
        }
    }

    @ViewBuilder private func pageStack(_ id: TabID) -> some View {
        Group {
            switch id {
            case .search:
                CompatStack { page(.search) }
            case .downloads:
                CompatStack { page(.downloads) }
            case .packages:
                PackagesTabStack()
            case .purchased:
                CompatStack { page(.purchased) }
            case .accounts:
                AccountsTabStack(nav: store.accountNav)
            }
        }
        .modifier(LegacyTabBarChromeModifier())
    }
    @ViewBuilder private func tabLabel(_ item: Destination) -> some View {
        if !vectorTabBarUnavailable, RevealAnimationLibrary.syncLoad(item.kind) != nil {
            Label { Text(item.title) } icon: { Image(uiImage: TabVectorIconView.placeholderImage) }
        } else {
            Label(item.title, systemImage: item.symbol)
        }
    }
    @ViewBuilder private func page(_ id: TabID) -> some View {
        switch id {
        case .search: SearchView()
        case .downloads: DownloadsView()
        case .packages: PackagesView()
        case .purchased: PurchasedView()
        case .accounts: AccountsView()
        }
    }
}

private struct IPadTopBarActiveKey: EnvironmentKey {
    static let defaultValue = false
}

private struct IPadNativeTopTabBarKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var iPadTopBarActive: Bool {
        get { self[IPadTopBarActiveKey.self] }
        set { self[IPadTopBarActiveKey.self] = newValue }
    }
    var iPadNativeTopTabBar: Bool {
        get { self[IPadNativeTopTabBarKey.self] }
        set { self[IPadNativeTopTabBarKey.self] = newValue }
    }
}

struct IPadTopTabBarStrip: View {
    private var store: ToolStore { AppContainer.shared }
    @EnvironmentObject private var chrome: AppChromeState
    @EnvironmentObject private var tabs: TabState
    @EnvironmentObject private var downloadsBadgeState: DownloadsBadgeState
    @Environment(\.colorScheme) private var colorScheme

    private struct Item: Identifiable {
        let id: TabID
        let title: LocalizedStringKey
    }

    private var items: [Item] {
        var list: [Item] = [
            Item(id: .search, title: "搜索"),
            Item(id: .downloads, title: "下载")
        ]
        if chrome.proMode {
            list.append(Item(id: .packages, title: "应用包"))
        }
        list.append(contentsOf: [
            Item(id: .purchased, title: "已购"),
            Item(id: .accounts, title: "账号")
        ])
        return list
    }

    private var activeTab: TabID {
        (tabs.id == .packages && !chrome.proMode) ? .search : tabs.id
    }

    private var downloadsBadge: Int { downloadsBadgeState.count }

    var body: some View {
        let horizontalInset: CGFloat = items.count >= 5 ? 10 : 12
        HStack(spacing: 2) {
            ForEach(items) { item in
                let isSelected = item.id == activeTab
                let badgeCount = item.id == .downloads ? downloadsBadge : 0
                let showsUpdateDot = item.id == .accounts && chrome.appUpdate != nil
                Button {
                    if item.id != activeTab {
                        store.selectTab(item.id)
                    } else {
                        UX.tapSoft()
                        Self.scrollActiveWindowToTop()
                        NotificationCenter.default.post(name: .iPadnScrollActiveTabToTop, object: item.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(item.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        if badgeCount > 0 {
                            Text("\(badgeCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.red, in: Capsule())
                        } else if showsUpdateDot {
                            Circle()
                                .fill(UX.tint)
                                .frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .frame(height: 32)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.10))
                        }
                    }
                    .contentShape(Capsule())
                    .hoverEffect(.highlight)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("ipad.topbar." + item.id.rawValue)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08), lineWidth: 0.5))
        .fixedSize(horizontal: false, vertical: true)
    }

    private static func scrollActiveWindowToTop() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let rootView = scene?.windows.first(where: \.isKeyWindow)?.rootViewController?.view
            ?? scene?.windows.first?.rootViewController?.view else { return }
        func findPrimaryScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView,
               !scroll.isHidden,
               scroll.alpha > 0.01,
               scroll.bounds.height > 200,
               scroll.contentSize.height + scroll.adjustedContentInset.top + scroll.adjustedContentInset.bottom > scroll.bounds.height {
                return scroll
            }
            for sub in view.subviews.reversed() {
                if let found = findPrimaryScrollView(in: sub) { return found }
            }
            return nil
        }
        if let scroll = findPrimaryScrollView(in: rootView) {
            let topOffset = CGPoint(x: scroll.contentOffset.x, y: -scroll.adjustedContentInset.top)
            scroll.setContentOffset(topOffset, animated: true)
        }
    }
}

extension Notification.Name {
    static let iPadnScrollActiveTabToTop = Notification.Name("iPadn.scrollActiveTabToTop")
    static let iPadnFocusSearch = Notification.Name("iPadn.focusSearch")
    static let iPadnRefreshActivePage = Notification.Name("iPadn.refreshActivePage")
}

private struct AccountsTabStack: View {
    @ObservedObject var nav: AccountNavigation
    var body: some View {
        CompatPathStack(path: $nav.path) {
            AccountsView()
        } destination: { route in
            AccountRouteDestination(route: route)
        }
    }
}

private struct AccountRouteDestination: View {
    @EnvironmentObject private var store: ToolStore
    let route: AccountRoute
    var body: some View {
        Group {
            switch route {
            case .login:
                LoginView()
            case .reauthenticate(let id):
                LoginView(initialAccountID: id)
            case .installedApps:
                InstalledAppsView()
            case .wifiTransfer:
                WiFiTransferView()
            case .testFlight:
                TestFlightRouteDestination()
            case .testFlightAccount:
                TestFlightAccountRouteDestination()
            case .testFlightDiagnostics:
                TestFlightDiagnosticsRouteDestination()
            case .testFlightInvites:
                TestFlightInvitesRouteDestination()
            case .settings(let page):
                SettingsView(page: page)
            case .searchRegions:
                SearchRegionsView()
            case .installation:
                InstallationSettingsView()
            case .credentials:
                ProModeCredentialsDestination()
            case .storage:
                StorageView()
            case .versionSource(let id):
                VersionSourceRouteDestination(sourceID: id)
            case .appUpdate:
                AppUpdateRouteDestination()
            case .support:
                SupportView()
            case .feedback:
                FeedbackView()
            }
        }
        .onAppear { store.accountNav.notePresented(route) }
    }
}

private struct AccountNavigationDestinationsModifier: ViewModifier {
    @EnvironmentObject private var store: ToolStore
    func body(content: Content) -> some View {
        content.compatNavigationDestination(for: AccountRoute.self) { route in
            Group {
                switch route {
                case .login:
                    LoginView()
                case .reauthenticate(let id):
                    LoginView(initialAccountID: id)
                case .installedApps:
                    InstalledAppsView()
                case .wifiTransfer:
                    WiFiTransferView()
                case .testFlight:
                    TestFlightRouteDestination()
                case .testFlightAccount:
                    TestFlightAccountRouteDestination()
                case .testFlightDiagnostics:
                    TestFlightDiagnosticsRouteDestination()
                case .testFlightInvites:
                    TestFlightInvitesRouteDestination()
                case .settings(let page):
                    SettingsView(page: page)
                case .searchRegions:
                    SearchRegionsView()
                case .installation:
                    InstallationSettingsView()
                case .credentials:
                    ProModeCredentialsDestination()
                case .storage:
                    StorageView()
                case .versionSource(let id):
                    VersionSourceRouteDestination(sourceID: id)
                case .appUpdate:
                    AppUpdateRouteDestination()
                case .support:
                    SupportView()
                case .feedback:
                    FeedbackView()
                }
            }
            .onAppear { store.accountNav.notePresented(route) }
        }
    }
}

/// TestFlight entry point.
///
/// The page lives in the `TestFlightKit` package target, which only links in the
/// device (xtool) build; every other build gets an explicit "unavailable" page
/// instead of a compile error, so Xcode and CI stay green.
private struct TestFlightRouteDestination: View {
    var body: some View {
        #if canImport(TestFlightKit)
        TestFlightHomeView()
        #else
        List {
            Section {
                EmptyState(
                    title: "TestFlight 不可用",
                    message: "当前构建未包含 TestFlight 模块。",
                    symbol: "airplane"
                )
            }
        }
        .toolPage()
        .navigationTitle("TestFlight")
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

private struct TestFlightAccountRouteDestination: View {
    var body: some View {
        #if canImport(TestFlightKit)
        TestFlightAccountRouteView()
        #else
        EmptyView()
        #endif
    }
}

private struct TestFlightDiagnosticsRouteDestination: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        #if canImport(TestFlightKit)
        TFDiagnosticsContent(model: TFHomeModel.shared, dismissSheet: { dismiss() })
        #else
        EmptyView()
        #endif
    }
}

private struct TestFlightInvitesRouteDestination: View {
    var body: some View {
        #if canImport(TestFlightKit)
        TFInviteHubView()
        #else
        EmptyView()
        #endif
    }
}

private struct ProModeCredentialsDestination: View {
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CredentialsView()
            .onAppear { if !store.settings.proMode { dismiss() } }
            .compatibleOnChange(of: store.settings.proMode) { enabled in
                if !enabled { dismiss() }
            }
    }
}

private struct VersionSourceRouteDestination: View {
    let sourceID: UUID
    @EnvironmentObject private var store: ToolStore
    @Environment(\.dismiss) private var dismiss
    @State private var fallback = VersionSource(name: "", urlTemplate: "", containerKey: "", reverse: false)

    private var sourceBinding: Binding<VersionSource> {
        Binding(
            get: {
                store.settings.versionSources.first(where: { $0.id == sourceID }) ?? fallback
            },
            set: { updated in
                fallback = updated
                guard let index = store.settings.versionSources.firstIndex(where: { $0.id == sourceID }) else { return }
                store.settings.versionSources[index] = updated
            }
        )
    }

    var body: some View {
        VersionSourceEditor(source: sourceBinding)
            .onAppear {
                if let current = store.settings.versionSources.first(where: { $0.id == sourceID }) {
                    fallback = current
                } else {
                    dismiss()
                }
            }
            .compatibleOnChange(of: store.settings.versionSources.map(\.id)) { ids in
                if !ids.contains(sourceID) { dismiss() }
            }
    }
}

private struct AppUpdateRouteDestination: View {
    @EnvironmentObject private var chrome: AppChromeState
    @Environment(\.dismiss) private var dismiss
    @State private var cachedRelease: AppRelease?

    var body: some View {
        Group {
            if let release = chrome.appUpdate ?? cachedRelease {
                AppUpdateView(release: release)
            } else {
                Color.clear
            }
        }
        .onAppear {
            if let current = chrome.appUpdate {
                cachedRelease = current
            } else if cachedRelease == nil {
                dismiss()
            }
        }
        .compatibleOnChange(of: chrome.appUpdate == nil) { isNil in
            if !isNil, let current = chrome.appUpdate {
                cachedRelease = current
            } else if isNil {
                dismiss()
            }
        }
    }
}

extension View {
    func accountNavigationDestinations() -> some View {
        modifier(AccountNavigationDestinationsModifier())
    }
}

private struct RootNoticeOverlay: View {
    @ObservedObject var notices: NoticeCenter
    let onUndo: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var dragOffsetY: CGFloat = 0

    var body: some View {
        let message = notices.undoNotice?.message ?? notices.infoMessage
        let isUndo = notices.undoNotice != nil
        ZStack(alignment: .top) {
            if let message {
                Group {
                    if let notice = notices.undoNotice {
                        HStack(spacing: 8) {
                            UndoCountdown(start: notice.created, duration: UndoNotice.duration)
                            Text(message).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .compatibleNumericTransition()
                            Button("撤销") {
                                UX.tapLight()
                                withAnimation(UX.motion(reduceMotion)) { onUndo() }
                            }
                            .font(.subheadline.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
                            .compatibleInteractionShape(Rectangle())
                            .accessibilityIdentifier("notice.undo")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.90), value: notice.revision)
                    } else {
                        // Match 1.8.0: the whole compact notice dismisses on tap.
                        Button { notices.infoMessage = nil } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                Text(message).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .compatContentTransitionOpacity()
                            }
                            .padding(.horizontal, 18).padding(.vertical, 11).frame(minHeight: 44)
                        }
                        .compatibleInteractionShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .accessibilityLabel(message).accessibilityHint("点按关闭提示")
                        .accessibilityIdentifier("notice.banner")
                    }
                }
                // Solid elevated capsule with an analytic rounded-rect shadow avoids both
                // `.regularMaterial` SDFLayer backdrop recomputation and offscreen shadow passes,
                // keeping rapid toast transitions locked at 120Hz.
                .background {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground).opacity(0.97))
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                }
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .buttonStyle(.plain)
                .frame(maxWidth: sizeClass == .regular ? 380 : 320)
                .padding(.horizontal, 24)
                // Clear the top navigation bar (and iPad/Duo floating top tab bar / iOS 26 Liquid Glass bar).
                .padding(.top, {
                    if verticalSizeClass == .compact { return 8 }
                    if sizeClass == .regular && verticalSizeClass == .regular { return 64 }
                    if #available(iOS 26, *) { return 64 }
                    return 56
                }())
                .offset(y: isUndo ? 0 : dragOffsetY)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            guard !isUndo else { return }
                            let dy = value.translation.height
                            dragOffsetY = dy < 0 ? dy : min(6, dy * 0.15)
                        }
                        .onEnded { value in
                            guard !isUndo else { dragOffsetY = 0; return }
                            if value.translation.height < -18 || value.predictedEndTranslation.height < -32 {
                                UX.tapSoft()
                                notices.infoMessage = nil
                                dragOffsetY = 0
                            } else {
                                withAnimation(UX.Motion.interactive(reduceMotion)) {
                                    dragOffsetY = 0
                                }
                            }
                        }
                )
                .onDisappear { dragOffsetY = 0 }
                .id(isUndo ? "undo" : "info")
                .transition(reduceMotion
                            ? .opacity
                            : .offset(y: -14).combined(with: .opacity).combined(with: .scale(scale: 0.96, anchor: .top)))
                .zIndex(1)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.92), value: notices.infoMessage)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.92), value: notices.undoNotice?.id)
        .task(id: notices.undoNotice.map { "\($0.id.uuidString)-\($0.revision)" }) {
            guard let notice = notices.undoNotice else { return }
            if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning {
                UIAccessibility.post(notification: .announcement, argument: AppText.text("\(notice.message)，可以撤销"))
            }
            let remaining = notice.created.addingTimeInterval(UndoNotice.duration).timeIntervalSinceNow
            if remaining > 0 {
                do { try await compatSleep(seconds: Double(remaining)) } catch { return }
            }
            if notices.undoNotice?.id == notice.id && notices.undoNotice?.revision == notice.revision {
                notices.undoNotice = nil
            }
        }
        .task(id: notices.infoMessage) {
            guard let message = notices.infoMessage else { return }
            if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning {
                UIAccessibility.post(notification: .announcement, argument: message)
            }
            #if DEBUG
            // Deterministic geometry checks without changing real notice timing.
            if LocalResources.isPreview && ProcessInfo.processInfo.arguments.contains("--notice-preview") { return }
            #endif
            // Longer notices (setup steps, other languages) stay up longer.
            let seconds = min(8, max(3.5, Double(message.count) / 14))
            do { try await compatSleep(seconds: Double(seconds)) } catch { return }
            if notices.infoMessage == message { notices.infoMessage = nil }
        }
    }
}

/// RenderServer GPU-driven countdown ring (zero 120Hz main-thread SwiftUI diffing).
private struct UndoRingLayerView: UIViewRepresentable {
    let start: Date
    let duration: TimeInterval
    let reduceMotion: Bool

    final class RingUIView: UIView {
        private static let strokeKey = "ipadn.undo.strokeEnd"
        private let trackLayer = CAShapeLayer()
        private let progressLayer = CAShapeLayer()
        private var lastBounds: CGRect = .zero
        private var lastStart: Date?
        private var lastDuration: TimeInterval = 0
        private var lastReduceMotion: Bool = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            trackLayer.fillColor = UIColor.clear.cgColor
            trackLayer.lineWidth = 2
            progressLayer.fillColor = UIColor.clear.cgColor
            progressLayer.lineWidth = 2
            progressLayer.lineCap = .round
            layer.addSublayer(trackLayer)
            layer.addSublayer(progressLayer)
            updateColors()
            if #available(iOS 17.0, *) {
                registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: RingUIView, _) in
                    self.updateColors()
                }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncPathIfNeeded()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if #available(iOS 17.0, *) { return }
            if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
                updateColors()
            }
        }

        private func updateColors() {
            let fg = UIColor.label.resolvedColor(with: traitCollection)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.strokeColor = fg.withAlphaComponent(0.12).cgColor
            progressLayer.strokeColor = fg.cgColor
            CATransaction.commit()
        }

        private func syncPathIfNeeded() {
            guard bounds.width > 0, bounds.height > 0, bounds != lastBounds else { return }
            lastBounds = bounds
            let rect = bounds.insetBy(dx: 1, dy: 1)
            let radius = max(1, min(rect.width, rect.height) * 0.5)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let path = UIBezierPath(arcCenter: center, radius: radius,
                                    startAngle: -.pi / 2, endAngle: .pi * 1.5, clockwise: true).cgPath
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trackLayer.frame = bounds
            trackLayer.path = path
            progressLayer.frame = bounds
            progressLayer.path = path
            CATransaction.commit()
        }

        func apply(start: Date, duration: TimeInterval, reduceMotion: Bool) {
            syncPathIfNeeded()
            updateColors()
            guard lastStart != start || abs(lastDuration - duration) > 0.001 || lastReduceMotion != reduceMotion else { return }
            lastStart = start
            lastDuration = duration
            lastReduceMotion = reduceMotion
            let remaining = max(0, duration - Date().timeIntervalSince(start))
            let startFraction = duration > 0 ? min(1, remaining / duration) : 0
            progressLayer.removeAnimation(forKey: Self.strokeKey)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressLayer.strokeEnd = reduceMotion ? CGFloat(startFraction) : 0
            CATransaction.commit()
            guard !reduceMotion, remaining > 0.01 else { return }
            let anim = CABasicAnimation(keyPath: "strokeEnd")
            anim.fromValue = startFraction
            anim.toValue = 0.0
            anim.duration = remaining
            anim.isRemovedOnCompletion = false
            anim.fillMode = .forwards
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            if #available(iOS 15.0, *) {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            }
            progressLayer.add(anim, forKey: Self.strokeKey)
        }
    }

    func makeUIView(context: Context) -> RingUIView {
        let view = RingUIView()
        view.apply(start: start, duration: duration, reduceMotion: reduceMotion)
        return view
    }

    func updateUIView(_ uiView: RingUIView, context: Context) {
        uiView.apply(start: start, duration: duration, reduceMotion: reduceMotion)
    }
}

/// Telegram's undo countdown: a GPU-driven ring that runs down with the 1Hz
/// seconds left inside it, strictly respecting Reduce Motion.
struct UndoCountdown: View {
    let start: Date
    let duration: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            UndoRingLayerView(start: start, duration: duration, reduceMotion: reduceMotion)
            TimelineView(.periodic(from: start, by: 1)) { context in
                let left = max(0, duration - context.date.timeIntervalSince(start))
                let seconds = Int(left.rounded(.up))
                Text("\(seconds)")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .compatibleCountdownTransition()
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: seconds)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

@MainActor
private final class TabVectorIconView: UIView {
    static let placeholderImage: UIImage = {
        let side: CGFloat
        if #available(iOS 26.0, *) {
            side = 26
        } else {
            // Pre-Liquid Glass tab bars (iOS 16-18) size SF Symbol tab icons at ~24pt;
            // matching 24pt prevents iOS 17.0 cold-launch label crowding/shrinking.
            side = 24
        }
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in }.withRenderingMode(.alwaysTemplate)
    }()

    let kind: RevealAnimationKind
    private let stage = CALayer()
    private var shapes: [CAShapeLayer] = []
    private var prepared: PreparedRevealAnimation?

    init(kind: RevealAnimationKind) {
        self.kind = kind
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = false
        layer.addSublayer(stage)
        if let loaded = RevealAnimationLibrary.syncLoad(kind) {
            prepared = loaded
            shapes = loaded.makeShapeLayers(color: resolvedColor(), into: stage)
            loaded.applyFrame(last: true, to: shapes)
        }
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TabVectorIconView, _) in
                self.syncColors()
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func resolvedColor() -> CGColor {
        tintColor.resolvedColor(with: traitCollection).cgColor
    }

    func syncColors() {
        prepared?.applyColors(resolvedColor(), to: shapes)
    }

    override func didMoveToSuperview() { super.didMoveToSuperview(); syncColors() }
    override func didMoveToWindow() { super.didMoveToWindow(); syncColors(); layoutStage() }
    override func tintColorDidChange() { super.tintColorDidChange(); syncColors() }
    override func layoutSubviews() { super.layoutSubviews(); layoutStage() }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #available(iOS 17.0, *) { return }
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            syncColors()
        }
    }

    private func layoutStage() {
        guard let asset = prepared?.asset, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / asset.canvas[0], bounds.height / asset.canvas[1])
        let width = asset.canvas[0] * scale
        let height = asset.canvas[1] * scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.anchorPoint = .zero
        stage.position = CGPoint(x: (bounds.width - width) * 0.5, y: (bounds.height - height) * 0.5)
        stage.bounds = CGRect(x: 0, y: 0, width: asset.canvas[0], height: asset.canvas[1])
        stage.transform = CATransform3DMakeScale(scale, scale, 1)
        CATransaction.commit()
    }

    func play(beginTime: CFTimeInterval) {
        prepared?.play(on: shapes, in: window, beginTime: beginTime, key: "tab.vector")
    }
}

/// Tapping the tab you are already on scrolls its list back to the top, as in
/// Telegram. It also renders multi-part vector animations inside native UITabBar
/// / Liquid Glass tab slots at full display refresh rate.
struct TabReselectScroll: UIViewRepresentable {
    enum VectorAttachmentResult: Equatable {
        case attached
        case deferred
        case unsupportedHierarchy
    }

    let selected: Int
    let selectedID: TabID
    let reduceMotion: Bool
    let kinds: [RevealAnimationKind]
    let enableVectorIcons: Bool
    let onVectorFallback: () -> Void
    final class Anchor: UIView {
        var moved: (() -> Void)?
        override func didMoveToWindow() { super.didMoveToWindow(); moved?() }
    }
    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var anchor: Anchor?
        private weak var watched: UITabBar?
        private var tap: UITapGestureRecognizer?
        private var selectedAtTouch: Int?
        private var lastSelectedID: TabID?
        private var installTask: Task<Void, Never>?
        private var followUpTask: Task<Void, Never>?
        private var fallbackNotified = false
        private var isAttached = false
        private var lastAppliedKinds: [RevealAnimationKind] = []
        private var lastAppliedEnableVector: Bool?
        private var lastBarWidth: CGFloat = -1
        private final class WeakIconBox {
            weak var view: TabVectorIconView?
            init(_ view: TabVectorIconView) { self.view = view }
        }
        private var cachedIcons: [[WeakIconBox]] = []
        var reduceMotion = false
        var kinds: [RevealAnimationKind] = []
        var enableVectorIcons = true
        var onVectorFallback: (() -> Void)?

        func install() {
            installTask?.cancel()
            installTask = nil
            if attachCurrent() == .attached {
                if enableVectorIcons { scheduleFollowUpAttach() }
                return
            }
            installTask = Task { @MainActor [weak self] in
                for delayMs in [16, 40, 100, 220, 450] {
                    try? await compatSleep(milliseconds: Double(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    let result = self.attachCurrent()
                    if result == .attached {
                        if self.enableVectorIcons { self.scheduleFollowUpAttach() }
                        return
                    }
                    if delayMs == 450, result == .unsupportedHierarchy {
                        self.notifyVectorFallbackIfNeeded(in: self.watched)
                    }
                }
            }
        }

        private func scheduleFollowUpAttach() {
            guard enableVectorIcons else { return }
            followUpTask?.cancel()
            followUpTask = Task { @MainActor [weak self] in
                try? await compatSleep(milliseconds: 50)
                guard !Task.isCancelled, let self, self.enableVectorIcons, let bar = self.watched else { return }
                let (result, icons) = TabReselectScroll.attachVectorIconsWithReferences(in: bar, kinds: self.kinds)
                if result == .attached {
                    self.cacheAttachedIcons(icons, barWidth: bar.bounds.width)
                } else if result == .unsupportedHierarchy {
                    self.cachedIcons = []
                    self.isAttached = false
                    self.install()
                }
            }
        }

        @discardableResult
        private func attachCurrent() -> VectorAttachmentResult {
            guard let window = anchor?.window, let bar = Self.tabBar(in: window) else {
                isAttached = false
                return .deferred
            }
            let isNewBar = (bar !== watched)
            if isNewBar {
                detachTapOnly()
                let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
                tap.cancelsTouchesInView = false
                tap.delegate = self
                bar.addGestureRecognizer(tap)
                self.tap = tap
                watched = bar
                if #unavailable(iOS 26.0) {
                    // iOS 17.0 can lay out UITabBar button labels in a shrunken state on cold launch
                    // until the next navigation transition triggers a relayout. Force one clean pass
                    // after the initial window layout completes.
                    DispatchQueue.main.async { [weak bar] in
                        guard let bar, bar.window != nil else { return }
                        TabReselectScroll.refreshLegacyTabBarLabelsIfNeeded(in: bar)
                    }
                }
            }
            guard enableVectorIcons else {
                TabReselectScroll.removeVectorIcons(in: bar)
                cachedIcons = []
                isAttached = true
                lastAppliedKinds = kinds
                lastAppliedEnableVector = false
                return .attached
            }
            let (result, icons) = TabReselectScroll.attachVectorIconsWithReferences(in: bar, kinds: kinds)
            if result == .attached {
                cacheAttachedIcons(icons, barWidth: bar.bounds.width)
                isAttached = true
                lastAppliedKinds = kinds
                lastAppliedEnableVector = true
            } else {
                cachedIcons = []
                isAttached = false
            }
            return result
        }

        private func cacheAttachedIcons(_ icons: [[TabVectorIconView]], barWidth: CGFloat) {
            cachedIcons = icons.map { $0.map(WeakIconBox.init) }
            lastBarWidth = barWidth
        }

        /// Plays the cached `TabVectorIconView`s directly with zero `layoutIfNeeded()` and
        /// zero subview hierarchy traversal; returns `false` if cache must be rebuilt.
        private func playCachedTabIcon(at index: Int, in bar: UITabBar, kinds: [RevealAnimationKind]) -> Bool {
            guard (0..<kinds.count).contains(index),
                  cachedIcons.count == kinds.count,
                  abs(bar.bounds.width - lastBarWidth) < 0.5 else {
                return false
            }
            let kind = kinds[index]
            let live = cachedIcons[index].compactMap(\.view).filter { $0.window != nil && $0.kind == kind && $0.isDescendant(of: bar) }
            guard !live.isEmpty else { return false }
            let syncTime = CACurrentMediaTime()
            for iconView in live {
                iconView.play(beginTime: syncTime)
            }
            return true
        }

        func updateSelection(_ selected: Int, selectedID: TabID, reduceMotion: Bool, kinds: [RevealAnimationKind],
                             enableVectorIcons: Bool, onVectorFallback: @escaping () -> Void) {
            self.reduceMotion = reduceMotion
            self.onVectorFallback = onVectorFallback
            let needsAttach = !isAttached
                || watched == nil
                || watched?.window == nil
                || lastAppliedKinds != kinds
                || lastAppliedEnableVector != enableVectorIcons
            self.kinds = kinds
            self.enableVectorIcons = enableVectorIcons
            if needsAttach {
                install()
            }
            guard let previousID = lastSelectedID else {
                lastSelectedID = selectedID
                return
            }
            guard previousID != selectedID else { return }
            lastSelectedID = selectedID
            guard !reduceMotion, enableVectorIcons, let bar = watched else { return }
            DispatchQueue.main.async { [weak self, weak bar, kinds] in
                guard let self, let bar, self.enableVectorIcons else { return }
                if self.playCachedTabIcon(at: selected, in: bar, kinds: kinds) {
                    return
                }
                let (result, icons) = TabReselectScroll.attachVectorIconsWithReferences(in: bar, kinds: kinds)
                if result == .attached {
                    self.cacheAttachedIcons(icons, barWidth: bar.bounds.width)
                    _ = self.playCachedTabIcon(at: selected, in: bar, kinds: kinds)
                } else if result == .unsupportedHierarchy {
                    self.cachedIcons = []
                    self.isAttached = false
                    self.install()
                }
            }
        }

        private func notifyVectorFallbackIfNeeded(in bar: UITabBar?) {
            if let bar { TabReselectScroll.removeVectorIcons(in: bar) }
            guard !fallbackNotified else { return }
            fallbackNotified = true
            enableVectorIcons = false
            #if DEBUG
            if CommandLine.arguments.contains("--reveal-metrics") {
                Logger(subsystem: "app.local.iPadn", category: "Reveal")
                    .notice("TabBar vector hierarchy unavailable; reverting to SF Symbols")
            }
            #endif
            onVectorFallback?()
        }

        private func detachTapOnly() {
            if let tap { watched?.removeGestureRecognizer(tap) }
            tap = nil; watched = nil; selectedAtTouch = nil; isAttached = false; cachedIcons = []; lastBarWidth = -1
        }

        func detach() {
            installTask?.cancel()
            installTask = nil
            followUpTask?.cancel()
            followUpTask = nil
            detachTapOnly()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let bar = watched else { return false }
            // Capture BEFORE UIKit changes selection, not when the tap ends.
            // Comparing item indices also avoids assuming LTR button positions.
            let current = bar.items?.firstIndex { $0 === bar.selectedItem }
            selectedAtTouch = current
            var view = touch.view
            while let node = view, node !== bar {
                if node is UIControl { return true }
                view = node.superview
            }
            if let current, Self.tabIndex(at: touch.location(in: bar), in: bar) == current {
                return true
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc private func tapped(_ gesture: UITapGestureRecognizer) {
            guard let bar = gesture.view as? UITabBar, let before = selectedAtTouch else { return }
            selectedAtTouch = nil
            let reduce = reduceMotion
            let kinds = kinds
            DispatchQueue.main.async { [weak self, weak bar] in
                guard let self, let bar, bar.items?.firstIndex(where: { $0 === bar.selectedItem }) == before else { return }
                let scrolled = Self.scrollToTop(in: bar.window)
                #if DEBUG
                if CommandLine.arguments.contains("--reveal-metrics") {
                    Logger(subsystem: "app.local.iPadn", category: "Reveal")
                        .info("TabBar reselect index=\(before, privacy: .public) scrolled=\(scrolled, privacy: .public)")
                }
                #endif
                if !reduce, self.enableVectorIcons {
                    if !self.playCachedTabIcon(at: before, in: bar, kinds: kinds) {
                        let (result, icons) = TabReselectScroll.attachVectorIconsWithReferences(in: bar, kinds: kinds)
                        if result == .attached {
                            self.cacheAttachedIcons(icons, barWidth: bar.bounds.width)
                            _ = self.playCachedTabIcon(at: before, in: bar, kinds: kinds)
                        } else {
                            self.cachedIcons = []
                            self.install()
                        }
                    }
                }
            }
        }

        private static func tabButtonGroups(in bar: UITabBar, count: Int) -> [[UIView]] {
            var byParent: [ObjectIdentifier: [UIView]] = [:]
            var stack: [UIView] = [bar]
            while let view = stack.popLast() {
                let name = String(describing: type(of: view))
                if name.contains("Badge") { continue }
                if (name.contains("TabButton") || name.contains("TabBarButton")), let parent = view.superview, !view.isHidden, view.alpha > 0.01 {
                    byParent[ObjectIdentifier(parent), default: []].append(view)
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            let isRTL = bar.effectiveUserInterfaceLayoutDirection == .rightToLeft
            return byParent.values.compactMap { group in
                guard group.count == count else { return nil }
                let sorted = group.sorted {
                    $0.convert($0.bounds, to: bar).midX < $1.convert($1.bounds, to: bar).midX
                }
                return isRTL ? Array(sorted.reversed()) : sorted
            }
        }

        private static func firstTabImageView(in button: UIView) -> UIImageView? {
            var stack: [UIView] = [button]
            while let view = stack.popLast() {
                let name = String(describing: type(of: view))
                if name.contains("Badge") { continue }
                if let imageView = view as? UIImageView,
                   !imageView.isHidden, imageView.alpha > 0.01,
                   imageView.image != nil,
                   imageView.bounds.width >= 14, imageView.bounds.width <= 48,
                   imageView.bounds.height >= 14, imageView.bounds.height <= 48 {
                    return imageView
                }
                stack.append(contentsOf: view.subviews)
            }
            return nil
        }

        private static func fallbackImageColumns(in bar: UITabBar, count: Int) -> [[UIImageView]] {
            var candidates: [(midX: CGFloat, view: UIImageView)] = []
            var stack: [UIView] = [bar]
            while let view = stack.popLast() {
                let name = String(describing: type(of: view))
                if name.contains("Badge") { continue }
                if let imageView = view as? UIImageView,
                   !imageView.isHidden, imageView.alpha > 0.01,
                   imageView.image != nil,
                   imageView.bounds.width >= 14, imageView.bounds.width <= 48,
                   imageView.bounds.height >= 14, imageView.bounds.height <= 48 {
                    let midX = imageView.convert(CGPoint(x: imageView.bounds.midX, y: imageView.bounds.midY), to: bar).x
                    candidates.append((midX, imageView))
                }
                stack.append(contentsOf: view.subviews)
            }
            candidates.sort { $0.midX < $1.midX }
            var columns: [(anchorX: CGFloat, views: [UIImageView])] = []
            for item in candidates {
                if let idx = columns.firstIndex(where: { abs($0.anchorX - item.midX) <= 14 }) {
                    columns[idx].views.append(item.view)
                } else {
                    columns.append((item.midX, [item.view]))
                }
            }
            guard columns.count == count else { return [] }
            let ordered = columns.map(\.views)
            return bar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? Array(ordered.reversed()) : ordered
        }

        fileprivate static func resolvedTabImageViews(in bar: UITabBar, count: Int) -> [[UIImageView]] {
            bar.layoutIfNeeded()
            let groups = tabButtonGroups(in: bar, count: count)
            if !groups.isEmpty {
                var byIndex = Array(repeating: [UIImageView](), count: count)
                for group in groups {
                    for (index, button) in group.enumerated() {
                        button.clipsToBounds = false
                        if let imageView = firstTabImageView(in: button) {
                            byIndex[index].append(imageView)
                        }
                    }
                }
                if byIndex.allSatisfy({ !$0.isEmpty }) {
                    return byIndex
                }
            }
            return fallbackImageColumns(in: bar, count: count)
        }

        private static func playTabIcon(at index: Int, in bar: UITabBar, kinds: [RevealAnimationKind]) {
            guard (0..<kinds.count).contains(index) else { return }
            let kind = kinds[index]
            let columns = resolvedTabImageViews(in: bar, count: kinds.count)
            guard columns.count == kinds.count else { return }
            let syncTime = CACurrentMediaTime()
            var played = 0
            for imageView in columns[index] {
                if let iconView = imageView.subviews.compactMap({ $0 as? TabVectorIconView }).first(where: { $0.kind == kind }) {
                    iconView.play(beginTime: syncTime)
                    played += 1
                }
            }
            #if DEBUG
            if CommandLine.arguments.contains("--reveal-metrics") {
                Logger(subsystem: "app.local.iPadn", category: "Reveal")
                    .info("TabBar vector index=\(index, privacy: .public) views=\(played, privacy: .public)")
            }
            #endif
        }

        private static func tabIndex(at point: CGPoint, in bar: UITabBar) -> Int? {
            guard bar.bounds.contains(point), let count = bar.items?.count, count > 0, bar.bounds.width > 0 else { return nil }
            let groups = tabButtonGroups(in: bar, count: count)
            if let primary = groups.first {
                return primary.enumerated().min(by: {
                    let a = $0.element.convert($0.element.bounds, to: bar).midX
                    let b = $1.element.convert($1.element.bounds, to: bar).midX
                    return abs(a - point.x) < abs(b - point.x)
                })?.offset
            }
            let raw = min(count - 1, max(0, Int((point.x / bar.bounds.width) * CGFloat(count))))
            return bar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? (count - 1 - raw) : raw
        }

        private static func tabBar(in view: UIView) -> UITabBar? {
            if let bar = view as? UITabBar { return bar }
            for sub in view.subviews { if let bar = tabBar(in: sub) { return bar } }
            return nil
        }
        private static func enclosingNavigationController(for view: UIView) -> UINavigationController? {
            var responder: UIResponder? = view.next
            while let current = responder {
                if let vc = current as? UIViewController {
                    return (vc as? UINavigationController) ?? vc.navigationController
                }
                responder = current.next
            }
            return nil
        }
        /// The visible, scrollable list with the most area on screen.
        @discardableResult
        private static func scrollToTop(in window: UIWindow?) -> Bool {
            guard let window else { return false }
            var best: UIScrollView?
            var bestArea: CGFloat = 0
            var stack: [UIView] = [window]
            while let view = stack.popLast() {
                guard !view.isHidden, view.alpha > 0.01, view.layer.opacity > 0.01 else { continue }
                if let scroll = view as? UIScrollView,
                   scroll.contentSize.height > scroll.bounds.height + 2 {
                    let visible = scroll.convert(scroll.bounds, to: window).intersection(window.bounds)
                    let area = visible.width * visible.height
                    if area > bestArea { best = scroll; bestArea = area }
                }
                stack.append(contentsOf: view.subviews)
            }
            guard let scroll = best else { return false }
            if let nav = enclosingNavigationController(for: scroll),
               let root = nav.viewControllers.first,
               nav.viewControllers.count > 1,
               nav.topViewController !== root {
                return false
            }
            let topY = -scroll.adjustedContentInset.top
            guard scroll.contentOffset.y > topY + 2 else { return false }
            UX.tapSoft()
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: topY), animated: true)
            return true
        }
    }
    @MainActor
    @discardableResult
    static func attachVectorIcons(in bar: UITabBar, kinds: [RevealAnimationKind]) -> VectorAttachmentResult {
        attachVectorIconsWithReferences(in: bar, kinds: kinds).0
    }

    @MainActor
    fileprivate static func attachVectorIconsWithReferences(in bar: UITabBar, kinds: [RevealAnimationKind]) -> (VectorAttachmentResult, [[TabVectorIconView]]) {
        guard !kinds.isEmpty, bar.window != nil, bar.bounds.width > 0,
              let items = bar.items, items.count == kinds.count else {
            return (.deferred, [])
        }
        let expectedSlots = kinds.filter { RevealAnimationLibrary.syncLoad($0) != nil }.count
        guard expectedSlots > 0 else {
            removeVectorIcons(in: bar)
            return (.unsupportedHierarchy, [])
        }
        let columns = Coordinator.resolvedTabImageViews(in: bar, count: kinds.count)
        guard columns.count == kinds.count else {
            removeVectorIcons(in: bar)
            return (.unsupportedHierarchy, [])
        }
        var attachedSlots = 0
        var attachedIcons = Array(repeating: [TabVectorIconView](), count: kinds.count)
        for (index, imageViews) in columns.enumerated() {
            let kind = kinds[index]
            guard RevealAnimationLibrary.syncLoad(kind) != nil else { continue }
            var slotReady = false
            for imageView in imageViews {
                imageView.clipsToBounds = false
                if let existing = imageView.subviews.compactMap({ $0 as? TabVectorIconView }).first {
                    if existing.kind == kind {
                        existing.frame = imageView.bounds
                        existing.syncColors()
                        attachedIcons[index].append(existing)
                        slotReady = true
                        continue
                    }
                    existing.removeFromSuperview()
                }
                let iconView = TabVectorIconView(kind: kind)
                iconView.frame = imageView.bounds
                iconView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                imageView.addSubview(iconView)
                attachedIcons[index].append(iconView)
                slotReady = true
            }
            if slotReady { attachedSlots += 1 }
        }
        guard attachedSlots == expectedSlots else {
            removeVectorIcons(in: bar)
            return (.unsupportedHierarchy, [])
        }
        if #unavailable(iOS 26.0) {
            refreshLegacyTabBarLabelsIfNeeded(in: bar)
        }
        return (.attached, attachedIcons)
    }

    @MainActor
    fileprivate static func refreshLegacyTabBarLabelsIfNeeded(in bar: UITabBar) {
        guard bar.window != nil, bar.bounds.width > 0 else { return }
        var stack: [UIView] = [bar]
        while let view = stack.popLast() {
            if let label = view as? UILabel {
                let name = String(describing: type(of: label))
                if name.contains("TabBarButtonLabel") || name.contains("TabButton") {
                    label.invalidateIntrinsicContentSize()
                    label.setNeedsLayout()
                }
            }
            stack.append(contentsOf: view.subviews)
        }
        bar.invalidateIntrinsicContentSize()
        bar.setNeedsLayout()
        bar.layoutIfNeeded()
    }

    @MainActor
    static func removeVectorIcons(in root: UIView) {
        var stack: [UIView] = [root]
        while let view = stack.popLast() {
            if let icon = view as? TabVectorIconView {
                icon.removeFromSuperview()
                continue
            }
            stack.append(contentsOf: view.subviews)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        context.coordinator.anchor = view
        view.moved = { [weak coordinator = context.coordinator] in coordinator?.install() }
        return view
    }
    func updateUIView(_ view: Anchor, context: Context) {
        context.coordinator.updateSelection(selected, selectedID: selectedID, reduceMotion: reduceMotion, kinds: kinds,
                                            enableVectorIcons: enableVectorIcons, onVectorFallback: onVectorFallback)
    }
    static func dismantleUIView(_ view: Anchor, coordinator: Coordinator) {
        view.moved = nil
        coordinator.detach()
    }
}

/// The top notice inside a sheet, which covers RootView's own banner. The
/// root still times the notice out and announces it; this only shows it.
private struct SheetNotice: ViewModifier {
    @EnvironmentObject private var store: ToolStore
    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            SheetNoticeOverlay(notices: store.notices)
        }
    }
}

private struct SheetNoticeOverlay: View {
    @ObservedObject var notices: NoticeCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffsetY: CGFloat = 0
    var body: some View {
        ZStack(alignment: .top) {
            if let message = notices.infoMessage {
                Button { notices.infoMessage = nil } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(message).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .compatContentTransitionOpacity()
                    }
                    .padding(.horizontal, 18).padding(.vertical, 11).frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .background(Color(.secondarySystemGroupedBackground).opacity(0.97),
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                .frame(maxWidth: 360)
                .padding(.horizontal, 24)
                .padding(.top, {
                    if #available(iOS 26, *) { return 60 }
                    return 54
                }())
                .offset(y: dragOffsetY)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { value in
                            let dy = value.translation.height
                            dragOffsetY = dy < 0 ? dy : min(6, dy * 0.15)
                        }
                        .onEnded { value in
                            if value.translation.height < -18 || value.predictedEndTranslation.height < -32 {
                                UX.tapSoft()
                                notices.infoMessage = nil
                                dragOffsetY = 0
                            } else {
                                withAnimation(UX.Motion.interactive(reduceMotion)) {
                                    dragOffsetY = 0
                                }
                            }
                        }
                )
                .onDisappear { dragOffsetY = 0 }
                .accessibilityLabel(message).accessibilityHint("点按或上滑关闭提示")
                .transition(reduceMotion
                            ? .opacity
                            : .offset(y: -14).combined(with: .opacity).combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .animation(UX.Motion.hud(reduceMotion), value: notices.infoMessage)
    }
}

private struct LegacyTabBarChromeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else if #available(iOS 16.0, *) {
            content
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(.ultraThinMaterial, for: .tabBar)
        } else {
            content
        }
    }
}

extension View {
    /// Shows the app's top notice while this view is presented as a sheet.
    func sheetNotice() -> some View { modifier(SheetNotice()) }
}
