import LocalAuthentication
import SwiftUI
import UIKit

/// Face ID, Touch ID or the device passcode in front of iPadn (Settings ›
/// App Lock). The lock screen is its own window above everything, sheets
/// included, and also hides the app in the app switcher.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()

    enum Method { case faceID, touchID, passcode, unavailable }

    private static var cachedMethod: Method?

    /// Clears the cached biometry/passcode evaluation (called on scene foreground/background).
    static func invalidateMethodCache() {
        cachedMethod = nil
    }

    /// How this device can confirm its owner. Cached for the current foreground session
    /// to avoid repeated synchronous `LAContext.canEvaluatePolicy` IPCs in SwiftUI `body`.
    static var method: Method {
        if let cachedMethod { return cachedMethod }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            cachedMethod = .unavailable
            return .unavailable
        }
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let resolved: Method
        switch context.biometryType {
        case .faceID: resolved = .faceID
        case .touchID: resolved = .touchID
        default: resolved = .passcode
        }
        cachedMethod = resolved
        return resolved
    }

    static var unlockTitle: LocalizedStringKey {
        switch method {
        case .faceID: return "使用面容 ID 解锁"
        case .touchID: return "使用触控 ID 解锁"
        default: return "使用密码解锁"
        }
    }

    @Published private(set) var locked = false
    /// The system prompt makes the scene inactive; that is not leaving the app.
    private var authenticating = false
    private var leftAt: Date?
    private var windows: [ObjectIdentifier: UIWindow] = [:]
    private var sceneObservers: [NSObjectProtocol] = []
    private var lastActive = true
    private var lastBackground = false
    private var hasConfigured = false
    private var enabled = false
    private var delay: TimeInterval = 0
    private var appearance = "system"

    private init() {
        let names: [Notification.Name] = [
            UIScene.willConnectNotification,
            UIScene.didActivateNotification,
            UIScene.didDisconnectNotification
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateCover(active: self.lastActive, background: self.lastBackground)
                }
            }
            sceneObservers.append(token)
        }
    }

    /// Called with the settings at launch and whenever they change.
    func configure(enabled: Bool, delay: Int, appearance: String, launching: Bool) {
        let supported = Self.method != .unavailable
        self.enabled = enabled && supported
        self.delay = TimeInterval(max(0, delay))
        self.appearance = appearance
        if !self.enabled { locked = false }
        else if launching || !hasConfigured { locked = true }
        hasConfigured = true
        updateCover(active: lastActive, background: lastBackground)
        for cover in windows.values {
            cover.overrideUserInterfaceStyle = style
        }
    }

    /// Evaluates whether an incoming AppIntent / background entry must be
    /// blocked behind authentication (accounting for background lock delay).
    func shouldRequireUnlock() -> Bool {
        guard enabled, Self.method != .unavailable else { return false }
        if locked { return true }
        if let left = leftAt, Date().timeIntervalSince(left) >= delay {
            locked = true
            updateCover(active: lastActive, background: lastBackground)
            return true
        }
        if UIApplication.shared.applicationState != .active, delay == 0 {
            locked = true
            updateCover(active: lastActive, background: lastBackground)
            return true
        }
        return false
    }

    func sceneChanged(to phase: ScenePhase) {
        switch phase {
        case .background:
            Self.invalidateMethodCache()
            if leftAt == nil { leftAt = Date() }
            updateCover(active: false, background: true)
        case .inactive:
            updateCover(active: false, background: false)
        case .active:
            Self.invalidateMethodCache()
            if Self.method == .unavailable {
                locked = false
                leftAt = nil
                updateCover(active: true, background: false)
                return
            }
            // Only a return from the background asks again: the scene also
            // turns active when a cancelled prompt goes away.
            guard let left = leftAt else { updateCover(active: true, background: false); return }
            leftAt = nil
            if enabled, Date().timeIntervalSince(left) >= delay { locked = true }
            updateCover(active: true, background: false)
            if locked { Task { await unlock() } }
        @unknown default: break
        }
    }

    /// Asks for Face ID, Touch ID or the passcode.
    func authenticate(reason: String) async -> Bool {
        guard Self.method != .unavailable else { return false }
        guard !authenticating else { return false }
        authenticating = true
        defer { authenticating = false }
        let context = LAContext()
        context.localizedFallbackTitle = ""
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }

    #if DEBUG
    /// Screenshots of the lock screen without asking anyone to authenticate.
    func showPreview() {
        enabled = true
        locked = true
    }
    #endif

    func unlock() async {
        if Self.method == .unavailable {
            locked = false
            updateCover(active: true, background: false)
            return
        }
        guard locked, UIApplication.shared.applicationState == .active else { return }
        if await authenticate(reason: AppText.text("解锁 iPadn")) {
            locked = false
            updateCover(active: true, background: false)
        }
    }

    private var style: UIUserInterfaceStyle {
        switch appearance { case "light": return .light; case "dark": return .dark; default: return .unspecified }
    }

    private func updateCover(active: Bool, background: Bool = false) {
        lastActive = active
        lastBackground = background
        let visible = enabled && (locked || background || (!active && !authenticating))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let connectedIDs = Set(scenes.map { ObjectIdentifier($0) })

        for (id, cover) in windows where !connectedIDs.contains(id) {
            windows.removeValue(forKey: id)
            cover.isHidden = true
        }

        if visible {
            for scene in scenes {
                let id = ObjectIdentifier(scene)
                if let existing = windows[id] {
                    existing.overrideUserInterfaceStyle = style
                    if existing.isHidden {
                        if locked { existing.makeKeyAndVisible() }
                        else { existing.isHidden = false }
                    } else if locked && !existing.isKeyWindow {
                        existing.makeKey()
                    }
                } else {
                    let cover = UIWindow(windowScene: scene)
                    cover.windowLevel = .alert + 1
                    cover.overrideUserInterfaceStyle = style
                    let host = UIHostingController(rootView: AppLockScreen(lock: self))
                    host.view.backgroundColor = .systemBackground
                    cover.rootViewController = host
                    // Avoid stealing key-window focus during passive `.inactive` privacy shielding
                    // (e.g. iPad Split View divider drag, Stage Manager focus switch, or Duo fold/unfold).
                    if locked {
                        cover.makeKeyAndVisible()
                    } else {
                        cover.isHidden = false
                    }
                    windows[id] = cover
                }
            }
        } else if !windows.isEmpty {
            let activeCovers = windows
            windows.removeAll()
            for cover in activeCovers.values {
                cover.isHidden = true
                cover.windowScene?.windows.first { $0 !== cover && !$0.isHidden }?.makeKey()
            }
        }
    }
}

