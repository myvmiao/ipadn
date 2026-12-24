import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Unified Entry

struct CommandCenterEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSharedSnapshot
    let hasSharedData: Bool
    let directLoopbackAvailable: Bool
    let smallModeRaw: String
    let circularModeRaw: String
    let darkForced: Bool
    let lastRefreshedAt: Date
    let directTFJoinReady: Bool

    var effectiveLoopbackConnected: Bool {
        if let recent = WidgetDataStore.recentLoopbackOverride() {
            return recent
        }
        return snapshot.loopbackConnected
    }

    var loopbackReachable: Bool {
        effectiveLoopbackConnected || snapshot.loopbackExternal
    }

    var updatableCount: Int {
        snapshot.updatableItems.count
    }

    static func placeholder() -> CommandCenterEntry {
        let now = Date()
        let sample = WidgetSharedSnapshot(
            updatedAt: now,
            privacyMode: false,
            loopbackSupported: true,
            loopbackConnected: true,
            loopbackExternal: false,
            isCellularOnly: false,
            pairingReady: true,
            activeDownload: nil,
            completedPackageCount: 6,
            updatableItems: [
                .init(appID: "1", name: "Shadowrocket", oldVersion: "2.2.64", newVersion: "2.2.65", country: "US", isTestFlight: false, iconKey: nil),
                .init(appID: "2", name: "Telegram", oldVersion: "11.4", newVersion: "11.5", country: "US", isTestFlight: true, iconKey: nil),
                .init(appID: "3", name: "Surge 5", oldVersion: "5.14.0", newVersion: "5.15.1", country: "HK", isTestFlight: false, iconKey: nil),
                .init(appID: "4", name: "Loon", oldVersion: "3.2.1", newVersion: "3.2.4", country: "US", isTestFlight: false, iconKey: nil),
            ],
            tfWatches: [],
            tfDiscovery: []
        )
        return CommandCenterEntry(
            date: now,
            snapshot: sample,
            hasSharedData: true,
            directLoopbackAvailable: true,
            smallModeRaw: "smart",
            circularModeRaw: "updates",
            darkForced: false,
            lastRefreshedAt: now,
            directTFJoinReady: true
        )
    }

    static func buildLive() async -> CommandCenterEntry {
        var snap = WidgetDataStore.loadSnapshot() ?? WidgetSharedSnapshot()
        let hasShared = WidgetCapability.hasSharedContainer && WidgetDataStore.loadSnapshot() != nil
        let directNE = WidgetCapability.supportsDirectLoopbackControl
        if directNE {
            snap.loopbackSupported = true
            if let liveConnected = await WidgetLoopbackController.readCurrentConnected() {
                snap.loopbackConnected = liveConnected
            }
        }
        let builtInActive = WidgetDataStore.recentLoopbackOverride() ?? snap.loopbackConnected
        if builtInActive {
            snap.loopbackExternal = false
        } else if let recentExt = WidgetDataStore.recentExternalLoopbackOverride() {
            snap.loopbackExternal = recentExt
        } else {
            let probe = await WidgetLoopbackController.probeExternalReachable(
                hintPort: snap.loopbackPort,
                hintBootTime: snap.loopbackBootTime
            )
            snap.loopbackExternal = probe.reachable
        }
        snap.isCellularOnly = WidgetLoopbackController.isCellularOnlyActive()
        // Enrich TF watch preview with locally probed real names / icons
        if !snap.tfWatches.isEmpty {
            let localByCode = Dictionary(
                uniqueKeysWithValues: WidgetDataStore.loadIndependentTFWatches().map { ($0.code, $0) }
            )
            snap.tfWatches = snap.tfWatches.map { item in
                let iconKey = item.iconKey ?? WidgetDataStore.safeKey("tf_\(item.code)")
                var merged = item
                merged.iconKey = iconKey
                if let local = localByCode[item.code] {
                    if let localDate = local.lastCheckedAt,
                       (item.lastCheckedAt.map { localDate.timeIntervalSinceReferenceDate > $0.timeIntervalSinceReferenceDate } ?? true) {
                        if local.state == "joining", Date().timeIntervalSince(localDate) > 25 {
                            merged.state = item.state
                        } else {
                            merged.state = (item.state == "joined") ? "joined" : local.state
                        }
                        merged.lastCheckedAt = localDate
                    }
                    if WidgetTFProber.isFallbackName(merged.name, code: merged.code),
                       !WidgetTFProber.isFallbackName(local.name, code: local.code) {
                        merged.name = local.name
                    }
                }
                return merged
            }
        }
        let prefs = snap.preferences ?? WidgetSharedSnapshot.Preferences()
        let refreshed: Date = {
            if let local = WidgetDataStore.commandRefreshedAt(),
               local.timeIntervalSinceReferenceDate > snap.updatedAt.timeIntervalSinceReferenceDate {
                return local
            }
            return snap.updatedAt
        }()
        return CommandCenterEntry(
            date: Date(),
            snapshot: snap,
            hasSharedData: hasShared,
            directLoopbackAvailable: directNE,
            smallModeRaw: prefs.commandSmallMode,
            circularModeRaw: prefs.commandCircularMode,
            darkForced: prefs.visualTheme == "midnight",
            lastRefreshedAt: refreshed,
            directTFJoinReady: (snap.tfDirectJoinReady == true) || WidgetTFDirectJoiner.isAvailable
        )
    }
}

