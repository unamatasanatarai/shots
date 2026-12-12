import AppKit
import Carbon
import CoreGraphics

public final class AutoscrollCaptureCoordinator: NSObject {
    public static let shared = AutoscrollCaptureCoordinator()

    private var hudWindow: NSPanel?
    private let stateLock = NSLock()
    private var _isAborted = false
    private var _isFinishedEarly = false

    public var isAborted: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isAborted
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _isAborted = newValue
        }
    }

    public var isFinishedEarly: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isFinishedEarly
        }
        set {
            stateLock.lock()
            defer { stateLock.unlock() }
            _isFinishedEarly = newValue
        }
    }

    private var _isRunning = false

    /// True from the moment a scrolling capture starts (including region selection) until its completion fires
    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    /// Atomically claims the coordinator; returns false when a session is already in flight
    func tryBeginRun() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !_isRunning else { return false }
        _isRunning = true
        return true
    }

    func endRun() {
        stateLock.lock()
        _isRunning = false
        stateLock.unlock()
    }

    /// Wraps a caller completion so the running flag is released exactly when the session ends
    private func releasingCompletion(_ completion: ((CGImage?) -> Void)?) -> (CGImage?) -> Void {
        return { [weak self] image in
            self?.endRun()
            completion?(image)
        }
    }

    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?

    private override init() {
        super.init()
    }

    // MARK: - Public Entry Point

    public func startAutoscrollCapture(delay: Int? = nil, completion: ((CGImage?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Scrolling Capture") else {
            completion?(nil)
            return
        }
        // Re-entry guard: a second start must not reset the abort flags of, or race, a running loop
        guard tryBeginRun() else {
            NSLog("Scrolling capture already in progress; ignoring new request")
            completion?(nil)
            return
        }
        beginAutoscrollFlow(completion: releasingCompletion(completion))
    }

    /// Repeats a previous scrolling capture over the same region without asking for a new selection
    public func repeatAutoscrollCapture(region: SelectedRegionInfo, completion: ((CGImage?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Scrolling Capture") else {
            completion?(nil)
            return
        }
        guard tryBeginRun() else {
            NSLog("Scrolling capture already in progress; ignoring repeat request")
            completion?(nil)
            return
        }
        executeAutoscrollSession(region: region, completion: releasingCompletion(completion))
    }

    private func beginAutoscrollFlow(completion: @escaping (CGImage?) -> Void) {
        RegionSelectionCoordinator.shared.startRegionSelection { [weak self] regionInfo in
            guard let self = self, let region = regionInfo else {
                completion(nil)
                return
            }
            self.executeAutoscrollSession(region: region, completion: completion)
        }
    }

    // MARK: - Auto-scroll Execution Session

    private func executeAutoscrollSession(region: SelectedRegionInfo, completion: @escaping (CGImage?) -> Void) {
        isAborted = false
        isFinishedEarly = false

        // Compute screen coordinates for the center of the region on main thread
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let screenFrame = region.screen.frame
        let screenSize = screenFrame.size
        let regionRect = region.rect
        let displayID = region.displayID
        let globalAppKitX = screenFrame.origin.x + regionRect.midX
        let globalAppKitY = screenFrame.origin.y + regionRect.midY
        let targetCenterCG = CGPoint(x: globalAppKitX, y: primaryHeight - globalAppKitY)

        // Present floating status HUD
        showHUD(near: region)

        // Capture off the main thread to maintain responsive UI
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self = self else { return }

            // Allow window server time to cleanly dismiss selection overlay
            usleep(250_000)

            guard !self.isAborted else {
                DispatchQueue.main.async {
                    self.dismissHUD()
                    completion(nil)
                }
                return
            }

            // 1. Initial Frame Capture
            // Region-only captures: frames never pin a full-display buffer
            guard let firstFrame = CaptureService.shared.captureRegion(displayID: displayID, selRect: regionRect, in: screenSize) else {
                DispatchQueue.main.async {
                    self.dismissHUD()
                    completion(nil)
                }
                return
            }

            let maxSteps = 80 // Safety ceiling: prevents runaway loops on infinite feeds
            let speedConfig = AppSettings.shared.captureSnapshot.scrollingCaptureSpeed
            let scrollPixels = speedConfig.scrollDeltaPixels(forRegionHeight: regionRect.height)
            let stepDelay = speedConfig.stepDelayMicroseconds
            // Only the newly revealed rows of each frame are kept; the frames themselves are released
            let stepper = AutoscrollStepper(
                firstFrame: firstFrame,
                maxHeight: ScrollingCaptureService.maxAllowedHeight,
                expectedShift: AutoscrollStepper.expectedShift(
                    scrollPixels: scrollPixels, frameHeight: firstFrame.height, regionHeight: regionRect.height
                )
            )

            for _ in 0..<maxSteps {
                guard !self.isAborted && !self.isFinishedEarly else { break }

                // Post synthetic scroll event down targeted at the window center
                self.postScrollEvent(deltaY: scrollPixels, at: targetCenterCG)

                // Wait configured settling pause for content animation, inertial scrolling, and GPU redraw
                usleep(stepDelay)

                guard !self.isAborted && !self.isFinishedEarly else { break }

                let reachedEnd: Bool = autoreleasepool {
                    // Capture next frame
                    stepper.consume(CaptureService.shared.captureRegion(displayID: displayID, selRect: regionRect, in: screenSize))
                }
                if reachedEnd { break }
            }

            // Dismiss floating HUD
            DispatchQueue.main.async {
                self.dismissHUD()
            }

            // If user aborted via Escape: do NOT stitch, do NOT store to disk, do NOT copy to clipboard
            if self.isAborted {
                NSLog("Scrolling capture aborted via Escape. Discarding all frames without saving.")
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }

            let finalImage = stepper.stitcher.makeImage() ?? firstFrame

            let lastRecord = LastCaptureRecord(
                mode: .scrolling(rect: regionRect, screenFrame: screenFrame, displayID: displayID)
            )
            DispatchQueue.main.async {
                CaptureManager.shared.lastCapture = lastRecord
            }
            CaptureManager.shared.processCapturedImage(finalImage)

            DispatchQueue.main.async {
                completion(finalImage)
            }
        }
    }

    // MARK: - Synthetic Scrolling Dispatch

    private func postScrollEvent(deltaY: Int32, at point: CGPoint) {
        // Dispatch pixel-based scroll wheel event to hardware HID tap only (avoid double dispatch)
        if let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -deltaY,
            wheel2: 0,
            wheel3: 0
        ) {
            event.location = point
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Floating Status HUD

    private func showHUD(near region: SelectedRegionInfo) {
        dismissHUD()

        let hudW: CGFloat = 260
        let hudH: CGFloat = 36
        let screenFrame = region.screen.frame

        let posX = (screenFrame.origin.x + region.rect.midX) - (hudW / 2)
        var posY = (screenFrame.origin.y + region.rect.maxY) + 12
        if posY + hudH > screenFrame.maxY - 10 {
            posY = (screenFrame.origin.y + region.rect.minY) - hudH - 12
        }

        let panel = NSPanel(
            contentRect: NSRect(x: posX, y: posY, width: hudW, height: hudH),
            styleMask: [.nonactivatingPanel, .borderless, .hudWindow],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        // Keep the HUD out of the frames being captured
        panel.sharingType = .none

        let hudView = AutoscrollHUDView(frame: NSRect(x: 0, y: 0, width: hudW, height: hudH)) { [weak self] in
            self?.finishAutoscroll()
        }
        panel.contentView = hudView
        panel.orderFrontRegardless()
        self.hudWindow = panel

        // Local monitor when Shots receives events
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Self.handleLocalKeyDown(event) { self?.perform($0) }
        }

        // Global monitor while user is in target window/app
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let action = Self.hudKeyAction(forKeyCode: event.keyCode) else { return }
            DispatchQueue.main.async {
                self?.perform(action)
            }
        }
    }

    enum HUDKeyAction: Equatable {
        /// Esc: abort immediately without saving
        case abort
        /// Return, Space: finish and save
        case finish
    }

    static func hudKeyAction(forKeyCode keyCode: UInt16) -> HUDKeyAction? {
        switch keyCode {
        case 53: return .abort
        case 36, 49: return .finish
        default: return nil
        }
    }

    func perform(_ action: HUDKeyAction) {
        switch action {
        case .abort: abortAutoscroll()
        case .finish: finishAutoscroll()
        }
    }

    /// Local key monitor: HUD keys are handled and swallowed, others pass through
    static func handleLocalKeyDown(_ event: NSEvent, perform: (HUDKeyAction) -> Void) -> NSEvent? {
        guard let action = hudKeyAction(forKeyCode: event.keyCode) else { return event }
        perform(action)
        return nil
    }

    public func abortAutoscroll() {
        isAborted = true
        DispatchQueue.main.async { [weak self] in
            self?.dismissHUD()
        }
    }

    public func finishAutoscroll() {
        isFinishedEarly = true
        DispatchQueue.main.async { [weak self] in
            self?.dismissHUD()
        }
    }

    public func stopAutoscroll() {
        finishAutoscroll()
    }

    private func dismissHUD() {
        Self.removeMonitor(&localKeyMonitor)
        Self.removeMonitor(&globalKeyMonitor)
        hudWindow?.orderOut(nil)
        hudWindow = nil
    }

    /// Removes an installed event monitor and clears its slot
    static func removeMonitor(_ monitor: inout Any?, remove: (Any) -> Void = NSEvent.removeMonitor) {
        guard let installed = monitor else { return }
        remove(installed)
        monitor = nil
    }
}

