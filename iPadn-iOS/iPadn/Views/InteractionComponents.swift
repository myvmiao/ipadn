import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

private struct ActionConfirmationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let title: LocalizedStringKey
    let message: LocalizedStringKey?
    let detail: String?
    let confirmTitle: LocalizedStringKey
    let cancelTitle: LocalizedStringKey
    let destructive: Bool
    let action: () -> Void
    @State private var presentationToken = 0

    func body(content: Content) -> some View {
        let alertBinding = Binding<Bool>(
            get: { isPresented },
            set: { newValue in
                guard !newValue else { return }
                let token = presentationToken
                // Defer clearing the caller's binding by one main-actor turn so bindings backed
                // by optional state (`deleting != nil`) stay populated while the confirm button's
                // action closure runs, even if SwiftUI clears `isPresented` before firing it.
                Task { @MainActor in
                    if presentationToken == token && isPresented {
                        isPresented = false
                    }
                }
            }
        )
        content
            .compatibleOnChange(of: isPresented) { shown in
                if shown { presentationToken += 1 }
            }
            .alert(title, isPresented: alertBinding) {
                Button(cancelTitle, role: .cancel) {
                    presentationToken += 1
                    isPresented = false
                }
                Button(confirmTitle, role: destructive ? .destructive : nil) {
                    presentationToken += 1
                    if destructive { UX.tapLight() }
                    action()
                    isPresented = false
                }
            } message: {
                alertMessage
            }
    }

    @ViewBuilder
    private var alertMessage: some View {
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let message, !trimmedDetail.isEmpty {
            Text(message) + Text(verbatim: "\n\n" + trimmedDetail)
        } else if let message {
            Text(message)
        } else if !trimmedDetail.isEmpty {
            Text(verbatim: trimmedDetail)
        }
    }
}
extension View {
    func actionConfirmation(isPresented: Binding<Bool>, title: LocalizedStringKey, message: LocalizedStringKey? = nil, detail: String? = nil, confirmTitle: LocalizedStringKey, cancelTitle: LocalizedStringKey = "取消", destructive: Bool = true, action: @escaping () -> Void) -> some View {
        modifier(ActionConfirmationModifier(isPresented: isPresented, title: title, message: message, detail: detail, confirmTitle: confirmTitle, cancelTitle: cancelTitle, destructive: destructive, action: action))
    }
}

struct PackageDocumentPicker: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let completion: (Result<[URL], Error>) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard isPresented, coordinator.picker == nil else { return }
        // Providers disagree about the IPA UTI. Allow files here, then validate the
        // extension and archive contents in the import service instead of disabling IPAs.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .archive], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = coordinator
        coordinator.picker = picker
        DispatchQueue.main.async {
            guard coordinator.parent.isPresented, let root = host.view.window?.rootViewController else {
                coordinator.finish(.failure(ToolError.message(AppText.text("无法打开文件选择器，请重试。"))))
                return
            }
            var presenter = root
            while let next = presenter.presentedViewController { presenter = next }
            guard !presenter.isBeingDismissed, !(presenter is UIAlertController),
                  presenter.viewIfLoaded?.window != nil else {
                coordinator.finish(.failure(ToolError.message(AppText.text("无法打开文件选择器，请重试。"))))
                return
            }
            presenter.present(picker, animated: true)
            picker.presentationController?.delegate = coordinator
        }
    }

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: PackageDocumentPicker
        var picker: UIDocumentPickerViewController?
        init(_ parent: PackageDocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard controller === picker else { return }
            finish(.success(urls))
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            if controller === picker { finish(nil) }
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if presentationController.presentedViewController === picker { finish(nil) }
        }
        func finish(_ result: Result<[URL], Error>?) {
            guard let controller = picker else { return }
            picker = nil
            parent.isPresented = false
            guard let result else { return }
            // Defer opening details / dismissing the host sheet until UIKit is done.
            let complete = parent.completion
            Task { @MainActor in
                for _ in 0..<40 {
                    guard controller.presentingViewController != nil else { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                complete(result)
            }
        }
    }
}

/// UIKit `UIDocumentPickerViewController(..., asCopy: true)` wrapper used across
/// all import flows (pairing files, PKCS#12 certificates, and backups).
/// SwiftUI's `.fileImporter` always opens in-place (`asCopy: false`), which silently
/// fails to respond to taps in self-signed, enterprise-signed, and LiveContainer installs.
struct DocumentImportPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    var allowsMultipleSelection: Bool = false
    let onComplete: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        picker.presentationController?.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private let onComplete: ([URL]) -> Void
        private var finished = false

        init(onComplete: @escaping ([URL]) -> Void) { self.onComplete = onComplete }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !finished else { return }
            finished = true
            onComplete(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard !finished else { return }
            finished = true
            onComplete([])
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard !finished else { return }
            finished = true
            onComplete([])
        }
    }
}

/// Safely reads bytes from a picked or externally shared file URL (supporting
/// both `asCopy: true` local inbox copies and security-scoped FileProvider URLs),
/// and cleans up transient `tmp` / `Documents/Inbox` copies after reading.
enum DocumentImportReader {
    private struct SizeLimitExceeded: Error {}

