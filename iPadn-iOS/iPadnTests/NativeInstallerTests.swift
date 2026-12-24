import XCTest
@testable import iPadn

final class NativeInstallerTests: XCTestCase {
    private func plist(_ value: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    }

    func testPairingFileValidationMatchesOSVersionFormat() throws {
        let key = Data(repeating: 7, count: 32)
        let ios174 = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)
        let ios165 = OperatingSystemVersion(majorVersion: 16, minorVersion: 5, patchVersion: 0)
        let rppairing = try plist(["public_key": key, "private_key": key, "identifier": "host"])
        let classic = try plist([
            "HostCertificate": Data(repeating: 1, count: 16),
            "HostPrivateKey": Data(repeating: 2, count: 16),
            "RootCertificate": Data(repeating: 3, count: 16),
            "DeviceCertificate": Data(repeating: 4, count: 16),
            "HostID": "HOST-1",
            "SystemBUID": "BUID-1"
        ])

        XCTAssertEqual(NativeInstaller.detectPairingFileFormat(rppairing), .remotePairing)
        XCTAssertEqual(NativeInstaller.detectPairingFileFormat(classic), .classicLockdown)

        // iOS 17.4+ accepts both RPPairing (loopback) and classic lockdown (Wi-Fi direct).
        XCTAssertEqual(try NativeInstaller.validatePairingFile(rppairing, for: ios174), .remote)
        XCTAssertEqual(try NativeInstaller.validatePairingFile(plist(["public_key": key, "private_key": key, "identifier": "host", "alt_irk": Data(count: 16)]), for: ios174), .remote)
        XCTAssertEqual(try NativeInstaller.validatePairingFile(classic, for: ios174), .classic)