// MARK: - Provider & Widget

struct CommandCenterProvider: TimelineProvider {
    func placeholder(in context: Context) -> CommandCenterEntry { .placeholder() }

    func getSnapshot(in context: Context, completion: @escaping (CommandCenterEntry) -> Void) {
        if context.isPreview { completion(.placeholder()); return }
        Task { completion(await CommandCenterEntry.buildLive()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CommandCenterEntry>) -> Void) {
        Task {
            let entry = await CommandCenterEntry.buildLive()
            completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(15 * 60))))
        }
    }
}

struct CommandCenterWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "app.local.iPadn.shortcuts", provider: CommandCenterProvider()) { entry in
            CommandCenterWidgetView(entry: entry)
        }
        .configurationDisplayName(String(localized: "更新与控制台"))
        .description(String(localized: "快速搜索、粘贴链接直达、实时查看待更新应用与一键切换内置回环。"))
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
        .compatibleContentMarginsDisabled()
    }
}

// MARK: - Routes

private enum CommandRoutes {
    static let searchFocus = URL(string: "ipadn://open?tab=search&focus=1")!
    static let clipboard = URL(string: "ipadn://clipboard")!
    static let downloads = URL(string: "ipadn://open?tab=downloads")!
    static let installed = URL(string: "ipadn://open?route=installed")!
    static let testFlight = URL(string: "ipadn://open?route=testflight")!
    static let tfInvites = URL(string: "ipadn://open?route=tf-invites")!
    static let installation = URL(string: "ipadn://open?route=installation")!
    static let toggleLoopback = URL(string: "ipadn://open?route=installation&toggleLoopback=1")!

    static func appDetail(id: String, country: String) -> URL {
        URL(string: "ipadn://app?id=\(id)&country=\(country)") ?? searchFocus
    }

    static func tfJoin(code: String) -> URL {
        URL(string: "ipadn://tf-join?code=\(code)") ?? tfInvites
    }
}

// MARK: - Swiss-Instrument Borderless Renderer

