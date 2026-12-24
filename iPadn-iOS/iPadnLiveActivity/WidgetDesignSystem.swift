import SwiftUI
import UIKit
import WidgetKit

// MARK: - Swiss Instrument & Borderless Studio Token System
//
// Micro-craft principles:
// 1. Tonal porcelain (#FFFFFF → #F7F7FA) / lifted obsidian (#17171B → #0A0A0D) canvas.
// 2. ZERO black/gray wireframe borders. Controls use cool-titanium pearl fills in Light
//    and smoked glass + subtle top-lit specular gradient sheen in Dark.
// 3. Inverted-contrast FlatBrandMark (black on Light, white on Dark) matching the main app.
// 4. Dieter Rams ghost header utility glyphs (timestamp + crisp borderless ↻).
// 5. Precision micro-ring dials, tabular tight-tracked numerals, and 0.33pt inset rules.

enum WidgetStudio {
    // MARK: Canvas Surface
    @ViewBuilder
    static func canvas(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> some View {
        if mode != .fullColor {
            Color.clear
        } else if darkForced || scheme == .dark {
            LinearGradient(
                colors: [
                    Color(red: 0.024, green: 0.024, blue: 0.031), // #060608 true OLED obsidian
                    Color.black,                                  // #000000 deep pure black
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            LinearGradient(
                colors: [
                    Color(red: 1.000, green: 1.000, blue: 1.000), // #FFFFFF porcelain
                    Color(red: 0.969, green: 0.971, blue: 0.980), // #F7F8FA subtle cool falloff
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    // MARK: Typography Ink
    static func ink(_ scheme: ColorScheme, darkForced: Bool) -> Color {
        if darkForced || scheme == .dark {
            return Color(red: 0.965, green: 0.965, blue: 0.975) // #F6F6F9
        }
        return Color(red: 0.047, green: 0.047, blue: 0.059) // #0C0C0F
    }

    static func secondaryInk(_ scheme: ColorScheme, darkForced: Bool) -> Color {
        if darkForced || scheme == .dark {
            return Color(red: 0.600, green: 0.604, blue: 0.647) // #999AA5
        }
        return Color(red: 0.427, green: 0.435, blue: 0.475) // #6D6F79
    }

    static func tertiaryInk(_ scheme: ColorScheme, darkForced: Bool) -> Color {
        if darkForced || scheme == .dark {
            return Color(red: 0.392, green: 0.396, blue: 0.439) // #646570
        }
        return Color(red: 0.616, green: 0.624, blue: 0.663) // #9D9FA9
    }

    // MARK: Cool-Titanium & Smoked-Glass Control Surfaces
    static func controlFill(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.12) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.115) }
        return Color(red: 0.945, green: 0.949, blue: 0.961) // #F1F2F5 cool titanium pearl
    }

    static func inputFill(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.09) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.088) }
        return Color(red: 0.953, green: 0.957, blue: 0.969) // #F3F4F7 airy pearl input
    }

    static func softCardFill(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.08) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.068) }
        return Color(red: 0.961, green: 0.965, blue: 0.976) // #F5F6F9 whisper card
    }

    static func solidFill(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.22) }
        if darkForced || scheme == .dark { return Color(red: 0.961, green: 0.961, blue: 0.973) } // #F5F5F8
        return Color(red: 0.067, green: 0.071, blue: 0.086) // #111216 obsidian ink
    }

    static func solidInk(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return .primary }
        if darkForced || scheme == .dark { return Color(red: 0.047, green: 0.047, blue: 0.059) }
        return Color.white
    }

    /// Subtle dark-mode top-lit glass specular highlight (never a black wireframe border!).
    static func darkSpecularSheen(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> LinearGradient {
        let isDark = mode == .fullColor && (darkForced || scheme == .dark)
        if isDark {
            return LinearGradient(
                colors: [Color.white.opacity(0.14), Color.white.opacity(0.02)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(colors: [.clear, .clear], startPoint: .top, endPoint: .bottom)
    }

    // MARK: Whisper Optical Rules (0.33pt = 1 physical pixel on 3x display)
    static func whisperRule(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.12) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.09) }
        return Color.black.opacity(0.06)
    }

    static func iconKeyline(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.14) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.10) }
        return Color.black.opacity(0.05)
    }

    // MARK: Signal Colors (Dots, Micro-Rings & Pulse Bars Only)
    static let emerald = Color(red: 0.063, green: 0.725, blue: 0.506) // #10B981
    static let amber   = Color(red: 0.961, green: 0.620, blue: 0.043) // #F59E0B

    static func sky(_ scheme: ColorScheme, darkForced: Bool) -> Color {
        if darkForced || scheme == .dark {
            return Color(red: 0.220, green: 0.741, blue: 0.973) // #38BDF8
        }
        return Color(red: 0.055, green: 0.647, blue: 0.914) // #0EA5E9
    }

    static func ringTrack(_ scheme: ColorScheme, darkForced: Bool, mode: WidgetRenderingMode) -> Color {
        if mode != .fullColor { return Color.primary.opacity(0.16) }
        if darkForced || scheme == .dark { return Color.white.opacity(0.14) }
        return Color.black.opacity(0.075)
    }

    static func inactiveDot(_ scheme: ColorScheme, darkForced: Bool) -> Color {
        if darkForced || scheme == .dark { return Color.white.opacity(0.28) }
        return Color.black.opacity(0.20)
    }
}