    nonisolated static func readData(from url: URL, maxBytes: Int, tooLargeError: Error, cleanupCopy: Bool = true) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
            if cleanupCopy { cleanupImportedCopyIfTemporary(url) }
        }

        func readChecked(_ target: URL) throws -> Data {
            let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey])
            guard values.isSymbolicLink != true,
                  values.isDirectory != true,
                  values.isRegularFile == true else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            if let fileSize = values.fileSize, fileSize > maxBytes {
                throw SizeLimitExceeded()
            }
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if data.count > maxBytes {
                throw SizeLimitExceeded()
            }
            return data
        }

        var coordinatorError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { coordinatedURL in
            readResult = Result { try readChecked(coordinatedURL) }
        }
        if let readResult {
            switch readResult {
            case .success(let data):
                return data
            case .failure(is SizeLimitExceeded):
                throw tooLargeError
            case .failure:
                // Fall back to direct read if coordinated read failed on a local tmp/Inbox copy.
                do {
                    return try readChecked(url)
                } catch is SizeLimitExceeded {
                    throw tooLargeError
                } catch {
                    throw error
                }
            }
        }
        do {
            return try readChecked(url)
        } catch is SizeLimitExceeded {
            throw tooLargeError
        } catch {
            if let coordinatorError { throw coordinatorError }
            throw error
        }
    }

    nonisolated static func cleanupImportedCopyIfTemporary(_ url: URL) {
        guard url.isFileURL else { return }
        let name = url.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return }
        // Never follow or remove symlinks pointing outside transient import folders.
        if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { return }
        let fm = FileManager()
        let resolvedParent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
        let parentCheck = resolvedParent.hasSuffix("/") ? resolvedParent : resolvedParent + "/"

        func isInside(_ root: URL) -> Bool {
            let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            return resolvedFile.hasPrefix(prefix) && (resolvedParent == rootPath || parentCheck.hasPrefix(prefix))
        }

        if isInside(fm.temporaryDirectory) {
            try? fm.removeItem(at: url)
            return
        }
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let inbox = docs.appendingPathComponent("Inbox", isDirectory: true)
            if isInside(inbox) {
                try? fm.removeItem(at: url)
            }
        }
    }
}

/// Coordinates sequential modal/alert presentations after dismissing UIKit pickers
/// so iOS never silently drops an alert or full-screen cover mid-transition.
@MainActor
enum ModalPresentationGate {
    static var hasActiveModal: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController?
            .presentedViewController != nil
    }

    static func waitUntilDismissed(initialDelayNs: UInt64 = 160_000_000, maxPolls: Int = 24) async {
        try? await Task.sleep(nanoseconds: initialDelayNs)
        for _ in 0..<maxPolls {
            if Task.isCancelled { return }
            if !hasActiveModal { break }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
    }
}

/// Out-of-process UIKit photo picker (`PHPickerViewController`, iOS 14+).
/// Returns the selected `NSItemProvider` immediately so the sheet dismisses right away
/// without blocking open during iCloud downloads.
struct PhotoLibraryImagePicker: UIViewControllerRepresentable {
    let onPick: (NSItemProvider?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPick: (NSItemProvider?) -> Void
        private var finished = false

        init(onPick: @escaping (NSItemProvider?) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !finished else { return }
            finished = true
            let provider = results.first?.itemProvider
            Task { @MainActor [onPick] in
                onPick(provider)
            }
        }
    }

    private struct TooLargeMarker: Error {}

    private struct UncheckedProviderBox: @unchecked Sendable {
        let provider: NSItemProvider
    }

    /// Reads image bytes from a picked `NSItemProvider`, preferring `loadFileRepresentation`
    /// so files exceeding `maxBytes` are rejected before allocating memory.
    nonisolated static func loadImageData(
        from provider: NSItemProvider,
        maxBytes: Int = 25 * 1024 * 1024,
        tooLargeError: Error,
        unreadableError: Error
    ) async throws -> Data {
        let typeID = UTType.image.identifier
        let providerBox = UncheckedProviderBox(provider: provider)
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: Result<Data, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }

            providerBox.provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, fileError in
                if let url {
                    do {
                        let data = try DocumentImportReader.readData(
                            from: url,
                            maxBytes: maxBytes,
                            tooLargeError: TooLargeMarker(),
                            cleanupCopy: false
                        )
                        if !data.isEmpty {
                            finish(.success(data))
                            return
                        }
                    } catch is TooLargeMarker {
                        finish(.failure(tooLargeError))
                        return
                    } catch {
                        // Fall through to `loadDataRepresentation`.
                    }
                }
                providerBox.provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, dataError in
                    if let data, !data.isEmpty {
                        if data.count > maxBytes {
                            finish(.failure(tooLargeError))
                        } else {
                            finish(.success(data))
                        }
                    } else {
                        finish(.failure(dataError ?? fileError ?? unreadableError))
                    }
                }
            }
        }
    }
}

/// Interactive circular avatar crop / pan / pinch-zoom editor presented full-screen
/// so downward panning never fights SwiftUI's interactive sheet dismiss gesture.
struct AvatarCropView: UIViewControllerRepresentable {
    let image: UIImage
    let hasTransparency: Bool
    let onCancel: () -> Void
    let onConfirm: @MainActor (CGRect) async -> Void

    func makeUIViewController(context: Context) -> AvatarCropViewController {
        AvatarCropViewController(
            image: image,
            hasTransparency: hasTransparency,
            onCancel: onCancel,
            onConfirm: onConfirm
        )
    }

    func updateUIViewController(_ uiViewController: AvatarCropViewController, context: Context) {}
}

final class AvatarCropViewController: UIViewController, UIScrollViewDelegate {
    private static let maxZoomFactor: CGFloat = 5.0
    private static let doubleTapZoomFactor: CGFloat = 2.2

    private let image: UIImage
    private let hasTransparency: Bool
    private let onCancel: () -> Void
    private let onConfirm: @MainActor (CGRect) async -> Void

    private let alphaBackdropView = UIView()
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let overlayView = CropMaskOverlayView()

    private let titleLabel = UILabel()
    private let bottomBar = UIView()
    private let zoomOutIcon = UIImageView()
    private let zoomInIcon = UIImageView()
    private let zoomSlider = UISlider()
    private let zoomValueLabel = UILabel()
    private let cancelButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private let confirmButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var cropRect: CGRect = .zero
    private var baseScale: CGFloat = 1
    private var hasConfiguredInitialZoom = false
    private var lastLayoutSize: CGSize = .zero
    private var lastSafeInsets: UIEdgeInsets = .zero
    private var isAdjustingSlider = false
    private var isSaving = false

