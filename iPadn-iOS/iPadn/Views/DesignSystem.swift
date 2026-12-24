import SwiftUI
import UIKit
import QuartzCore

// Visual language modeled on the App Store with the iPadn monochrome accent:
// grouped backgrounds, capsule action buttons, ring progress, large titles.
enum UX {
    enum Radius {
        static var card: CGFloat {
            if #available(iOS 26, *) { return 26 }
            return 10
        }
        static let control: CGFloat = 14
        static let inset: CGFloat = 12
        static let hud: CGFloat = 20
        static let skeleton: CGFloat = 4
    }

    enum Semantic {
        static let positiveText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemGreen
                : UIColor(red: 0.078, green: 0.478, blue: 0.212, alpha: 1)
        })
        static let warningText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemOrange
                : UIColor(red: 0.722, green: 0.353, blue: 0.0, alpha: 1)
        })
        static let dangerText = Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? .systemRed
                : UIColor(red: 0.765, green: 0.133, blue: 0.122, alpha: 1)
        })

        static func badgeText(for tint: Color) -> Color {
            if tint == .green { return positiveText }
            if tint == .orange { return warningText }
            if tint == .red { return dangerText }
            return tint
        }
    }

    enum Motion {
        /// Crisp tactile spring for press highlights, chevron rotations and toggle feedback.
        static func interactive(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)
        }
        /// Smooth layout spring for expand/collapse, selection bars and card reveals.
        static func layout(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88)
        }
        /// Subtle crossfade for toolbar principal icon and status swaps.
        static func gentle(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .easeInOut(duration: 0.18)
        }
        /// Restrained pop-in spring for blocking HUDs and floating surfaces.
        static func hud(_ reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)
        }
    }

    static var toolbarMoreSymbol: String {
        if #available(iOS 26, *) { return "ellipsis" }
        return "ellipsis.circle"
    }

    static func motion(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.9)
    }
    static let tint = Color.accentColor
    static let buttonTint = Color.accentColor
    static let onAccent = Color(uiColor: .systemBackground)
    /// The monochrome accent is near-white in dark mode, which would make an "on" switch
    /// track blend into its white thumb; switch to system green there.
    static let switchTint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemGreen : (UIColor(named: "AccentColor") ?? .label)
    })
    static let iconCorner: CGFloat = 0.2237
    @MainActor private static let selectionGenerator = UISelectionFeedbackGenerator()
    @MainActor private static let lightImpactGenerator = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let softImpactGenerator = UIImpactFeedbackGenerator(style: .soft)
    @MainActor private static let notificationGenerator = UINotificationFeedbackGenerator()
    @MainActor static func prepare() {
        selectionGenerator.prepare()
        lightImpactGenerator.prepare()
    }
    @MainActor static func feedback() {
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }
    @MainActor static func tapLight() {
        lightImpactGenerator.impactOccurred(intensity: 0.72)
        lightImpactGenerator.prepare()
    }
    @MainActor static func tapSoft() {
        softImpactGenerator.impactOccurred(intensity: 0.6)
        softImpactGenerator.prepare()
    }
    @MainActor static func success() {
        notificationGenerator.notificationOccurred(.success)
        notificationGenerator.prepare()
    }
    @MainActor static func warning() {
        notificationGenerator.notificationOccurred(.warning)
        notificationGenerator.prepare()
    }
    @MainActor static func error() {
        notificationGenerator.notificationOccurred(.error)
        notificationGenerator.prepare()
    }
    @MainActor static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Opens Apple's `resetAndRedirect` App Store URL (`itms-apps://`) to refresh the local
/// App Store / `appstored` storefront view cache without changing the Apple ID country
/// or cancelling active subscriptions. Note: this only refreshes client-side storefront cache
/// and cannot bypass Apple's server-side account-country territory checks on TestFlight.
enum SystemStorefrontSwitcher {
    struct Option: Identifiable {
        let code: String
        let storefrontID: String
        let titleKey: LocalizedStringKey
        var id: String { code }
        var url: URL? {
            let cc = code.lowercased()
            return URL(string: "itms-apps://itunes.apple.com/WebObjects/MZStore.woa/wa/resetAndRedirect?dsf=\(storefrontID)&mt=8&url=/WebObjects/MZStore.woa/wa/viewSoftware?mt=8&id=1108187390&cc=\(cc)&urlDesc=")
        }
    }

    static let presets: [Option] = [
        Option(code: "US", storefrontID: "143441", titleKey: "美区（US）"),
        Option(code: "HK", storefrontID: "143463", titleKey: "港区（HK）"),
        Option(code: "JP", storefrontID: "143462", titleKey: "日区（JP）"),
        Option(code: "TW", storefrontID: "143470", titleKey: "台区（TW）"),
        Option(code: "CN", storefrontID: "143465", titleKey: "切回国区（CN）")
    ]
}

/// Full-width primary action (App Store sign-in "继续" style).
struct PrimaryButtonStyle: ButtonStyle {
    var isLoading = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !isLoading
        let baseColor = configuration.role == .destructive ? Color.red : UX.buttonTint
        let bgOpacity: Double = isLoading ? 0.82 : (pressed ? 0.8 : 1)
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(configuration.role == .destructive ? Color.white : UX.onAccent)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .background(baseColor.opacity(bgOpacity),
                        in: RoundedRectangle(cornerRadius: UX.Radius.control, style: .continuous))
            .opacity(isLoading ? 1 : (enabled ? 1 : 0.35))
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: pressed)
            .hoverEffect(.lift)
            .compatibleOnChange(of: pressed) { down in if down { UX.prepare() } }
            .allowsHitTesting(!isLoading)
    }
}
typealias MonochromeButtonStyle = PrimaryButtonStyle

/// Crisp tactile press feedback (`0.97` spring scale + light dim) for capsule filter pills and menus.
struct TactilePillButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.80 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: configuration.isPressed)
            .hoverEffect(.highlight)
            .compatibleOnChange(of: configuration.isPressed) { down in if down { UX.prepare() } }
    }
}

/// Subtle full-row press highlight for interactive rows inside `CardSection`.
struct CardRowButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color.primary.opacity(configuration.isPressed ? 0.06 : 0))
            .animation(UX.Motion.interactive(reduceMotion), value: configuration.isPressed)
            .hoverEffect(.highlight)
            .compatibleOnChange(of: configuration.isPressed) { down in if down { UX.prepare() } }
    }
}

/// RTL-safe disclosure indicator with fixed horizontal footprint and smooth optional rotation.
struct DisclosureChevron: View {
    var rotated = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 12, alignment: .center)
            .rotationEffect(.degrees(rotated ? 90 : 0))
            .animation(UX.Motion.interactive(reduceMotion), value: rotated)
            .accessibilityHidden(true)
    }
}

/// Unified blocking progress HUD with continuous corners, dark/light hairline border,
/// tap-through prevention, and subtle spring entrance.
struct BlockingHUD: View {
    var title: LocalizedStringKey? = nil
    var cancelTitle: LocalizedStringKey = "取消"
    var onCancel: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.10)
                .ignoresSafeArea()
                .contentShape(Rectangle())
            VStack(spacing: 12) {
                if let title {
                    ProgressView(title)
                } else {
                    ProgressView()
                }
                if let onCancel {
                    Button(cancelTitle, action: onCancel)
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 32)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(
                Color(.secondarySystemGroupedBackground).opacity(0.96),
                in: RoundedRectangle(cornerRadius: UX.Radius.hud, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: UX.Radius.hud, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
            .scaleEffect(appeared || reduceMotion ? 1 : 0.96)
            .opacity(appeared || reduceMotion ? 1 : 0)
            .onAppear {
                withAnimation(UX.Motion.hud(reduceMotion)) { appeared = true }
            }
        }
    }
}

/// Unified bottom batch-selection bar: floating Liquid Glass capsule pill on iOS 26+,
/// hairline-bordered material bar on iOS 16–18, capped to readable width on iPad.
struct BatchSelectionBar<Content: View>: View {
    @ViewBuilder var content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                HStack(spacing: 14) {
                    content
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .frame(maxWidth: 560)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
            } else {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 14) {
                        content
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
                }
                .background(.regularMaterial)
            }
        }
        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
    }
}

/// Constrains page content to a comfortable reading width on regular-width iPad canvases.
private struct ReadablePageWidthModifier: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    func body(content: Content) -> some View {
        if sizeClass == .regular {
            content
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        } else {
            content
        }
    }
}

extension View {
    func readablePageWidth(_ maxWidth: CGFloat = 720) -> some View {
        modifier(ReadablePageWidthModifier(maxWidth: maxWidth))
    }
}

/// A titled group of rows on a rounded card, like an inset grouped list
/// section, or (plain) content straight on the page.
struct CardSection<Content: View, Header: View>: View {
    static var pageMargin: CGFloat { 16 }
    static var cornerRadius: CGFloat { UX.Radius.card }
    var plain = false
    @ViewBuilder var content: Content
    @ViewBuilder var header: Header
    init(plain: Bool = false, @ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) {
        self.plain = plain; self.content = content(); self.header = header()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header.padding(.horizontal, Self.pageMargin + 20)
            if plain { content } else {
                _VariadicView.Tree(CardRows()) { content }
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
                    .padding(.horizontal, Self.pageMargin)
            }
        }
    }
}
extension CardSection where Header == EmptyView {
    init(plain: Bool = false, @ViewBuilder content: () -> Content) {
        self.init(plain: plain, content: content) { EmptyView() }
    }
}

private struct CardRowInsetsKey: _ViewTraitKey {
    static var defaultValue: EdgeInsets? { nil }
}
extension View {
    /// Padding of this row inside a card (default: as in a list row).
    func cardRowInsets(_ insets: EdgeInsets) -> some View { _trait(CardRowInsetsKey.self, insets) }
}

/// Rows of a card with hairlines between them.
private struct CardRows: _VariadicView_UnaryViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children) { child in
                child
                    .padding(child[CardRowInsetsKey.self] ?? EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                if child.id != last { Divider().padding(.leading, 20) }
            }
        }
    }
}

/// System switch with a tint that stays legible in both appearances (see `UX.switchTint`).
struct TintedSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(UX.switchTint)
    }
}

private struct CapsuleAppearanceModifier: ViewModifier {
    let filled: Bool
    let pressed: Bool
    let enabled: Bool
    let suppressesPress: Bool
    let pressScale: CGFloat
    let pressOpacity: Double
    var managesPressAndEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let down = pressed && !suppressesPress
        content
            .environment(\.isEnabled, enabled || suppressesPress)
            .font(.subheadline.weight(.bold))
            .lineLimit(1)
            // Capsule labels ("Download", "Get") must never be clipped.
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(filled ? UX.onAccent : UX.tint)
            .padding(.horizontal, 16).frame(minWidth: 74, minHeight: 30)
            .background(filled ? AnyShapeStyle(UX.tint) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Capsule())
            .opacity(managesPressAndEnabled ? (down ? pressOpacity : enabled || suppressesPress ? 1 : 0.4) : 1)
            .scaleEffect(managesPressAndEnabled && down && !reduceMotion ? pressScale : 1)
            .animation(managesPressAndEnabled && !reduceMotion ? .compatibleSnappy(duration: 0.14) : nil, value: down)
            .contentShape(Capsule())
    }
}

/// Shared touch-down tracker so custom UIKit tap targets highlight on finger-down
/// while cancelling cleanly during list scroll or horizontal swipe gestures.
final class TactileContainerView: UIView {
    var onPressChange: ((Bool) -> Void)?
    private var pressed = false

    private func setPressed(_ down: Bool) {
        guard pressed != down else { return }
        pressed = down
        if down { UX.prepare() }
        onPressChange?(down)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        setPressed(bounds.insetBy(dx: -12, dy: -12).contains(touch.location(in: self)))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        setPressed(false)
    }
}

