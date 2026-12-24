import CoreLocation
import Foundation
import OSLog

private let locationKeepAliveLog = Logger(subsystem: "app.local.iPadn", category: "LocationKeepAlive")

/// Optional lowest-power background location keep-alive used strictly while a custom
/// ActivityKit download Live Activity or on-device pairing session is active, allowing
/// `liveactivitiesd` to accept local `activity.update()` calls past Apple's ~30-second
/// MediaPlayback restriction on iOS 16–27.
///
/// Privacy guarantee: coordinates are never read, stored, logged, or transmitted.
@MainActor
final class BackgroundLocationKeepAlive: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = BackgroundLocationKeepAlive()

    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var isRunning = false
    @Published private(set) var isPreferenceEnabled = false

    var onAuthorizationChange: (() -> Void)?

    private var managerStorage: CLLocationManager?
    private var leases: Set<String> = []

    private override init() {
        super.init()
        refreshAuthorizationStatus()
    }

    static var isBackgroundLocationDeclared: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        return modes.contains("location")
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    var canRun: Bool {
        Self.isBackgroundLocationDeclared && isAuthorized
    }

    var canUseForBackgroundTasks: Bool {
        isPreferenceEnabled && canRun
    }

    func setPreferenceEnabled(_ enabled: Bool) {
        isPreferenceEnabled = enabled
    }

    private func ensureManager() -> CLLocationManager {
        if let existing = managerStorage { return existing }
        let mgr = CLLocationManager()
        mgr.delegate = self
        mgr.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        mgr.distanceFilter = kCLDistanceFilterNone
        mgr.activityType = .other
        mgr.pausesLocationUpdatesAutomatically = false
        if Self.isBackgroundLocationDeclared {
            mgr.allowsBackgroundLocationUpdates = true
        }
        mgr.showsBackgroundLocationIndicator = false
        managerStorage = mgr
        authorizationStatus = mgr.authorizationStatus
        return mgr
    }

    func refreshAuthorizationStatus() {
        if let existing = managerStorage {
            authorizationStatus = existing.authorizationStatus
        } else {
            authorizationStatus = CLLocationManager().authorizationStatus
        }
    }

    func requestAuthorization() {
        guard Self.isBackgroundLocationDeclared else { return }
        let mgr = ensureManager()
        let status = mgr.authorizationStatus
        authorizationStatus = status
        if status == .notDetermined {
            mgr.requestWhenInUseAuthorization()
        }
    }

    func acquire(lease: String) {
        guard canRun else { return }
        leases.insert(lease)
        syncRunningState()
    }

    func release(lease: String) {
        leases.remove(lease)
        syncRunningState()
    }

    private func syncRunningState() {
        if !leases.isEmpty && canRun {
            guard !isRunning else { return }
            let mgr = ensureManager()
            mgr.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            mgr.pausesLocationUpdatesAutomatically = false
            mgr.allowsBackgroundLocationUpdates = true
            mgr.showsBackgroundLocationIndicator = false
            mgr.startUpdatingLocation()
            isRunning = true
            locationKeepAliveLog.notice("location keep-alive started (auth=\(self.authorizationStatus.rawValue), leases=\(self.leases.count))")
        } else if isRunning {
            managerStorage?.stopUpdatingLocation()
            isRunning = false
            locationKeepAliveLog.notice("location keep-alive stopped")
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if !self.isAuthorized {
                self.leases.removeAll()
                self.syncRunningState()
            }
            self.onAuthorizationChange?()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Intentionally empty: coordinates are immediately discarded and never accessed.
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Transient location errors are harmless; keep-alive remains active.
    }
}