enum WidgetMetrics {
    static let outerPadding: CGFloat = 15
    static let iconCornerRatio: CGFloat = 0.2237
    static let whisper: CGFloat = 0.33
}

// MARK: - Exact TestFlight Propeller Vector (Mirrored from DesignSystem.swift)

struct WidgetTestFlightBadgeShape: Shape {
    private struct UnitBladeArc {
        let p0: CGPoint
        let c1: CGPoint
        let c2: CGPoint
        let tip: CGPoint
        let hubAngle: CGFloat
    }

    private static let hubR: CGFloat = 0.17
    private static let unitBlade: UnitBladeArc = {
        let baseW: CGFloat = 0.11
        let midW: CGFloat = 0.21
        let tipR: CGFloat = 0.96
        let midR: CGFloat = 0.64
        let p0 = CGPoint(x: -baseW, y: 0)
        let p1 = CGPoint(x: -midW, y: -midR * 0.62)
        let p2 = CGPoint(x: -midW * 0.85, y: -tipR * 0.96)
        let p3 = CGPoint(x: 0, y: -tipR)

        func eval(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            let u2 = u * u, t2 = t * t
            return CGPoint(
                x: u2 * u * p0.x + 3 * u2 * t * p1.x + 3 * u * t2 * p2.x + t2 * t * p3.x,
                y: u2 * u * p0.y + 3 * u2 * t * p1.y + 3 * u * t2 * p2.y + t2 * t * p3.y
            )
        }

        var lo: CGFloat = 0
        var hi: CGFloat = 1
        let targetSq = hubR * hubR
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let pt = eval(mid)
            if pt.x * pt.x + pt.y * pt.y < targetSq { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) * 0.5
        func lerp(_ a: CGPoint, _ b: CGPoint, _ s: CGFloat) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * s, y: a.y + (b.y - a.y) * s)
        }
        let q0 = lerp(p0, p1, t)
        let q1 = lerp(p1, p2, t)
        let q2 = lerp(p2, p3, t)
        let r0 = lerp(q0, q1, t)
        let r1 = lerp(q1, q2, t)
        let s0 = lerp(r0, r1, t)
        let angle = atan2(abs(s0.x), -s0.y)
        return UnitBladeArc(p0: s0, c1: r1, c2: q2, tip: p3, hubAngle: angle)
    }()

    func path(in rect: CGRect) -> Path {
        var path = RoundedRectangle(cornerRadius: min(rect.width, rect.height) * 0.24, style: .continuous)
            .path(in: rect)

        let inset = min(rect.width, rect.height) * 0.16
        let inner = rect.insetBy(dx: inset, dy: inset)
        let cx = inner.midX
        let cy = inner.midY
        let r = min(inner.width, inner.height) * 0.5
        guard r > 0 else { return path }

        let b = Self.unitBlade
        let hubRadius = Self.hubR * r
        let angles: [CGFloat] = [-.pi / 2, .pi / 6, 5 * .pi / 6]

        func localPoint(_ pt: CGPoint, bladeAngle: CGFloat) -> CGPoint {
            let theta = bladeAngle + .pi / 2
            let cosT = cos(theta), sinT = sin(theta)
            let sx = pt.x * r, sy = pt.y * r
            return CGPoint(x: cx + sx * cosT - sy * sinT, y: cy + sx * sinT + sy * cosT)
        }
        func mirrorX(_ pt: CGPoint) -> CGPoint { CGPoint(x: -pt.x, y: pt.y) }

        var union = Path()
        for idx in 0..<angles.count {
            let angle = angles[idx]
            let start = localPoint(b.p0, bladeAngle: angle)
            if idx == 0 { union.move(to: start) }
            union.addCurve(
                to: localPoint(b.tip, bladeAngle: angle),
                control1: localPoint(b.c1, bladeAngle: angle),
                control2: localPoint(b.c2, bladeAngle: angle)
            )
            union.addCurve(
                to: localPoint(mirrorX(b.p0), bladeAngle: angle),
                control1: localPoint(mirrorX(b.c2), bladeAngle: angle),
                control2: localPoint(mirrorX(b.c1), bladeAngle: angle)
            )
            let nextAngle = angles[(idx + 1) % angles.count]
            let arcStart = Angle(radians: Double(angle + b.hubAngle))
            let arcEnd = Angle(radians: Double(nextAngle - b.hubAngle))
            union.addArc(center: CGPoint(x: cx, y: cy), radius: hubRadius,
                         startAngle: arcStart, endAngle: arcEnd, clockwise: false)
        }
        union.closeSubpath()
        path.addPath(union)
        return path
    }
}