private struct TactileTapOverlay: UIViewRepresentable {
    let enabled: Bool
    let onPressChange: (Bool) -> Void
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> TactileContainerView {
        let view = TactileContainerView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isAccessibilityElement = false
        view.onPressChange = { [weak coordinator = context.coordinator] down in
            coordinator?.handlePressChange(down)
        }
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = true
        tap.delaysTouchesBegan = false
        tap.delaysTouchesEnded = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: TactileContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.isUserInteractionEnabled = enabled
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TactileTapOverlay
        init(parent: TactileTapOverlay) { self.parent = parent }

        func handlePressChange(_ down: Bool) {
            parent.onPressChange(down)
        }

        @objc func tapped() {
            guard parent.enabled else { return }
            parent.onTap()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            parent.enabled
        }
    }
}

private struct TactileNavigationTapModifier: ViewModifier {
    let enabled: Bool
    let pressScale: CGFloat
    let pressOpacity: Double
    let suppressPostTapPulse: Bool
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.revealSuppressesPress) private var suppressesPress
    @State private var pressed = false
    @State private var downAt: CFTimeInterval = 0
    @State private var pulseClearWork: DispatchWorkItem?

    func body(content: Content) -> some View {
        let active = pressed && enabled && !suppressesPress
        content
            .opacity(active ? pressOpacity : (enabled || suppressesPress ? 1 : 0.4))
            .scaleEffect(active && !reduceMotion ? pressScale : 1)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.14), value: active)
            .overlay {
                TactileTapOverlay(
                    enabled: enabled && !suppressesPress,
                    onPressChange: { down in
                        if down {
                            pulseClearWork?.cancel()
                            pulseClearWork = nil
                            downAt = CACurrentMediaTime()
                            pressed = true
                        } else if pulseClearWork == nil {
                            pressed = false
                        }
                    },
                    onTap: {
                        let elapsed = downAt > 0 ? CACurrentMediaTime() - downAt : 0
                        downAt = 0
                        if !suppressPostTapPulse && !reduceMotion && elapsed < 0.06 {
                            pulseClearWork?.cancel()
                            pressed = true
                            let work = DispatchWorkItem {
                                pulseClearWork = nil
                                pressed = false
                            }
                            pulseClearWork = work
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
                        } else {
                            pulseClearWork?.cancel()
                            pulseClearWork = nil
                            pressed = false
                        }
                        onTap()
                    }
                )
            }
    }
}

extension View {
    /// Scroll-safe, swipe-safe tap control for buttons nested inside a List `NavigationLink`.
    func tactileNavigationTap(enabled: Bool = true, pressScale: CGFloat = 0.94, pressOpacity: Double = 0.72,
                              suppressPostTapPulse: Bool = false,
                              onTap: @escaping () -> Void) -> some View {
        modifier(TactileNavigationTapModifier(enabled: enabled, pressScale: pressScale, pressOpacity: pressOpacity,
                                              suppressPostTapPulse: suppressPostTapPulse, onTap: onTap))
    }
}

/// App Store "获取 / 打开" capsule. `filled` is the prominent variant.
struct CapsuleButtonStyle: ButtonStyle {
    var filled = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.revealSuppressesPress) private var suppressesPress
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .modifier(CapsuleAppearanceModifier(filled: filled, pressed: pressed, enabled: enabled,
                                              suppressesPress: suppressesPress, pressScale: 0.94, pressOpacity: 0.72))
            .hoverEffect(.lift)
            .compatibleOnChange(of: pressed) { down in if down { UX.prepare() } }
    }
}

/// Primary row action pill: native `Button` outside `NavigationLink`, or
/// scroll-safe UIKit tap overlay inside a `NavigationLink` row so tapping
/// "Get" doesn't also push the detail page.
struct RowCapsule: View {
    let title: LocalizedStringKey
    var filled = false
    var enabled = true
    var insideNavigationLink = false
    var haptic = true
    let action: () -> Void
    @Environment(\.revealSuppressesPress) private var suppressesPress
    var body: some View {
        if insideNavigationLink {
            Text(title)
                .modifier(CapsuleAppearanceModifier(filled: filled, pressed: false, enabled: enabled,
                                                  suppressesPress: suppressesPress, pressScale: 1, pressOpacity: 1,
                                                  managesPressAndEnabled: false))
                .tactileNavigationTap(enabled: enabled) {
                    if haptic { UX.tapLight() }
                    action()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(title)
                .accessibilityAction {
                    if enabled {
                        if haptic { UX.tapLight() }
                        action()
                    }
                }
        } else {
            Button {
                if haptic { UX.tapLight() }
                action()
            } label: {
                Text(title)
            }
            .buttonStyle(CapsuleButtonStyle(filled: filled))
            .disabled(!enabled)
            .accessibilityLabel(title)
        }
    }
}

/// App Store button display state for pill-to-ring morph animations.
enum AppStoreActionPhase: Equatable {
    case capsule(title: String, filled: Bool = false, enabled: Bool = true)
    case cloud(enabled: Bool = true)
    case loading
    case downloading(Double)
    case processing
    case completedCheck

    var isCircular: Bool {
        switch self {
        case .loading, .downloading, .processing, .completedCheck: return true
        case .capsule, .cloud: return false
        }
    }

    var isCloud: Bool {
        if case .cloud = self { return true }
        return false
    }

    var isProcessing: Bool {
        if case .processing = self { return true }
        return false
    }

    var isCompletedCheck: Bool {
        if case .completedCheck = self { return true }
        return false
    }

    var isEnabled: Bool {
        switch self {
        case .capsule(_, _, let enabled), .cloud(let enabled): return enabled
        case .loading, .downloading, .processing, .completedCheck: return true
        }
    }
}

struct PillButtonPressStyle: ButtonStyle {
    let scale: CGFloat
    let opacity: Double
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.revealSuppressesPress) private var suppressesPress
    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && !suppressesPress
        configuration.label
            .opacity(pressed ? opacity : (enabled || suppressesPress ? 1 : 0.4))
            .scaleEffect(pressed && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : .compatibleSnappy(duration: 0.14), value: pressed)
            .compatibleOnChange(of: pressed) { down in if down { UX.prepare() } }
    }
}

/// Monochrome App Store action control that smoothly morphs a capsule button into
/// a rotating open arc while loading and a clockwise progress ring while downloading.
struct AppStoreActionButton: View {
    let phase: AppStoreActionPhase
    var alignment: Alignment = .center
    var minSlotHeight: CGFloat = 36
    var insideNavigationLink = false
    var showsStopSquare = true
    var ringSymbol = "pause.fill"
    var usesSpinningProcessingRing = false
    var accessibilityLabelText: String? = nil
    var accessibilityValueText: String? = nil
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.revealSuppressesPress) private var suppressesPress

    @State private var lastTitle = "获取"
    @State private var lastFilled = false
    @State private var pillWidth: CGFloat = 74
    @State private var pillHeight: CGFloat = 30

    private var morphAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84)
    }

    private var isCircular: Bool { phase.isCircular }
    private var ringSize: CGFloat { max(30, dynamicTypeSize.isAccessibilitySize ? min(36, pillHeight) : 30) }
    private var slotMinWidth: CGFloat { max(74, pillWidth) }
    private var activeTitle: String {
        if case .capsule(let title, _, _) = phase, !title.isEmpty { return title }
        return lastTitle
    }
    private var activeFilled: Bool {
        if case .capsule(_, let filled, _) = phase { return filled }
        return lastFilled
    }
    private var ringProgress: Double? {
        switch phase {
        case .downloading(let fraction): return fraction
        case .loading, .processing, .completedCheck: return nil
        case .capsule, .cloud: return nil
        }
    }
    private var targetWidth: CGFloat {
        if isCircular { return ringSize }
        if phase.isCloud { return max(34, ringSize) }
        return max(74, pillWidth)
    }
    private var targetHeight: CGFloat {
        if isCircular { return ringSize }
        if phase.isCloud { return max(30, ringSize) }
        return max(30, pillHeight)
    }

    @ViewBuilder private var morphBody: some View {
        let circular = isCircular
        let cloud = phase.isCloud
        let completedCheck = phase.isCompletedCheck
        let processingRing = usesSpinningProcessingRing && phase.isProcessing
        let showPill = !circular && !cloud
        ZStack {
            ZStack {
                Capsule()
                    .fill(activeFilled ? AnyShapeStyle(UX.tint) : AnyShapeStyle(Color(.tertiarySystemFill)))
                    .opacity(showPill ? 1 : 0)
                    .animation(
                        reduceMotion
                            ? nil
                            : (showPill ? .easeOut(duration: 0.18).delay(0.05) : .easeOut(duration: 0.12)),
                        value: showPill
                    )
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: activeFilled)

                Text(LocalizedStringKey(activeTitle))
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 0.75 : 0.85)
                    .foregroundStyle(activeFilled ? UX.onAccent : UX.tint)
                    .padding(.horizontal, 16)
                    .frame(width: max(74, pillWidth), height: max(30, pillHeight))
                    .opacity(showPill ? 1 : 0)
                    .scaleEffect(showPill || reduceMotion ? 1 : 0.72)
                    .animation(
                        reduceMotion
                            ? nil
                            : (showPill ? .easeOut(duration: 0.18).delay(0.08) : .easeOut(duration: 0.10)),
                        value: showPill
                    )
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: activeTitle)
            }
            .frame(width: targetWidth, height: targetHeight)
            .clipShape(Capsule())

            Image(systemName: "icloud.and.arrow.down")
                .font(.title3.weight(.medium))
                .foregroundStyle(UX.tint)
                .opacity(cloud ? 1 : 0)
                .scaleEffect(cloud || reduceMotion ? 1 : 0.6)
                .animation(
                    reduceMotion
                        ? nil
                        : (cloud ? .easeOut(duration: 0.16).delay(0.06) : .easeOut(duration: 0.10)),
                    value: cloud
                )

            if circular {
                Group {
                    if completedCheck {
                        CompletionRing(outerPadding: 0)
                    } else if processingRing {
                        SpinningRing(outerPadding: 0)
                    } else {
                        ProgressRing(
                            progress: ringProgress,
                            symbol: ringSymbol,
                            showsStopSquare: showsStopSquare,
                            size: ringSize,
                            outerPadding: 0
                        )
                    }
                }
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity
                                .combined(with: .scale(scale: 0.76))
                                .animation(.spring(response: 0.30, dampingFraction: 0.82).delay(0.05)),
                            removal: .opacity
                                .combined(with: .scale(scale: 0.74))
                                .animation(.easeIn(duration: 0.10))
                        )
                )
            }
        }
        .frame(width: targetWidth, height: targetHeight)
        .animation(morphAnimation, value: targetWidth)
        .animation(morphAnimation, value: targetHeight)
        .animation(morphAnimation, value: circular)
        .animation(morphAnimation, value: cloud)
        .animation(morphAnimation, value: completedCheck)
        .animation(morphAnimation, value: processingRing)
        .background {
            Text(LocalizedStringKey(activeTitle))
                .font(.subheadline.weight(.bold))
                .lineLimit(1)
                .padding(.horizontal, 16)
                .fixedSize()
                .hidden()
                .accessibilityHidden(true)
                .compatibleOnGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    let maxWidth: CGFloat = dynamicTypeSize.isAccessibilitySize ? 240 : 200
                    let nextWidth = min(maxWidth, max(74, size.width.rounded(.up)))
                    let nextHeight = max(30, size.height.rounded(.up))
                    if size.width > 0, abs(nextWidth - pillWidth) > 0.5 { pillWidth = nextWidth }
                    if size.height > 0, abs(nextHeight - pillHeight) > 0.5 { pillHeight = nextHeight }
                }
        }
        .frame(minWidth: slotMinWidth, minHeight: minSlotHeight, alignment: alignment)
        .animation(morphAnimation, value: slotMinWidth)
        .contentShape(Rectangle())
        .onAppear { syncCachedCapsule(phase) }
        .compatibleOnChange(of: phase) { next in syncCachedCapsule(next) }
    }

    private func syncCachedCapsule(_ current: AppStoreActionPhase) {
        if case .capsule(let title, let filled, _) = current {
            lastTitle = title
            lastFilled = filled
        }
    }

    private var accessibleLabel: Text {
        accessibilityLabelText.map { Text(verbatim: $0) } ?? Text(LocalizedStringKey(activeTitle))
    }

    var body: some View {
        let enabled = phase.isEnabled
        if insideNavigationLink {
            morphBody
                .tactileNavigationTap(
                    enabled: enabled && !suppressesPress,
                    pressScale: isCircular ? 0.90 : 0.94,
                    pressOpacity: isCircular ? 0.65 : 0.72,
                    suppressPostTapPulse: true
                ) {
                    UX.tapLight()
                    action()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(accessibleLabel)
                .accessibilityValue(Text(accessibilityValueText ?? ""))
                .accessibilityAction {
                    guard enabled else { return }
                    UX.tapLight()
                    action()
                }
        } else {
            Button {
                UX.tapLight()
                action()
            } label: {
                morphBody
            }
            .buttonStyle(PillButtonPressStyle(scale: isCircular ? 0.90 : 0.94, opacity: isCircular ? 0.65 : 0.72))
            .hoverEffect(.lift)
            .disabled(!enabled)
            .accessibilityLabel(accessibleLabel)
            .accessibilityValue(Text(accessibilityValueText ?? ""))
        }
    }
}