struct CommandCenterWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let entry: CommandCenterEntry

    private var ink: Color { WidgetStudio.ink(scheme, darkForced: entry.darkForced) }
    private var secondary: Color { WidgetStudio.secondaryInk(scheme, darkForced: entry.darkForced) }
    private var tertiary: Color { WidgetStudio.tertiaryInk(scheme, darkForced: entry.darkForced) }
    private var solidInk: Color { WidgetStudio.solidInk(scheme, darkForced: entry.darkForced, mode: mode) }
    private var skyColor: Color { WidgetStudio.sky(scheme, darkForced: entry.darkForced) }
    private var inactiveDot: Color { WidgetStudio.inactiveDot(scheme, darkForced: entry.darkForced) }

    var body: some View {
        switch family {
        case .accessoryCircular:
            lockCircularView.widgetStudioCanvas(padded: false) { Color.clear }
        case .accessoryRectangular:
            lockRectangularView.widgetStudioCanvas(padded: false) { Color.clear }
        case .accessoryInline:
            lockInlineView.widgetStudioCanvas(padded: false) { Color.clear }
        case .systemSmall:
            smallView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        case .systemMedium:
            mediumView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        case .systemLarge:
            largeView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        default:
            mediumView.widgetStudioCanvas(padded: true) {
                WidgetStudio.canvas(scheme, darkForced: entry.darkForced, mode: mode)
            }
        }
    }

    // MARK: - Small (2x2) — Sculpted KPI + Precision Micro-Ring + Cool-Titanium Dock

    @ViewBuilder
    private var smallView: some View {
        switch entry.smallModeRaw {
        case "loopback":
            smallLoopbackView
        case "updates":
            smallUpdatesView
        default:
            smallSmartView
        }
    }

    private var smallSmartView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Minimal Swiss Header: Inverted BrandMark + Ghost Refresh (exact 20pt height)
            HStack(spacing: 6) {
                WidgetBrandBadge(size: 18, darkForced: entry.darkForced)
                Text(verbatim: "iPadn")
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(ink)
                Spacer(minLength: 2)
                ghostRefreshButton(showTimestamp: false)
            }
            .frame(height: 20)

            Spacer(minLength: 6)

            // Hero Instrument Area: Live Download / Updatables / Rich 2-Column Steady-State Console
            if let dl = entry.snapshot.activeDownload {
                Link(destination: CommandRoutes.downloads) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(dl.paused ? String(localized: "已暂停") : String(localized: "下载中"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(secondary)
                        HStack(alignment: .center, spacing: 6) {
                            Text(dl.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: 30, weight: .semibold))
                                .tracking(-1.1)
                                .monospacedDigit()
                                .foregroundStyle(ink)
                                .widgetNumericTransition()
                            Spacer(minLength: 4)
                            StudioMicroRing(
                                progress: dl.fraction,
                                tint: dl.paused ? inactiveDot : skyColor,
                                size: 34,
                                lineWidth: 2.8,
                                darkForced: entry.darkForced
                            ) {
                                Image(systemName: dl.paused ? "pause.fill" : "arrow.down")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(ink)
                            }
                        }
                        Text(dl.name)
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(tertiary)
                            .lineLimit(1)
                    }
                }
            } else if entry.updatableCount > 0 {
                Link(destination: CommandRoutes.installed) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "待更新"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(secondary)
                        HStack(alignment: .center, spacing: 6) {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text("\(entry.updatableCount)")
                                    .font(.system(size: 34, weight: .semibold))
                                    .tracking(-1.4)
                                    .monospacedDigit()
                                    .foregroundStyle(ink)
                                    .widgetNumericTransition()
                                StudioDot(color: WidgetStudio.emerald, size: 5.5)
                            }
                            Spacer(minLength: 4)
                            StudioMicroRing(
                                progress: 0.72,
                                tint: WidgetStudio.emerald,
                                size: 34,
                                lineWidth: 2.8,
                                darkForced: entry.darkForced
                            ) {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(WidgetStudio.emerald)
                            }
                        }
                        if let first = entry.snapshot.updatableItems.first {
                            Text(first.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                // Steady State: Sculpted 2-Column Readout + Live Telemetry Strip (Zero Monotony!)
                let openTFCount = entry.snapshot.tfWatches.filter { $0.state == "open" }.count
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .bottom, spacing: 0) {
                        Link(destination: CommandRoutes.installed) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(String(localized: "待更新"))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(secondary)
                                Text("0")
                                    .font(.system(size: 26, weight: .semibold))
                                    .tracking(-1.0)
                                    .monospacedDigit()
                                    .foregroundStyle(ink)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        StudioWhisperRule(vertical: true, darkForced: entry.darkForced)
                            .frame(height: 30)

                        Link(destination: CommandRoutes.downloads) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(String(localized: "本地包"))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(secondary)
                                HStack(alignment: .firstTextBaseline, spacing: 2.5) {
                                    Text("\(entry.snapshot.completedPackageCount)")
                                        .font(.system(size: 26, weight: .semibold))
                                        .tracking(-1.0)
                                        .monospacedDigit()
                                        .foregroundStyle(ink)
                                        .widgetNumericTransition()
                                    Text(verbatim: "IPA")
                                        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(tertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 10)
                        }
                    }

                    // Live Context Pill Strip
                    Link(destination: openTFCount > 0 || !entry.snapshot.tfWatches.isEmpty ? CommandRoutes.tfInvites : CommandRoutes.installed) {
                        HStack(spacing: 5) {
                            if openTFCount > 0 {
                                StudioDot(color: WidgetStudio.emerald, size: 5)
                                Text(String(localized: "\(openTFCount) 个 TF 空位"))
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(WidgetStudio.emerald)
                                    .lineLimit(1)
                            } else if entry.loopbackReachable {
                                StudioDot(color: WidgetStudio.emerald, size: 5)
                                Text(String(localized: "10.7.0.1 已连接"))
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(ink)
                                    .lineLimit(1)
                            } else if !entry.snapshot.tfWatches.isEmpty {
                                WidgetTestFlightGlyph(size: 10.5, tint: secondary)
                                Text(String(localized: "TF 监测 \(entry.snapshot.tfWatches.count) 项"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(secondary)
                                    .lineLimit(1)
                            } else {
                                StudioDot(color: WidgetStudio.emerald, size: 5)
                                Text(entry.snapshot.pairingReady ? String(localized: "配对就绪") : String(localized: "全部最新"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(tertiary)
                        }
                        .padding(.horizontal, 8.5)
                        .frame(height: 23)
                        .studioSoftCard(scheme: scheme, darkForced: entry.darkForced, mode: mode, radius: 7.5)
                    }
                }
            }

            Spacer(minLength: 8)

            // Tactile Concentric Capsules
            HStack(spacing: 6) {
                Link(destination: CommandRoutes.searchFocus) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(String(localized: "搜索"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                }

                loopbackAction {
                    HStack(spacing: 4.5) {
                        StudioDot(
                            color: entry.loopbackReachable
                                ? WidgetStudio.emerald
                                : (entry.snapshot.isCellularOnly ? WidgetStudio.amber : inactiveDot),
                            size: 5
                        )
                        Text(String(localized: "回环"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(entry.effectiveLoopbackConnected ? solidInk : ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background {
                        if entry.effectiveLoopbackConnected {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.solidFill(scheme, darkForced: entry.darkForced, mode: mode))
                        } else {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.controlFill(scheme, darkForced: entry.darkForced, mode: mode))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: entry.darkForced, mode: mode), lineWidth: 0.5)
                                )
                        }
                    }
                }
            }
        }
        .widgetURL(CommandRoutes.searchFocus)
    }

    private var smallLoopbackView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                StudioDot(
                    color: entry.loopbackReachable
                        ? WidgetStudio.emerald
                        : (entry.snapshot.isCellularOnly ? WidgetStudio.amber : inactiveDot),
                    size: 6
                )
                Text(String(localized: "本机回环"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(secondary)
                Spacer(minLength: 2)
                if entry.snapshot.isCellularOnly {
                    Text(String(localized: "仅蜂窝"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WidgetStudio.amber)
                }
            }

            Spacer(minLength: 8)

            Text(verbatim: "10.7.0.1")
                .font(.system(size: 21, weight: .semibold, design: .monospaced))
                .tracking(-0.6)
                .foregroundStyle(ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Text(entry.effectiveLoopbackConnected ? String(localized: "内置回环已连接")
                 : entry.snapshot.loopbackExternal ? String(localized: "外部回环已就绪")
                 : String(localized: "未开启"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(secondary)
                .padding(.top, 2)

            Spacer(minLength: 10)

            loopbackAction {
                HStack(spacing: 5) {
                    Image(systemName: entry.effectiveLoopbackConnected ? "power" : "bolt.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(entry.effectiveLoopbackConnected ? String(localized: "关闭回环") : String(localized: "开启回环"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(entry.effectiveLoopbackConnected ? ink : solidInk)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background {
                    if entry.effectiveLoopbackConnected {
                        Capsule(style: .continuous)
                            .fill(WidgetStudio.controlFill(scheme, darkForced: entry.darkForced, mode: mode))
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: entry.darkForced, mode: mode), lineWidth: 0.5)
                            )
                    } else {
                        Capsule(style: .continuous)
                            .fill(WidgetStudio.solidFill(scheme, darkForced: entry.darkForced, mode: mode))
                    }
                }
            }
        }
        .widgetURL(CommandRoutes.installation)
    }

    private var smallUpdatesView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(String(localized: "待更新"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(secondary)
                Spacer()
                ghostRefreshButton(showTimestamp: false)
            }

            Spacer(minLength: 6)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(entry.updatableCount)")
                    .font(.system(size: 38, weight: .semibold))
                    .tracking(-1.5)
                    .monospacedDigit()
                    .foregroundStyle(ink)
                    .widgetNumericTransition()
                Text(String(localized: "款应用"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(secondary)
            }

            Spacer(minLength: 10)

            if let first = entry.snapshot.updatableItems.first {
                HStack(spacing: 6) {
                    WidgetAppIcon(iconKey: first.iconKey, fallbackTitle: first.name, size: 20, isTestFlight: first.isTestFlight, darkForced: entry.darkForced)
                    Text(first.name)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(verbatim: first.newVersion)
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
            } else {
                HStack(spacing: 5) {
                    StudioDot(color: WidgetStudio.emerald, size: 5)
                    Text(String(localized: "均为最新版本"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                }
            }
        }
        .widgetURL(CommandRoutes.installed)
    }

    // MARK: - Medium (4x2) — Floating Pill Bar + Editorial Metrics + Soft Capsules

    private var mediumView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Link(destination: CommandRoutes.searchFocus) {
                    HStack(spacing: 7) {
                        WidgetBrandBadge(size: 17, darkForced: entry.darkForced)
                        Text(String(localized: "搜索应用、App ID 或商店链接…"))
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(tertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 31)
                    .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode, isInput: true)
                }

                Link(destination: CommandRoutes.clipboard) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ink)
                        .frame(width: 31, height: 31)
                        .studioSoftCircle(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                }
                .accessibilityLabel(String(localized: "从剪贴板打开"))

                ghostRefreshButton(showTimestamp: false)
            }

            Spacer(minLength: 8)

            telemetryStrip(compact: true)

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                softCapsuleLink(title: String(localized: "本机应用"), symbol: "square.grid.2x2", destination: CommandRoutes.installed)
                softCapsuleLink(title: "TestFlight", symbol: nil, isTestFlight: true, destination: CommandRoutes.testFlight)

                loopbackAction {
                    HStack(spacing: 5) {
                        StudioDot(
                            color: entry.loopbackReachable
                                ? WidgetStudio.emerald
                                : (entry.snapshot.isCellularOnly ? WidgetStudio.amber : inactiveDot),
                            size: 5
                        )
                        Text(entry.effectiveLoopbackConnected ? String(localized: "关闭回环") : String(localized: "开启回环"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(entry.effectiveLoopbackConnected ? solidInk : ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 29)
                    .background {
                        if entry.effectiveLoopbackConnected {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.solidFill(scheme, darkForced: entry.darkForced, mode: mode))
                        } else {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.controlFill(scheme, darkForced: entry.darkForced, mode: mode))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: entry.darkForced, mode: mode), lineWidth: 0.5)
                                )
                        }
                    }
                }
            }
        }
        .widgetURL(CommandRoutes.searchFocus)
    }

    // MARK: - Large (4x4) — Precision Telemetry Dashboard (Zero Empty Desert!)

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Swiss Header: Inverted BrandMark + Title + Ghost Timestamp/Refresh + Text Link
            HStack(spacing: 7) {
                WidgetBrandBadge(size: 19, darkForced: entry.darkForced)
                Text(String(localized: "更新与控制台"))
                    .font(.system(size: 14, weight: .semibold))
                    .tracking(-0.25)
                    .foregroundStyle(ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                ghostRefreshButton(showTimestamp: true)
                Link(destination: CommandRoutes.installed) {
                    HStack(spacing: 2) {
                        Text(String(localized: "全部"))
                            .font(.system(size: 11.5, weight: .medium))
                        Image(systemName: "chevron.forward")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(secondary)
                    .padding(.leading, 4)
                }
            }
            .padding(.bottom, 12)

            // Always-visible 3-Column Precision Telemetry Strip
            telemetryStrip(compact: false)
                .padding(.bottom, 12)

            // Optional Live Download Strip
            if let dl = entry.snapshot.activeDownload {
                Link(destination: CommandRoutes.downloads) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            StudioDot(color: dl.paused ? inactiveDot : skyColor, size: 5.5)
                            Text(dl.name)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(ink)
                                .lineLimit(1)
                            Spacer()
                            Text(dl.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(secondary)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(WidgetStudio.ringTrack(scheme, darkForced: entry.darkForced, mode: mode))
                                Capsule()
                                    .fill(ink)
                                    .frame(width: max(4, geo.size.width * dl.fraction))
                            }
                        }
                        .frame(height: 3.5)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .studioSoftCard(scheme: scheme, darkForced: entry.darkForced, mode: mode, radius: 13)
                }
                .padding(.bottom, 10)
            }

            // Adaptive Middle Mission Area
            let visibleLimit = entry.snapshot.activeDownload == nil ? 4 : 3
            let rows = Array(entry.snapshot.updatableItems.prefix(visibleLimit))
            if !rows.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { idx, item in
                        Link(destination: item.isTestFlight ? CommandRoutes.testFlight : CommandRoutes.appDetail(id: item.appID, country: item.country)) {
                            HStack(spacing: 10) {
                                WidgetAppIcon(iconKey: item.iconKey, fallbackTitle: item.name, size: 30, isTestFlight: item.isTestFlight, darkForced: entry.darkForced)
                                VStack(alignment: .leading, spacing: 1.5) {
                                    HStack(spacing: 4) {
                                        Text(item.name)
                                            .font(.system(size: 13, weight: .medium))
                                            .tracking(-0.15)
                                            .foregroundStyle(ink)
                                            .lineLimit(1)
                                        if item.isTestFlight {
                                            WidgetTestFlightGlyph(size: 10.5, tint: secondary)
                                        }
                                    }
                                    Text(verbatim: item.oldVersion.isEmpty ? "v\(item.newVersion)" : "\(item.oldVersion) → \(item.newVersion)")
                                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                                        .foregroundStyle(secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                StudioActionPill(title: String(localized: "更新"), solid: false, darkForced: entry.darkForced)
                            }
                            .padding(.vertical, 7)
                        }
                        if idx < rows.count - 1 {
                            StudioWhisperRule(darkForced: entry.darkForced)
                                .padding(.leading, 40)
                        }
                    }
                }
            } else {
                // Crafted All-Clear Status Card + Live TestFlight Mini-Feed (Zero Blank Void!)
                VStack(alignment: .leading, spacing: 11) {
                    Link(destination: CommandRoutes.installed) {
                        HStack(spacing: 10) {
                            StudioMicroRing(
                                progress: 1.0,
                                tint: WidgetStudio.emerald,
                                size: 30,
                                lineWidth: 2.3,
                                darkForced: entry.darkForced
                            ) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(WidgetStudio.emerald)
                            }
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(entry.hasSharedData ? String(localized: "全部应用已是最新") : String(localized: "控制台已就绪"))
                                    .font(.system(size: 13, weight: .semibold))
                                    .tracking(-0.2)
                                    .foregroundStyle(ink)
                                Text(entry.snapshot.pairingReady ? String(localized: "配对就绪 · 点击检查更新") : String(localized: "点击进入本机应用检查更新"))
                                    .font(.system(size: 10.5, weight: .regular))
                                    .foregroundStyle(secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(tertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .studioSoftCard(scheme: scheme, darkForced: entry.darkForced, mode: mode, radius: 14)
                    }

                    // Show live TestFlight watches if available; otherwise clean sculpted quick-entry tiles
                    let tfPreview = Array(entry.snapshot.tfWatches.prefix(3))
                    if !tfPreview.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 5) {
                                WidgetTestFlightGlyph(size: 11.5, tint: secondary)
                                Text(String(localized: "TestFlight 监测"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(secondary)
                                Spacer()
                                Link(destination: CommandRoutes.tfInvites) {
                                    HStack(spacing: 2) {
                                        Text(String(localized: "\(entry.snapshot.tfWatches.count) 项"))
                                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        Image(systemName: "chevron.forward")
                                            .font(.system(size: 8.5, weight: .semibold))
                                    }
                                    .foregroundStyle(tertiary)
                                }
                            }
                            .padding(.bottom, 5)

                            ForEach(Array(tfPreview.enumerated()), id: \.element.id) { idx, tf in
                                let isOpen = tf.state == "open"
                                HStack(spacing: 9) {
                                    Link(destination: CommandRoutes.tfJoin(code: tf.code)) {
                                        HStack(spacing: 9) {
                                            WidgetAppIcon(
                                                iconKey: tf.iconKey ?? WidgetDataStore.safeKey("tf_\(tf.code)"),
                                                fallbackTitle: tf.name,
                                                size: 24,
                                                isTestFlight: true,
                                                darkForced: entry.darkForced
                                            )
                                            Text(tf.name)
                                                .font(.system(size: 13, weight: .medium))
                                                .tracking(-0.15)
                                                .foregroundStyle(ink)
                                                .lineLimit(1)
                                            Spacer(minLength: 4)
                                        }
                                    }

                                    if isOpen {
                                        tfJoinAction(code: tf.code) {
                                            StudioActionPill(title: String(localized: "加入"), solid: true, darkForced: entry.darkForced)
                                        }
                                    } else if tf.state == "joining" {
                                        StudioActionPill(title: String(localized: "加入中…"), solid: false, darkForced: entry.darkForced)
                                            .compatibleInvalidatableContent()
                                    } else {
                                        Link(destination: CommandRoutes.tfJoin(code: tf.code)) {
                                            HStack(spacing: 4.5) {
                                                StudioDot(
                                                    color: tf.state == "joined" ? WidgetStudio.emerald
                                                        : tf.state == "rateLimited" ? WidgetStudio.amber
                                                        : inactiveDot,
                                                    size: 4.5
                                                )
                                                tfMiniStatus(tf.state)
                                            }
                                            .compatibleInvalidatableContent()
                                        }
                                    }
                                }
                                .padding(.vertical, 6)

                                if idx < tfPreview.count - 1 {
                                    StudioWhisperRule(darkForced: entry.darkForced)
                                        .padding(.leading, 33)
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            quickLaunchTile(
                                title: String(localized: "本机应用"),
                                subtitle: String(localized: "检查版本更新"),
                                symbol: "square.grid.2x2",
                                isTestFlight: false,
                                destination: CommandRoutes.installed
                            )
                            quickLaunchTile(
                                title: "TestFlight",
                                subtitle: String(localized: "空位与版本监测"),
                                symbol: nil,
                                isTestFlight: true,
                                destination: CommandRoutes.testFlight
                            )
                        }
                    }
                }
            }

            Spacer(minLength: 8)

            // Floating Borderless Command Dock
            HStack(spacing: 7) {
                Link(destination: CommandRoutes.searchFocus) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(secondary)
                        Text(String(localized: "搜索应用或粘贴链接"))
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(secondary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 32)
                    .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode, isInput: true)
                }

                Link(destination: CommandRoutes.clipboard) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ink)
                        .frame(width: 32, height: 32)
                        .studioSoftCircle(scheme: scheme, darkForced: entry.darkForced, mode: mode)
                }

                loopbackAction {
                    HStack(spacing: 4.5) {
                        StudioDot(
                            color: entry.loopbackReachable ? WidgetStudio.emerald : inactiveDot,
                            size: 5
                        )
                        Text(entry.effectiveLoopbackConnected ? String(localized: "回环开") : String(localized: "回环"))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(entry.effectiveLoopbackConnected ? solidInk : ink)
                    .padding(.horizontal, 11)
                    .frame(height: 32)
                    .background {
                        if entry.effectiveLoopbackConnected {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.solidFill(scheme, darkForced: entry.darkForced, mode: mode))
                        } else {
                            Capsule(style: .continuous)
                                .fill(WidgetStudio.controlFill(scheme, darkForced: entry.darkForced, mode: mode))
                                .overlay(
                                    Capsule(style: .continuous)
                                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: entry.darkForced, mode: mode), lineWidth: 0.5)
                                )
                        }
                    }
                }
            }
        }
        .widgetURL(CommandRoutes.installed)
    }

    // MARK: - Shared Strict 3-Column Swiss Grid Telemetry Strip

    private func telemetryStrip(compact: Bool) -> some View {
        let valueSlotHeight: CGFloat = compact ? 26 : 28
        return HStack(alignment: .bottom, spacing: 0) {
            Link(destination: CommandRoutes.installed) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "待更新"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(entry.updatableCount)")
                            .font(.system(size: compact ? 23 : 25, weight: .semibold))
                            .tracking(-0.9)
                            .monospacedDigit()
                            .foregroundStyle(ink)
                            .widgetNumericTransition()
                        if entry.updatableCount > 0 {
                            StudioDot(color: WidgetStudio.emerald, size: 5.5)
                        }
                    }
                    .frame(height: valueSlotHeight, alignment: .bottomLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }

            StudioWhisperRule(vertical: true, darkForced: entry.darkForced)
                .frame(height: compact ? 32 : 34)

            Link(destination: CommandRoutes.downloads) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.snapshot.activeDownload != nil
                         ? (entry.snapshot.activeDownload?.paused == true ? String(localized: "已暂停") : String(localized: "下载中"))
                         : String(localized: "本地包"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                    Group {
                        if let dl = entry.snapshot.activeDownload {
                            Text(dl.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.system(size: compact ? 23 : 25, weight: .semibold))
                                .tracking(-0.9)
                                .monospacedDigit()
                                .foregroundStyle(ink)
                                .widgetNumericTransition()
                        } else {
                            HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                                Text("\(entry.snapshot.completedPackageCount)")
                                    .font(.system(size: compact ? 23 : 25, weight: .semibold))
                                    .tracking(-0.9)
                                    .monospacedDigit()
                                    .foregroundStyle(ink)
                                    .widgetNumericTransition()
                                Text(verbatim: "IPA")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(tertiary)
                            }
                        }
                    }
                    .frame(height: valueSlotHeight, alignment: .bottomLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 11)
            }

            StudioWhisperRule(vertical: true, darkForced: entry.darkForced)
                .frame(height: compact ? 32 : 34)

            loopbackAction {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "10.7.0.1")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(secondary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        StudioDot(
                            color: entry.loopbackReachable
                                ? WidgetStudio.emerald
                                : (entry.snapshot.isCellularOnly ? WidgetStudio.amber : inactiveDot),
                            size: 6
                        )
                        Text(entry.effectiveLoopbackConnected ? String(localized: "已连接")
                             : entry.snapshot.loopbackExternal ? String(localized: "外部")
                             : String(localized: "未开启"))
                            .font(.system(size: 14.5, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(ink)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(height: valueSlotHeight, alignment: .bottomLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 11)
            }
        }
    }

    @ViewBuilder
    private func tfJoinAction<Content: View>(code: String, @ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 17.0, *), entry.directTFJoinReady {
            Button(intent: JoinTestFlightSlotIntent(code: code)) {
                content()
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
        } else {
            Link(destination: CommandRoutes.tfJoin(code: code)) {
                content()
            }
        }
    }

    @ViewBuilder
    private func tfMiniStatus(_ state: String) -> some View {
        switch state {
        case "open":
            StudioActionPill(title: String(localized: "加入"), solid: true, darkForced: entry.darkForced)
        case "joining":
            StudioActionPill(title: String(localized: "加入中…"), solid: false, darkForced: entry.darkForced)
        case "joined":
            Text(String(localized: "已加入"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetStudio.emerald)
        case "rateLimited":
            Text(String(localized: "限流"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetStudio.amber)
        case "full":
            Text(String(localized: "已满"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(secondary)
        default:
            Text(String(localized: "待检测"))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(tertiary)
        }
    }

    private func quickLaunchTile(
        title: String,
        subtitle: String,
        symbol: String?,
        isTestFlight: Bool,
        destination: URL
    ) -> some View {
        Link(destination: destination) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    if isTestFlight {
                        WidgetTestFlightGlyph(size: 15, tint: ink)
                    } else if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ink)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.forward")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tertiary)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(secondary)
                    .lineLimit(1)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioSoftCard(scheme: scheme, darkForced: entry.darkForced, mode: mode, radius: 14)
        }
    }

    // MARK: - Lock Screen Accessories

    private var lockCircularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            switch entry.circularModeRaw {
            case "search":
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 19, weight: .medium))
            case "loopback":
                VStack(spacing: 1) {
                    Image(systemName: entry.loopbackReachable ? "network" : "network.slash")
                        .font(.system(size: 16, weight: .medium))
                    Text(entry.loopbackReachable ? "ON" : "OFF")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                }
            default:
                if let dl = entry.snapshot.activeDownload {
                    Gauge(value: dl.fraction) {
                        Image(systemName: "arrow.down").font(.system(size: 10, weight: .semibold))
                    } currentValueLabel: {
                        Text(dl.fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .gaugeStyle(.accessoryCircular)
                } else {
                    VStack(spacing: 1) {
                        Image(systemName: "arrow.down.app").font(.system(size: 11, weight: .medium))
                        Text("\(entry.updatableCount)")
                            .font(.system(size: 18, weight: .semibold))
                            .monospacedDigit()
                            .widgetNumericTransition()
                    }
                }
            }
        }
        .widgetURL(entry.circularModeRaw == "loopback" ? CommandRoutes.toggleLoopback : entry.circularModeRaw == "search" ? CommandRoutes.searchFocus : CommandRoutes.installed)
    }

    private var lockRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.app").font(.system(size: 10.5, weight: .semibold))
                Text(verbatim: "iPadn").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                if entry.loopbackReachable {
                    Text(verbatim: "10.7.0.1")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .opacity(0.75)
                }
            }
            if let dl = entry.snapshot.activeDownload {
                Text(dl.name).font(.system(size: 12, weight: .medium)).lineLimit(1).privacySensitive()
                ProgressView(value: dl.fraction).progressViewStyle(.linear)
            } else if !entry.snapshot.updatableItems.isEmpty {
                ForEach(entry.snapshot.updatableItems.prefix(2)) { item in
                    HStack(spacing: 4) {
                        Text(item.name).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Spacer(minLength: 2)
                        Text(verbatim: item.newVersion)
                            .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                            .opacity(0.8)
                    }
                    .privacySensitive()
                }
            } else {
                Text(entry.loopbackReachable ? String(localized: "回环已连接 · 均为最新") : String(localized: "应用均为最新版本"))
                    .font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                Text(String(localized: "本地 \(entry.snapshot.completedPackageCount) 个安装包"))
                    .font(.system(size: 10.5, design: .monospaced)).opacity(0.75).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.snapshot.activeDownload != nil ? CommandRoutes.downloads : CommandRoutes.installed)
    }

    private var lockInlineView: some View {
        Group {
            if let dl = entry.snapshot.activeDownload {
                Label(String(localized: "iPadn · 下载中 \(Int((dl.fraction * 100).rounded()))%"), systemImage: "arrow.down.circle")
            } else if entry.updatableCount > 0 {
                Label(String(localized: "iPadn · \(entry.updatableCount) 个应用可更新"), systemImage: "arrow.triangle.2.circlepath")
            } else if entry.loopbackReachable {
                Label(String(localized: "iPadn · 回环已连接"), systemImage: "network")
            } else {
                Label(String(localized: "iPadn · 已是最新"), systemImage: "arrow.down.app")
            }
        }
        .widgetURL(entry.updatableCount > 0 ? CommandRoutes.installed : CommandRoutes.searchFocus)
    }

    // MARK: - Controls

    @ViewBuilder
    private func softCapsuleLink(title: String, symbol: String?, isTestFlight: Bool = false, destination: URL) -> some View {
        Link(destination: destination) {
            HStack(spacing: 4.5) {
                if isTestFlight {
                    WidgetTestFlightGlyph(size: 11, tint: ink)
                } else if let symbol {
                    Image(systemName: symbol).font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(ink)
            .frame(maxWidth: .infinity)
            .frame(height: 29)
            .studioSoftCapsule(scheme: scheme, darkForced: entry.darkForced, mode: mode)
        }
    }

    @ViewBuilder
    private func loopbackAction<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 17.0, *), entry.directLoopbackAvailable {
            Button(intent: ToggleWidgetLoopbackIntent()) {
                content()
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
        } else {
            Link(destination: CommandRoutes.toggleLoopback) {
                content()
            }
        }
    }

    /// Dieter Rams borderless ghost refresh glyph with generous tap target.
    @ViewBuilder
    private func ghostRefreshButton(showTimestamp: Bool) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: RefreshCommandCenterIntent()) {
                HStack(spacing: 4) {
                    if showTimestamp {
                        Text(WidgetTimeText.shortRelative(since: entry.lastRefreshedAt))
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(tertiary)
                    }
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(secondary)
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .compatibleInvalidatableContent()
            .accessibilityLabel(String(localized: "刷新"))
        } else {
            EmptyView()
        }
    }
}