    init(
        image: UIImage,
        hasTransparency: Bool,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping @MainActor (CGRect) async -> Void
    ) {
        self.image = image
        self.hasTransparency = hasTransparency
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        if hasTransparency {
            alphaBackdropView.backgroundColor = UIColor(white: 0.16, alpha: 1)
            alphaBackdropView.isUserInteractionEnabled = false
            view.addSubview(alphaBackdropView)
        }

        scrollView.delegate = self
        scrollView.backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bounces = true
        scrollView.bouncesZoom = true
        scrollView.decelerationRate = .normal
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.clipsToBounds = true
        view.addSubview(scrollView)

        imageView.image = image
        imageView.contentMode = .scaleToFill
        imageView.frame = CGRect(origin: .zero, size: image.size)
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)
        scrollView.contentSize = image.size

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        overlayView.isUserInteractionEnabled = false
        view.addSubview(overlayView)

        titleLabel.text = AppText.text("移动和缩放")
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        configureBottomControls()
        view.accessibilityIdentifier = "avatar.crop-view"
    }

    private func configureBottomControls() {
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomBar)

        let iconConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        zoomOutIcon.image = UIImage(systemName: "minus.magnifyingglass", withConfiguration: iconConfig)
        zoomOutIcon.tintColor = UIColor.white.withAlphaComponent(0.72)
        zoomOutIcon.contentMode = .scaleAspectFit
        zoomOutIcon.setContentHuggingPriority(.required, for: .horizontal)

        zoomInIcon.image = UIImage(systemName: "plus.magnifyingglass", withConfiguration: iconConfig)
        zoomInIcon.tintColor = UIColor.white.withAlphaComponent(0.72)
        zoomInIcon.contentMode = .scaleAspectFit
        zoomInIcon.setContentHuggingPriority(.required, for: .horizontal)

        zoomSlider.minimumValue = 0
        zoomSlider.maximumValue = 1
        zoomSlider.value = 0
        zoomSlider.minimumTrackTintColor = .white
        zoomSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        zoomSlider.accessibilityLabel = AppText.text("缩放比例")
        zoomSlider.accessibilityIdentifier = "avatar.crop-slider"
        zoomSlider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        zoomSlider.addTarget(self, action: #selector(sliderChanged(_:)), for: .valueChanged)
        zoomSlider.addTarget(self, action: #selector(sliderTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        zoomValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        zoomValueLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        zoomValueLabel.textAlignment = .center
        zoomValueLabel.text = "1.0×"
        zoomValueLabel.translatesAutoresizingMaskIntoConstraints = false

        let sliderRow = UIStackView(arrangedSubviews: [zoomOutIcon, zoomSlider, zoomInIcon])
        sliderRow.axis = .horizontal
        sliderRow.alignment = .center
        sliderRow.spacing = 12
        sliderRow.translatesAutoresizingMaskIntoConstraints = false

        var cancelConfig = UIButton.Configuration.plain()
        cancelConfig.baseForegroundColor = .white
        cancelConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 4, bottom: 10, trailing: 12)
        cancelConfig.attributedTitle = AttributedString(
            AppText.text("取消"),
            attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .body)])
        )
        cancelButton.configuration = cancelConfig
        cancelButton.accessibilityIdentifier = "avatar.crop-cancel"
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        var resetConfig = UIButton.Configuration.plain()
        resetConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        resetConfig.background.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        resetConfig.cornerStyle = .capsule
        resetConfig.attributedTitle = AttributedString(
            AppText.text("还原"),
            attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .subheadline)])
        )
        resetButton.configuration = resetConfig
        resetButton.configurationUpdateHandler = { button in
            var updated = button.configuration ?? UIButton.Configuration.plain()
            let active = button.isEnabled
            updated.baseForegroundColor = UIColor.white.withAlphaComponent(active ? 0.94 : 0.45)
            updated.background.backgroundColor = UIColor.white.withAlphaComponent(active ? 0.22 : 0.11)
            button.configuration = updated
        }
        resetButton.isEnabled = false
        resetButton.accessibilityIdentifier = "avatar.crop-reset"
        resetButton.addTarget(self, action: #selector(resetTapped), for: .touchUpInside)

        var confirmConfig = UIButton.Configuration.plain()
        confirmConfig.baseForegroundColor = .white
        confirmConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 4)
        let confirmFont = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold))
        confirmConfig.attributedTitle = AttributedString(
            AppText.text("使用"),
            attributes: AttributeContainer([.font: confirmFont])
        )
        confirmButton.configuration = confirmConfig
        confirmButton.accessibilityIdentifier = "avatar.crop-confirm"
        confirmButton.addTarget(self, action: #selector(confirmTapped), for: .touchUpInside)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let buttonsBar = UIView()
        buttonsBar.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        confirmButton.translatesAutoresizingMaskIntoConstraints = false
        buttonsBar.addSubview(cancelButton)
        buttonsBar.addSubview(resetButton)
        buttonsBar.addSubview(confirmButton)
        buttonsBar.addSubview(spinner)

        bottomBar.addSubview(zoomValueLabel)
        bottomBar.addSubview(sliderRow)
        bottomBar.addSubview(buttonsBar)

        let guide = view.safeAreaLayoutGuide
        let bottomBarFillLeading = bottomBar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20)
        bottomBarFillLeading.priority = .defaultHigh
        let bottomBarFillTrailing = bottomBar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20)
        bottomBarFillTrailing.priority = .defaultHigh
        let resetCenterX = resetButton.centerXAnchor.constraint(equalTo: buttonsBar.centerXAnchor)
        resetCenterX.priority = .defaultHigh
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: guide.topAnchor, constant: 12),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),

            bottomBar.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            bottomBar.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            bottomBar.leadingAnchor.constraint(greaterThanOrEqualTo: guide.leadingAnchor, constant: 20),
            bottomBar.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -20),
            bottomBarFillLeading,
            bottomBarFillTrailing,
            bottomBar.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -8),

            zoomValueLabel.topAnchor.constraint(equalTo: bottomBar.topAnchor),
            zoomValueLabel.centerXAnchor.constraint(equalTo: bottomBar.centerXAnchor),

            sliderRow.topAnchor.constraint(equalTo: zoomValueLabel.bottomAnchor, constant: 4),
            sliderRow.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 8),
            sliderRow.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -8),

            buttonsBar.topAnchor.constraint(equalTo: sliderRow.bottomAnchor, constant: 16),
            buttonsBar.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            buttonsBar.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
            buttonsBar.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor),
            buttonsBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            cancelButton.leadingAnchor.constraint(equalTo: buttonsBar.leadingAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: buttonsBar.topAnchor),
            cancelButton.bottomAnchor.constraint(lessThanOrEqualTo: buttonsBar.bottomAnchor),

            resetCenterX,
            resetButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            resetButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            resetButton.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: 12),

            confirmButton.trailingAnchor.constraint(equalTo: buttonsBar.trailingAnchor),
            confirmButton.leadingAnchor.constraint(greaterThanOrEqualTo: resetButton.trailingAnchor, constant: 12),
            confirmButton.centerYAnchor.constraint(equalTo: buttonsBar.centerYAnchor),
            confirmButton.topAnchor.constraint(greaterThanOrEqualTo: buttonsBar.topAnchor),
            confirmButton.bottomAnchor.constraint(lessThanOrEqualTo: buttonsBar.bottomAnchor),

            spinner.centerXAnchor.constraint(equalTo: confirmButton.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: confirmButton.centerYAnchor)
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard bounds.size != lastLayoutSize || safe != lastSafeInsets else { return }

        let preservedRelZoom: CGFloat
        let preservedCenter: CGPoint
        if hasConfiguredInitialZoom, baseScale > 0, cropRect.width > 0 {
            preservedRelZoom = max(1, scrollView.zoomScale / baseScale)
            preservedCenter = view.convert(CGPoint(x: cropRect.midX, y: cropRect.midY), to: imageView)
        } else {
            preservedRelZoom = 1
            preservedCenter = CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5)
        }

        lastLayoutSize = bounds.size
        lastSafeInsets = safe

        scrollView.frame = bounds
        overlayView.frame = bounds

        let topLimit = max(safe.top + 52, titleLabel.frame.maxY + 16)
        let bottomHeight = bottomBar.frame.height > 0 ? (bounds.height - bottomBar.frame.minY + 16) : (safe.bottom + 140)
        let available = CGRect(
            x: safe.left + 20,
            y: topLimit,
            width: max(120, bounds.width - safe.left - safe.right - 40),
            height: max(120, bounds.height - topLimit - bottomHeight)
        )
        let diameter = min(available.width, available.height, 440)
        cropRect = CGRect(
            x: available.midX - diameter * 0.5,
            y: available.midY - diameter * 0.5,
            width: diameter,
            height: diameter
        )
        overlayView.cropRect = cropRect

        if hasTransparency {
            alphaBackdropView.frame = cropRect
            alphaBackdropView.layer.cornerRadius = diameter * 0.5
            alphaBackdropView.clipsToBounds = true
        }

        let imgW = max(image.size.width, 1)
        let imgH = max(image.size.height, 1)
        baseScale = max(diameter / imgW, diameter / imgH)
        scrollView.minimumZoomScale = baseScale
        scrollView.maximumZoomScale = baseScale * Self.maxZoomFactor
        scrollView.contentInset = UIEdgeInsets(
            top: cropRect.minY,
            left: cropRect.minX,
            bottom: max(0, bounds.height - cropRect.maxY),
            right: max(0, bounds.width - cropRect.maxX)
        )

        let targetScale = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, baseScale * preservedRelZoom))
        scrollView.zoomScale = targetScale
        scrollView.contentOffset = clampedOffset(centering: preservedCenter, at: targetScale)
        hasConfiguredInitialZoom = true
        syncZoomControls()
    }

    private func clampedOffset(centering imagePoint: CGPoint, at scale: CGFloat) -> CGPoint {
        let minX = -cropRect.minX
        let maxX = max(minX, image.size.width * scale - cropRect.maxX)
        let minY = -cropRect.minY
        let maxY = max(minY, image.size.height * scale - cropRect.maxY)
        let rawX = imagePoint.x * scale - cropRect.midX
        let rawY = imagePoint.y * scale - cropRect.midY
        return CGPoint(
            x: min(maxX, max(minX, rawX)),
            y: min(maxY, max(minY, rawY))
        )
    }

    private func defaultCenteredOffset() -> CGPoint {
        clampedOffset(
            centering: CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5),
            at: baseScale
        )
    }

    private func syncZoomControls() {
        guard baseScale > 0 else { return }
        let factor = max(1, min(Self.maxZoomFactor, scrollView.zoomScale / baseScale))
        if !isAdjustingSlider {
            let t = Float(log(factor) / log(Self.maxZoomFactor))
            zoomSlider.setValue(max(0, min(1, t)), animated: false)
        }
        zoomValueLabel.text = String(format: "%.1f×", factor)
        let defaultOffset = defaultCenteredOffset()
        let moved = abs(scrollView.contentOffset.x - defaultOffset.x) > 1.5
            || abs(scrollView.contentOffset.y - defaultOffset.y) > 1.5
        let zoomed = factor > 1.02
        let shouldEnableReset = (moved || zoomed) && !isSaving
        if resetButton.isEnabled != shouldEnableReset {
            resetButton.isEnabled = shouldEnableReset
            resetButton.setNeedsUpdateConfiguration()
        }
    }

    private func currentCropRectInImage() -> CGRect {
        let raw = view.convert(cropRect, to: imageView)
        let imgW = image.size.width
        let imgH = image.size.height
        let side = max(1, min(raw.width, raw.height, imgW, imgH))
        let originX = min(max(0, raw.midX - side * 0.5), max(0, imgW - side))
        let originY = min(max(0, raw.midY - side * 0.5), max(0, imgH - side))
        return CGRect(x: originX, y: originY, width: side, height: side)
    }

    // MARK: Actions

    @objc private func sliderTouchDown() {
        isAdjustingSlider = true
        overlayView.setInteracting(true)
    }

    @objc private func sliderChanged(_ sender: UISlider) {
        guard baseScale > 0 else { return }
        let centerInImage = view.convert(CGPoint(x: cropRect.midX, y: cropRect.midY), to: imageView)
        let factor = pow(Self.maxZoomFactor, CGFloat(sender.value))
        let newScale = min(scrollView.maximumZoomScale, max(scrollView.minimumZoomScale, baseScale * factor))
        scrollView.zoomScale = newScale
        scrollView.contentOffset = clampedOffset(centering: centerInImage, at: newScale)
        syncZoomControls()
    }

    @objc private func sliderTouchUp() {
        isAdjustingSlider = false
        overlayView.setInteracting(false)
        syncZoomControls()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !isSaving, baseScale > 0 else { return }
        let currentFactor = scrollView.zoomScale / baseScale
        let targetScale: CGFloat
        let targetPoint: CGPoint
        if currentFactor > 1.08 {
            targetScale = baseScale
            targetPoint = CGPoint(x: image.size.width * 0.5, y: image.size.height * 0.5)
        } else {
            targetScale = min(scrollView.maximumZoomScale, baseScale * Self.doubleTapZoomFactor)
            targetPoint = gesture.location(in: imageView)
        }
        let targetOffset = clampedOffset(centering: targetPoint, at: targetScale)
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.scrollView.zoomScale = targetScale
            self.scrollView.contentOffset = targetOffset
        } completion: { _ in
            self.syncZoomControls()
        }
    }

    @objc private func resetTapped() {
        guard !isSaving, baseScale > 0 else { return }
        let targetOffset = defaultCenteredOffset()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.scrollView.zoomScale = self.baseScale
            self.scrollView.contentOffset = targetOffset
        } completion: { _ in
            self.syncZoomControls()
        }
    }

    @objc private func cancelTapped() {
        guard !isSaving else { return }
        onCancel()
    }

    @objc private func confirmTapped() {
        guard !isSaving else { return }
        isSaving = true
        scrollView.isUserInteractionEnabled = false
        zoomSlider.isEnabled = false
        cancelButton.isEnabled = false
        resetButton.isEnabled = false
        confirmButton.alpha = 0
        confirmButton.isEnabled = false
        spinner.startAnimating()

        let rect = currentCropRectInImage()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.onConfirm(rect)
            self.spinner.stopAnimating()
            self.isSaving = false
            self.scrollView.isUserInteractionEnabled = true
            self.zoomSlider.isEnabled = true
            self.cancelButton.isEnabled = true
            self.confirmButton.alpha = 1
            self.confirmButton.isEnabled = true
            self.syncZoomControls()
        }
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        syncZoomControls()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if hasConfiguredInitialZoom { syncZoomControls() }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        overlayView.setInteracting(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { overlayView.setInteracting(false) }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        overlayView.setInteracting(false)
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        overlayView.setInteracting(true)
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        overlayView.setInteracting(false)
        syncZoomControls()
    }
}