/// RenderServer GPU-driven 120Hz spinning arc backed by `CAShapeLayer` + `CABasicAnimation`,
/// keeping loading rings locked at 120Hz with zero per-frame main-thread SwiftUI diffing.
struct SpinningArcLayerView: UIViewRepresentable {
    var arcFraction: CGFloat = 0.78
    var lineWidth: CGFloat = 3.0
    var strokeInset: CGFloat = 1.5
    var duration: CFTimeInterval = 0.85
    var reduceMotion: Bool = false

    final class ArcUIView: UIView {
        private static let rotationKey = "ipadn.spinning.arc.rotation"
        private let arcLayer = CAShapeLayer()
        private var lastBounds: CGRect = .zero
        private var lastArcFraction: CGFloat = -1
        private var lastLineWidth: CGFloat = -1
        private var lastStrokeInset: CGFloat = -1
        private var lastDuration: CFTimeInterval = -1
        private var foregroundObserver: NSObjectProtocol?

        var arcFraction: CGFloat = 0.78
        var lineWidth: CGFloat = 3.0
        var strokeInset: CGFloat = 1.5
        var duration: CFTimeInterval = 0.85
        var isReduceMotionEnabled: Bool = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            isOpaque = false
            arcLayer.fillColor = UIColor.clear.cgColor
            arcLayer.lineCap = .round
            arcLayer.strokeStart = 0
            layer.addSublayer(arcLayer)
            updateColor()
            if #available(iOS 17.0, *) {
                registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: ArcUIView, _) in
                    self.updateColor()
                }
            }
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncAnimation(force: false) }
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        deinit {
            if let foregroundObserver {
                NotificationCenter.default.removeObserver(foregroundObserver)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                arcLayer.removeAnimation(forKey: Self.rotationKey)
            } else {
                updateColor()
                syncGeometryIfNeeded()
                syncAnimation(force: true)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncGeometryIfNeeded()
            syncAnimation(force: false)
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            updateColor()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if #available(iOS 17.0, *) { return }
            if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
                updateColor()
            }
        }

        func apply(arcFraction: CGFloat, lineWidth: CGFloat, strokeInset: CGFloat, duration: CFTimeInterval, reduceMotion: Bool) {
            let motionChanged = self.isReduceMotionEnabled != reduceMotion
            let durationChanged = abs(self.duration - duration) > 0.001
            self.arcFraction = arcFraction
            self.lineWidth = lineWidth
            self.strokeInset = strokeInset
            self.duration = duration
            self.isReduceMotionEnabled = reduceMotion
            syncGeometryIfNeeded()
            updateColor()
            if motionChanged || durationChanged {
                syncAnimation(force: true)
            } else {
                syncAnimation(force: false)
            }
        }

        func teardown() {
            arcLayer.removeAnimation(forKey: Self.rotationKey)
        }

        private func updateColor() {
            let color = (UIColor(named: "AccentColor") ?? tintColor ?? UIColor.label)
                .resolvedColor(with: traitCollection)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arcLayer.strokeColor = color.cgColor
            CATransaction.commit()
        }

        private func syncGeometryIfNeeded() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            if lastBounds == bounds,
               abs(lastArcFraction - arcFraction) < 0.0001,
               abs(lastLineWidth - lineWidth) < 0.0001,
               abs(lastStrokeInset - strokeInset) < 0.0001 {
                return
            }
            lastBounds = bounds
            lastArcFraction = arcFraction
            lastLineWidth = lineWidth
            lastStrokeInset = strokeInset
            let rect = bounds.insetBy(dx: strokeInset, dy: strokeInset)
            let radius = max(1, min(rect.width, rect.height) * 0.5)
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let startAngle = -CGFloat.pi / 2
            let endAngle = startAngle + CGFloat.pi * 2 * max(0.05, min(1, arcFraction))
            let path = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arcLayer.frame = bounds
            arcLayer.lineWidth = lineWidth
            arcLayer.path = path.cgPath
            CATransaction.commit()
        }

        private func syncAnimation(force: Bool) {
            guard window != nil, !isReduceMotionEnabled, !UIAccessibility.isReduceMotionEnabled, duration > 0 else {
                arcLayer.removeAnimation(forKey: Self.rotationKey)
                return
            }
            if !force, abs(lastDuration - duration) < 0.001, arcLayer.animation(forKey: Self.rotationKey) != nil {
                return
            }
            lastDuration = duration
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = Double.pi * 2.0
            anim.duration = duration
            anim.repeatCount = .infinity
            anim.isRemovedOnCompletion = false
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            if #available(iOS 15.0, *) {
                anim.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            }
            arcLayer.removeAnimation(forKey: Self.rotationKey)
            arcLayer.add(anim, forKey: Self.rotationKey)
        }
    }

    func makeUIView(context: Context) -> ArcUIView {
        let view = ArcUIView()
        view.apply(arcFraction: arcFraction, lineWidth: lineWidth, strokeInset: strokeInset, duration: duration, reduceMotion: reduceMotion)
        return view
    }

    func updateUIView(_ uiView: ArcUIView, context: Context) {
        uiView.apply(arcFraction: arcFraction, lineWidth: lineWidth, strokeInset: strokeInset, duration: duration, reduceMotion: reduceMotion)
    }

    static func dismantleUIView(_ uiView: ArcUIView, coordinator: ()) {
        uiView.teardown()
    }
}

/// App Store download progress: an open monochrome spinning arc while waiting,
/// or a clockwise circular progress ring with a stop/pause glyph inside.
struct ProgressRing: View {
    var progress: Double?
    var symbol = "pause.fill"
    var showsStopSquare = false
    var size: CGFloat = 30
    var trackLineWidth: CGFloat = 3.0
    var guideLineWidth: CGFloat = 3.0
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Keeps strokes inside `size × size` so surrounding `Capsule()` morph clips never slice the ring in half.
    private var strokeInset: CGFloat {
        max(trackLineWidth, guideLineWidth) / 2
    }

    var body: some View {
        ZStack {
            Circle()
                .inset(by: strokeInset)
                .stroke(UX.tint.opacity(0.18), lineWidth: guideLineWidth)
                .opacity(progress == nil ? 0 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress == nil)
            if let progress {
                Circle()
                    .inset(by: strokeInset)
                    .trim(from: 0, to: max(0.02, min(1, progress)))
                    .stroke(UX.tint, style: StrokeStyle(lineWidth: trackLineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
                if showsStopSquare {
                    RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                        .fill(UX.tint)
                        .frame(width: 9, height: 9)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
                } else if !symbol.isEmpty {
                    Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(UX.tint)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.6)))
                }
            } else {
                SpinningArcLayerView(
                    arcFraction: 0.78,
                    lineWidth: trackLineWidth,
                    strokeInset: strokeInset,
                    duration: 0.85,
                    reduceMotion: reduceMotion
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86), value: progress == nil)
        .frame(width: size, height: size)
        .padding(outerPadding)
        .contentShape(Circle())
    }
}

/// The ring while a finished download is checked and prepared: an arc that
/// keeps turning on the same track, so the ring never disappears mid-task.
struct SpinningRing: View {
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Circle()
                .inset(by: 1.5)
                .stroke(Color(.tertiarySystemFill), lineWidth: 3)
            SpinningArcLayerView(
                arcFraction: 0.28,
                lineWidth: 3,
                strokeInset: 1.5,
                duration: 0.9,
                reduceMotion: reduceMotion
            )
        }
        .frame(width: 30, height: 30)
        .padding(outerPadding)
    }
}

/// Telegram's finished state: the ring closes and a check draws inside it.
struct CompletionRing: View {
    var outerPadding: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ring: CGFloat = 0.28
    @State private var check: CGFloat = 0
    @State private var pop: CGFloat = 1
    var body: some View {
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 3)
            Circle().trim(from: 0, to: ring)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            CheckShape().trim(from: 0, to: check)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                .frame(width: 13, height: 10)
        }
        .frame(width: 30, height: 30)
        .scaleEffect(pop)
        .padding(outerPadding)
        .onAppear {
            guard !reduceMotion else { ring = 1; check = 1; return }
            withAnimation(.easeOut(duration: 0.25)) { ring = 1 }
            withAnimation(.easeOut(duration: 0.2).delay(0.2)) { check = 1 }
            withAnimation(.spring(response: 0.25, dampingFraction: 0.5).delay(0.35)) { pop = 1.12 }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7).delay(0.5)) { pop = 1 }
        }
        .accessibilityLabel("下载完成")
    }
}

struct CheckShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.36, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        return path
    }
}

/// Flat, high-contrast brand mark: dark flat mark on light surfaces and light flat mark
/// on dark surfaces by default, with a crisp hairline border and zero drop shadow.
struct BrandMark: View {
    var size: CGFloat = 40
    var invertedContrast: Bool = true
    @Environment(\.colorScheme) private var colorScheme

    private var effectiveScheme: ColorScheme {
        invertedContrast ? (colorScheme == .dark ? .light : .dark) : colorScheme
    }

    var body: some View {
        let radius = size * UX.iconCorner
        Image("FlatBrandMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .environment(\.colorScheme, effectiveScheme)
            .accessibilityHidden(true)
    }
}

struct EmptyState: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let symbol: String
    var actionTitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                .padding(.bottom, 6)
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(CapsuleButtonStyle()).padding(.top, 8)
            }
        }.padding(.vertical, 28).frame(maxWidth: .infinity).padding(.horizontal, 12)
    }
}

struct InlineIssue: View {
    /// Already in its final language: service errors and store state arrive as text.
    let message: String
    var retry: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.title3)
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if let retry { Button("重试", action: retry).buttonStyle(CapsuleButtonStyle()) }
            }
        }.padding(.vertical, 6)
    }
}

/// In-list search field. `capsule` is the App Store search-tab bar: a
/// full-width pill that searches from the keyboard's Search key.
struct SearchInput: View {
    @Binding var text: String
    var placeholder: LocalizedStringKey
    var capsule = false
    var submit: (() -> Void)? = nil
    var clear: (() -> Void)? = nil
    @FocusState private var focused: Bool
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(placeholder, text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search).focused($focused)
                .onSubmit { focused = false; if !trimmed.isEmpty { submit?() } }
                .accessibilityLabel(placeholder)
            if !text.isEmpty {
                Button { text = ""; clear?() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary).frame(width: 32, height: 32) }
                    .buttonStyle(.borderless).accessibilityLabel("清空输入")
            }
            if submit != nil && !capsule {
                Button { focused = false; submit?() } label: { Text("搜索").font(.subheadline.weight(.semibold)) }
                    .buttonStyle(.borderless)
                    .disabled(trimmed.isEmpty)
                    .accessibilityLabel("搜索应用").accessibilityIdentifier("search.submit")
            }
        }
        .padding(.leading, capsule ? 14 : 10).padding(.trailing, capsule ? 6 : 8)
        .frame(minHeight: capsule ? 44 : 40)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: capsule ? 22 : 10, style: .continuous))
        .background(KeyboardDismissExclusionMarker())
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onReceive(NotificationCenter.default.publisher(for: .iPadnFocusSearch)) { _ in
            focused = true
        }
    }
}

