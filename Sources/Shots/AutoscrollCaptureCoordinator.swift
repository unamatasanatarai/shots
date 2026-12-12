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

    /// The system calls behind a session: permissions, region selection, threads, sleeping, screen grabs,
    /// synthetic scrolling, settings, the HUD, key monitors and the capture pipeline
    struct Environment {
        var ensurePermissions: (String) -> Bool
        var startRegionSelection: (@escaping (SelectedRegionInfo?) -> Void) -> Void
        var primaryScreenHeight: () -> CGFloat
        var runInBackground: (@escaping () -> Void) -> Void
        var onMain: (@escaping () -> Void) -> Void
        var sleep: (useconds_t) -> Void
        var captureRegion: (CGDirectDisplayID, NSRect, NSSize) -> CGImage?
        var postScroll: (Int32, CGPoint) -> Void
        var scrollSpeed: () -> ScrollingCaptureSpeed
        var orderFront: (NSPanel) -> Void
        var addLocalMonitor: (@escaping (NSEvent) -> NSEvent?) -> Any?
        var addGlobalMonitor: (@escaping (NSEvent) -> Void) -> Any?
        var removeMonitor: (Any) -> Void
        var recordCapture: (LastCaptureRecord) -> Void
        var process: (CGImage) -> Void

        static let live = Environment(
            ensurePermissions: { PermissionsManager.shared.ensurePermissions(for: $0) },
            startRegionSelection: { RegionSelectionCoordinator.shared.startRegionSelection(completion: $0) },
            primaryScreenHeight: { CaptureService.primaryScreenHeight },
            runInBackground: { DispatchQueue.global(qos: .userInteractive).async(execute: $0) },
            onMain: { DispatchQueue.main.async(execute: $0) },
            sleep: { usleep($0) },
            captureRegion: { CaptureService.shared.captureRegion(displayID: $0, selRect: $1, in: $2) },
            postScroll: AutoscrollCaptureCoordinator.postScrollEvent,
            scrollSpeed: { AppSettings.shared.captureSnapshot.scrollingCaptureSpeed },
            orderFront: { $0.orderFrontRegardless() },
            addLocalMonitor: { NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: $0) },
            addGlobalMonitor: { NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: $0) },
            removeMonitor: { NSEvent.removeMonitor($0) },
            recordCapture: { CaptureManager.shared.lastCapture = $0 },
            process: { CaptureManager.shared.processCapturedImage($0) }
        )
    }

    private let environment: Environment

    init(environment: Environment = .live) {
        self.environment = environment
        super.init()
    }

    // MARK: - Public Entry Point

    public func startAutoscrollCapture(delay: Int? = nil, completion: ((CGImage?) -> Void)? = nil) {
        guard environment.ensurePermissions("Scrolling Capture") else {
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
        guard environment.ensurePermissions("Scrolling Capture") else {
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
        environment.startRegionSelection { [weak self] regionInfo in
            guard let self = self, let region = regionInfo else {
                completion(nil)
                return
            }
            self.executeAutoscrollSession(region: region, completion: completion)
        }
    }

    // MARK: - Auto-scroll Execution Session

    /// The fixed parameters of one session
    struct Session {
        let rect: NSRect
        let screenFrame: NSRect
        let displayID: CGDirectDisplayID
        /// Centre of the region in CoreGraphics global coordinates, where scroll events are posted
        let targetCenter: CGPoint

        init(region: SelectedRegionInfo, primaryHeight: CGFloat) {
            rect = region.rect
            screenFrame = region.screen.frame
            displayID = region.displayID
            targetCenter = CGPoint(
                x: screenFrame.origin.x + rect.midX,
                y: primaryHeight - (screenFrame.origin.y + rect.midY)
            )
        }
    }

    /// Safety ceiling: prevents runaway loops on infinite feeds
    static let maxSteps = 80

    private func executeAutoscrollSession(region: SelectedRegionInfo, completion: @escaping (CGImage?) -> Void) {
        isAborted = false
        isFinishedEarly = false

        // Compute screen coordinates for the center of the region on main thread
        let session = Session(region: region, primaryHeight: environment.primaryScreenHeight())

        // Present floating status HUD
        showHUD(near: region)

        // Capture off the main thread to maintain responsive UI
        environment.runInBackground { [weak self] in
            self?.runSession(session, completion: completion)
        }
    }

    /// The session body (background queue): first frame, scroll loop, then stitch and hand off
    private func runSession(_ session: Session, completion: @escaping (CGImage?) -> Void) {
        // Allow window server time to cleanly dismiss selection overlay
        environment.sleep(250_000)

        // 1. Initial Frame Capture (skipped when aborted meanwhile)
        guard !isAborted, let firstFrame = captureFrame(session) else {
            environment.onMain { [weak self] in
                self?.dismissHUD()
                completion(nil)
            }
            return
        }

        let speed = environment.scrollSpeed()
        let scrollPixels = speed.scrollDeltaPixels(forRegionHeight: session.rect.height)
        // Only the newly revealed rows of each frame are kept; the frames themselves are released
        let stepper = AutoscrollStepper(
            firstFrame: firstFrame,
            maxHeight: ScrollingCaptureService.maxAllowedHeight,
            expectedShift: AutoscrollStepper.expectedShift(
                scrollPixels: scrollPixels, frameHeight: firstFrame.height, regionHeight: session.rect.height
            )
        )
        scrollUntilDone(stepper, session: session, scrollPixels: scrollPixels, stepDelay: speed.stepDelayMicroseconds)

        // Dismiss floating HUD
        environment.onMain { [weak self] in
            self?.dismissHUD()
        }
        deliverResult(of: stepper, firstFrame: firstFrame, session: session, completion: completion)
    }

    /// Region-only captures: frames never pin a full-display buffer
    private func captureFrame(_ session: Session) -> CGImage? {
        environment.captureRegion(session.displayID, session.rect, session.screenFrame.size)
    }

    /// Neither aborted nor finished early
    var shouldContinue: Bool { !isAborted && !isFinishedEarly }

    private func scrollUntilDone(_ stepper: AutoscrollStepper, session: Session, scrollPixels: Int32, stepDelay: useconds_t) {
        for _ in 0..<Self.maxSteps {
            guard scrollStep(stepper, session: session, scrollPixels: scrollPixels, stepDelay: stepDelay) else { break }
        }
    }

    /// One scroll and capture; false when the session should stop
    private func scrollStep(_ stepper: AutoscrollStepper, session: Session, scrollPixels: Int32, stepDelay: useconds_t) -> Bool {
        guard shouldContinue else { return false }

        // Post synthetic scroll event down targeted at the window center
        environment.postScroll(scrollPixels, session.targetCenter)

        // Wait configured settling pause for content animation, inertial scrolling, and GPU redraw
        environment.sleep(stepDelay)

        guard shouldContinue else { return false }

        let reachedEnd: Bool = autoreleasepool {
            // Capture next frame
            stepper.consume(captureFrame(session))
        }
        return !reachedEnd
    }

    /// Stitches and hands on the image, or discards everything when the session was aborted
    private func deliverResult(
        of stepper: AutoscrollStepper, firstFrame: CGImage, session: Session, completion: @escaping (CGImage?) -> Void
    ) {
        // If user aborted via Escape: do NOT stitch, do NOT store to disk, do NOT copy to clipboard
        if isAborted {
            NSLog("Scrolling capture aborted via Escape. Discarding all frames without saving.")
            environment.onMain {
                completion(nil)
            }
            return
        }

        let finalImage = stepper.stitcher.makeImage() ?? firstFrame

        let lastRecord = LastCaptureRecord(
            mode: .scrolling(rect: session.rect, screenFrame: session.screenFrame, displayID: session.displayID)
        )
        let environment = self.environment
        environment.onMain {
            environment.recordCapture(lastRecord)
        }
        environment.process(finalImage)

        environment.onMain {
            completion(finalImage)
        }
    }

    // MARK: - Synthetic Scrolling Dispatch

    static func postScrollEvent(deltaY: Int32, at point: CGPoint) {
        // Dispatch pixel-based scroll wheel event to hardware HID tap only (avoid double dispatch)
        let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: -deltaY,
            wheel2: 0,
            wheel3: 0
        )
        event?.location = point
        event?.post(tap: .cghidEventTap)
    }

    // MARK: - Floating Status HUD

    static let hudSize = NSSize(width: 260, height: 36)

    /// Centred 12 pt above the region, or below it when there is no room above
    static func hudFrame(regionRect: NSRect, screenFrame: NSRect) -> NSRect {
        let posX = (screenFrame.origin.x + regionRect.midX) - (hudSize.width / 2)
        var posY = (screenFrame.origin.y + regionRect.maxY) + 12
        if posY + hudSize.height > screenFrame.maxY - 10 {
            posY = (screenFrame.origin.y + regionRect.minY) - hudSize.height - 12
        }
        return NSRect(origin: NSPoint(x: posX, y: posY), size: hudSize)
    }

    private func showHUD(near region: SelectedRegionInfo) {
        dismissHUD()

        let frame = Self.hudFrame(regionRect: region.rect, screenFrame: region.screen.frame)
        let panel = NSPanel(
            contentRect: frame,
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

        let hudView = AutoscrollHUDView(frame: NSRect(origin: .zero, size: frame.size)) { [weak self] in
            self?.finishAutoscroll()
        }
        panel.contentView = hudView
        environment.orderFront(panel)
        self.hudWindow = panel

        // Local monitor when Shots receives events
        localKeyMonitor = environment.addLocalMonitor { [weak self] event in
            Self.handleLocalKeyDown(event) { self?.perform($0) }
        }

        // Global monitor while user is in target window/app
        let onMain = environment.onMain
        globalKeyMonitor = environment.addGlobalMonitor { [weak self] event in
            Self.handleGlobalKeyDown(event) { action in
                onMain {
                    self?.perform(action)
                }
            }
        }
    }

    /// The HUD panel while a session shows it
    var hudPanel: NSPanel? { hudWindow }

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

    /// Global key monitor: HUD keys are handled (the event cannot be swallowed)
    static func handleGlobalKeyDown(_ event: NSEvent, perform: (HUDKeyAction) -> Void) {
        guard let action = hudKeyAction(forKeyCode: event.keyCode) else { return }
        perform(action)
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
        Self.removeMonitor(&localKeyMonitor, remove: environment.removeMonitor)
        Self.removeMonitor(&globalKeyMonitor, remove: environment.removeMonitor)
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
