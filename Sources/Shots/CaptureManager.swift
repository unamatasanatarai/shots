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

        /// The selection of a region, scrolling or OCR record; nil for fullscreen and window records
        var areaSelection: AreaSelection? {
            switch self {
            case .region(let rect, let screenFrame, let displayID), .scrolling(let rect, let screenFrame, let displayID),
                 .ocr(let rect, let screenFrame, let displayID):
                return AreaSelection(rect: rect, screenFrame: screenFrame, displayID: displayID)
            default:
                return nil
            }
        }
    }

    /// A selected rect (view coordinates of its screen) on a display
    struct AreaSelection: Equatable {
        let rect: NSRect
        let screenFrame: NSRect
        let displayID: CGDirectDisplayID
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

    /// A captured display image and the screen it shows
    typealias ScreenShot = (image: CGImage, screen: NSScreen)

    /// The system calls behind the capture triggers: permissions, settings, screens, the countdown,
    /// the selection overlay, screen grabs, cursor compositing, autoscroll and recognition
    struct Environment {
        var ensurePermissions: (String) -> Bool
        var captureDelaySeconds: () -> Int
        var includeCursor: () -> Bool
        var screens: () -> [NSScreen]
        var activeScreen: () -> NSScreen?
        var countdown: (Int, NSScreen?, @escaping () -> Void) -> Void
        var startSelection: (CaptureOverlayMode, Int, @escaping (CGImage?) -> Void) -> Void
        var startRuler: (((String?) -> Void)?) -> Void
        var startColorPicker: (((String?) -> Void)?) -> Void
        var startAutoscroll: (((CGImage?) -> Void)?) -> Void
        var repeatAutoscroll: (SelectedRegionInfo) -> Void
        var recognize: (CGImage, @escaping (Result<RecognitionItem?, Error>) -> Void) -> Void
        var publishRecognized: (RecognitionItem) -> Void
        var displayID: (NSScreen) -> CGDirectDisplayID?
        var captureDisplay: (CGDirectDisplayID) -> CGImage?
        var captureActiveFullscreen: () -> (image: CGImage?, screen: NSScreen, displayID: CGDirectDisplayID)?
        var captureRegion: (CGDirectDisplayID, NSRect, NSSize) -> CGImage?
        var captureWindow: (CGWindowID) -> CGImage?
        var captureWindowWithCursor: (CGWindowID, Bool) -> CGImage?
        var compositeCursor: (CGImage, NSScreen, NSRect?) -> CGImage?

        static let live = Environment(
            ensurePermissions: { PermissionsManager.shared.ensurePermissions(for: $0) },
            captureDelaySeconds: { AppSettings.shared.captureDelaySeconds },
            includeCursor: { AppSettings.shared.includeCursor },
            screens: { NSScreen.screens },
            activeScreen: { CaptureService.shared.activeScreen() },
            countdown: { CountdownHUDController.shared.startCountdown(seconds: $0, screen: $1, onComplete: $2) },
            startSelection: { RegionSelectionCoordinator.shared.startSelection(mode: $0, delaySeconds: $1, completion: $2) },
            startRuler: { RegionSelectionCoordinator.shared.startRuler(completion: $0) },
            startColorPicker: { RegionSelectionCoordinator.shared.startColorPicker(completion: $0) },
            startAutoscroll: { AutoscrollCaptureCoordinator.shared.startAutoscrollCapture(completion: $0) },
            repeatAutoscroll: { AutoscrollCaptureCoordinator.shared.repeatAutoscrollCapture(region: $0) },
            recognize: { RecognitionService.shared.recognizeUnifiedAsync(in: $0, completion: $1) },
            publishRecognized: { recognized in
                RecognitionService.shared.copyPayloadToPasteboard(recognized)
                OCRNotificationController.shared.show(snippet: recognized.payload)
            },
            displayID: { CaptureService.shared.displayID(for: $0) },
            captureDisplay: { CGDisplayCreateImage($0) },
            captureActiveFullscreen: { CaptureService.shared.captureActiveFullscreen() },
            captureRegion: { CaptureService.shared.captureRegion(displayID: $0, selRect: $1, in: $2) },
            captureWindow: { CaptureService.shared.captureWindow($0) },
            captureWindowWithCursor: { CaptureService.shared.captureWindowWithCursor($0, includeCursor: $1) },
            compositeCursor: { CaptureService.shared.compositeCursor(on: $0, screen: $1, cropRect: $2) }
        )
    }

    private let environment: Environment

    /// Test hook: receives captured images instead of the encode/save/open/copy pipeline
    var imageSink: ((CGImage) -> Void)?

    init(environment: Environment = .live) {
        self.environment = environment
    }

    // MARK: - Capture Triggers

    public func startRegionCapture(delay: Int? = nil) {
        guard environment.ensurePermissions("Area Screenshot") else { return }
        let delaySeconds = delay ?? environment.captureDelaySeconds()
        executeRegionCapture(delaySeconds: delaySeconds)
    }

    private func executeRegionCapture(delaySeconds: Int = 0) {
        guard environment.ensurePermissions("Area Screenshot") else { return }
        environment.startSelection(.area, delaySeconds) { [weak self] capturedImage in
            self?.deliverSelected(capturedImage)
        }
    }

    /// Hands a selected image (nil when the selection was cancelled) to the pipeline
    private func deliverSelected(_ capturedImage: CGImage?) {
        guard let image = capturedImage else { return }
        deliver(image)
    }

    public func startOCRRecognition(delay: Int? = nil, completion: ((RecognitionItem?) -> Void)? = nil) {
        guard environment.ensurePermissions("OCR Recognition") else {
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
        guard environment.ensurePermissions("OCR Recognition") else {
            completion?(nil)
            return
        }
        environment.startSelection(.ocr, 0) { [weak self] capturedImage in
            self?.recognizeSelected(capturedImage, completion: completion)
        }
    }

    /// Recognizes a selected OCR image; a cancelled selection completes with nil
    private func recognizeSelected(_ capturedImage: CGImage?, completion: ((RecognitionItem?) -> Void)?) {
        guard let image = capturedImage else {
            completion?(nil)
            return
        }
        recognize(image, label: "OCR Recognition", completion: completion)
    }

    /// Runs unified recognition on a captured image as a new OCR generation
    private func recognize(_ image: CGImage, label: String, completion: ((RecognitionItem?) -> Void)?) {
        let generation = Self.nextOCRGeneration()
        let publish = environment.publishRecognized
        environment.recognize(image) { result in
            Self.handleRecognitionResult(result, generation: generation, label: label, publish: publish, completion: completion)
        }
    }

    /// Delivers a finished recognition: a found item is published only when its generation is still the newest
    static func handleRecognitionResult(
        _ result: Result<RecognitionItem?, Error>, generation: Int, label: String,
        publish: (RecognitionItem) -> Void, completion: ((RecognitionItem?) -> Void)?
    ) {
        switch result {
        case .success(let item):
            publishIfNewest(item, generation: generation, label: label, publish: publish)
            completion?(item)
        case .failure(let err):
            NSLog("%@ error: %@", label, err.localizedDescription)
            completion?(nil)
        }
    }

    /// A slower, older recognition must not overwrite the clipboard after a newer one
    private static func publishIfNewest(
        _ item: RecognitionItem?, generation: Int, label: String, publish: (RecognitionItem) -> Void
    ) {
        guard let recognized = item, generation == ocrGeneration else { return }
        publish(recognized)
        NSLog("%@ succeeded (%@): %@", label, recognized.type.rawValue, recognized.payload)
    }

    // MARK: - Screen Ruler & Color Picker

    public func startRuler(delay: Int? = nil, completion: ((String?) -> Void)? = nil) {
        guard environment.ensurePermissions("Screen Ruler") else {
            completion?(nil)
            return
        }
        executeRuler(completion: completion)
    }

    private func executeRuler(completion: ((String?) -> Void)? = nil) {
        guard environment.ensurePermissions("Screen Ruler") else {
            completion?(nil)
            return
        }
        environment.startRuler(completion)
    }

    public func startColorPicker(delay: Int? = nil, completion: ((String?) -> Void)? = nil) {
        guard environment.ensurePermissions("Color Picker") else {
            completion?(nil)
            return
        }
        executeColorPicker(completion: completion)
    }

    private func executeColorPicker(completion: ((String?) -> Void)? = nil) {
        guard environment.ensurePermissions("Color Picker") else {
            completion?(nil)
            return
        }
        environment.startColorPicker(completion)
    }

    // MARK: - Scrolling Capture

    public func startScrollingCapture(delay: Int? = nil, completion: ((CGImage?) -> Void)? = nil) {
        guard environment.ensurePermissions("Scrolling Capture") else {
            completion?(nil)
            return
        }
        executeScrollingCapture(completion: completion)
    }

    private func executeScrollingCapture(completion: ((CGImage?) -> Void)? = nil) {
        guard environment.ensurePermissions("Scrolling Capture") else {
            completion?(nil)
            return
        }
        environment.startAutoscroll(completion)
    }

    @discardableResult
    public func processScrollingFrames(_ frames: [CGImage], dispatch: Bool = false) -> CGImage? {
        guard let stitched = ScrollingCaptureService.shared.stitchFrames(frames) else {
            return nil
        }
        if dispatch {
            deliver(stitched)
        }
        return stitched
    }

    public func captureFullscreen(screen: NSScreen? = nil, delay: Int? = nil) {
        guard environment.ensurePermissions("Fullscreen Screenshot") else { return }
        let delaySeconds = delay ?? environment.captureDelaySeconds()
        let environment = self.environment
        afterCountdown(
            seconds: delaySeconds,
            screen: { Self.countdownScreen(explicit: screen, active: environment.activeScreen) }
        ) { [weak self] in
            self?.executeFullscreenCapture(screen: screen)
        }
    }

    /// Runs `action` after a countdown HUD on `screen()` when `seconds` > 0, otherwise at once
    private func afterCountdown(seconds: Int, screen: () -> NSScreen?, action: @escaping () -> Void) {
        if seconds > 0 {
            environment.countdown(seconds, screen(), action)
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
        guard let screenFrame = mode.screenFrame else { return countdownScreen(explicit: nil, active: active) }
        return screens.first { $0.frame == screenFrame } ?? NSScreen.main
    }

    public func repeatPreviousScreenshot(ocrCompletion: ((RecognitionItem?) -> Void)? = nil) {
        guard environment.ensurePermissions("Repeat Screenshot") else { return }
        guard let last = lastCapture else {
            return
        }

        let environment = self.environment
        afterCountdown(
            seconds: environment.captureDelaySeconds(),
            screen: { Self.countdownScreen(for: last.mode, screens: environment.screens(), active: environment.activeScreen) }
        ) { [weak self] in
            self?.executeRepeatCapture(last, ocrCompletion: ocrCompletion)
        }
    }

    private func executeRepeatCapture(_ record: LastCaptureRecord, ocrCompletion: ((RecognitionItem?) -> Void)? = nil) {
        guard environment.ensurePermissions("Repeat Screenshot") else { return }
        performRepeat(of: record.mode, ocrCompletion: ocrCompletion)
    }

    private func performRepeat(of mode: LastCaptureRecord.Mode, ocrCompletion: ((RecognitionItem?) -> Void)?) {
        if let area = mode.areaSelection {
            repeatArea(area, of: mode, ocrCompletion: ocrCompletion)
            return
        }
        switch mode {
        case .window(let windowID, _, let isOCR):
            repeatWindow(windowID, isOCR: isOCR, ocrCompletion: ocrCompletion)
        default:
            executeFullscreenCapture(screen: nil)
        }
    }

    private func repeatArea(_ area: LastCaptureRecord.AreaSelection, of mode: LastCaptureRecord.Mode,
                            ocrCompletion: ((RecognitionItem?) -> Void)?) {
        switch mode {
        case .scrolling:
            repeatScrolling(area)
        case .ocr:
            repeatOCR(area, ocrCompletion: ocrCompletion)
        default:
            repeatRegion(area)
        }
    }

    private func repeatRegion(_ area: LastCaptureRecord.AreaSelection) {
        // No full-display fallback: a failed region capture must not silently save the whole screen
        guard let image = environment.captureRegion(area.displayID, area.rect, area.screenFrame.size) else {
            NSLog("Failed to capture display for repeated region")
            return
        }
        deliver(withCursor(image, screen: screenOrMain(forDisplayID: area.displayID), cropRect: area.rect))
    }

    private func repeatScrolling(_ area: LastCaptureRecord.AreaSelection) {
        guard let targetScreen = scrollingScreen(for: area) else {
            NSLog("No screen available for repeated scrolling capture")
            return
        }
        environment.repeatAutoscroll(SelectedRegionInfo(rect: area.rect, screen: targetScreen, displayID: area.displayID))
    }

    private func repeatOCR(_ area: LastCaptureRecord.AreaSelection, ocrCompletion: ((RecognitionItem?) -> Void)?) {
        guard let image = environment.captureRegion(area.displayID, area.rect, area.screenFrame.size) else {
            NSLog("Failed to capture display for repeated OCR")
            ocrCompletion?(nil)
            return
        }
        recognize(image, label: "Repeated OCR Recognition", completion: ocrCompletion)
    }

    /// No full-display fallback: the window may have been closed since the original capture
    private func repeatWindow(_ windowID: CGWindowID, isOCR: Bool, ocrCompletion: ((RecognitionItem?) -> Void)?) {
        if isOCR {
            repeatWindowOCR(windowID, ocrCompletion: ocrCompletion)
        } else {
            repeatWindowShot(windowID)
        }
    }

    private func repeatWindowOCR(_ windowID: CGWindowID, ocrCompletion: ((RecognitionItem?) -> Void)?) {
        guard let image = environment.captureWindow(windowID) else {
            NSLog("Window %u is no longer available for repeated capture", windowID)
            ocrCompletion?(nil)
            return
        }
        recognize(image, label: "Repeated OCR Recognition", completion: ocrCompletion)
    }

    private func repeatWindowShot(_ windowID: CGWindowID) {
        guard let image = environment.captureWindowWithCursor(windowID, environment.includeCursor()) else {
            NSLog("Window %u is no longer available for repeated capture", windowID)
            return
        }
        deliver(image)
    }

    /// The connected screen showing a display
    private func screen(forDisplayID displayID: CGDirectDisplayID) -> NSScreen? {
        let environment = self.environment
        return environment.screens().first { environment.displayID($0) == displayID }
    }

    /// The screen showing a display, else the main screen
    private func screenOrMain(forDisplayID displayID: CGDirectDisplayID) -> NSScreen {
        screen(forDisplayID: displayID) ?? NSScreen.main ?? NSScreen()
    }

    /// The screen for a repeated scrolling capture: by display, else by recorded frame, else the main screen
    private func scrollingScreen(for area: LastCaptureRecord.AreaSelection) -> NSScreen? {
        screen(forDisplayID: area.displayID) ?? environment.screens().first { $0.frame == area.screenFrame } ?? NSScreen.main
    }

    private func executeFullscreenCapture(screen: NSScreen? = nil) {
        guard environment.ensurePermissions("Fullscreen Screenshot") else { return }
        self.lastCapture = LastCaptureRecord(mode: .fullscreen)
        guard let shot = fullscreenShot(of: screen) else {
            captureFallback()
            return
        }
        deliver(withCursor(shot.image, screen: shot.screen, cropRect: nil))
    }

    /// The requested screen's display, or the active display when no screen is given
    private func fullscreenShot(of screen: NSScreen?) -> ScreenShot? {
        guard let explicitScreen = screen else { return activeScreenShot() }
        return explicitScreenShot(explicitScreen)
    }

    private func explicitScreenShot(_ screen: NSScreen) -> ScreenShot? {
        let displayID = environment.displayID(screen) ?? CGMainDisplayID()
        return environment.captureDisplay(displayID).map { ($0, screen) }
    }

    private func activeScreenShot() -> ScreenShot? {
        guard let result = environment.captureActiveFullscreen(), let image = result.image else { return nil }
        return (image, result.screen)
    }

    /// The image with the cursor composited when enabled (unchanged when compositing fails)
    private func withCursor(_ image: CGImage, screen: NSScreen, cropRect: NSRect?) -> CGImage {
        guard environment.includeCursor() else { return image }
        return environment.compositeCursor(image, screen, cropRect) ?? image
    }

    private func captureFallback() {
        guard let cgImage = environment.captureDisplay(CGMainDisplayID()) else {
            NSLog("Fallback CGDisplayCreateImage failed for main display ID")
            return
        }
        deliver(cgImage)
    }

    /// Sends an image to the test sink when one is set, else through the pipeline
    private func deliver(_ image: CGImage) {
        guard let sink = imageSink else {
            processCapturedImage(image)
            return
        }
        sink(image)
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
        DispatchQueue.global(qos: .userInitiated).async {
            Self.runCapturePipeline(
                cgImage, format: format, copyToClipboard: snapshot.copyToClipboard,
                encode: { saveService.encodeImage($0, format: format, quality: snapshot.jpgCompressionFactor) },
                save: {
                    Self.saveImageToDisk(
                        data: $0, format: format, folderURL: settings.resolvedSaveDirectoryURL, saveService: saveService,
                        record: { ScreenshotHistoryService.shared.recordNewScreenshot(fileURL: $0) }
                    )
                },
                present: { savedFileURL in
                    DispatchQueue.main.async {
                        Self.openInImpact(
                            cgImage, savedFileURL: savedFileURL,
                            openFile: { ImpactLauncher.shared.openImageFile(url: $0) },
                            openImage: { ImpactLauncher.shared.openImpact(with: $0) }
                        )
                    }
                },
                copy: { encodedData, savedFileURL in
                    DispatchQueue.main.async {
                        Self.copyToClipboard(
                            cgImage, encodedData: encodedData, format: format, savedFileURL: savedFileURL,
                            copyPNG: { saveService.copyToPasteboard(image: $0, pngData: $1, fileURL: $2) },
                            copyLazy: Self.writeLazyJPG
                        )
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

    /// Opens the saved file in Impact, or the in-memory image when saving failed
    static func openInImpact(
        _ cgImage: CGImage, savedFileURL: URL?, openFile: (URL) -> Void, openImage: (CGImage) -> Void
    ) {
        if let fileURL = savedFileURL {
            openFile(fileURL)
        } else {
            openImage(cgImage)
        }
    }

    /// PNG goes to the pasteboard with the image and file; JPG is promised lazily
    static func copyToClipboard(
        _ cgImage: CGImage, encodedData: Data, format: ImageFormat, savedFileURL: URL?,
        copyPNG: (CGImage, Data, URL?) -> Void, copyLazy: (Data) -> Void
    ) {
        if format == .png {
            copyPNG(cgImage, encodedData, savedFileURL)
        } else {
            copyLazy(encodedData)
        }
    }

    /// Promise only the (much smaller) JPG bytes, decoded if something pastes: capturing the
    /// CGImage would pin the raw bitmap (hundreds of MB for a scroll capture) until the
    /// clipboard changes. Pasted pixels then match the saved JPG.
    private static func writeLazyJPG(_ encodedData: Data) {
        LazyImagePasteboard.write(pngData: nil) { LazyImagePasteboard.decodeImage(from: encodedData) }
    }

    // MARK: - File Serialization Helper

    /// Saves the encoded image under a unique name in the folder and records it in the history
    static func saveImageToDisk(
        data: Data, format: ImageFormat, folderURL: URL, saveService: SaveService, record: (URL) -> Void
    ) -> URL? {
        let destinationURL = saveService.resolveUniqueDestinationURL(in: folderURL, format: format)

        do {
            try saveService.saveImageData(data, to: folderURL, filename: destinationURL.lastPathComponent)
            record(destinationURL)
            NSLog("Screenshot saved to disk: %@", destinationURL.path)
            return destinationURL
        } catch {
            NSLog("Failed to persist screenshot to disk (%@): %@", destinationURL.path, error.localizedDescription)
            return nil
        }
    }
}