/// Marks a SwiftUI subtree (such as `SearchInput`) so `dismissKeyboardOnBackgroundTap`
/// ignores taps on the text field or its inline clear/submit buttons.
private struct KeyboardDismissExclusionMarker: UIViewRepresentable {
    static let markerTag = 0x5EA2C4
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.tag = Self.markerTag
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Attaches a non-interfering `UITapGestureRecognizer` (`cancelsTouchesInView = false`)
/// to the enclosing scroll view so tapping blank space or navigating into a row
/// dismisses the software keyboard immediately without swallowing taps or scrolling.
private struct BackgroundTapKeyboardDismissAttachment: UIViewRepresentable {
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var attachedView: UIView?
        var recognizer: UITapGestureRecognizer?

        func attach(from probe: UIView) {
            let target = findHostView(from: probe)
            guard let target, target !== attachedView else { return }
            detach()
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            target.addGestureRecognizer(tap)
            attachedView = target
            recognizer = tap
        }

        func detach() {
            if let recognizer, let attachedView {
                attachedView.removeGestureRecognizer(recognizer)
            }
            recognizer = nil
            attachedView = nil
        }

        private func findHostView(from view: UIView) -> UIView? {
            var responder: UIResponder? = view.next
            while let current = responder {
                if let vc = current as? UIViewController, let hostView = vc.view {
                    return hostView
                }
                responder = current.next
            }
            return view.window
        }

        private func isInsideKeyboardInput(_ view: UIView?, pointInWindow: CGPoint) -> Bool {
            var current = view
            while let candidate = current {
                if candidate is UITextField || candidate is UITextView || candidate is UISearchBar {
                    return true
                }
                current = candidate.superview
            }
            if let root = attachedView,
               let marker = root.viewWithTag(KeyboardDismissExclusionMarker.markerTag),
               let window = marker.window {
                let rect = marker.convert(marker.bounds, to: window)
                if rect.contains(pointInWindow) { return true }
            }
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let point = touch.location(in: nil)
            return !isInsideKeyboardInput(touch.view, pointInWindow: point)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func handleTap() {
            Task { @MainActor in UX.dismissKeyboard() }
        }
    }

    final class ProbeView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                coordinator?.attach(from: self)
            } else {
                coordinator?.detach()
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        if uiView.window != nil {
            context.coordinator.attach(from: uiView)
        }
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

extension View {
    func dismissKeyboardOnBackgroundTap() -> some View {
        background(BackgroundTapKeyboardDismissAttachment().frame(width: 0, height: 0).allowsHitTesting(false))
    }
}

/// A section header's 刷新 that turns into a small spinner while busy, in
/// the same place, so nothing around it moves. Taps while busy are ignored.
struct RefreshButton: View {
    let busy: Bool
    let action: () -> Void
    @State private var showsSpinner = false
    var body: some View {
        ZStack(alignment: .trailing) {
            Button("刷新") { if !busy { action() } }
                .font(.body).textCase(nil)
                .opacity(showsSpinner ? 0 : 1)
            if showsSpinner { ProgressView().controlSize(.small).transition(.opacity) }
        }
        .revealAfterDelay(busy, into: $showsSpinner)
        .accessibilityValue(busy ? "正在刷新" : "")
    }
}

/// Root-tab chrome that pairs with `PageHeader`. The navigation bar stays
/// visible (hiding it made the page jump when popping back from a pushed
/// page); it shows the small title only once the header has scrolled away.
struct RootTabBar: ViewModifier {
    @Environment(\.iPadTopBarActive) private var iPadTopBarActive
    @Environment(\.iPadNativeTopTabBar) private var iPadNativeTopTabBar
    let title: LocalizedStringKey
    let headerScrolledAway: Bool
    func body(content: Content) -> some View {
        content
            .compatibleVerticalContentMargin(.top, 0)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if iPadTopBarActive {
                        IPadTopTabBarStrip()
                    } else if iPadNativeTopTabBar {
                        Color.clear.frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                    } else {
                        Text(title).font(.headline)
                            .opacity(headerScrolledAway ? 1 : 0)
                            .animation(.easeInOut(duration: 0.18), value: headerScrolledAway)
                            .accessibilityHidden(!headerScrolledAway)
                    }
                }
            }
    }
}
private struct ScrolledUnderBarModifier: ViewModifier {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let action: (Bool) -> Void

    private var threshold: CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        let safeTop = (activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first)?.safeAreaInsets.top
            ?? (verticalSizeClass == .compact ? 0 : 47)
        let barHeight: CGFloat = {
            if verticalSizeClass == .compact { return 36 }
            if #available(iOS 26, *) { return 54 }
            return 44
        }()
        return safeTop + barHeight
    }

    func body(content: Content) -> some View {
        let cutoff = threshold
        content.compatibleOnGeometryChange(for: Bool.self) { proxy in
            proxy.frame(in: .global).maxY < cutoff
        } action: { action($0) }
    }
}

extension View {
    /// Sets `shown` once `active` has lasted a moment and clears it as soon
    /// as it ends, so quick work (a cache hit) never flashes a spinner.
    func revealAfterDelay(_ active: Bool, into shown: Binding<Bool>, delay: TimeInterval = 0.3) -> some View {
        task(id: active) {
            guard active else {
                if shown.wrappedValue { withAnimation(.easeOut(duration: 0.15)) { shown.wrappedValue = false } }
                return
            }
            try? await compatSleep(seconds: delay)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.15)) { shown.wrappedValue = true }
        }
    }
    func rootTabBar(_ title: LocalizedStringKey, headerScrolledAway: Bool) -> some View {
        modifier(RootTabBar(title: title, headerScrolledAway: headerScrolledAway))
    }
    /// Reports whether this view has scrolled up under the navigation bar.
    func onScrolledUnderBar(_ action: @escaping (Bool) -> Void) -> some View {
        modifier(ScrolledUnderBarModifier(action: action))
    }
}

/// App Store root-tab header: large title with the trailing control (the
/// account avatar) on the same line, instead of a separate toolbar row.
struct PageHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(title).font(.largeTitle.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
    }
}
extension PageHeader where Trailing == EmptyView {
    init(title: LocalizedStringKey) { self.init(title: title) { EmptyView() } }
}

struct TaskStatusPill: View {
    let status: DownloadStatus
    private var color: Color {
        switch status {
        case .failed: return .red
        case .completed: return .green
        case .paused: return .secondary
        default: return UX.tint
        }
    }
    var body: some View {
        // Not a Label: inside List rows a Label gets the list's icon column,
        // which leaves a wide gap between the glyph and the text.
        HStack(spacing: 4) {
            Image(systemName: status.symbol).imageScale(.small).accessibilityHidden(true)
            Text(status.title)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .accessibilityElement(children: .combine)
    }
}

/// Small outlined capsule for platform and state tags (iOS, 已下架…).
struct TagBadge: View {
    let text: LocalizedStringKey
    var tint: Color = .secondary
    var symbol: String? = nil
    var flexibleWidth = false
    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
            }
            Text(text)
                .lineLimit(1)
                .minimumScaleFactor(flexibleWidth ? 0.8 : 1.0)
                .truncationMode(.tail)
        }
        .font(.caption2.weight(.semibold).monospacedDigit())
        .textCase(nil)
        .foregroundStyle(UX.Semantic.badgeText(for: tint))
        .lineLimit(1)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(tint.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 0.5))
        .fixedSize(horizontal: !flexibleWidth, vertical: true)
    }
}

/// Monochrome 3-blade TestFlight propeller squircle rendered as a single non-overlapping
/// even-odd `Path` (squircle outer contour minus exact analytical union of hub + 3 blades),
/// avoiding `.compositingGroup()` + `.blendMode(.destinationOut)` offscreen GPU passes.
private struct TestFlightBadgeShape: Shape {
    private struct UnitBladeArc {
        let p0: CGPoint
        let c1: CGPoint
        let c2: CGPoint
        let tip: CGPoint
        let hubAngle: CGFloat // angle from -y axis where left blade edge meets hub circle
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
            let x = u2 * u * p0.x + 3 * u2 * t * p1.x + 3 * u * t2 * p2.x + t2 * t * p3.x
            let y = u2 * u * p0.y + 3 * u2 * t * p1.y + 3 * u * t2 * p2.y + t2 * t * p3.y
            return CGPoint(x: x, y: y)
        }

        // Binary-search exact parameter t where the blade curve exits the hub circle.
        var lo: CGFloat = 0
        var hi: CGFloat = 1
        let targetSq = hubR * hubR
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let pt = eval(mid)
            if pt.x * pt.x + pt.y * pt.y < targetSq { lo = mid } else { hi = mid }
        }
        let t = (lo + hi) * 0.5
        // De Casteljau right sub-curve [t, 1] from hub intersection to blade tip.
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
            if idx == 0 {
                union.move(to: start)
            }
            // Left edge: hub intersection -> tip
            union.addCurve(
                to: localPoint(b.tip, bladeAngle: angle),
                control1: localPoint(b.c1, bladeAngle: angle),
                control2: localPoint(b.c2, bladeAngle: angle)
            )
            // Right edge (mirror): tip -> hub intersection
            union.addCurve(
                to: localPoint(mirrorX(b.p0), bladeAngle: angle),
                control1: localPoint(mirrorX(b.c2), bladeAngle: angle),
                control2: localPoint(mirrorX(b.c1), bladeAngle: angle)
            )
            // Short clockwise hub arc to next blade's left intersection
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

/// Compact monochrome TestFlight squircle icon aligned to the metadata platform glyph slot.
struct TestFlightIcon: View {
    var size: CGFloat = 15
    var body: some View {
        TestFlightBadgeShape()
            .fill(Color.secondary.opacity(0.85), style: FillStyle(eoFill: true))
            .frame(width: size, height: size)
            .accessibilityLabel("TestFlight")
    }
}

/// Compact monochrome client-platform icon paired beside `TestFlightIcon` or package metadata.
struct PlatformGlyph: View {
    let platform: String
    var size: CGFloat = 14

    static func symbol(for platform: String) -> String {
        switch platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "appletvos", "tvos", "atv9", "apple tv": return "appletv"
        case "xros", "visionos", "apple vision":
            if #available(iOS 17, *) { return "visionpro" }
            return "eyeglasses"
        case "ipad", "ipados": return "ipad"
        case "osx", "macos", "mac":
            if #available(iOS 17, *) { return "macbook" }
            return "laptopcomputer"
        case "ios", "iphoneos", "iphone": return "iphone"
        default: return "shippingbox"
        }
    }

    static func displayName(for platform: String) -> String {
        switch platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "appletvos", "tvos", "atv9", "apple tv": return "Apple TV"
        case "xros", "visionos", "apple vision": return "visionOS"
        case "ipad", "ipados": return "iPad"
        case "osx", "macos", "mac": return "Mac"
        case "ios", "iphoneos", "iphone": return "iOS"
        default: return platform
        }
    }

    var body: some View {
        Image(systemName: Self.symbol(for: platform))
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(.secondary)
            .accessibilityLabel(Self.displayName(for: platform))
    }
}

/// Pure-Swift coordinate & phase math for window-synchronized skeleton shimmer.
enum ShimmerLayoutMath {
    static let period: CFTimeInterval = 1.45
    static let sweepFraction: Double = 0.72