struct WidgetTestFlightGlyph: View {
    var size: CGFloat = 14
    var tint: Color = .primary

    var body: some View {
        WidgetTestFlightBadgeShape()
            .fill(tint, style: FillStyle(eoFill: true))
            .frame(width: size, height: size)
            .widgetAccentable()
            .accessibilityLabel("TestFlight")
    }
}

// MARK: - Inverted-Contrast Flat Brand Mark & App Icon

struct WidgetBrandBadge: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    var size: CGFloat = 18
    var darkForced: Bool = false

    private var isDarkCanvas: Bool {
        darkForced || scheme == .dark
    }

    var body: some View {
        let radius = size * WidgetMetrics.iconCornerRatio
        let brandImage = isDarkCanvas ? (AppMark.lightImage ?? AppMark.image) : AppMark.image
        ZStack {
            if mode == .fullColor, let img = brandImage {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(WidgetStudio.controlFill(scheme, darkForced: darkForced, mode: mode))
                Image(systemName: "arrow.down.app")
                    .font(.system(size: size * 0.56, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(WidgetStudio.iconKeyline(scheme, darkForced: darkForced, mode: mode), lineWidth: WidgetMetrics.whisper)
        )
        .widgetAccentable()
        .accessibilityHidden(true)
    }
}

struct WidgetAppIcon: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    let iconKey: String?
    let fallbackTitle: String
    var size: CGFloat = 28
    var isTestFlight: Bool = false
    var darkForced: Bool = false

    var body: some View {
        let radius = size * WidgetMetrics.iconCornerRatio
        let loaded = WidgetDataStore.loadIcon(key: iconKey)
        Group {
            if let img = loaded {
                accentedImage(img)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(WidgetStudio.controlFill(scheme, darkForced: darkForced, mode: mode))
                    if isTestFlight {
                        WidgetTestFlightGlyph(size: size * 0.50, tint: WidgetStudio.ink(scheme, darkForced: darkForced))
                    } else {
                        Text(String(fallbackTitle.prefix(1)).uppercased())
                            .font(.system(size: size * 0.42, weight: .semibold))
                            .foregroundStyle(WidgetStudio.ink(scheme, darkForced: darkForced))
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(WidgetStudio.iconKeyline(scheme, darkForced: darkForced, mode: mode), lineWidth: WidgetMetrics.whisper)
        )
    }

    @ViewBuilder
    private func accentedImage(_ img: UIImage) -> some View {
        if #available(iOS 18.0, *), mode != .fullColor {
            Image(uiImage: img)
                .resizable()
                .widgetAccentedRenderingMode(.accentedDesaturated)
                .aspectRatio(contentMode: .fill)
        } else {
            Image(uiImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
        }
    }
}

// MARK: - Precision Instrument Primitives

/// Crisp pure signal dot — zero outer box.
struct StudioDot: View {
    let color: Color
    var size: CGFloat = 5.5

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .widgetAccentable()
    }
}

/// Crisp precision vector Sparkline for price history (zero Charts framework overhead, iOS 16-27 safe).
struct StudioSparkline: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let values: [Double]
    let tint: Color
    var targetValue: Double? = nil
    var lineWidth: CGFloat = 1.8
    var showEndDot: Bool = true
    var showFill: Bool = true
    var darkForced: Bool = false

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let points = normalizedPoints(width: w, height: h)
            ZStack {
                if let targetY = targetLineY(height: h) {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: targetY))
                        p.addLine(to: CGPoint(x: w, y: targetY))
                    }
                    .stroke(
                        WidgetStudio.whisperRule(scheme, darkForced: darkForced, mode: mode).opacity(1.6),
                        style: StrokeStyle(lineWidth: 0.75, dash: [2.5, 2.5])
                    )
                }

                if showFill, points.count >= 2 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: h))
                        for pt in points { p.addLine(to: pt) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: h))
                        p.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(mode == .fullColor ? 0.22 : 0.14), tint.opacity(0.0)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }

                if points.count >= 2 {
                    Path { p in
                        p.move(to: points[0])
                        for pt in points.dropFirst() {
                            p.addLine(to: pt)
                        }
                    }
                    .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                    .widgetAccentable()
                }

                if showEndDot, let last = points.last {
                    Circle()
                        .fill(tint)
                        .frame(width: lineWidth * 2.7, height: lineWidth * 2.7)
                        .position(last)
                        .widgetAccentable()
                }
            }
        }
    }

    private func valueBounds() -> (lo: Double, hi: Double) {
        var all = values
        if let t = targetValue { all.append(t) }
        guard let mn = all.min(), let mx = all.max() else { return (0, 1) }
        if abs(mx - mn) < 0.001 {
            return (max(0, mn - 1), mx + 1)
        }
        return (mn, mx)
    }

    private func normalizedPoints(width: CGFloat, height: CGFloat) -> [CGPoint] {
        guard width > 2, height > 2 else { return [] }
        let series: [Double] = {
            if values.isEmpty { return [1, 1] }
            if values.count == 1 { return [values[0], values[0]] }
            return values
        }()
        let bounds = valueBounds()
        let span = max(0.001, bounds.hi - bounds.lo)
        let padY: CGFloat = showEndDot ? max(3, lineWidth * 1.8) : lineWidth
        let padX: CGFloat = showEndDot ? max(2.5, lineWidth * 1.5) : 1
        let drawW = max(1, width - padX * 2)
        let drawH = max(1, height - padY * 2)
        let step = drawW / CGFloat(max(1, series.count - 1))
        return series.enumerated().map { idx, val in
            let x = padX + CGFloat(idx) * step
            let norm = CGFloat((val - bounds.lo) / span)
            let y = padY + (1 - norm) * drawH
            return CGPoint(x: x, y: y)
        }
    }

    private func targetLineY(height: CGFloat) -> CGFloat? {
        guard let targetValue, !values.isEmpty, height > 8 else { return nil }
        let bounds = valueBounds()
        let span = max(0.001, bounds.hi - bounds.lo)
        let padY: CGFloat = showEndDot ? max(3, lineWidth * 1.8) : lineWidth
        let drawH = max(1, height - padY * 2)
        let norm = CGFloat((targetValue - bounds.lo) / span)
        return padY + (1 - norm) * drawH
    }
}

