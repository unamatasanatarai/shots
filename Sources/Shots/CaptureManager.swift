import Cocoa
import CoreGraphics

public struct LastCaptureRecord: Equatable {
    public enum Mode: Equatable {
        case fullscreen
        case region(rect: NSRect, screenFrame: NSRect, displayID: CGDirectDisplayID)
        case scrolling(rect: NSRect, screenFrame: NSRect, displayID: CGDirectDisplayID)
        case ocr(rect: NSRect, screenFrame: NSRect, displayID: CGDirectDisplayID)
        /// A single window picked by clicking during area (isOCR false) or OCR (isOCR true) selection
        case window(windowID: CGWindowID, screenFrame: NSRect, isOCR: Bool)

        /// The frame of the screen the capture was taken on; nil for fullscreen (follows the active screen)
        public var screenFrame: NSRect? {
            switch self {
            case .fullscreen:
                return nil
            case .region(_, let screenFrame, _), .scrolling(_, let screenFrame, _), .ocr(_, let screenFrame, _),
                 .window(_, let screenFrame, _):
                return screenFrame
            }
        }
    }

    public let mode: Mode
    public let timestamp: Date

    public init(mode: Mode, timestamp: Date = Date()) {
        self.mode = mode
        self.timestamp = timestamp
    }
}

public final class CaptureManager {
    public static let shared = CaptureManager()

    private let lock = NSLock()
    private var _lastCapture: LastCaptureRecord?