    /// Aligns every mounted shimmer layer to a single wall-clock phase so rows
    /// appearing at different times sweep as one continuous wave.
    static func beginTime(forWallClock wallClock: CFTimeInterval, layerTime: CFTimeInterval,
                          period: CFTimeInterval = Self.period) -> CFTimeInterval {
        guard period > 0 else { return layerTime }
        var phase = wallClock.truncatingRemainder(dividingBy: period)
        if phase < 0 { phase += period }
        return layerTime - phase
    }

    /// Maps a global horizontal gleam sweep `[ -bandWidth, containerWidth + bandWidth ]`
    /// back into `CAGradientLayer` unit space `[0, 1]` for a subview at `viewFrameInContainer`.
    static func unitSweepEndpoints(viewFrameInContainer: CGRect, containerWidth: CGFloat) -> (
        startFrom: CGPoint, endFrom: CGPoint, startTo: CGPoint, endTo: CGPoint
    ) {
        let viewWidth = max(viewFrameInContainer.width, 1)
        let effectiveContainerWidth = max(containerWidth, viewFrameInContainer.maxX, viewWidth)
        let bandWidth = max(140, effectiveContainerWidth * 0.55)
        func unitX(_ containerX: CGFloat) -> CGFloat {
            (containerX - viewFrameInContainer.minX) / viewWidth
        }
        return (
            startFrom: CGPoint(x: unitX(-bandWidth), y: 0.25),
            endFrom: CGPoint(x: unitX(0), y: 0.75),
            startTo: CGPoint(x: unitX(effectiveContainerWidth), y: 0.25),
            endTo: CGPoint(x: unitX(effectiveContainerWidth + bandWidth), y: 0.75)
        )
    }
}

private final class ShimmerTrackUIView: UIView {
    private static let animationKey = "ipadn.monochrome.shimmer"
    private let gradientLayer = CAGradientLayer()
    private var lastAnimatedWidth: CGFloat = -1
    private var lastAnimatedHeight: CGFloat = -1
    private var lastWindowMinX: CGFloat = .nan
    var isReduceMotionEnabled = false {
        didSet {
            if oldValue != isReduceMotionEnabled { syncAnimation(force: true) }
        }
    }
    var isDarkAppearance = false {
        didSet {
            if oldValue != isDarkAppearance { updatePalette() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        gradientLayer.type = .axial
        gradientLayer.locations = [0, 0.5, 1]
        gradientLayer.opacity = 0
        layer.addSublayer(gradientLayer)
        updatePalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            teardown()
        } else {
            syncAnimation(force: true)
        }
    }

    func teardown() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.removeAnimation(forKey: Self.animationKey)
        gradientLayer.opacity = 0
        CATransaction.commit()
        lastAnimatedWidth = -1
        lastAnimatedHeight = -1
        lastWindowMinX = .nan
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
        syncAnimation(force: false)
    }

    private func updatePalette() {
        // Masked by skeleton bone shapes (~12% light / ~24% dark alpha), so this
        // translucent gleam lifts/deepens only by ~6-10% luminance without color shift.
        let dark = isDarkAppearance || traitCollection.userInterfaceStyle == .dark
        let sheen: UIColor = dark
            ? UIColor.white.withAlphaComponent(0.42)
            : UIColor.black.withAlphaComponent(0.55)
        let edge = sheen.withAlphaComponent(0)
        gradientLayer.colors = [edge.cgColor, sheen.cgColor, edge.cgColor]
    }

    private func syncAnimation(force: Bool) {
        guard let window, !isReduceMotionEnabled, !UIAccessibility.isReduceMotionEnabled,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 1, bounds.height > 1,
              window.bounds.width.isFinite, window.bounds.width > 1 else {
            teardown()
            return
        }
        let frameInWindow = convert(bounds, to: window)
        guard frameInWindow.minX.isFinite, frameInWindow.width.isFinite else {
            teardown()
            return
        }
        let roundedX = frameInWindow.minX.rounded()
        if !force,
           abs(bounds.width - lastAnimatedWidth) < 0.5,
           abs(bounds.height - lastAnimatedHeight) < 0.5,
           roundedX == lastWindowMinX,
           gradientLayer.animation(forKey: Self.animationKey) != nil {
            return
        }
        lastAnimatedWidth = bounds.width
        lastAnimatedHeight = bounds.height
        lastWindowMinX = roundedX

        let endpoints = ShimmerLayoutMath.unitSweepEndpoints(
            viewFrameInContainer: frameInWindow,
            containerWidth: window.bounds.width
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.startPoint = endpoints.startTo
        gradientLayer.endPoint = endpoints.endTo
        gradientLayer.opacity = 1
        CATransaction.commit()

        let keyTimes: [NSNumber] = [0, NSNumber(value: ShimmerLayoutMath.sweepFraction), 1]
        let timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .linear),
        ]

        let startAnim = CAKeyframeAnimation(keyPath: "startPoint")
        startAnim.values = [endpoints.startFrom, endpoints.startTo, endpoints.startTo]
        startAnim.keyTimes = keyTimes
        startAnim.timingFunctions = timingFunctions

        let endAnim = CAKeyframeAnimation(keyPath: "endPoint")
        endAnim.values = [endpoints.endFrom, endpoints.endTo, endpoints.endTo]
        endAnim.keyTimes = keyTimes
        endAnim.timingFunctions = timingFunctions

        let group = CAAnimationGroup()
        group.animations = [startAnim, endAnim]
        group.duration = ShimmerLayoutMath.period
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        group.fillMode = .both
        let wallNow = CACurrentMediaTime()
        let layerNow = gradientLayer.convertTime(wallNow, from: nil)
        group.beginTime = ShimmerLayoutMath.beginTime(forWallClock: wallNow, layerTime: layerNow)
        if #available(iOS 15.0, *) {
            group.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        gradientLayer.removeAnimation(forKey: Self.animationKey)
        gradientLayer.add(group, forKey: Self.animationKey)
    }
}

private struct MonochromeShimmerOverlay: UIViewRepresentable {
    let reduceMotion: Bool
    let isDark: Bool
    func makeUIView(context: Context) -> ShimmerTrackUIView {
        let view = ShimmerTrackUIView()
        view.isReduceMotionEnabled = reduceMotion
        view.isDarkAppearance = isDark
        return view
    }
    func updateUIView(_ view: ShimmerTrackUIView, context: Context) {
        view.isReduceMotionEnabled = reduceMotion
        view.isDarkAppearance = isDark
    }
    static func dismantleUIView(_ view: ShimmerTrackUIView, coordinator: ()) {
        view.teardown()
    }
}

private struct MonochromeShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.overlay {
                MonochromeShimmerOverlay(reduceMotion: reduceMotion, isDark: colorScheme == .dark)
                    .allowsHitTesting(false)
                    .mask { content }
            }
        }
    }
}

extension View {
    /// Sweeps a synchronized, 120Hz GPU-driven monochrome gleam across placeholder shapes.
    func monochromeShimmer() -> some View {
        modifier(MonochromeShimmerModifier())
    }
}

struct AppSkeleton: View {
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 64 * UX.iconCorner, style: .continuous).fill(Color(.tertiarySystemFill)).frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: UX.Radius.skeleton, style: .continuous).fill(Color(.tertiarySystemFill)).frame(width: 150, height: 13)
                RoundedRectangle(cornerRadius: UX.Radius.skeleton, style: .continuous).fill(Color(.quaternarySystemFill)).frame(width: 100, height: 10)
            }
            Spacer()
            Capsule().fill(Color(.tertiarySystemFill)).frame(width: 74, height: 30)
        }
        .monochromeShimmer()
        .padding(.vertical, 6)
        .accessibilityHidden(true)
    }
}