struct AppLockScreen: View {
    @ObservedObject var lock: AppLock
    @Environment(\.colorScheme) private var colorScheme
    @State private var shown = false
    /// The icon the Home Screen shows: its style, and its light or dark look.
    private let icon = AppIconService.shared.current
    private var brand: String { icon.style.preview }
    private var iconScheme: ColorScheme {
        switch icon.theme {
        case .light: return .light
        case .dark: return .dark
        case .automatic:
            guard #available(iOS 18, *) else { return .light }
            let style = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first(where: { $0.activationState == .foregroundActive })?.screen.traitCollection.userInterfaceStyle
                ?? UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first?.screen.traitCollection.userInterfaceStyle
            if let style { return style == .dark ? .dark : .light }
            return colorScheme
        }
    }
    private var symbol: String {
        switch AppLock.method {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        default: return "lock.open.fill"
        }
    }
    var body: some View {
        ZStack {
            background
            VStack(spacing: 0) {
                Spacer()
                VStack(spacing: 18) {
                    Image(brand).resizable().scaledToFit().frame(width: 92, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 92 * UX.iconCorner, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 92 * UX.iconCorner, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                        .environment(\.colorScheme, iconScheme)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.18), radius: 22, y: 10)
                        .accessibilityHidden(true)
                    Text(verbatim: "iPadn").font(.system(.largeTitle, design: .rounded).weight(.bold))
                    Label("已锁定", systemImage: "lock.fill")
                        .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.thinMaterial, in: Capsule())
                }
                .scaleEffect(shown ? 1 : 0.94).opacity(shown ? 1 : 0)
                Spacer()
                if lock.locked {
                    Button { Task { await lock.unlock() } } label: {
                        VStack(spacing: 12) {
                            Image(systemName: symbol).font(.system(size: 34, weight: .regular))
                                .frame(width: 76, height: 76)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                            Text(AppLock.unlockTitle).font(.subheadline.weight(.medium))
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("appLock.unlock")
                    .transition(.opacity)
                }
            }
            .padding(.bottom, 56)
        }
        .onAppear { withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { shown = true } }
    }

    /// A quiet wash of grey with the brand mark blurred far behind.
    private var background: some View {
        ZStack {
            Color(.systemBackground)
            LinearGradient(colors: [Color(.secondarySystemBackground), Color(.systemBackground)],
                           startPoint: .top, endPoint: .bottom)
            Image(brand).resizable().scaledToFit().frame(width: 420, height: 420)
                .environment(\.colorScheme, iconScheme)
                .blur(radius: 90).opacity(colorScheme == .dark ? 0.35 : 0.12)
                .offset(y: -120)
        }
        .ignoresSafeArea()
    }
}