    public var lastCapture: LastCaptureRecord? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _lastCapture
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _lastCapture = newValue
        }
    }

    private init() {}

    // MARK: - Capture Triggers

    public func startRegionCapture(delay: Int? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Area Screenshot") else { return }
        let delaySeconds = delay ?? AppSettings.shared.captureDelaySeconds
        executeRegionCapture(delaySeconds: delaySeconds)
    }

    private func executeRegionCapture(delaySeconds: Int = 0) {
        guard PermissionsManager.shared.ensurePermissions(for: "Area Screenshot") else { return }
        RegionSelectionCoordinator.shared.startSelection(mode: .area, delaySeconds: delaySeconds) { [weak self] capturedImage in
            guard let image = capturedImage else { return }
            self?.processCapturedImage(image)
        }
    }

    public func startOCRRecognition(delay: Int? = nil, completion: ((RecognitionItem?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "OCR Recognition") else {
            completion?(nil)
            return
        }
        executeOCRRecognition(completion: completion)
    }

    /// Bumped (main thread) for each OCR started; only the newest one's result reaches the clipboard
    private(set) static var ocrGeneration = 0

    /// Starts a new OCR generation and returns it
    static func nextOCRGeneration() -> Int {
        ocrGeneration += 1
        return ocrGeneration
    }

    private func executeOCRRecognition(completion: ((RecognitionItem?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "OCR Recognition") else {
            completion?(nil)
            return
        }
        RegionSelectionCoordinator.shared.startSelection(mode: .ocr) { capturedImage in
            guard let image = capturedImage else {
                completion?(nil)
                return
            }
            Self.recognize(image, label: "OCR Recognition", completion: completion)
        }
    }

    /// Runs unified recognition on a captured image as a new OCR generation
    private static func recognize(_ image: CGImage, label: String, completion: ((RecognitionItem?) -> Void)?) {
        let generation = nextOCRGeneration()
        RecognitionService.shared.recognizeUnifiedAsync(in: image) { result in
            handleRecognitionResult(result, generation: generation, label: label, publish: publishRecognized, completion: completion)
        }
    }

    /// Copies a recognized payload to the clipboard and shows the OCR notification
    private static func publishRecognized(_ recognized: RecognitionItem) {
        RecognitionService.shared.copyPayloadToPasteboard(recognized)
        OCRNotificationController.shared.show(snippet: recognized.payload)
    }

    /// Delivers a finished recognition: a found item is published only when its generation is still the newest
    static func handleRecognitionResult(
        _ result: Result<RecognitionItem?, Error>, generation: Int, label: String,
        publish: (RecognitionItem) -> Void, completion: ((RecognitionItem?) -> Void)?
    ) {
        switch result {
        case .success(let item):
            // A slower, older recognition must not overwrite the clipboard after a newer one
            if let recognized = item, generation == ocrGeneration {
                publish(recognized)
                NSLog("%@ succeeded (%@): %@", label, recognized.type.rawValue, recognized.payload)
            }
            completion?(item)
        case .failure(let err):
            NSLog("%@ error: %@", label, err.localizedDescription)
            completion?(nil)
        }
    }

    // MARK: - Screen Ruler & Color Picker

    public func startRuler(delay: Int? = nil, completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Screen Ruler") else {
            completion?(nil)
            return
        }
        executeRuler(completion: completion)
    }

    private func executeRuler(completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Screen Ruler") else {
            completion?(nil)
            return
        }
        RegionSelectionCoordinator.shared.startRuler(completion: completion)
    }

    public func startColorPicker(delay: Int? = nil, completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Color Picker") else {
            completion?(nil)
            return
        }
        executeColorPicker(completion: completion)
    }

    private func executeColorPicker(completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Color Picker") else {
            completion?(nil)
            return
        }
        RegionSelectionCoordinator.shared.startColorPicker(completion: completion)
    }

    // MARK: - Scrolling Capture

    public func startScrollingCapture(delay: Int? = nil, completion: ((CGImage?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Scrolling Capture") else {
            completion?(nil)
            return
        }
        executeScrollingCapture(completion: completion)
    }

    private func executeScrollingCapture(completion: ((CGImage?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Scrolling Capture") else {
            completion?(nil)
            return
        }
        AutoscrollCaptureCoordinator.shared.startAutoscrollCapture(completion: completion)
    }

    @discardableResult
    public func processScrollingFrames(_ frames: [CGImage], dispatch: Bool = false) -> CGImage? {
        guard let stitched = ScrollingCaptureService.shared.stitchFrames(frames) else {
            return nil
        }
        if dispatch {
            processCapturedImage(stitched)
        }
        return stitched
    }

    public func captureFullscreen(screen: NSScreen? = nil, delay: Int? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Fullscreen Screenshot") else { return }
        let delaySeconds = delay ?? AppSettings.shared.captureDelaySeconds
        Self.afterCountdown(
            seconds: delaySeconds,
            screen: { Self.countdownScreen(explicit: screen, active: CaptureService.shared.activeScreen) }
        ) { [weak self] in
            self?.executeFullscreenCapture(screen: screen)
        }
    }

    /// Runs `action` after a countdown HUD on `screen()` when `seconds` > 0, otherwise at once
    private static func afterCountdown(seconds: Int, screen: () -> NSScreen?, action: @escaping () -> Void) {
        if seconds > 0 {
            CountdownHUDController.shared.startCountdown(seconds: seconds, screen: screen(), onComplete: action)
        } else {
            action()
        }
    }

    /// Screen for a fullscreen countdown: the requested one, else the active one, else the main screen
    static func countdownScreen(explicit: NSScreen?, active: () -> NSScreen?) -> NSScreen? {
        explicit ?? active() ?? NSScreen.main
    }

    /// Screen for a repeat countdown: the active one for fullscreen, else the recorded screen
    /// (each falling back to the main screen)
    static func countdownScreen(for mode: LastCaptureRecord.Mode, screens: [NSScreen], active: () -> NSScreen?) -> NSScreen? {
        guard let screenFrame = mode.screenFrame else { return active() ?? NSScreen.main }
        return screens.first { $0.frame == screenFrame } ?? NSScreen.main
    }

    public func repeatPreviousScreenshot(ocrCompletion: ((RecognitionItem?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Repeat Screenshot") else { return }
        guard let last = lastCapture else {
            return
        }

        Self.afterCountdown(
            seconds: AppSettings.shared.captureDelaySeconds,
            screen: { Self.countdownScreen(for: last.mode, screens: NSScreen.screens, active: CaptureService.shared.activeScreen) }
        ) { [weak self] in
            self?.executeRepeatCapture(last, ocrCompletion: ocrCompletion)
        }
    }

    private func executeRepeatCapture(_ record: LastCaptureRecord, ocrCompletion: ((RecognitionItem?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Repeat Screenshot") else { return }
        switch record.mode {
        case .fullscreen:
            executeFullscreenCapture(screen: nil)

        case .region(let selRect, let screenFrame, let displayID):
            // No full-display fallback: a failed region capture must not silently save the whole screen
            guard var image = CaptureService.shared.captureRegion(displayID: displayID, selRect: selRect, in: screenFrame.size) else {
                NSLog("Failed to capture display for repeated region")
                return
            }

            if AppSettings.shared.includeCursor {
                let screen = NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
                } ?? NSScreen.main ?? NSScreen()
                image = CaptureService.shared.compositeCursor(on: image, screen: screen, cropRect: selRect) ?? image
            }
            processCapturedImage(image)

        case .scrolling(let selRect, let screenFrame, let displayID):
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
            } ?? NSScreen.screens.first { $0.frame == screenFrame } ?? NSScreen.main
            guard let targetScreen = screen else {
                NSLog("No screen available for repeated scrolling capture")
                return
            }
            let region = SelectedRegionInfo(rect: selRect, screen: targetScreen, displayID: displayID)
            AutoscrollCaptureCoordinator.shared.repeatAutoscrollCapture(region: region)

        case .ocr(let selRect, let screenFrame, let displayID):
            guard let image = CaptureService.shared.captureRegion(displayID: displayID, selRect: selRect, in: screenFrame.size) else {
                NSLog("Failed to capture display for repeated OCR")
                ocrCompletion?(nil)
                return
            }
            recognizeRepeated(image, ocrCompletion: ocrCompletion)

        case .window(let windowID, _, let isOCR):
            // No full-display fallback: the window may have been closed since the original capture
            guard let image = isOCR
                    ? CaptureService.shared.captureWindow(windowID)
                    : CaptureService.shared.captureWindowWithCursor(windowID, includeCursor: AppSettings.shared.includeCursor) else {
                NSLog("Window %u is no longer available for repeated capture", windowID)
                if isOCR { ocrCompletion?(nil) }
                return
            }
            if isOCR {
                recognizeRepeated(image, ocrCompletion: ocrCompletion)
            } else {
                processCapturedImage(image)
            }
        }
    }

    private func recognizeRepeated(_ image: CGImage, ocrCompletion: ((RecognitionItem?) -> Void)?) {
        Self.recognize(image, label: "Repeated OCR Recognition", completion: ocrCompletion)
    }

    private func executeFullscreenCapture(screen: NSScreen? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Fullscreen Screenshot") else { return }
        self.lastCapture = LastCaptureRecord(mode: .fullscreen)
        if let explicitScreen = screen {
            let displayID = CaptureService.shared.displayID(for: explicitScreen) ?? CGMainDisplayID()
            if var image = CaptureService.shared.captureFullscreen(displayID: displayID) {
                if AppSettings.shared.includeCursor {
                    image = CaptureService.shared.compositeCursor(on: image, screen: explicitScreen) ?? image
                }
                processCapturedImage(image)
            } else {
                captureFallback()
            }
        } else {
            guard let result = CaptureService.shared.captureActiveFullscreen(),
                  var image = result.image else {
                captureFallback()
                return
            }
            if AppSettings.shared.includeCursor {
                image = CaptureService.shared.compositeCursor(on: image, screen: result.screen) ?? image
            }
            processCapturedImage(image)
        }
    }

    private func captureFallback() {
        let displayID = CGMainDisplayID()
        guard let cgImage = CGDisplayCreateImage(displayID) else {
            NSLog("Fallback CGDisplayCreateImage failed for main display ID")
            return
        }
        processCapturedImage(cgImage)
    }

    // MARK: - Image Processing & Fan-out Pipeline

    public func processCapturedImage(_ cgImage: CGImage) {
        // May be called from background queues (autoscroll): read settings through the
        // lock-protected snapshot, never the main-thread-only @Published storage.
        let settings = AppSettings.shared
        let snapshot = settings.captureSnapshot
        let saveService = SaveService.shared
        let format = snapshot.imageFormat

        // Perform encoding, save to destination, and launch Impact with the fresh file
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            Self.runCapturePipeline(
                cgImage, format: format, copyToClipboard: snapshot.copyToClipboard,
                encode: { saveService.encodeImage($0, format: format, quality: snapshot.jpgCompressionFactor) },
                save: { self.saveImageToDisk(data: $0, format: format, settings: settings) },
                present: { savedFileURL in
                    DispatchQueue.main.async { Self.openInImpact(cgImage, savedFileURL: savedFileURL) }
                },
                copy: { encodedData, savedFileURL in
                    DispatchQueue.main.async {
                        Self.copyToClipboard(cgImage, encodedData: encodedData, format: format, savedFileURL: savedFileURL, saveService: saveService)
                    }
                }
            )
        }
    }

    /// Encode, save, present, then (if enabled) copy, with each side effect injected
    static func runCapturePipeline(
        _ cgImage: CGImage, format: ImageFormat, copyToClipboard: Bool,
        encode: (CGImage) -> Data?, save: (Data) -> URL?,
        present: (URL?) -> Void, copy: (Data, URL?) -> Void
    ) {
        // 1. Format-aware image encoding (PNG / JPG)
        guard let encodedData = encode(cgImage) else {
            NSLog("Failed to encode bitmap into format: %@", format.rawValue)
            return
        }

        // 2. Disk Persistence: save to destination folder
        let savedFileURL = save(encodedData)

        // 3. Launch Impact with the freshly saved file (or fallback to memory image if disk save failed)
        present(savedFileURL)

        // 4. System Pasteboard Synchronization
        if copyToClipboard {
            copy(encodedData, savedFileURL)
        }
    }

    private static func openInImpact(_ cgImage: CGImage, savedFileURL: URL?) {
        if let fileURL = savedFileURL {
            ImpactLauncher.shared.openImageFile(url: fileURL)
        } else {
            ImpactLauncher.shared.openImpact(with: cgImage)
        }
    }

    private static func copyToClipboard(_ cgImage: CGImage, encodedData: Data, format: ImageFormat, savedFileURL: URL?, saveService: SaveService) {
        if format == .png {
            saveService.copyToPasteboard(image: cgImage, pngData: encodedData, fileURL: savedFileURL)
        } else {
            // Promise only the (much smaller) JPG bytes, decoded if something pastes: capturing the
            // CGImage would pin the raw bitmap (hundreds of MB for a scroll capture) until the
            // clipboard changes. Pasted pixels then match the saved JPG.
            LazyImagePasteboard.write(pngData: nil) { LazyImagePasteboard.decodeImage(from: encodedData) }
        }
    }

    // MARK: - File Serialization Helper

    private func saveImageToDisk(data: Data, format: ImageFormat, settings: AppSettings) -> URL? {
        let folderURL = settings.resolvedSaveDirectoryURL
        let destinationURL = SaveService.shared.resolveUniqueDestinationURL(in: folderURL, format: format)

        do {
            try SaveService.shared.saveImageData(data, to: folderURL, filename: destinationURL.lastPathComponent)
            ScreenshotHistoryService.shared.recordNewScreenshot(fileURL: destinationURL)
            NSLog("Screenshot saved to disk: %@", destinationURL.path)
            return destinationURL
        } catch {
            NSLog("Failed to persist screenshot to disk (%@): %@", destinationURL.path, error.localizedDescription)
            return nil
        }
    }
}