/// One cell of the App Store product page's horizontal info strip.
struct InfoStripItem: View {
    let caption: LocalizedStringKey
    /// Store data (version, size, category): already in its final language.
    let value: String
    var detail: String? = nil
    var symbol: String? = nil
    var valueColor: Color = .primary
    var body: some View {
        VStack(spacing: 4) {
            Text(caption)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    Text(value).font(.title3.weight(.bold).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
                        .foregroundStyle(valueColor)
                }
            }
            .frame(height: 26)
            Text(detail ?? (symbol == nil ? " " : value)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Six separate digit boxes like Apple's two-factor screen. Backed by a UIKit
/// one-time-code `UITextField` so iPadOS Stage Manager / system 2FA alerts never
/// leave SwiftUI's `@FocusState` stuck while the software keyboard stays hidden.
struct VerificationCodeField: View {
    @Binding var code: String
    var length = 6
    var disabled = false
    var onComplete: (String) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var focused = false
    @State private var focusRequest = 0
    @State private var forceKeyboardReload = false
    @State private var userInitiatedFocus = false
    @State private var lastActiveRecovery: TimeInterval = 0

    var body: some View {
        ZStack {
            VerificationCodeInputField(
                code: $code,
                isFocused: $focused,
                length: length,
                disabled: disabled,
                focusRequest: focusRequest,
                forceKeyboardReload: forceKeyboardReload,
                userInitiatedFocus: userInitiatedFocus,
                onComplete: onComplete
            )
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56)
            .opacity(0.02)
            .accessibilityIdentifier("apple.verification.code")

            HStack(spacing: 8) {
                ForEach(0..<length, id: \.self) { index in
                    let characters = Array(code)
                    let current = index == characters.count && focused && !disabled
                    Text(index < characters.count ? String(characters[index]) : "")
                        .font(.title.monospacedDigit().weight(.semibold))
                        .foregroundStyle(disabled ? .secondary : .primary)
                        .frame(minWidth: 36, maxWidth: 44, minHeight: 52, maxHeight: 56)
                        .background(Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(current ? UX.tint : Color(.separator), lineWidth: current ? 2 : 0.5))
                }
            }
            .environment(\.layoutDirection, .leftToRight)
            .contentShape(Rectangle())
            .onTapGesture { requestFocus(forceReload: true, userInitiated: true) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("验证码，已输入 \(code.count) 位")
        }
        .onAppear { requestFocus(forceReload: false, userInitiated: false) }
        .compatibleOnChange(of: disabled) { value in
            if !value { requestFocus(forceReload: false, userInitiated: false) }
        }
        .compatibleOnChange(of: scenePhase) { phase in
            // After dismissing Apple's system 2FA popup on iPadOS, the app scene
            // transitions back to `.active`; re-assert first responder cleanly.
            if phase == .active { requestActiveRecoveryFocus() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            requestActiveRecoveryFocus()
        }
    }

    private func requestActiveRecoveryFocus() {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastActiveRecovery > 0.4 else { return }
        lastActiveRecovery = now
        requestFocus(forceReload: true, userInitiated: false)
    }

    private func requestFocus(forceReload: Bool, userInitiated: Bool) {
        guard !disabled else { return }
        forceKeyboardReload = forceReload
        userInitiatedFocus = userInitiated
        focusRequest &+= 1
    }
}

private struct VerificationCodeInputField: UIViewRepresentable {
    @Binding var code: String
    @Binding var isFocused: Bool
    let length: Int
    let disabled: Bool
    let focusRequest: Int
    let forceKeyboardReload: Bool
    let userInitiatedFocus: Bool
    let onComplete: (String) -> Void

    final class HiddenCursorTextField: UITextField {
        override func caretRect(for position: UITextPosition) -> CGRect { .zero }
        override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

        var onWindowReady: (() -> Void)?
        private(set) var keyboardVisible = false

        func invalidateKeyboardVisibility() {
            keyboardVisible = false
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: UIWindow.didBecomeKeyNotification, object: nil)
            center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: UIWindow.didResignKeyNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardHidden(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardHidden(_:)), name: UIResponder.keyboardDidHideNotification, object: nil)
            center.addObserver(self, selector: #selector(keyboardMoved(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            keyboardVisible = false
            if window?.isKeyWindow == true && traitCollection.userInterfaceIdiom == .pad { onWindowReady?() }
        }

        @objc private func keyWindowChanged(_ note: Notification) {
            guard let window, note.object as? UIWindow === window else { return }
            if note.name == UIWindow.didResignKeyNotification { keyboardVisible = false }
            else if traitCollection.userInterfaceIdiom == .pad { onWindowReady?() }
        }
        @objc private func keyboardHidden(_ note: Notification) { keyboardVisible = false }
        @objc private func keyboardMoved(_ note: Notification) {
            guard isFirstResponder, let window, window.isKeyWindow,
                  let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // Keyboard notifications are process-wide, including other iPad windows.
            let local = window.convert(frame, from: window.screen.coordinateSpace)
            keyboardVisible = window.bounds.intersection(local).height > window.safeAreaInsets.bottom
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: VerificationCodeInputField
        var lastFocusRequest = -1
        var lastCompletedCode: String?
        private var pendingRetry: DispatchWorkItem?

        init(_ parent: VerificationCodeInputField) {
            self.parent = parent
        }

        deinit {
            pendingRetry?.cancel()
        }

        @objc func editingChanged(_ textField: UITextField) {
            applyText(textField.text ?? "", to: textField)
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = true
                }
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.isFocused = false
                }
            }
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            guard !parent.disabled else { return false }
            let current = textField.text ?? ""
            guard let swiftRange = Range(range, in: current) else { return false }
            let proposed = current.replacingCharacters(in: swiftRange, with: string)
            applyText(proposed, to: textField)
            return false
        }

        private func applyText(_ raw: String, to textField: UITextField) {
            let digits = String(raw.filter { $0.isASCII && $0.isNumber }.prefix(parent.length))
            if textField.text != digits {
                textField.text = digits
            }
            if digits.count < parent.length {
                lastCompletedCode = nil
            }
            if parent.code != digits {
                parent.code = digits
            }
            if digits.count == parent.length, lastCompletedCode != digits {
                lastCompletedCode = digits
                parent.onComplete(digits)
            }
        }

        func cancelPendingFocus() {
            pendingRetry?.cancel()
            pendingRetry = nil
        }

        func focusIfNeeded(_ textField: HiddenCursorTextField, forceReload: Bool, userInitiated: Bool) {
            guard !parent.disabled else {
                cancelPendingFocus()
                if textField.isFirstResponder { textField.resignFirstResponder() }
                return
            }
            cancelPendingFocus()
            // On iPadOS, Apple's SpringBoard 2FA popup can dismiss the software keyboard
            // without firing UIResponder.keyboardWillHideNotification in our process,
            // leaving `keyboardVisible` stale. Clear it on iPad foreground recovery or
            // explicit iPad tap so the keyboard can always be brought back (while avoiding
            // unnecessary bounce on iPhone when the keyboard is already visible).
            if textField.traitCollection.userInterfaceIdiom == .pad && (userInitiated || forceReload) {
                textField.invalidateKeyboardVisibility()
            }

            scheduleFocus(textField, forceReload: forceReload, userInitiated: userInitiated, attempt: 0)
        }

        private func scheduleFocus(_ field: HiddenCursorTextField, forceReload: Bool, userInitiated: Bool, attempt: Int) {
            let work = DispatchWorkItem { [weak self, weak field] in
                guard let self, let field, field.isEnabled, !self.parent.disabled else { return }
                if let window = field.window, window.isKeyWindow,
                   window.windowScene?.activationState == .foregroundActive {
                    if field.isFirstResponder {
                        guard forceReload, !field.keyboardVisible else { return }
                        // On explicit tap (attempt 0) or after UIKit's grace window (attempt > 0),
                        // cycle first responder so iPadOS restores the software keyboard.
                        if userInitiated || attempt > 0 {
                            field.resignFirstResponder()
                            field.invalidateKeyboardVisibility()
                            let reassert = DispatchWorkItem { [weak self, weak field] in
                                guard let self, let field, field.isEnabled, !self.parent.disabled else { return }
                                _ = field.becomeFirstResponder()
                                field.reloadInputViews()
                            }
                            self.pendingRetry = reassert
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: reassert)
                            return
                        }
                    } else if field.becomeFirstResponder() {
                        field.reloadInputViews()
                        if field.traitCollection.userInterfaceIdiom == .pad && forceReload && !userInitiated {
                            self.scheduleFocus(field, forceReload: true, userInitiated: false, attempt: 1)
                        }
                        return
                    }
                }
                if attempt < 3 {
                    self.scheduleFocus(field, forceReload: forceReload, userInitiated: userInitiated, attempt: attempt + 1)
                }
            }
            pendingRetry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.24), execute: work)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> HiddenCursorTextField {
        let field = HiddenCursorTextField(frame: .zero)
        field.onWindowReady = { [weak coordinator = context.coordinator, weak field] in
            guard let field else { return }
            coordinator?.focusIfNeeded(field, forceReload: true, userInitiated: false)
        }
        field.keyboardType = .numberPad
        field.textContentType = .oneTimeCode
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.textColor = .clear
        field.tintColor = .clear
        field.backgroundColor = .clear
        field.borderStyle = .none
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ uiView: HiddenCursorTextField, context: Context) {
        context.coordinator.parent = self
        uiView.isEnabled = !disabled
        if uiView.text != code {
            uiView.text = code
        }
        if code.count < length {
            context.coordinator.lastCompletedCode = nil
        }
        if disabled {
            context.coordinator.cancelPendingFocus()
            if uiView.isFirstResponder { uiView.resignFirstResponder() }
            return
        }
        if context.coordinator.lastFocusRequest != focusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            context.coordinator.focusIfNeeded(uiView, forceReload: forceKeyboardReload, userInitiated: userInitiatedFocus)
        }
    }
}

struct ToolPageStyle: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var extraHorizontalMargin: CGFloat = 0

    func body(content: Content) -> some View {
        let activeMargin = (sizeClass == .regular && verticalSizeClass == .regular) ? extraHorizontalMargin : 0
        content.listStyle(.insetGrouped).compatHideScrollContentBackground()
            .compatInteractiveKeyboardDismissal()
            .compatibleListSectionSpacing(20)
            .compatibleVerticalContentMargin(.bottom, 20)
            .compatibleReadableScrollMargins(activeMargin)
            .background(Color(.systemGroupedBackground))
            .compatibleOnGeometryChange(for: CGFloat.self) { proxy in
                let width = proxy.size.width
                guard width.isFinite, width > 900 else { return 0 }
                return max(0, ((width - 860) / 2).rounded())
            } action: { margin in
                if abs(extraHorizontalMargin - margin) > 1 {
                    extraHorizontalMargin = margin
                }
            }
    }
}
extension View { func toolPage() -> some View { modifier(ToolPageStyle()) } }

/// One line of text that, when it does not fit, scrolls once in place to
/// reveal the rest and returns, instead of being cut off with an ellipsis.
struct MarqueeText: View {
    let text: String
    var font: Font = .subheadline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    private var overflow: CGFloat { max(0, textWidth - boxWidth) }
    var body: some View {
        // The hidden copy sets the line height and takes the available width.
        Text(text).font(font).lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                Text(text).font(font).lineLimit(1).fixedSize()
                    .offset(x: offset)
                    .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                        if abs(textWidth - nextWidth) > 0.5 { textWidth = nextWidth }
                    }
            }
            .compatibleOnGeometryChange(for: CGFloat.self) { $0.size.width } action: { nextWidth in
                if abs(boxWidth - nextWidth) > 0.5 { boxWidth = nextWidth }
            }
            .clipped()
            .modifier(ConditionalTrailingFadeMask(active: overflow > 0))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityAddTraits(.isStaticText)
            .task(id: overflow) {
                offset = 0
                guard overflow > 1, !reduceMotion else { return }
                do {
                    try await compatSleep(milliseconds: Double(900))
                    withAnimation(.easeInOut(duration: max(0.8, Double(overflow) / 35))) { offset = -overflow - 14 }
                    try await compatSleep(milliseconds: Double(Int(max(0.8, Double(overflow) / 35) * 1000) + 1200))
                    withAnimation(.easeInOut(duration: 0.45)) { offset = 0 }
                } catch { offset = 0 }
            }
    }
}

private struct ConditionalTrailingFadeMask: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                }
            }
        } else {
            content
        }
    }
}

extension AnyTransition {
    /// Replaces a status label or button without the old and new content
    /// being visible at the same time: the old one fades out quickly, then
    /// the new one fades and scales in.
    static var statusSwap: AnyTransition {
        .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 4))
                .animation(.easeOut(duration: 0.18).delay(0.06)),
            removal: .opacity.combined(with: .offset(y: -3))
                .animation(.easeIn(duration: 0.10)))
    }

    static func statusSwap(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : statusSwap
    }
}

extension Animation {
    static var compatibleSnappy: Animation {
        if #available(iOS 17, *) { return .snappy }
        return compatibleSnappy(duration: 0.5)
    }
    static func compatibleSnappy(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .snappy(duration: duration) }
        return .spring(response: duration, dampingFraction: 0.85)
    }
}

extension View {
    @ViewBuilder func compatibleSymbolReplacement() -> some View {
        if #available(iOS 17, *) { contentTransition(.symbolEffect(.replace)) }
        else { compatContentTransitionOpacity() }
    }
    @ViewBuilder func compatibleSelectionFeedback<T: Equatable>(trigger: T) -> some View {
        if #available(iOS 17, *) { sensoryFeedback(.selection, trigger: trigger) }
        else { onChange(of: trigger) { _ in UX.feedback() } }
    }
    @ViewBuilder func compatibleListSectionSpacing(_ spacing: CGFloat) -> some View {
        if #available(iOS 17, *) { listSectionSpacing(spacing) }
        else { self }
    }
    @ViewBuilder func compatibleVerticalContentMargin(_ edge: Edge.Set, _ length: CGFloat) -> some View {
        if #available(iOS 17, *) { contentMargins(edge, length, for: .scrollContent) }
        else { self }
    }
    @ViewBuilder func compatibleScrollTargetLayout() -> some View {
        if #available(iOS 17, *) { scrollTargetLayout() }
        else { self }
    }
    @ViewBuilder func compatibleViewAlignedScrolling() -> some View {
        if #available(iOS 17, *) { scrollTargetBehavior(.viewAligned) }
        else { self }
    }
}