/// Sculpted Braun/Dieter Rams circular micro-ring gauge (34–40pt).
struct StudioMicroRing<Center: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let progress: Double
    let tint: Color
    var size: CGFloat = 36
    var lineWidth: CGFloat = 2.8
    var darkForced: Bool = false
    @ViewBuilder let center: () -> Center

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        ZStack {
            Circle()
                .stroke(
                    WidgetStudio.ringTrack(scheme, darkForced: darkForced, mode: mode),
                    style: StrokeStyle(lineWidth: lineWidth)
                )
            if clamped > 0.005 {
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
            }
            center()
        }
        .frame(width: size, height: size)
    }
}

/// Whisper-thin 0.33pt optical rule (inset list divider or subtle column hairline).
struct StudioWhisperRule: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    var vertical: Bool = false
    var darkForced: Bool = false

    var body: some View {
        let color = WidgetStudio.whisperRule(scheme, darkForced: darkForced, mode: mode)
        if vertical {
            Rectangle().fill(color).frame(width: WidgetMetrics.whisper)
        } else {
            Rectangle().fill(color).frame(height: WidgetMetrics.whisper)
        }
    }
}

/// Borderless cool-titanium capsule action or solid high-contrast CTA.
struct StudioActionPill: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    let title: String
    var solid: Bool = false
    var darkForced: Bool = false

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .tracking(-0.1)
            .lineLimit(1)
            .foregroundStyle(
                solid
                    ? WidgetStudio.solidInk(scheme, darkForced: darkForced, mode: mode)
                    : WidgetStudio.ink(scheme, darkForced: darkForced)
            )
            .padding(.horizontal, 10)
            .frame(height: 23)
            .background {
                if solid {
                    Capsule(style: .continuous)
                        .fill(WidgetStudio.solidFill(scheme, darkForced: darkForced, mode: mode))
                } else {
                    Capsule(style: .continuous)
                        .fill(WidgetStudio.controlFill(scheme, darkForced: darkForced, mode: mode))
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: darkForced, mode: mode), lineWidth: 0.5)
                        )
                }
            }
    }
}