private final class CropMaskOverlayView: UIView {
    private let maskLayer = CAShapeLayer()
    private let topScrimLayer = CAGradientLayer()
    private let bottomScrimLayer = CAGradientLayer()
    private let gridLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()

    var cropRect: CGRect = .zero {
        didSet { updatePaths() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        maskLayer.fillRule = .evenOdd
        maskLayer.fillColor = UIColor.black.withAlphaComponent(0.62).cgColor
        layer.addSublayer(maskLayer)

        topScrimLayer.colors = [UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.clear.cgColor]
        topScrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        topScrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(topScrimLayer)

        bottomScrimLayer.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.68).cgColor]
        bottomScrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        bottomScrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(bottomScrimLayer)

        gridLayer.fillColor = UIColor.clear.cgColor
        gridLayer.strokeColor = UIColor.white.withAlphaComponent(0.28).cgColor
        gridLayer.lineWidth = 0.5
        gridLayer.opacity = 0
        layer.addSublayer(gridLayer)

        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.strokeColor = UIColor.white.withAlphaComponent(0.68).cgColor
        ringLayer.lineWidth = 1.5
        layer.addSublayer(ringLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        maskLayer.frame = bounds
        let topLimit = max(72, safeAreaInsets.top + 36)
        let topScrimHeight = cropRect.minY > 0 ? min(cropRect.minY, topLimit) : topLimit
        topScrimLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topScrimHeight)
        let bottomStart = cropRect.maxY > 0 ? cropRect.maxY : max(0, bounds.height - 190)
        bottomScrimLayer.frame = CGRect(x: 0, y: bottomStart, width: bounds.width, height: max(0, bounds.height - bottomStart))
        gridLayer.frame = bounds
        ringLayer.frame = bounds
        updatePaths()
    }

    func setInteracting(_ active: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.18)
        gridLayer.opacity = active ? 1 : 0
        ringLayer.strokeColor = UIColor.white.withAlphaComponent(active ? 0.96 : 0.68).cgColor
        maskLayer.fillColor = UIColor.black.withAlphaComponent(active ? 0.48 : 0.62).cgColor
        CATransaction.commit()
    }

    private func updatePaths() {
        guard bounds.width > 0, bounds.height > 0, cropRect.width > 0 else { return }
        let topScrimHeight = min(cropRect.minY, max(72, safeAreaInsets.top + 36))
        topScrimLayer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topScrimHeight)
        bottomScrimLayer.frame = CGRect(x: 0, y: cropRect.maxY, width: bounds.width, height: max(0, bounds.height - cropRect.maxY))
        let outer = UIBezierPath(rect: bounds)
        let circle = UIBezierPath(ovalIn: cropRect)
        outer.append(circle)
        maskLayer.path = outer.cgPath
        ringLayer.path = circle.cgPath

        let clip = CAShapeLayer()
        clip.path = circle.cgPath
        gridLayer.mask = clip

        let grid = UIBezierPath()
        let thirdW = cropRect.width / 3
        let thirdH = cropRect.height / 3
        for i in 1...2 {
            let x = cropRect.minX + thirdW * CGFloat(i)
            grid.move(to: CGPoint(x: x, y: cropRect.minY))
            grid.addLine(to: CGPoint(x: x, y: cropRect.maxY))
            let y = cropRect.minY + thirdH * CGFloat(i)
            grid.move(to: CGPoint(x: cropRect.minX, y: y))
            grid.addLine(to: CGPoint(x: cropRect.maxX, y: y))
        }
        gridLayer.path = grid.cgPath
    }
}