// MARK: - Autoscroll Step Logic

/// Consumes the frames of an autoscroll session: appends each frame's newly revealed rows and decides
/// when capturing should stop (bottom of the page reached, or the stitched image is full)
final class AutoscrollStepper {
    let stitcher: ScrollStitcher
    private var lastPixels: FramePixels
    private(set) var consecutiveIdenticalCount = 0
    private let expectedShift: Int?

    init(firstFrame: CGImage, maxHeight: Int, expectedShift: Int) {
        stitcher = ScrollStitcher(firstFrame: firstFrame, maxHeight: maxHeight)
        lastPixels = FramePixels(firstFrame)
        self.expectedShift = expectedShift > 0 ? expectedShift : nil
    }

    /// The posted scroll in frame pixels (frames are captured at backing scale)
    static func expectedShift(scrollPixels: Int32, frameHeight: Int, regionHeight: CGFloat) -> Int {
        let pixelsPerPoint = regionHeight > 0 ? CGFloat(frameHeight) / regionHeight : 1
        return Int((CGFloat(abs(scrollPixels)) * pixelsPerPoint).rounded())
    }

    /// Takes the next captured frame (nil when the capture failed); returns true when capturing should stop
    func consume(_ frame: CGImage?) -> Bool {
        guard let currentFrame = frame else { return true }

        // Detect vertical pixel offset
        let currentPixels = FramePixels(currentFrame)
        let shift = ScrollingCaptureService.shared.detectVerticalOffset(
            between: lastPixels, and: currentPixels, expectedShift: expectedShift
        )

        // No movement, or no overlap found at all (a full-height "shift"): appending the whole frame
        // would stitch a duplicate or a discontinuity, so it counts toward stopping instead
        if shift == 0 || shift >= currentFrame.height {
            consecutiveIdenticalCount += 1
            // If content didn't move 2 consecutive times, bottom of page is reached
            return consecutiveIdenticalCount >= 2
        }
        consecutiveIdenticalCount = 0
        stitcher.append(currentFrame, newRows: shift)
        lastPixels = currentPixels
        return stitcher.isFull
    }
}

// MARK: - Autoscroll HUD View

private final class AutoscrollHUDView: NSView {
    private let onFinish: () -> Void

    init(frame frameRect: NSRect, onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        super.init(frame: frameRect)
        wantsLayer = true
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(red: 0.12, green: 0.12, blue: 0.15, alpha: 0.94).cgColor
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.25).cgColor
        layer?.borderWidth = 1.0

        // Status Label
        let label = NSTextField(labelWithString: "⏬ Scrolling... (Esc to cancel)")
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.frame = NSRect(x: 12, y: 8, width: 180, height: 20)
        addSubview(label)

        // Finish Button
        let finishButton = NSButton(title: "Finish", target: self, action: #selector(finishClicked))
        finishButton.bezelStyle = .rounded
        finishButton.controlSize = .small
        finishButton.font = NSFont.systemFont(ofSize: 11, weight: .bold)
        finishButton.frame = NSRect(x: bounds.width - 66, y: 7, width: 56, height: 22)
        addSubview(finishButton)
    }

    @objc private func finishClicked() {
        onFinish()
    }
}