// MARK: - Relative Time Formatter

enum WidgetTimeText {
    static func shortRelative(since date: Date?) -> String {
        guard let date else { return String(localized: "未检测") }
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return String(localized: "刚刚") }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "\(minutes) 分钟前") }
        let hours = minutes / 60
        if hours < 24 { return String(localized: "\(hours) 小时前") }
        let days = hours / 24
        return String(localized: "\(days) 天前")
    }
}

// MARK: - Container & Borderless Surface Modifiers

extension WidgetConfiguration {
    func compatibleContentMarginsDisabled() -> some WidgetConfiguration {
        if #available(iOS 17.0, *) {
            return contentMarginsDisabled()
        } else {
            return self
        }
    }
}

extension View {
    @ViewBuilder
    func widgetStudioCanvas<BG: View>(padded: Bool = true, @ViewBuilder background: () -> BG) -> some View {
        if #available(iOS 17.0, *) {
            self
                .padding(padded ? WidgetMetrics.outerPadding : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .containerBackground(for: .widget) { background() }
        } else {
            self
                .padding(padded ? WidgetMetrics.outerPadding : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { background() }
        }
    }

    @ViewBuilder
    func studioSoftCapsule(
        scheme: ColorScheme,
        darkForced: Bool,
        mode: WidgetRenderingMode,
        isInput: Bool = false
    ) -> some View {
        self.background(
            Capsule(style: .continuous)
                .fill(
                    isInput
                        ? WidgetStudio.inputFill(scheme, darkForced: darkForced, mode: mode)
                        : WidgetStudio.controlFill(scheme, darkForced: darkForced, mode: mode)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: darkForced, mode: mode), lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    func studioSolidCapsule(
        scheme: ColorScheme,
        darkForced: Bool,
        mode: WidgetRenderingMode
    ) -> some View {
        self.background(
            Capsule(style: .continuous)
                .fill(WidgetStudio.solidFill(scheme, darkForced: darkForced, mode: mode))
        )
    }

    @ViewBuilder
    func studioSoftCircle(
        scheme: ColorScheme,
        darkForced: Bool,
        mode: WidgetRenderingMode
    ) -> some View {
        self.background(
            Circle()
                .fill(WidgetStudio.controlFill(scheme, darkForced: darkForced, mode: mode))
                .overlay(
                    Circle()
                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: darkForced, mode: mode), lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    func studioSoftCard(
        scheme: ColorScheme,
        darkForced: Bool,
        mode: WidgetRenderingMode,
        radius: CGFloat = 14
    ) -> some View {
        self.background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(WidgetStudio.softCardFill(scheme, darkForced: darkForced, mode: mode))
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(WidgetStudio.darkSpecularSheen(scheme, darkForced: darkForced, mode: mode), lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    func widgetNumericTransition() -> some View {
        if #available(iOS 16.0, *) {
            self.contentTransition(.numericText())
        } else {
            self
        }
    }

    @ViewBuilder
    func compatibleInvalidatableContent() -> some View {
        if #available(iOS 17.0, *) {
            self.invalidatableContent()
        } else {
            self
        }
    }
}