/// First-launch onboarding gate that strictly skips upgrading / existing users.
@MainActor
enum OnboardingGate {
    static let currentVersion = 1
    static let completedVersionKey = "onboarding.completedVersion"

    static var completedVersion: Int {
        LocalResources.defaults.integer(forKey: completedVersionKey)
    }

    static func markCompleted() {
        LocalResources.defaults.set(currentVersion, forKey: completedVersionKey)
    }

    /// Returns `true` only on a genuinely fresh install with zero existing accounts,
    /// downloads, search history, favorites, or persisted settings.
    static func shouldPresentOnLaunch(store: ToolStore) -> Bool {
        guard !LocalResources.isPreview else { return false }
        if completedVersion >= currentVersion { return false }
        let hasSavedSettings = LocalResources.defaults.data(forKey: LocalResources.settings) != nil
        let hasExistingData = !store.apple.accounts.isEmpty
            || !store.downloads.jobs.isEmpty
            || !store.searchState.searchHistory.isEmpty
            || !store.favorites.isEmpty
            || hasSavedSettings
        if hasExistingData {
            markCompleted()
            return false
        }
        return true
    }
}

/// Immersive full-screen 4-step real setup wizard for first-time users
/// (and replayable from Settings › About iPadn without overwriting settings on skip).
struct WelcomeSheet: View {
    var isReplay: Bool = false
    var onSignIn: () -> Void
    var onDismiss: () -> Void