        // iOS 16.0–17.3 requires classic lockdown pairing file.
        XCTAssertEqual(try NativeInstaller.validatePairingFile(classic, for: ios165), .classic)
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(rppairing, for: ios165)) { error in
            XCTAssertTrue(error.localizedDescription.contains("17.4+"))
        }

        // Malformed files and incomplete classic pair records are rejected on all versions.
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(Data("not a plist".utf8), for: ios174))
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(plist(["public_key": Data(count: 31), "private_key": key, "identifier": "host"]), for: ios174))
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(plist(["public_key": key, "private_key": key, "identifier": ""]), for: ios174))
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(plist(["public_key": key, "identifier": "host"]), for: ios174))
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(Data(count: 64 * 1024 + 1), for: ios174))
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(plist(["HostCertificate": Data(count: 8), "HostID": "x"]), for: ios174)) { error in
            XCTAssertTrue(error.localizedDescription.contains("经典配对"))
        }
        XCTAssertThrowsError(try NativeInstaller.validatePairingFile(plist(["HostCertificate": Data(count: 8), "HostID": "x"]), for: ios165)) { error in
            XCTAssertTrue(error.localizedDescription.contains("经典配对"))
        }
    }

    func testLookupReplyDistinguishesStoreManifestAndMissingApps() throws {
        let store = try NativeInstaller.lookupResult(from: Data(#"{"ok":true,"app":{"installed":true,"version":"26.1.4","build":"59151816","signer":"Apple iPhone OS Application Signing","placeholder":false,"store_item_id":"477537958","store_version_id":"894270367","has_purchase_record":true,"manifest_install":false}}"#.utf8))
        XCTAssertTrue(store.recognisedByAppStore)
        XCTAssertEqual(store.version, "26.1.4")
        XCTAssertEqual(store.storeItemID, "477537958")

        let manifest = try NativeInstaller.lookupResult(from: Data(#"{"ok":true,"app":{"installed":true,"version":"3.20.1","store_item_id":null,"store_version_id":null,"has_purchase_record":false,"manifest_install":true}}"#.utf8))
        XCTAssertTrue(manifest.installed)
        XCTAssertFalse(manifest.recognisedByAppStore)

        let missing = try NativeInstaller.lookupResult(from: Data(#"{"ok":true,"app":{"installed":false}}"#.utf8))
        XCTAssertFalse(missing.installed)
        XCTAssertFalse(missing.recognisedByAppStore)

        // A reply without an app must not read as "not installed".
        XCTAssertThrowsError(try NativeInstaller.lookupResult(from: Data(#"{"ok":true}"#.utf8)))
        XCTAssertThrowsError(try NativeInstaller.lookupResult(from: Data("garbage".utf8)))
    }

    func testInstallReplyReportsUpgradeFailureStageAndCancellation() throws {
        let upgraded = try NativeInstaller.installResult(from: Data(#"{"ok":true,"upgraded":true,"before":{"installed":true},"after":{"installed":true,"store_item_id":"1","has_purchase_record":true,"manifest_install":false}}"#.utf8))
        XCTAssertTrue(upgraded.upgraded)
        XCTAssertEqual(upgraded.after?.recognisedByAppStore, true)

        // The final lookup is best effort: a missing result is not a failure.
        let fresh = try NativeInstaller.installResult(from: Data(#"{"ok":true,"upgraded":false,"before":{"installed":false},"after":null}"#.utf8))
        XCTAssertFalse(fresh.upgraded)
        XCTAssertNil(fresh.after)

        XCTAssertThrowsError(try NativeInstaller.installResult(from: Data(#"{"ok":false,"stage":"pairing","message":"PairVerifyFailed"}"#.utf8))) { error in
            XCTAssertEqual(error as? NativeInstaller.Failure, NativeInstaller.Failure(stage: "pairing", detail: "PairVerifyFailed"))
            XCTAssertTrue(error.localizedDescription.contains("配对文件"))
        }
        XCTAssertThrowsError(try NativeInstaller.installResult(from: Data(#"{"ok":false,"stage":"cancelled","message":"cancelled"}"#.utf8))) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testPairingEventsAndReplyAreParsedStrictly() throws {
        let ready = NativeInstaller.readyEvent(from: Data(#"{"port":53211,"identifier":"ABC","txt":{"name":"iPadn","flags":"1"}}"#.utf8))
        XCTAssertEqual(ready, .ready(port: 53211, identifier: "ABC", txt: ["name": "iPadn", "flags": "1"]))
        XCTAssertNil(NativeInstaller.readyEvent(from: Data(#"{"port":0,"identifier":"ABC","txt":{}}"#.utf8)))
        XCTAssertNil(NativeInstaller.readyEvent(from: Data(#"{"port":53211,"identifier":"","txt":{}}"#.utf8)))

        let file = Data("pairing".utf8)
        let reply = Data(#"{"ok":true,"device_name":"iPhone","pairing_file":"\#(file.base64EncodedString())"}"#.utf8)
        XCTAssertEqual(try NativeInstaller.pairingFile(fromReply: reply), file)
        XCTAssertThrowsError(try NativeInstaller.pairingFile(fromReply: Data(#"{"ok":true}"#.utf8)))
        XCTAssertThrowsError(try NativeInstaller.pairingFile(fromReply: Data(#"{"ok":false,"stage":"cancelled","message":""}"#.utf8))) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(NativeInstaller.message(stage: "timeout", detail: "").contains("5 分钟"))
    }

    func testFailureMessagesNameWhatTheUserCanFix() {
        XCTAssertTrue(NativeInstaller.message(stage: "connect", detail: "timed out").contains("LocalDevVPN"))
        XCTAssertTrue(NativeInstaller.message(stage: "pairing", detail: "timed out").contains("无需反复重新配对"))
        XCTAssertTrue(NativeInstaller.message(stage: "pairing", detail: "PairVerifyFailed").contains("配对码"))
        XCTAssertTrue(NativeInstaller.message(stage: "install", detail: "ApplicationVerificationFailed").contains("验证"))
        XCTAssertTrue(NativeInstaller.message(stage: "install", detail: "DowngradeError").contains("降级"))
        XCTAssertTrue(NativeInstaller.message(stage: "upload", detail: "NoSpace").contains("存储空间"))
        // Unknown stages still surface the detail instead of hiding it.
        XCTAssertTrue(NativeInstaller.message(stage: "mystery", detail: "E42").contains("E42"))
    }

    func testNativeInstallationIsOptInAndKeepsTheOtherMethodChoice() throws {
        // Settings saved by earlier versions have no such key.
        var settings = try JSONDecoder().decode(ToolSettings.self, from: Data(#"{"automaticInstallation":false,"localInstallation":true}"#.utf8))
        XCTAssertFalse(settings.nativeInstallation)
        XCTAssertEqual(settings.installationMethodTitle, "本机证书")

        settings.nativeInstallation = true
        let restored = try JSONDecoder().decode(ToolSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(restored.nativeInstallation)
        XCTAssertFalse(restored.automaticInstallation)
        XCTAssertTrue(restored.localInstallation)
        // Without the library (simulator, builds without it) the choice
        // falls back to the method chosen before.
        XCTAssertEqual(restored.usesNativeInstallation, NativeInstaller.isAvailable)
        XCTAssertEqual(restored.installationMethodTitle, NativeInstaller.isAvailable ? "原生安装" : "本机证书")
    }

    @MainActor
    func testOnDevicePairingPrefersLiveActivityOverSystemNotificationsAndFormatsCode() {
        XCTAssertFalse(OnDevicePairing.shouldSendFallbackNotification(hasActiveLiveActivity: true))
        XCTAssertTrue(OnDevicePairing.shouldSendFallbackNotification(hasActiveLiveActivity: false))
        XCTAssertEqual(OnDevicePairing.formattedCode("482913"), "482 913")
        XCTAssertEqual(OnDevicePairing.formattedCode("12345"), "12345")

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        for step in 1...3 {
            XCTAssertEqual(
                OnDevicePairing.activityStaleDate(forStep: step, now: now),
                now.addingTimeInterval(OnDevicePairing.activityLifetime)
            )
        }
        XCTAssertNil(OnDevicePairing.activityStaleDate(forStep: 4, now: now))
        XCTAssertNil(OnDevicePairing.activityStaleDate(forStep: 0, now: now))

        if #available(iOS 16.2, *) {
            XCTAssertNotNil(OnDevicePairing.alertConfiguration(step: 1))
            XCTAssertNotNil(OnDevicePairing.alertConfiguration(step: 2))
            XCTAssertNotNil(OnDevicePairing.alertConfiguration(step: 3, code: "482913"))
            XCTAssertNotNil(OnDevicePairing.alertConfiguration(step: 4))
            XCTAssertNotNil(OnDevicePairing.alertConfiguration(step: 0, message: "timeout"))
        }
        // Step 2 updates quietly so ActivityKit's Dynamic Island alert budget stays reserved for Step 3 (PIN).
        XCTAssertTrue(OnDevicePairing.shouldAlertLiveActivity(forStep: 1))
        XCTAssertFalse(OnDevicePairing.shouldAlertLiveActivity(forStep: 2))
        XCTAssertTrue(OnDevicePairing.shouldAlertLiveActivity(forStep: 3))
        XCTAssertTrue(OnDevicePairing.shouldAlertLiveActivity(forStep: 4))

        // Step 3 must wait out audiomxd's cooldown when audio was recently paused,
        // even inside the initial 24s window, so the PIN banner is never dropped.
        let started = Date(timeIntervalSince1970: 1_700_000_000)
        let pausedAt = started.addingTimeInterval(15)
        let step3Wait = BackgroundKeepAlive.mediaAssertionWaitSeconds(
            releasedAt: pausedAt,
            activityStartedAt: started,
            allowLaunchGrantBypass: false,
            resumedInBackground: false,
            now: started.addingTimeInterval(16)
        )
        XCTAssertGreaterThan(step3Wait, 4.0)

        // Once 5.4s have elapsed since pausing audio at handoff, Step 3 waits 0s.
        let clearedWait = BackgroundKeepAlive.mediaAssertionWaitSeconds(
            releasedAt: started.addingTimeInterval(2),
            activityStartedAt: started,
            allowLaunchGrantBypass: false,
            resumedInBackground: false,
            now: started.addingTimeInterval(10)
        )
        XCTAssertEqual(clearedWait, 0, accuracy: 0.001)
    }

    func testPhaseIsCancellableDistinguishesTransferFromSystemInstall() {
        XCTAssertTrue(NativeInstaller.Phase.connecting.isCancellable)
        XCTAssertTrue(NativeInstaller.Phase.uploading(0).isCancellable)
        XCTAssertTrue(NativeInstaller.Phase.uploading(0.99).isCancellable)
        XCTAssertFalse(NativeInstaller.Phase.installing(0).isCancellable)
        XCTAssertFalse(NativeInstaller.Phase.installing(0.5).isCancellable)
    }

    func testRemotePairingPortCacheRespectsDiscoveryAndFallbackTTLs() {
        let cache = RemotePairingPort.Cache(discoveryTTL: 60, fallbackTTL: 8)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        cache.store(port: 54321, fromDiscovery: true, now: t0)
        XCTAssertEqual(cache.freshEntry(now: t0.addingTimeInterval(59))?.port, 54321)
        XCTAssertNil(cache.freshEntry(now: t0.addingTimeInterval(60)))

        cache.store(port: 62078, fromDiscovery: false, now: t0)
        XCTAssertEqual(cache.freshEntry(now: t0.addingTimeInterval(7))?.port, 62078)
        XCTAssertNil(cache.freshEntry(now: t0.addingTimeInterval(8)))

        cache.store(port: 54321, fromDiscovery: true, now: t0)
        cache.invalidate()
        XCTAssertNil(cache.freshEntry(now: t0))
    }

    func testNativeInstallerSupportsClassicLockdownOn16To17Point3AndRSDOn17Point4Plus() {
        let ios157 = OperatingSystemVersion(majorVersion: 15, minorVersion: 7, patchVersion: 0)
        let ios160 = OperatingSystemVersion(majorVersion: 16, minorVersion: 0, patchVersion: 0)
        let ios164 = OperatingSystemVersion(majorVersion: 16, minorVersion: 4, patchVersion: 0)
        let ios173 = OperatingSystemVersion(majorVersion: 17, minorVersion: 3, patchVersion: 1)
        let ios174 = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)
        let ios180 = OperatingSystemVersion(majorVersion: 18, minorVersion: 0, patchVersion: 0)
        let ios270 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)

        XCTAssertFalse(NativeInstaller.isSystemVersionSupported(ios157))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios160))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios164))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios173))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios174))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios180))
        XCTAssertTrue(NativeInstaller.isSystemVersionSupported(ios270))

        XCTAssertFalse(NativeInstaller.usesRemotePairing(ios160))
        XCTAssertFalse(NativeInstaller.usesRemotePairing(ios164))
        XCTAssertFalse(NativeInstaller.usesRemotePairing(ios173))
        XCTAssertTrue(NativeInstaller.usesRemotePairing(ios174))
        XCTAssertTrue(NativeInstaller.usesRemotePairing(ios180))
        XCTAssertTrue(NativeInstaller.usesRemotePairing(ios270))
    }

    func testRemotePairingPortRejectsPeerLANAddresses() {
        let local: Set<String> = ["127.0.0.1", "::1", "192.168.1.42", "10.7.0.1", "fe80::1"]
        XCTAssertTrue(RemotePairingPort.isLocalAddress("127.0.0.1", localAddresses: local))
        XCTAssertTrue(RemotePairingPort.isLocalAddress("::1", localAddresses: local))
        XCTAssertTrue(RemotePairingPort.isLocalAddress("::ffff:192.168.1.42", localAddresses: local))
        XCTAssertTrue(RemotePairingPort.isLocalAddress("fe80:0:0:0::1%en0", localAddresses: local))
        XCTAssertTrue(RemotePairingPort.isLocalAddress("10.7.0.1", localAddresses: local))
        XCTAssertFalse(RemotePairingPort.isLocalAddress("192.168.1.99", localAddresses: local))
        XCTAssertFalse(RemotePairingPort.isLocalAddress("fe80::dead:beef%en0", localAddresses: local))
        XCTAssertFalse(RemotePairingPort.isLocalAddress("", localAddresses: local))
    }

    func testNativeInstallerIdleCancelAndUnavailableBlockingRunnerDoesNotDeadlock() async {
        // Calling cancel() when no native install is active must be an idempotent no-op.
        NativeInstaller.cancel()

        if !NativeInstaller.isAvailable {
            do {
                _ = try await NativeInstaller.lookup(bundleID: "com.example.missing")
                XCTFail("Unavailable NativeInstaller component must throw")
            } catch {
                XCTAssertFalse(error.localizedDescription.isEmpty)
            }
        }
    }

    @MainActor
    func testInstalledAppCatalogVerifiesAuthoritativeExternalVersionIDForMismatchedVersionSchemes() async {
        // ICBC reports CFBundleShortVersionString "3.1.60" locally while App Store displays "11.1.1.1.0",
        // yet both share the exact same softwareVersionExternalIdentifier ("895799939").
        let icbcListing = StoreApp(
            id: "423514795",
            name: "中国工商银行",
            bundleID: "com.icbc.iphoneclient",
            version: "11.1.1.1.0",
            externalVersionID: nil
        )
        let catalog = InstalledAppCatalog(
            fetch: { _, _ in ["423514795": icbcListing] },
            fetchExternalVersionIDs: { ids, _ in
                XCTAssertEqual(ids, ["423514795"])
                return ["423514795": "895799939"]
            }
        )
        await catalog.load(
            ids: ["423514795"],
            country: "CN",
            installedCandidates: ["423514795": (version: "3.1.60", versionID: "895799939")]
        )
        var installed = NativeInstaller.InstalledApp(installed: true)
        installed.bundleID = "com.icbc.iphoneclient"
        installed.version = "3.1.60"
        installed.storeItemID = "423514795"
        installed.storeVersionID = "895799939"
        let resolved = catalog.listing(for: installed)
        XCTAssertEqual(resolved?.externalVersionID, "895799939")
        XCTAssertFalse(InstalledAppsView.isUpdate(resolved!, installed: "3.1.60", versionID: "895799939"))
        XCTAssertTrue(InstalledAppsView.isUpdate(resolved!, installed: "3.1.60", versionID: "890000000"))
    }

    func testDiskUsageProfilesAndUninstallReplyParsing() throws {
        let app = try NativeInstaller.lookupResult(from: Data(#"{"ok":true,"app":{"installed":true,"bundle_id":"com.example.demo","version":"1.2.3","static_disk_usage":104857600,"dynamic_disk_usage":20971520}}"#.utf8))
        XCTAssertEqual(app.staticDiskUsage, 104_857_600)
        XCTAssertEqual(app.dynamicDiskUsage, 20_971_520)
        XCTAssertEqual(app.totalDiskUsage, 125_829_120)

        let futureEpoch = Date().timeIntervalSince1970 + 10 * 86_400
        let profilesJSON = #"{"ok":true,"profiles":[{"uuid":"1111-2222","name":"Dev Profile","team_name":"Test Team","team_id":"ABCDE12345","app_id_name":"Demo","application_identifier":"ABCDE12345.com.example.demo","creation_date":1700000000,"expiration_date":\#(futureEpoch),"provisions_all_devices":false,"is_xcode_managed":false,"app_groups":["group.demo.1"],"entitlement_count":4}]}"#
        let profiles = try NativeInstaller.profilesResult(from: Data(profilesJSON.utf8))
        XCTAssertEqual(profiles.count, 1)
        XCTAssertEqual(profiles[0].uuid, "1111-2222")
        XCTAssertFalse(profiles[0].isExpired)
        XCTAssertEqual(profiles[0].appGroups, ["group.demo.1"])

        let uninstall = try NativeInstaller.uninstallResult(from: Data(#"{"ok":true,"removed":["com.example.a"],"failed":[{"bundle_id":"com.example.b","message":"NotFound"}]}"#.utf8))
        XCTAssertEqual(uninstall.removed, ["com.example.a"])
        XCTAssertEqual(uninstall.failed.count, 1)
        XCTAssertEqual(uninstall.failed[0].bundleID, "com.example.b")
    }

    func testWebhookAndSideloadHandoffBuildersAndSettingsCompat() throws {
        XCTAssertNil(WebhookNotificationService.normalizedTemplate("ftp://example.com"))
        XCTAssertNil(WebhookNotificationService.normalizedTemplate("not-a-url"))
        XCTAssertNotNil(WebhookNotificationService.normalizedTemplate("https://api.day.app/AbCdEfGhIjKlMnOpQrSt"))

        let barkReq = try WebhookNotificationService.buildRequest(
            template: "https://api.day.app/AbCdEfGhIjKlMnOpQrSt",
            event: .testFlight,
            title: "Hello",
            body: "World",
            linkURL: nil
        )
        XCTAssertEqual(barkReq.httpMethod, "POST")
        let barkObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(barkReq.httpBody)) as? [String: Any])
        XCTAssertEqual(barkObj["group"] as? String, "iPadn")

        let tplReq = try WebhookNotificationService.buildRequest(
            template: "https://push.example.com/send?t={title}&b={body}&e={event}",
            event: .watch,
            title: "Price Drop",
            body: "50% off",
            linkURL: nil
        )
        XCTAssertEqual(tplReq.httpMethod, "GET")
        XCTAssertTrue(tplReq.url?.absoluteString.contains("Price%20Drop") == true)

        let local = URL(string: "http://127.0.0.1:54321/tok/files/key/Demo.ipa")!
        XCTAssertEqual(SideloadTool.feather.installURL(for: local)?.absoluteString, "feather://install/http://127.0.0.1:54321/tok/files/key/Demo.ipa")
        XCTAssertEqual(SideloadTool.ksign.installURL(for: local)?.absoluteString, "ksign://install/http://127.0.0.1:54321/tok/files/key/Demo.ipa")
        XCTAssertTrue(SideloadTool.sidestore.installURL(for: local)?.absoluteString.hasPrefix("sidestore://install?url=") == true)
        XCTAssertTrue(SideloadTool.altstore.installURL(for: local)?.absoluteString.hasPrefix("altstore://install?url=") == true)

        let legacy = try JSONDecoder().decode(ToolSettings.self, from: Data(#"{}"#.utf8))
        XCTAssertFalse(legacy.webhookEnabled)
        XCTAssertTrue(legacy.tfExpiryNotifications)
        XCTAssertFalse(legacy.autoSelectAccountByRegion)
    }

    func testCode46FallbackOutcomeAndFullDiagnosticLogFormatting() throws {
        let outcome = try NativeInstaller.installResult(from: Data(#"{"ok":true,"upgraded":true,"fallback":"install_after_code46","after":{"installed":true,"bundle_id":"com.example.demo","version":"2.0","placeholder":false,"demoted":false}}"#.utf8))
        XCTAssertTrue(outcome.upgraded)
        XCTAssertEqual(outcome.fallback, "install_after_code46")
        XCTAssertEqual(outcome.after?.version, "2.0")
        XCTAssertEqual(outcome.after?.demoted, false)

        let longCode46 = #"UnknownErrorType("APIInternalError (Error Domain=IXErrorDomain Code=46 \"A coordinated app install already exists for [com.deepseek.[REDACTED][system-defined]] with scope IXCoordinatorScopeGlobal (creator App Store) but request by mobile_installation_proxy had scope requirement IXCoordinatorScopeRequirementRequired\") [before: installed=true placeholder=false demoted=false; install-fallback: same]")"#
        let formatted = NativeInstaller.sanitizedLogDetail(longCode46)
        XCTAssertTrue(formatted.contains("IXCoordinatorScopeGlobal"))
        XCTAssertTrue(formatted.contains("install-fallback: same"))
        XCTAssertLessThanOrEqual(formatted.count, 801)

        let msg = NativeInstaller.message(stage: "install", detail: longCode46, bundleID: "com.deepseek.chat")
        XCTAssertTrue(msg.contains("Code 46"))
        XCTAssertTrue(msg.contains("App Store"))

        let appStoreConflict = NativeInstaller.parseCode46Conflict(stage: "install", detail: longCode46)
        XCTAssertEqual(appStoreConflict?.creator, .appStore)
        XCTAssertEqual(appStoreConflict?.installed, true)
        XCTAssertEqual(appStoreConflict?.placeholder, false)
        XCTAssertEqual(appStoreConflict?.demoted, false)
        XCTAssertEqual(appStoreConflict?.mayEraseUserData, true)

        let placeholderOnly = NativeInstaller.parseCode46Conflict(
            stage: "install",
            detail: #"Error Domain=IXErrorDomain Code=46 "A coordinated app install already exists for [com.google.one] with scope IXCoordinatorScopeGlobal (creator App Store)" [before: installed=true placeholder=true demoted=false]"#
        )
        XCTAssertEqual(placeholderOnly?.creator, .appStore)
        // Conservative data-safety: iOS may report IsPlaceholder=true during an in-progress
        // App Store update of an installed app, so always warn before uninstalling unless installed=false.
        XCTAssertEqual(placeholderOnly?.mayEraseUserData, true)

        let notInstalled = NativeInstaller.parseCode46Conflict(
            stage: "install",
            detail: #"Error Domain=IXErrorDomain Code=46 "A coordinated app install already exists for [com.google.one] with scope IXCoordinatorScopeGlobal (creator App Store)" [before: installed=false placeholder=false demoted=false]"#
        )
        XCTAssertEqual(notInstalled?.creator, .appStore)
        XCTAssertEqual(notInstalled?.mayEraseUserData, false)

        let demotedCloud = NativeInstaller.parseCode46Conflict(
            stage: "install",
            detail: #"Error Domain=IXErrorDomain Code=46 "A coordinated app install already exists for [com.google.one] with scope IXCoordinatorScopeGlobal (creator MobileBackup)" [before: installed=true placeholder=true demoted=true]"#
        )
        XCTAssertEqual(demotedCloud?.creator, .mobileBackup)
        XCTAssertEqual(demotedCloud?.mayEraseUserData, true)
        XCTAssertTrue(NativeInstaller.message(stage: "install", detail: #"IXErrorDomain Code=46 (creator MobileBackup)"#).contains("iCloud"))

        XCTAssertNil(NativeInstaller.parseCode46Conflict(stage: "upload", detail: "IXErrorDomain Code=46"))
        XCTAssertNil(NativeInstaller.parseCode46Conflict(stage: "install", detail: "ApplicationVerificationFailed"))
    }

    func testSponsorUpdateSigningAndStatusParsing() throws {
        let sig = SponsorUpdateService.requestSignature(
            method: "POST",
            path: "/v1/bind",
            timestamp: "1700000000",
            nonce: "abcdef123456",
            body: Data("{\"mode\":\"code\"}".utf8),
            token: "test-secret-token"
        )
        XCTAssertEqual(sig.count, 64)
        XCTAssertEqual(
            sig,
            SponsorUpdateService.requestSignature(
                method: "POST",
                path: "/v1/bind",
                timestamp: "1700000000",
                nonce: "abcdef123456",
                body: Data("{\"mode\":\"code\"}".utf8),
                token: "test-secret-token"
            )
        )

        let replyJSON = #"{"ok":true,"device_token":"tok-123","sponsor_hint":"2026****8899","device_count":1,"device_limit":3,"available_version":"2.5.3","package_size":61400000,"devices":[{"device_id":"dev-1","device_name":"iPhone · iOS 27.0","bound_at":1700000000,"last_seen_at":1700000100,"is_current":true}]}"#
        let parsed = try SponsorUpdateService.parseStatusReply(Data(replyJSON.utf8))
        XCTAssertEqual(parsed.token, "tok-123")
        XCTAssertEqual(parsed.status.sponsorHint, "2026****8899")
        XCTAssertEqual(parsed.status.deviceCount, 1)
        XCTAssertEqual(parsed.status.deviceLimit, 3)
        XCTAssertEqual(parsed.status.devices.count, 1)
        XCTAssertTrue(parsed.status.devices[0].isCurrent)
    }
}