/// The reveal animation needs independently animated top and bottom radii.
/// Uses UIKit continuous-corner paths directly instead of `UnevenRoundedRectangle`
/// so builds compiled with newer iOS SDKs never emit strong `UnevenRoundedRectangle`
/// fixups that break early iOS 16 launches.
struct CompatibleCardShape: Shape {
    var top: CGFloat
    var bottom: CGFloat
    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(top, bottom) }
        set { top = newValue.first; bottom = newValue.second }
    }
    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let limit = max(0, min(rect.width, rect.height) / 2)
        let t = min(max(0, top), limit), b = min(max(0, bottom), limit)
        if abs(t - b) < 0.01 {
            return Path(UIBezierPath(roundedRect: rect, cornerRadius: t).cgPath)
        }
        if b < 0.01 {
            return Path(UIBezierPath(
                roundedRect: rect,
                byRoundingCorners: [.topLeft, .topRight],
                cornerRadii: CGSize(width: t, height: t)
            ).cgPath)
        }
        if t < 0.01 {
            return Path(UIBezierPath(
                roundedRect: rect,
                byRoundingCorners: [.bottomLeft, .bottomRight],
                cornerRadii: CGSize(width: b, height: b)
            ).cgPath)
        }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + t, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - t, y: rect.minY + t), radius: t,
                    startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - b))
        path.addArc(center: CGPoint(x: rect.maxX - b, y: rect.maxY - b), radius: b,
                    startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + b, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + b, y: rect.maxY - b), radius: b,
                    startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + t))
        path.addArc(center: CGPoint(x: rect.minX + t, y: rect.minY + t), radius: t,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

private struct GeometryObserver<Value: Equatable>: View {
    let value: Value
    let action: (Value) -> Void
    var body: some View {
        Color.clear
            .onAppear { action(value) }
            .compatibleOnChange(of: value) { next in action(next) }
    }
}

extension ToolbarItemPlacement {
    static var compatibleTopBarLeading: Self {
        if #available(iOS 17, *) { return .topBarLeading }
        return .navigationBarLeading
    }

    static var compatibleTopBarTrailing: Self {
        if #available(iOS 17, *) { return .topBarTrailing }
        return .navigationBarTrailing
    }
}

extension View {
    /// Observes a derived geometry value using `GeometryReader` + `onChange`, avoiding
    /// SwiftUI's backported `_GeometryActionModifier` strong link symbols on iOS 16
    /// and nonisolated layout-pass callbacks on Swift 6 / iOS 27.2 beta.
    func compatibleOnGeometryChange<T: Equatable>(
        for type: T.Type,
        of transform: @escaping (GeometryProxy) -> T,
        action: @escaping (T) -> Void
    ) -> some View {
        background(
            GeometryReader { proxy in
                GeometryObserver(value: transform(proxy), action: action)
            }
            .allowsHitTesting(false)
        )
    }

    @ViewBuilder func compatibleOnChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        if #available(iOS 17, *) { onChange(of: value) { _, newValue in action(newValue) } }
        else { onChange(of: value, perform: action) }
    }

    @ViewBuilder func compatibleNavigationDestination<Item: Hashable, Destination: View>(
        item: Binding<Item?>, @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if #available(iOS 17.0, *) {
            navigationDestination(item: item, destination: destination)
        } else {
            modifier(LegacyItemNavigationDestinationModifier(item: item, destination: destination))
        }
    }

    @ViewBuilder func compatibleInteractionShape<S: Shape>(_ shape: S) -> some View {
        if #available(iOS 17, *) { contentShape([.interaction, .accessibility], shape) }
        else { contentShape(.interaction, shape) }
    }

    @ViewBuilder func compatibleScrollBounce() -> some View {
        if #available(iOS 16.4, *) { scrollBounceBehavior(.basedOnSize) }
        else { self }
    }

    /// Digits roll down as a countdown ticks, like Telegram's undo timer.
    @ViewBuilder func compatibleCountdownTransition() -> some View {
        if #available(iOS 17, *) { contentTransition(.numericText(countsDown: true)) }
        else { compatNumericTextTransition() }
    }

    @ViewBuilder func compatibleNumericTransition() -> some View {
        compatNumericTextTransition()
    }

    @ViewBuilder func compatibleBounce(trigger: some Equatable) -> some View {
        if #available(iOS 17, *) { symbolEffect(.bounce, value: trigger) }
        else { self }
    }

    @ViewBuilder func compatibleHorizontalScrollMargins(_ margin: CGFloat) -> some View {
        if #available(iOS 17, *) { contentMargins(.horizontal, margin, for: .scrollContent) }
        else { self }
    }

    /// Centers inset-grouped lists & forms to a comfortable reading column on 11"/13" iPad
    /// and unfolded iPhone Duo while strictly adding onto existing safe areas (so an open
    /// iPadOS `.sidebarAdaptable` sidebar never gets overridden or clips leading card corners).
    @ViewBuilder func compatibleReadableScrollMargins(_ margin: CGFloat) -> some View {
        if #available(iOS 17, *), margin > 0 {
            safeAreaPadding(.horizontal, margin)
        } else {
            self
        }
    }

    /// Uses Apple's compact `.form` sheet sizing on iPadOS 18+ so utility/input sheets
    /// never bloat into oversized page sheets on 13" canvases.
    @ViewBuilder func compatibleFormSheetSizing() -> some View {
        if #available(iOS 18.0, *) {
            presentationSizing(.form)
        } else {
            self
        }
    }

    @ViewBuilder func legacyHorizontalPadding(_ margin: CGFloat) -> some View {
        if #available(iOS 17, *) { self }
        else { padding(.horizontal, margin) }
    }
}

/// Keeps the last presented item rendered during iOS 16's back-pop animation
/// so popping a destination pushed via `compatibleNavigationDestination(item:)`
/// never flashes blank mid-transition.
private struct LegacyItemNavigationDestinationModifier<Item: Hashable, Destination: View>: ViewModifier {
    @Binding var item: Item?
    let destination: (Item) -> Destination
    @State private var lastItem: Item?

    func body(content: Content) -> some View {
        content
            .onChange(of: item) { newValue in
                if let newValue { lastItem = newValue }
            }
            .compatNavigationDestination(isPresented: Binding(
                get: { item != nil },
                set: { if !$0 { item = nil } }
            )) {
                if let active = item ?? lastItem {
                    destination(active)
                        .onDisappear {
                            if item == nil { lastItem = nil }
                        }
                }
            }
    }
}

/// Places views left to right and wraps to a new line when one doesn't fit,
/// like tags (recent searches). Caches subview measurements per layout width so
/// `sizeThatFits` and `placeSubviews` measure each chip once instead of 3×.
@available(iOS 16.0, *)
struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    struct CacheData {
        var width: CGFloat = -1
        var sizes: [CGSize] = []
        var rows: [Row] = []
    }

    struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> CacheData { CacheData() }

    func updateCache(_ cache: inout CacheData, subviews: Subviews) {
        cache.width = -1
        cache.sizes.removeAll(keepingCapacity: true)
        cache.rows.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = resolve(subviews, width: width, cache: &cache)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout CacheData) {
        let rows = resolve(subviews, width: bounds.width, cache: &cache)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for index in row.indices {
                let size = index < cache.sizes.count
                    ? cache.sizes[index]
                    : subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private func resolve(_ subviews: Subviews, width: CGFloat, cache: inout CacheData) -> [Row] {
        if cache.sizes.count == subviews.count,
           (width == .infinity && cache.width == .infinity) || abs(cache.width - width) < 0.5 {
            return cache.rows
        }
        var sizes: [CGSize] = []
        sizes.reserveCapacity(subviews.count)
        var rows: [Row] = []
        var current = Row()
        let itemProposal = ProposedViewSize(width: width, height: nil)
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(itemProposal)
            sizes.append(size)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current); current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        cache.width = width
        cache.sizes = sizes
        cache.rows = rows
        return rows
    }
}

/// App Store-style product header layout: places a square icon on the leading edge,
/// pins the title/subtitle block to the icon's top edge, and pins the primary action row
/// flush with the icon's bottom edge (0pt delta for 1–2 line titles), while letting large
/// Dynamic Type text grow vertically without clipping or overlapping.
@available(iOS 16.0, *)
struct DetailHeaderLayout: Layout {
    var spacing: CGFloat = 16
    var minVerticalGap: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let icon = subviews.first else { return .zero }
        let iconSize = icon.sizeThatFits(.unspecified)
        let availableWidth = proposal.width ?? (iconSize.width + spacing + 200)
        let rightWidth = max(0, availableWidth - iconSize.width - spacing)
        let rightProposal = ProposedViewSize(width: rightWidth, height: nil)
        let topSize = subviews.count > 1 ? subviews[1].sizeThatFits(rightProposal) : .zero
        let bottomSize = subviews.count > 2 ? subviews[2].sizeThatFits(rightProposal) : .zero
        let rightMinHeight = bottomSize.height > 0
            ? topSize.height + minVerticalGap + bottomSize.height
            : topSize.height
        let height = max(iconSize.height, rightMinHeight)
        return CGSize(
            width: proposal.width ?? (iconSize.width + spacing + max(topSize.width, bottomSize.width)),
            height: height
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let icon = subviews.first else { return }
        let iconSize = icon.sizeThatFits(.unspecified)
        icon.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(iconSize)
        )
        let rightX = bounds.minX + iconSize.width + spacing
        let rightWidth = max(0, bounds.width - iconSize.width - spacing)
        let rightProposal = ProposedViewSize(width: rightWidth, height: nil)
        if subviews.count > 1 {
            let topSize = subviews[1].sizeThatFits(rightProposal)
            subviews[1].place(
                at: CGPoint(x: rightX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: rightWidth, height: topSize.height)
            )
        }
        if subviews.count > 2 {
            let bottomSize = subviews[2].sizeThatFits(rightProposal)
            subviews[2].place(
                at: CGPoint(x: rightX, y: bounds.maxY),
                anchor: .bottomLeading,
                proposal: ProposedViewSize(width: rightWidth, height: bottomSize.height)
            )
        }
    }
}

/// A capsule chip whose long-press menu lifts only the chip, keeping its round
/// ends. SwiftUI's own context menu inside a List lifts the whole row as a
/// square-cornered rectangle, so the menu comes from UIKit here.
struct MenuChip: UIViewRepresentable {
    let title: String
    let symbol: String
    let identifier: String
    let deleteTitle: String
    let onTap: () -> Void
    let onDelete: () -> Void

    struct Label: View {
        let title: String
        let symbol: String
        var pressed = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                Text(verbatim: title).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
            }
            .padding(.horizontal, 14).frame(minHeight: 38)
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            .opacity(pressed ? 0.80 : 1)
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: pressed)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> TactileContainerView {
        let host = UIHostingController(rootView: Label(title: title, symbol: symbol))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        context.coordinator.host = host
        let view = TactileContainerView()
        view.backgroundColor = .clear
        view.onPressChange = { [weak coordinator = context.coordinator] down in
            coordinator?.setPressed(down)
        }
        host.view.frame = view.bounds
        view.addSubview(host.view)
        view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        view.addInteraction(UIPointerInteraction(delegate: context.coordinator))
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped)))
        view.isAccessibilityElement = true
        view.accessibilityTraits = .button
        update(view, context: context)
        return view
    }

    func updateUIView(_ view: TactileContainerView, context: Context) {
        let coordinator = context.coordinator
        let contentChanged = coordinator.lastTitle != title
            || coordinator.lastSymbol != symbol
            || coordinator.lastPressed != coordinator.pressed
        let a11yChanged = coordinator.lastTitle != title
            || coordinator.lastIdentifier != identifier
            || coordinator.lastDeleteTitle != deleteTitle
        coordinator.chip = self
        if contentChanged {
            coordinator.lastTitle = title
            coordinator.lastSymbol = symbol
            coordinator.lastPressed = coordinator.pressed
            coordinator.host?.rootView = Label(title: title, symbol: symbol, pressed: coordinator.pressed)
        }
        if a11yChanged {
            coordinator.lastIdentifier = identifier
            coordinator.lastDeleteTitle = deleteTitle
            update(view, context: context)
        }
    }

    private func update(_ view: UIView, context: Context) {
        view.accessibilityLabel = title
        view.accessibilityIdentifier = identifier
        let coordinator = context.coordinator
        view.accessibilityCustomActions = [UIAccessibilityCustomAction(name: deleteTitle) { _ in
            coordinator.chip.onDelete(); return true
        }]
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TactileContainerView, context: Context) -> CGSize? {
        context.coordinator.host?.sizeThatFits(in: CGSize(width: proposal.width ?? .greatestFiniteMagnitude,
                                                          height: .greatestFiniteMagnitude))
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate, UIPointerInteractionDelegate {
        var chip: MenuChip
        var host: UIHostingController<Label>?
        var pressed = false
        var lastTitle: String?
        var lastSymbol: String?
        var lastIdentifier: String?
        var lastDeleteTitle: String?
        var lastPressed: Bool?
        init(_ chip: MenuChip) { self.chip = chip }

        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            guard let view = interaction.view else { return nil }
            let preview = UITargetedPreview(view: view)
            let shape = UIPointerShape.path(UIBezierPath(roundedRect: view.bounds, cornerRadius: view.bounds.height / 2))
            return UIPointerStyle(effect: .highlight(preview), shape: shape)
        }

        func setPressed(_ down: Bool) {
            guard pressed != down else { return }
            pressed = down
            lastPressed = down
            lastTitle = chip.title
            lastSymbol = chip.symbol
            host?.rootView = Label(title: chip.title, symbol: chip.symbol, pressed: down)
        }

        @objc func tapped() {
            setPressed(false)
            UX.tapSoft()
            chip.onTap()
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return nil }
                return UIMenu(children: [
                    UIAction(title: self.chip.deleteTitle, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                        self?.chip.onDelete()
                    },
                ])
            }
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            UIView.performWithoutAnimation { setPressed(false) }
            return preview(interaction)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            preview(interaction)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                    animator: (any UIContextMenuInteractionAnimating)?) {
            setPressed(false)
        }

        private func preview(_ interaction: UIContextMenuInteraction) -> UITargetedPreview? {
            guard let view = interaction.view, let window = view.window else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .clear
            parameters.visiblePath = UIBezierPath(roundedRect: view.bounds, cornerRadius: view.bounds.height / 2)
            // No drop shadow around the lifted chip.
            parameters.shadowPath = UIBezierPath()
            // Lift it in the window: the list cell clips the enlarged chip at its edge.
            let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
            return UITargetedPreview(view: view, parameters: parameters, target: UIPreviewTarget(container: window, center: center))
        }
    }
}