    @EnvironmentObject private var store: ToolStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var step = 0
    @State private var movingForward = true
    @State private var draftRegions: [String] = []
    @State private var draftMethod: SetupInstallMethod = .automatic
    @State private var preserveProxyMethod = false
    @State private var didLoadDraft = false

    private enum SetupInstallMethod: Equatable {
        case native
        case automatic
        case localCertificate
        case proxy

        var title: LocalizedStringKey {
            switch self {
            case .native: return "原生安装"
            case .automatic: return "一键安装"
            case .localCertificate: return "本机证书"
            case .proxy: return "代理服务"
            }
        }
    }

    private static let curatedRegions = StoreRegions.defaultSearchRegions

    private var nativeSupported: Bool {
        NativeInstaller.isAvailable && NativeInstaller.isSystemVersionSupported
    }

    private var hasSignedInAccount: Bool {
        !store.apple.accounts.isEmpty
    }

    private var availableRegions: [String] {
        var result = Self.curatedRegions
        for code in draftRegions where !result.contains(code) {
            result.append(code)
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            topNavigationBar

            ZStack {
                switch step {
                case 0:
                    welcomeStep
                        .transition(stepTransition)
                case 1:
                    regionStep
                        .transition(stepTransition)
                case 2:
                    installMethodStep
                        .transition(stepTransition)
                default:
                    accountFinishStep
                        .transition(stepTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            bottomActionZone
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .onAppear {
            loadInitialDraftIfNeeded()
        }
        .onDisappear {
            OnboardingGate.markCompleted()
        }
    }

    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: movingForward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: movingForward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: - Top Chrome

    private var topNavigationBar: some View {
        ZStack {
            // Setup progress segments shown on Steps 1...3 (Step 0 Welcome stays pure & uncluttered).
            HStack(spacing: 6) {
                ForEach(1...3, id: \.self) { index in
                    Capsule(style: .continuous)
                        .fill(index <= step ? Color.primary : Color.primary.opacity(0.14))
                        .frame(width: 28, height: 3.5)
                        .animation(UX.Motion.interactive(reduceMotion), value: step)
                }
            }
            .opacity(step > 0 ? 1 : 0)
            .animation(UX.Motion.gentle(reduceMotion), value: step)
            .accessibilityHidden(true)

            HStack {
                Button {
                    goBack()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.backward")
                            .font(.subheadline.weight(.semibold))
                        Text("返回")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(step > 0 ? 1 : 0)
                .allowsHitTesting(step > 0)
                .animation(UX.Motion.gentle(reduceMotion), value: step)
                .accessibilityIdentifier("welcome.back")

                Spacer()

                Button {
                    UX.tapSoft()
                    OnboardingGate.markCompleted()
                    onDismiss()
                } label: {
                    Text(isReplay ? "关闭" : "跳过")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(step < 3 ? 1 : 0)
                .allowsHitTesting(step < 3)
                .animation(UX.Motion.gentle(reduceMotion), value: step)
                .accessibilityIdentifier("welcome.skip")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .frame(height: 48)
        .readablePageWidth(520)
    }

    // MARK: - Step 0: Pure Apple First-Party Welcome

    private var welcomeStep: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                VStack(spacing: 14) {
                    BrandMark(size: 76)
                    Text("欢迎使用 iPadn")
                        .font(.largeTitle.weight(.bold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                    Text("跨区获取应用历史版本、管理 TestFlight 与原生安装。")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 44)
                .padding(.bottom, 40)

                VStack(alignment: .leading, spacing: 24) {
                    welcomeFeatureRow(
                        symbol: "globe",
                        title: "跨区搜索与历史版本",
                        detail: "自由切换全球商店，查询并下载任意历史版本。"
                    )
                    welcomeFeatureRow(
                        symbol: "arrow.down.app",
                        title: "原生安装与 TestFlight",
                        detail: "保留原应用数据与更新，支持测试版及邀请名额监测。"
                    )
                    welcomeFeatureRow(
                        symbol: "lock.shield",
                        title: "本机加密、多账号隔离",
                        detail: "登录会话仅保存在本机钥匙串，不经第三方服务器。"
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
            .readablePageWidth(480)
        }
    }

    private func welcomeFeatureRow(symbol: String, title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Step 1: Real Store Regions Selection

    private var regionStep: some View {
        // Adaptive columns yield 3 balanced columns on iPhone/iPad/Duo and gracefully
        // step down to 2 columns in 320pt iPad Slide Over or Accessibility Dynamic Type.
        let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 112 : 88), spacing: 10)]
        return ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                stepHeader(
                    eyebrow: "第 1 步，共 3 步",
                    title: "选择常用商店地区",
                    subtitle: "搜索页和地区切换栏会优先显示所选商店，随时可在设置中增减。"
                )

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(availableRegions, id: \.self) { code in
                        let selected = draftRegions.contains(code)
                        Button {
                            toggleRegion(code)
                        } label: {
                            VStack(spacing: 2) {
                                Text(verbatim: StoreRegions.name(code))
                                    .font(.footnote.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? UX.onAccent : .primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                Text(verbatim: code)
                                    .font(.caption2.monospaced().weight(.medium))
                                    .foregroundStyle(selected ? UX.onAccent.opacity(0.72) : .secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 54)
                            .padding(.horizontal, 8)
                            .background(
                                selected ? UX.buttonTint : Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(selected ? 0 : 0.07), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(TactilePillButtonStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("welcome.region.\(code)")
                    }
                }

                if let primary = draftRegions.first {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("已选 \(draftRegions.count) 个地区 · 默认商店：\(primary) \(StoreRegions.name(primary))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .readablePageWidth(520)
        }
    }

    // MARK: - Step 2: Real Default Installation Method

    private var installMethodStep: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                stepHeader(
                    eyebrow: "第 2 步，共 3 步",
                    title: "选择默认安装方式",
                    subtitle: "下载完成后优先按此方式安装，随时可在「安装设置」切换。"
                )

                VStack(spacing: 12) {
                    if nativeSupported {
                        installOptionCard(
                            method: .native,
                            symbol: "arrow.down.app",
                            title: "原生安装",
                            badge: "推荐",
                            detail: "与电脑安装效果一致，保留应用数据并支持 App Store 更新；首次需完成一次本机配对。"
                        )
                    }

                    installOptionCard(
                        method: .automatic,
                        symbol: "bolt.circle",
                        title: "一键安装",
                        badge: nativeSupported ? nil : "推荐",
                        detail: "通过系统描述文件直接下发安装，无需本机配对。"
                    )

                    installOptionCard(
                        method: .localCertificate,
                        symbol: "checkmark.seal",
                        title: "本机证书",
                        badge: nil,
                        detail: "使用自定义导入的本地证书与描述文件签名安装。"
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .readablePageWidth(520)
        }
    }

    private func installOptionCard(
        method: SetupInstallMethod,
        symbol: String,
        title: LocalizedStringKey,
        badge: LocalizedStringKey?,
        detail: LocalizedStringKey
    ) -> some View {
        let selected = draftMethod == method && !preserveProxyMethod
        return Button {
            UX.tapSoft()
            withAnimation(UX.Motion.interactive(reduceMotion)) {
                preserveProxyMethod = false
                draftMethod = method
            }
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: 26, height: 26, alignment: .center)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(selected ? UX.onAccent : .secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(
                                    selected ? UX.buttonTint : Color(.tertiarySystemFill),
                                    in: Capsule()
                                )
                        }
                    }
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(selected ? Color.primary : Color(.tertiaryLabel))
                    .padding(.top, 2)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        selected ? Color.primary : Color.primary.opacity(0.07),
                        lineWidth: selected ? 1.5 : 0.5
                    )
            )
        }
        .buttonStyle(TactilePillButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("welcome.install.\(method)")
    }

    // MARK: - Step 3: Real Apple Account & Ready Summary

    private var accountFinishStep: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                if hasSignedInAccount {
                    stepHeader(
                        eyebrow: "第 3 步，共 3 步",
                        title: "配置已就绪",
                        subtitle: "已检测到你的 Apple 账号，所选配置会在进入主页后立即生效。"
                    )
                } else {
                    stepHeader(
                        eyebrow: "第 3 步，共 3 步",
                        title: "登录 Apple 账号",
                        subtitle: "登录后即可下载应用、获取完整历史版本并同步已购列表。"
                    )
                }

                // Real signed-in account card when already logged in (never fake placeholder accounts).
                if let active = store.apple.active {
                    HStack(spacing: 14) {
                        AccountAvatar(account: active, size: 46, nameOrder: store.settings.accountNameOrder)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: PrivacyMask.displayName(active.displayName(order: store.settings.accountNameOrder), enabled: store.settings.privacyMode))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                if let country = StoreService.country(forStorefront: active.storeFront) {
                                    Text(verbatim: country)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                        .fixedSize()
                                }
                            }
                            Text(verbatim: PrivacyMask.email(active.id, enabled: store.settings.privacyMode))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if store.apple.accounts.count > 1 {
                            Text("共 \(store.apple.accounts.count) 个账号")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(UX.Semantic.positiveText)
                        }
                    }
                    .padding(16)
                    .background(
                        Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                }

                // Real summary of the choices made in Steps 1 & 2.
                VStack(spacing: 0) {
                    summaryRow(
                        symbol: "globe",
                        label: "常用商店地区",
                        value: regionSummaryText
                    )
                    Divider()
                        .padding(.leading, 50)
                    summaryRow(
                        symbol: "arrow.down.app",
                        label: "默认安装方式",
                        valueKey: effectiveMethod.title
                    )
                }
                .background(
                    Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                )

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, alignment: .center)
                        .padding(.top, 1)
                    Text("直接与 Apple 服务器通信，账号信息仅加密保存在本机钥匙串，绝不上传任何第三方。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .readablePageWidth(520)
        }
    }

    private func summaryRow(symbol: String, label: LocalizedStringKey, value: String? = nil, valueKey: LocalizedStringKey? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            if let value {
                Text(verbatim: value)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let valueKey {
                Text(valueKey)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func stepHeader(eyebrow: LocalizedStringKey, title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(eyebrow)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title.weight(.bold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Bottom CTA Zone

    private var bottomActionZone: some View {
        VStack(spacing: 8) {
            if step == 0 {
                Button {
                    goNext()
                } label: {
                    Text("开始配置")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("welcome.start")
            } else if step < 3 {
                Button {
                    goNext()
                } label: {
                    Text("继续")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("welcome.next")
            } else if !hasSignedInAccount {
                Button {
                    UX.tapLight()
                    applyDraftSettings()
                    OnboardingGate.markCompleted()
                    onSignIn()
                } label: {
                    Text("登录 Apple 账号")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("welcome.signin")
            } else {
                Button {
                    UX.success()
                    applyDraftSettings()
                    OnboardingGate.markCompleted()
                    onDismiss()
                } label: {
                    Text("开始使用")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .accessibilityIdentifier("welcome.done")
            }

            if step == 3 {
                if !hasSignedInAccount {
                    Button {
                        UX.tapSoft()
                        applyDraftSettings()
                        OnboardingGate.markCompleted()
                        onDismiss()
                    } label: {
                        Text("稍后登录")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcome.later")
                } else {
                    Button {
                        UX.tapSoft()
                        applyDraftSettings()
                        OnboardingGate.markCompleted()
                        onSignIn()
                    } label: {
                        Text("添加其他账号")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcome.add-account")
                }
            } else {
                Color.clear.frame(height: 38)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .readablePageWidth(520)
        .background(
            LinearGradient(
                colors: [
                    Color(.systemBackground).opacity(0),
                    Color(.systemBackground).opacity(0.92),
                    Color(.systemBackground)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - State & Actions

    private var effectiveMethod: SetupInstallMethod {
        preserveProxyMethod ? .proxy : draftMethod
    }

    private var regionSummaryText: String {
        let preview = draftRegions.prefix(4).joined(separator: " · ")
        if draftRegions.count <= 4 {
            return preview
        }
        return "\(preview)  +\(draftRegions.count - 4)"
    }

    private func loadInitialDraftIfNeeded() {
        guard !didLoadDraft else { return }
        didLoadDraft = true
        let existing = store.settings.searchRegions
        draftRegions = existing.isEmpty ? StoreRegions.defaultSearchRegions : existing
        if store.settings.usesNativeInstallation {
            draftMethod = .native
            preserveProxyMethod = false
        } else if store.settings.automaticInstallation {
            draftMethod = isReplay ? .automatic : (nativeSupported ? .native : .automatic)
            preserveProxyMethod = false
        } else if store.settings.localInstallation {
            draftMethod = .localCertificate
            preserveProxyMethod = false
        } else {
            draftMethod = .proxy
            preserveProxyMethod = true
        }
    }

    private func toggleRegion(_ code: String) {
        if let index = draftRegions.firstIndex(of: code) {
            guard draftRegions.count > 1 else {
                UX.feedback()
                return
            }
            UX.tapSoft()
            withAnimation(UX.Motion.interactive(reduceMotion)) {
                _ = draftRegions.remove(at: index)
            }
        } else {
            UX.tapSoft()
            withAnimation(UX.Motion.interactive(reduceMotion)) {
                draftRegions.append(code)
            }
        }
    }

    private func goNext() {
        guard step < 3 else { return }
        UX.tapLight()
        movingForward = true
        withAnimation(UX.Motion.layout(reduceMotion)) {
            step += 1
        }
    }

    private func goBack() {
        guard step > 0 else { return }
        UX.tapSoft()
        movingForward = false
        withAnimation(UX.Motion.layout(reduceMotion)) {
            step -= 1
        }
    }

    private func applyDraftSettings() {
        if !draftRegions.isEmpty && store.settings.searchRegions != draftRegions {
            store.settings.searchRegions = draftRegions
            if !draftRegions.contains(store.settings.store.country.uppercased()),
               let first = draftRegions.first {
                store.settings.store.country = first
            }
        }
        guard !preserveProxyMethod else { return }
        switch draftMethod {
        case .native:
            store.settings.nativeInstallation = true
        case .automatic:
            store.settings.nativeInstallation = false
            store.settings.automaticInstallation = true
        case .localCertificate:
            store.settings.nativeInstallation = false
            store.settings.automaticInstallation = false
            store.settings.localInstallation = true
        case .proxy:
            break
        }
    }
}