/// Transient copy confirmation icon that smoothly transitions to a green checkmark
/// for ~1.4 seconds after a copy action, with iOS 17+ symbol-replace isolation and
/// an iOS 16 scale/opacity fallback.
struct CopyFeedbackIcon: View {
    let copied: Bool
    var symbol: String = "doc.on.doc"
    var font: Font = .caption
    var idleColor: Color = .secondary
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if #available(iOS 17.0, *) {
                CopyFeedbackSymbolView(copied: copied, symbol: symbol, font: font, idleColor: idleColor)
            } else {
                ZStack {
                    if copied {
                        Image(systemName: "checkmark")
                            .font(font.weight(.semibold))
                            .foregroundStyle(UX.Semantic.positiveText)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                    } else {
                        Image(systemName: symbol)
                            .font(font)
                            .foregroundStyle(idleColor)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.72).combined(with: .opacity))
                    }
                }
            }
        }
        .animation(UX.Motion.interactive(reduceMotion), value: copied)
        .accessibilityHidden(true)
    }
}

@available(iOS 17.0, *)
private struct CopyFeedbackSymbolView: View {
    let copied: Bool
    let symbol: String
    let font: Font
    let idleColor: Color

    var body: some View {
        Image(systemName: copied ? "checkmark" : symbol)
            .font(copied ? font.weight(.semibold) : font)
            .foregroundStyle(copied ? UX.Semantic.positiveText : idleColor)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// Tactile micro-bounce for high-frequency toggle symbols (favorite star, update bell,
/// filter active icon, sort/edit toggle). Weak-links iOS 17+ `.symbolEffect(.bounce, value:)`
/// behind `@available` and falls back to a crisp scale pulse on iOS 16.
extension View {
    @ViewBuilder
    func compatibleSymbolBounce<Value: Equatable>(value: Value) -> some View {
        if #available(iOS 17.0, *) {
            modifier(SymbolBounce17Modifier(value: value))
        } else {
            modifier(SymbolBounce16Modifier(value: value))
        }
    }
}

@available(iOS 17.0, *)
private struct SymbolBounce17Modifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if reduceMotion {
            content
        } else {
            content.symbolEffect(.bounce, value: value)
        }
    }
}

private struct SymbolBounce16Modifier<Value: Equatable>: ViewModifier {
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(pulsing && !reduceMotion ? 1.15 : 1)
            .animation(UX.Motion.interactive(reduceMotion), value: pulsing)
            .compatibleOnChange(of: value) { _ in
                guard !reduceMotion else { return }
                pulsing = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    pulsing = false
                }
            }
    }
}

/// Persistent, dismissible progressive micro-hints across the app.
/// Each hint can be manually dismissed or automatically graduated once the user
/// completes the corresponding gesture/action at least once.
enum MicroHintID: String, CaseIterable, Identifiable {
    case searchChipDelete
    case searchAvatarQuickSwitch
    case searchPlatformPicker
    case downloadsSwipeAndMenu
    case accountsRowGestures
    case tfAvatarQuickSwitch
    case tfRowSwipeStopTesting
    case regionsDragReorder
    case sinfModelSwipe
    case installPairingRequired
    case installBuiltInLoopback
    case packageNativeInstall
    case appDetailVersionHistory
    case tfInviteMonitor
    case packagesSegmentIntro
    case sinfEmptyIntro

    var id: String { rawValue }
    var storageKey: String { "microhint.dismissed.\(rawValue)" }
}

@MainActor
final class MicroHintStore: ObservableObject {
    static let shared = MicroHintStore()
    static let liveContainerDismissedKey = "liveContainerTipDismissed"
    private static let cascadeCooldown: TimeInterval = 8.0

    @Published private var dismissed: Set<MicroHintID>
    @Published var activePresentedID: MicroHintID?
    @Published private(set) var resetGeneration: Int = 0
    private var lastDismissedAt: Date?

    private init() {
        let defaults = LocalResources.defaults
        var loaded = Set<MicroHintID>()
        for hint in MicroHintID.allCases where defaults.bool(forKey: hint.storageKey) {
            loaded.insert(hint)
        }
        dismissed = loaded
    }

    var isModalBlockingHints: Bool {
        let chrome = AppContainer.shared.chrome
        return chrome.showingWelcome
            || chrome.loginPrompt != nil
            || chrome.errorMessage != nil
            || AppLock.shared.locked
    }

    func isVisible(_ id: MicroHintID) -> Bool {
        !dismissed.contains(id)
    }

    func requestPresent(_ id: MicroHintID) -> Bool {
        guard isVisible(id), !isModalBlockingHints else { return false }
        guard activePresentedID == nil || activePresentedID == id else { return false }
        if activePresentedID == nil,
           let last = lastDismissedAt,
           Date().timeIntervalSince(last) < Self.cascadeCooldown {
            return false
        }
        activePresentedID = id
        return true
    }

    func relinquish(_ id: MicroHintID) {
        if activePresentedID == id {
            activePresentedID = nil
        }
    }

    func dismiss(_ id: MicroHintID) {
        let wasActive = (activePresentedID == id)
        if wasActive {
            activePresentedID = nil
            lastDismissedAt = Date()
        }
        guard dismissed.insert(id).inserted else { return }
        LocalResources.defaults.set(true, forKey: id.storageKey)
    }

    func complete(_ id: MicroHintID) {
        dismiss(id)
    }

    func resetAll() {
        let defaults = LocalResources.defaults
        for hint in MicroHintID.allCases {
            defaults.removeObject(forKey: hint.storageKey)
        }
        defaults.set(false, forKey: Self.liveContainerDismissedKey)
        activePresentedID = nil
        lastDismissedAt = nil
        dismissed.removeAll()
        resetGeneration &+= 1
    }
}

/// Apple TipKit-style anchored popover micro-hint.
/// On iOS 16.4+, presents a native compact popover with an arrow pointing to the anchored control
/// (automatic Liquid Glass styling on iOS 26/27, zero layout shift, dismisses on outside tap or `×`).
/// On iOS 16.0–16.3, passes content through untouched to avoid distorting toolbars and chips.
extension View {
    @ViewBuilder
    func microHintPopover(
        id: MicroHintID,
        message: LocalizedStringKey,
        symbol: String = "lightbulb",
        arrowEdge: Edge = .top,
        inToolbar: Bool = false,
        when condition: Bool = true
    ) -> some View {
        if #available(iOS 16.4, *) {
            modifier(MicroHintPopover164Modifier(
                id: id,
                message: message,
                symbol: symbol,
                arrowEdge: arrowEdge,
                inToolbar: inToolbar,
                condition: condition
            ))
        } else {
            modifier(MicroHintFallback160Modifier(
                id: id,
                message: message,
                symbol: symbol,
                condition: condition
            ))
        }
    }
}

@available(iOS 16.4, *)
private struct MicroHintPopover164Modifier: ViewModifier {
    let id: MicroHintID
    let message: LocalizedStringKey
    let symbol: String
    let arrowEdge: Edge
    let inToolbar: Bool
    let condition: Bool

    @ObservedObject private var hints = MicroHintStore.shared
    @State private var isOnScreen = false
    @State private var isInViewport = false

    private var isPresentedBinding: Binding<Bool> {
        Binding(
            get: {
                isOnScreen
                    && isInViewport
                    && condition
                    && hints.activePresentedID == id
                    && hints.isVisible(id)
                    && !hints.isModalBlockingHints
            },
            set: { next in
                if !next && hints.activePresentedID == id {
                    if isOnScreen && isInViewport {
                        hints.dismiss(id)
                    } else {
                        hints.relinquish(id)
                    }
                }
            }
        )
    }

    private var triggerKey: String {
        "\(isOnScreen)-\(isInViewport)-\(condition)-\(hints.isVisible(id))-\(hints.resetGeneration)"
    }

    private static func activeViewportMetrics() -> (bounds: CGRect, safeTop: CGFloat, safeBottom: CGFloat) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        if let window = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first {
            return (window.bounds, window.safeAreaInsets.top, window.safeAreaInsets.bottom)
        }
        return (CGRect(x: 0, y: 0, width: 390, height: 844), 47, 34)
    }

    func body(content: Content) -> some View {
        content
            .background {
                if hints.isVisible(id) {
                    Color.clear
                        .allowsHitTesting(false)
                        .onAppear { isOnScreen = true }
                        .onDisappear {
                            isOnScreen = false
                            isInViewport = false
                            hints.relinquish(id)
                        }
                        .compatibleOnGeometryChange(for: Bool.self) { proxy in
                            let frame = proxy.frame(in: .global)
                            let metrics = Self.activeViewportMetrics()
                            let viewport = metrics.bounds
                            let topClearance: CGFloat = inToolbar
                                ? max(metrics.safeTop - 8, 8)
                                : (metrics.safeTop + (viewport.height < 460 ? 28 : 42))
                            let bottomClearance: CGFloat = metrics.safeBottom + (viewport.height < 460 ? 28 : 54)
                            return frame.width > 1
                                && frame.height > 1
                                && frame.maxY > viewport.minY + topClearance
                                && frame.minY < viewport.maxY - bottomClearance
                                && frame.maxX > viewport.minX
                                && frame.minX < viewport.maxX
                        } action: { visible in
                            isInViewport = visible
                            if !visible && hints.activePresentedID == id {
                                hints.relinquish(id)
                            }
                        }
                        .task(id: triggerKey) {
                            guard isOnScreen, isInViewport, condition, hints.isVisible(id) else {
                                if !condition || !isOnScreen || !isInViewport {
                                    hints.relinquish(id)
                                }
                                return
                            }
                            // Wait for push/tab/scroll transition to settle before presenting the popover.
                            try? await Task.sleep(nanoseconds: 450_000_000)
                            guard !Task.isCancelled, isOnScreen, isInViewport, condition, hints.isVisible(id) else { return }
                            _ = hints.requestPresent(id)
                        }
                        .popover(
                            isPresented: isPresentedBinding,
                            attachmentAnchor: .rect(.bounds),
                            arrowEdge: arrowEdge
                        ) {
                            MicroHintPopoverBubble(id: id, message: message, symbol: symbol) {
                                UX.tapSoft()
                                hints.dismiss(id)
                            }
                            .presentationCompactAdaptation(.popover)
                        }
                }
            }
    }
}

@available(iOS 16.4, *)
private struct MicroHintPopoverBubble: View {
    let id: MicroHintID
    let message: LocalizedStringKey
    let symbol: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 18, height: 20, alignment: .center)
                .accessibilityHidden(true)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
            .accessibilityIdentifier("microhint.dismiss.\(id.rawValue)")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .frame(minWidth: 210, idealWidth: 248, maxWidth: 272, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("microhint.\(id.rawValue)")
    }
}

/// iOS 16.0–16.3 fallback: intentionally passes content through untouched so toolbar
/// items, filter chips, and segmented controls never distort before `.presentationCompactAdaptation`.
private struct MicroHintFallback160Modifier: ViewModifier {
    let id: MicroHintID
    let message: LocalizedStringKey
    let symbol: String
    let condition: Bool

    func body(content: Content) -> some View {
        content
    }
}
