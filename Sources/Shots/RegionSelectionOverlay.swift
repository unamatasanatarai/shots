import AppKit
import Carbon
import CoreGraphics

// MARK: - Capture Overlay Modes

public enum CaptureOverlayMode: String, CaseIterable {
    case area = "Area"
    case ocr = "OCR"
    case ruler = "Ruler"
    case colorPicker = "Color Picker"
}

// MARK: - Selected Region Data

public struct SelectedRegionInfo: Equatable {
    public let rect: NSRect
    public let screen: NSScreen
    public let displayID: CGDirectDisplayID

    public init(rect: NSRect, screen: NSScreen, displayID: CGDirectDisplayID) {
        self.rect = rect
        self.screen = screen
        self.displayID = displayID
    }
}

// MARK: - Region Selection Coordinator

public final class RegionSelectionCoordinator {
    public static let shared = RegionSelectionCoordinator()
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// internal(set) so tests can drive mode-specific logic without starting a session
    public internal(set) var activeMode: CaptureOverlayMode = .area
    public internal(set) var activeDelaySeconds: Int = 0
    var overlayPanels: [NSPanel] = []
    /// Overlay panels kept between sessions (one per display) so starting a selection skips window creation
    var panelPool: [CGDirectDisplayID: NSPanel] = [:]
    /// Pooled panels hold full-screen backing stores: they are released after a while without captures
    private var panelPoolPurge: DispatchWorkItem?
    private static let panelPoolLifetime: TimeInterval = 30
    /// internal(set) so tests can simulate an active session without showing overlay windows
    public internal(set) var isSelecting = false
    var completionHandler: ((CGImage?) -> Void)?
    var regionCompletionHandler: ((SelectedRegionInfo?) -> Void)?
    private var rulerCompletionHandler: ((String?) -> Void)?
    private var colorPickerCompletionHandler: ((String?) -> Void)?
    public internal(set) var currentColorPickerValue: String?
    private var colorPickerRefreshTimer: Timer?

    /// Latest live color picker sample, taken once per mouse move / timer tick (never inside draw)
    struct LiveColorSample {
        let point: CGPoint
        let hex: String
        let rgb: (r: Int, g: Int, b: Int)
        let color: NSColor
        let patch: CGImage?
        /// Raw RGBA bytes of the 9x9 patch, used to detect whether anything on screen changed
        let patchBytes: [UInt8]

        func differs(from other: LiveColorSample) -> Bool {
            point != other.point || hex != other.hex || patchBytes != other.patchBytes
        }
    }
    var liveColorSample: LiveColorSample?
    /// Primary display height captured when the session starts (avoids NSScreen.screens per mouse move)
    var sessionPrimaryHeight: CGFloat = 0
    var screenSnapshots: [CGDirectDisplayID: CGImage] = [:]
    private var localKeyDownMonitor: Any?

    private var escapeHotKeyRef: EventHotKeyRef?
    private var tabHotKeyRef: EventHotKeyRef?
    private var escapeEventHandlerRef: EventHandlerRef?
    private let escapeHotKeyID = EventHotKeyID(signature: 0x45534350 /* 'ESCP' */, id: 99)
    private let tabHotKeyID = EventHotKeyID(signature: 0x5441424B /* 'TABK' */, id: 98)

    /// Active consuming event tap that swallows clicks/drags so menus stay open
    /// and background windows are never activated.
    private var eventTap: CFMachPort?
    private var tapRunLoopSource: CFRunLoopSource?

    /// Live selection state driven exclusively by the event tap.
    var liveStartPoint: NSPoint?
    var liveCurrentPoint: NSPoint?
    var liveIsDragging = false
    private(set) var isCursorHidden = false

    /// Click-to-capture-window state (area and OCR modes). Windows are listed front to back in CG space.
    var sessionWindows: [CaptureService.WindowInfo] = []
    var sessionWindowsFetchedAt: TimeInterval = 0
    private static let windowListRefreshInterval: TimeInterval = 0.25
    /// Modifier that turns a click into a full-display capture, read from settings at session start
    var fullDisplayModifier: CGEventFlags = .maskAlternate
    var isFullDisplayModifierHeld = false
    /// A selection smaller than this (in either dimension) counts as a click
    static let minimumRegionSize: CGFloat = 6

    /// Screen pixel sources and user-visible side effects. Tests replace them so no real capture,
    /// pasteboard write or HUD happens; production always uses these defaults.
    var windowListImage: (CGRect) -> CGImage? = {
        CGWindowListCreateImage($0, .optionOnScreenOnly, kCGNullWindowID, .bestResolution)
    }
    var displayRectImage: (CGDirectDisplayID, CGRect) -> CGImage? = { CGDisplayCreateImage($0, rect: $1) }
    var fullDisplayImage: (CGDirectDisplayID) -> CGImage? = { CGDisplayCreateImage($0) }
    var writePasteboard: (String) -> Void = { text in
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
    var showNotification: (String) -> Void = { OCRNotificationController.shared.show(snippet: $0) }
    /// Captures of a finished selection and their side effects (same contract as above)
    var captureWindowImage: (CGWindowID) -> CGImage? = { CaptureService.shared.captureWindow($0) }
    var captureWindowImageWithCursor: (CGWindowID, Bool) -> CGImage? = {
        CaptureService.shared.captureWindowWithCursor($0, includeCursor: $1)
    }
    var captureRegionImage: (CGDirectDisplayID, NSRect, NSSize) -> CGImage? = {
        CaptureService.shared.captureRegion(displayID: $0, selRect: $1, in: $2)
    }
    var compositeCursor: (CGImage, NSScreen, NSRect?) -> CGImage? = {
        CaptureService.shared.compositeCursor(on: $0, screen: $1, cropRect: $2)
    }
    var includeCursor: () -> Bool = { AppSettings.shared.includeCursor }
    var recordLastCapture: (LastCaptureRecord) -> Void = { CaptureManager.shared.lastCapture = $0 }
    var startCountdown: (Int, NSScreen, @escaping () -> Void, @escaping () -> Void) -> Void = {
        CountdownHUDController.shared.startCountdown(seconds: $0, screen: $1, onComplete: $2, onCancel: $3)
    }
    var onScreenWindows: () -> [CaptureService.WindowInfo] = { CaptureService.shared.onScreenWindows() }

    private init() {
    }

    deinit {
    }

    // MARK: - Public API

    public func startRegionSelection(
        mode: CaptureOverlayMode = .area,
        completion: @escaping (SelectedRegionInfo?) -> Void
    ) {
        guard PermissionsManager.shared.ensurePermissions(for: "\(mode.rawValue) Selection") else {
            completion(nil)
            return
        }
        // A session is already active: report "no selection" so callers never hang
        guard !isSelecting else {
            completion(nil)
            return
        }
        regionCompletionHandler = completion
        startSelection(mode: mode) { _ in }
    }

    public func startRuler(completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Screen Ruler") else {
            completion?(nil)
            return
        }
        guard !isSelecting else {
            completion?(nil)
            return
        }
        rulerCompletionHandler = completion
        startSelection(mode: .ruler) { _ in }
    }

    public func startColorPicker(completion: ((String?) -> Void)? = nil) {
        guard PermissionsManager.shared.ensurePermissions(for: "Color Picker") else {
            completion?(nil)
            return
        }
        guard !isSelecting else {
            completion?(nil)
            return
        }
        colorPickerCompletionHandler = completion
        startSelection(mode: .colorPicker) { _ in }
    }

    public func startSelection(
        mode: CaptureOverlayMode = .area,
        delaySeconds: Int = 0,
        completion: @escaping (CGImage?) -> Void
    ) {
        guard canStartSession(mode: mode) else {
            completion(nil)
            return
        }
        isSelecting = true
        activeMode = mode
        activeDelaySeconds = delaySeconds
        completionHandler = completion

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            finish(with: nil)
            return
        }

        // Preflight Accessibility permission so users are prompted if not yet granted
        Self.promptAccessibilityIfNeeded()

        // Install global hotkeys so Escape cancels and Tab copies color immediately without needing window focus
        installHotKeys()

        // Local monitor for Escape, Tab, Return, Enter and Space
        installLocalKeyMonitor()

        resetSessionState(primaryHeight: Self.primaryScreenHeight(fallback: 0))
        prepareOverlayPanels(for: screens)

        // Install consuming event tap to intercept and swallow mouse clicks/drags
        installEventTap()

        showOverlays()
    }

    /// Permissions are granted and no session is active
    private func canStartSession(mode: CaptureOverlayMode) -> Bool {
        PermissionsManager.shared.ensurePermissions(for: "\(mode.rawValue) Selection") && !isSelecting
    }

    private static func promptAccessibilityIfNeeded() {
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }

    private func installLocalKeyMonitor() {
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            return self.handleSessionKey(keyCode: Int64(event.keyCode)) ? nil : event
        }
    }

    /// Keys handled while a session is active
    enum SessionKeyAction {
        case cancel
        case copyColor
    }

    /// Tab, Return, Enter and Space copy the color picker value
    static let colorCopyKeyCodes: Set<Int64> = [48, 36, 76, 49]

    /// Escape cancels any session; Tab, Return, Enter and Space copy the color in the color picker
    static func sessionKeyAction(keyCode: Int64, mode: CaptureOverlayMode) -> SessionKeyAction? {
        if keyCode == 53 { // Escape
            return .cancel
        }
        return mode == .colorPicker && colorCopyKeyCodes.contains(keyCode) ? .copyColor : nil
    }

    /// Performs the session action of a key press. Returns true when the key was handled (and must be swallowed).
    func handleSessionKey(keyCode: Int64) -> Bool {
        guard let action = Self.sessionKeyAction(keyCode: keyCode, mode: activeMode) else { return false }
        switch action {
        case .cancel:
            finish(with: nil)
        case .copyColor:
            copyCurrentColorPickerValue()
        }
        return true
    }

    private func resetSessionState(primaryHeight: CGFloat) {
        overlayPanels.removeAll()
        screenSnapshots.removeAll()
        liveColorSample = nil
        sessionPrimaryHeight = primaryHeight

        fullDisplayModifier = AppSettings.shared.fullDisplayClickModifier.cgFlag
        isFullDisplayModifierHeld = CGEventSource.flagsState(.combinedSessionState).contains(fullDisplayModifier)
        sessionWindows = []
        sessionWindowsFetchedAt = 0
        if supportsWindowClick {
            refreshSessionWindowsIfStale()
        }

        panelPoolPurge?.cancel()
        panelPoolPurge = nil
    }

    /// Fills `overlayPanels` with one panel per screen, reusing pooled panels where possible
    func prepareOverlayPanels(for screens: [NSScreen]) {
        // Drop pooled panels of displays that are gone
        let connectedIDs = Set(screens.compactMap { Self.screenNumber(of: $0) })
        panelPool = panelPool.filter { connectedIDs.contains($0.key) }

        for screen in screens {
            overlayPanels.append(overlayPanel(for: screen))
        }
    }

    /// The pooled panel of the screen's display when it still fits the screen, otherwise a new pooled panel
    func overlayPanel(for screen: NSScreen) -> NSPanel {
        let displayID = Self.displayID(of: screen)
        if let pooled = reusablePooledPanel(displayID: displayID, screen: screen) {
            return pooled
        }
        let panel = Self.makeOverlayPanel(for: screen, mode: activeMode)
        panelPool[displayID] = panel
        return panel
    }

    private func reusablePooledPanel(displayID: CGDirectDisplayID, screen: NSScreen) -> NSPanel? {
        guard let pooled = panelPool[displayID], pooled.frame == screen.frame,
              let pooledView = pooled.contentView as? RegionSelectionView else { return nil }
        pooledView.configure(screen: screen, mode: activeMode, screenImage: nil)
        return pooled
    }

    static func makeOverlayPanel(for screen: NSScreen, mode: CaptureOverlayMode) -> NSPanel {
        let panel = RegionOverlayPanel(
            contentRect: screen.frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        // Sit just above popUpMenu level so crosshairs draw over context menus,
        // while remaining completely transparent so video playback, menus and animations continue uninterrupted.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        panel.ignoresMouseEvents = false
        panel.acceptsMouseMovedEvents = true

        panel.contentView = RegionSelectionView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            screen: screen,
            mode: mode,
            screenImage: nil
        )
        return panel
    }

    private func showOverlays() {
        let initialCGLocation = CGEvent(source: nil)?.location ?? CGPoint.zero
        liveCurrentPoint = initialCGLocation
        if activeMode == .colorPicker {
            updateLiveColorSample(at: initialCGLocation)
        }
        updateOverlays(globalCGPoint: initialCGLocation)

        // Show transparent overlays without stealing key focus or deactivating frontmost app
        overlayPanels.forEach { $0.orderFrontRegardless() }
        hideSystemCursor()

        if activeMode == .colorPicker {
            startLiveColorPickerTimer()
        }

        updateOverlays(globalCGPoint: initialCGLocation)
    }

    // MARK: - Finish

    private func finish(with image: CGImage?, measurement: String? = nil, colorHex: String? = nil) {
        guard isSelecting else {
            showSystemCursor()
            return
        }
        isSelecting = false
        activeDelaySeconds = 0

        showSystemCursor()

        stopLiveColorPickerTimer()
        currentColorPickerValue = nil
        liveColorSample = nil

        removeHotKeys()
        removeEventTap()

        liveStartPoint = nil
        liveCurrentPoint = nil
        liveIsDragging = false
        sessionWindows = []
        isFullDisplayModifierHeld = false

        removeLocalKeyMonitor()

        for panel in overlayPanels {
            panel.orderOut(nil)
            (panel.contentView as? RegionSelectionView)?.reset()
        }
        overlayPanels.removeAll()
        screenSnapshots.removeAll()
        let purge = DispatchWorkItem { [weak self] in
            self?.purgePanelPoolIfIdle()
        }
        panelPoolPurge = purge
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.panelPoolLifetime, execute: purge)
        CATransaction.flush()

        let handler = completionHandler
        completionHandler = nil
        handler?(image)

        let regHandler = regionCompletionHandler
        regionCompletionHandler = nil
        regHandler?(nil)

        let rulerHandler = rulerCompletionHandler
        rulerCompletionHandler = nil
        rulerHandler?(measurement)

        let colorHandler = colorPickerCompletionHandler
        colorPickerCompletionHandler = nil
        colorHandler?(colorHex)
    }

    private func removeLocalKeyMonitor() {
        if let monitor = localKeyDownMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyDownMonitor = nil
        }
    }

    /// Releases the pooled overlay panels unless a new session is using them
    func purgePanelPoolIfIdle() {
        guard !isSelecting else { return }
        panelPool.removeAll()
    }

    // MARK: - Cursor Visibility Management

    private static var hasEnabledBackgroundCursor = false

    /// Enables cursor manipulation from background connections via CoreGraphics private API.
    /// This allows Shots to hide the system cursor and set custom cursors without activating
    /// or stealing key window status, preserving open context menus and submenus in other apps.
    private static func enableBackgroundCursorControl() {
        guard !hasEnabledBackgroundCursor else { return }
        hasEnabledBackgroundCursor = true
        _ = setCursorInBackgroundProperty(lookup: coreGraphicsSymbol)
    }

    typealias SymbolLookup = (String) -> UnsafeMutableRawPointer?

    /// Resolves a CoreGraphics symbol, falling back to the default (RTLD_DEFAULT) search
    static func coreGraphicsSymbol(_ name: String) -> UnsafeMutableRawPointer? {
        let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
        return handle.flatMap { dlsym($0, name) } ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)
    }

    /// Sets "SetsCursorInBackground" on the default connection. Returns false when the private API is unavailable.
    static func setCursorInBackgroundProperty(lookup: SymbolLookup) -> Bool {
        typealias CGSSetConnectionPropertyFunc = @convention(c) (Int32, Int32, CFString, CFBoolean) -> Int32
        typealias CGSDefaultConnectionFunc = @convention(c) () -> Int32

        guard let setProp = lookup("CGSSetConnectionProperty"), let defaultConn = lookup("_CGSDefaultConnection") else { return false }

        let setConnectionProperty = unsafeBitCast(setProp, to: CGSSetConnectionPropertyFunc.self)
        let defaultConnection = unsafeBitCast(defaultConn, to: CGSDefaultConnectionFunc.self)

        let cid = defaultConnection()
        _ = setConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        return true
    }

    private func hideSystemCursor() {
        guard isSelecting, !isCursorHidden else { return }
        isCursorHidden = true

        Self.enableBackgroundCursorControl()

        CGDisplayHideCursor(kCGNullDirectDisplay)
        for screen in NSScreen.screens {
            CGDisplayHideCursor(Self.displayID(of: screen))
        }
        NSCursor.hide()
        RegionSelectionView.invisibleCursor.push()
        RegionSelectionView.invisibleCursor.set()
    }

    func showSystemCursor() {
        guard isCursorHidden else {
            NSCursor.arrow.set()
            return
        }
        isCursorHidden = false

        for screen in NSScreen.screens {
            CGDisplayShowCursor(Self.displayID(of: screen))
        }
        CGDisplayShowCursor(kCGNullDirectDisplay)
        NSCursor.unhide()
        NSCursor.pop()
        NSCursor.arrow.set()
    }

    // MARK: - Consuming Event Tap (Live Mode)

    /// Installs a CGEventTap at `.defaultTap` (consuming mode) to **swallow**
    /// mouse-moved, click, drag, and scroll events before they reach underlying apps.
    /// This prevents hover events from opening submenus, changing focus, or activating buttons.
    private func installEventTap() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = Self.makeEventTap(userInfo: selfPtr) else { return }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    static func eventMask(for type: CGEventType) -> CGEventMask {
        CGEventMask(1) << type.rawValue
    }

    static let tapEventTypes: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown,
        .rightMouseUp, .otherMouseDown, .scrollWheel, .keyDown, .flagsChanged
    ]

    static var tapEventsOfInterest: CGEventMask {
        tapEventTypes.reduce(0) { $0 | eventMask(for: $1) }
    }

    typealias EventTapFactory = (
        CGEventTapLocation, CGEventTapPlacement, CGEventTapOptions, CGEventMask, CGEventTapCallBack, UnsafeMutableRawPointer?
    ) -> CFMachPort?

    /// Consuming tap callback: swallows the events `handleTapEvent` handles
    static let consumingTapCallback: CGEventTapCallBack = { (_, type, event, userInfo) -> Unmanaged<CGEvent>? in
        guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
        let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userInfo).takeUnretainedValue()
        let shouldConsume = coordinator.handleTapEvent(type: type, event: event)
        return shouldConsume ? nil : Unmanaged.passUnretained(event)
    }

    /// Listen-only fallback callback: observes events but always passes them on
    static let listenOnlyTapCallback: CGEventTapCallBack = { (_, type, event, userInfo) -> Unmanaged<CGEvent>? in
        guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
        let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userInfo).takeUnretainedValue()
        _ = coordinator.handleTapEvent(type: type, event: event)
        return Unmanaged.passUnretained(event)
    }

    static func promptAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Creates the consuming tap (session tap first, it swallows app dispatch while preserving system
    /// pointer motion; then the HID tap), falling back to a listen-only tap after prompting for Accessibility.
    static func makeEventTap(
        userInfo: UnsafeMutableRawPointer?,
        create: EventTapFactory = CGEvent.tapCreate(tap:place:options:eventsOfInterest:callback:userInfo:),
        onConsumingUnavailable: () -> Void = promptAccessibility
    ) -> CFMachPort? {
        let mask = tapEventsOfInterest
        if let tap = create(.cgSessionEventTap, .headInsertEventTap, .defaultTap, mask, consumingTapCallback, userInfo)
            ?? create(.cghidEventTap, .headInsertEventTap, .defaultTap, mask, consumingTapCallback, userInfo) {
            return tap
        }
        NSLog("Shots: Consuming event tap unavailable. Prompting Accessibility permission and falling back to listen-only.")
        onConsumingUnavailable()
        return create(.cgAnnotatedSessionEventTap, .tailAppendEventTap, .listenOnly, mask, listenOnlyTapCallback, userInfo)
    }

    private func removeEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let src = tapRunLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            }
            CFMachPortInvalidate(tap)
            eventTap = nil
            tapRunLoopSource = nil
        }
    }

    /// Handles observed mouse events. Returns `true` to swallow the event, `false` to pass through.
    @discardableResult
    func handleTapEvent(type: CGEventType, event: CGEvent) -> Bool {
        // Automatically recover if macOS disables the event tap due to timeout or user input
        if Self.isTapDisabledEvent(type) {
            reenableEventTap()
            return false
        }

        // The tap can still deliver events queued before it was removed; ignore them
        // so they cannot re-hide the cursor after the session has finished.
        guard isSelecting else { return false }
        return Self.tapEventHandlers[type.rawValue]?(self, event) ?? false
    }

    static func isTapDisabledEvent(_ type: CGEventType) -> Bool {
        type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
    }

    private func reenableEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    typealias TapEventHandler = (RegionSelectionCoordinator, CGEvent) -> Bool

    /// Session handlers by event type; events without a handler pass through
    static let tapEventHandlers: [UInt32: TapEventHandler] = {
        let consume: TapEventHandler = { _, _ in true }
        return [
            CGEventType.mouseMoved.rawValue: { $0.handlePointerMoved(to: $1.location) },
            CGEventType.leftMouseDragged.rawValue: { $0.handlePointerMoved(to: $1.location) },
            CGEventType.leftMouseDown.rawValue: { $0.handleLeftMouseDown($1) },
            CGEventType.leftMouseUp.rawValue: { $0.handleLeftMouseUp($1) },
            // Never swallow modifier changes
            CGEventType.flagsChanged.rawValue: { $0.handleFlagsChanged($1.flags) },
            CGEventType.rightMouseDown.rawValue: { coordinator, _ in coordinator.cancelSession() },
            CGEventType.scrollWheel.rawValue: consume,
            CGEventType.rightMouseUp.rawValue: consume,
            CGEventType.otherMouseDown.rawValue: consume,
            // Escape cancels; Tab, Return, Enter and Space copy the color in the color picker
            CGEventType.keyDown.rawValue: { $0.handleSessionKey(keyCode: $1.getIntegerValueField(.keyboardEventKeycode)) }
        ]
    }()

    /// Right click: cancels the session (consumed)
    func cancelSession() -> Bool {
        finish(with: nil)
        return true
    }

    /// Mouse moved or dragged: follow the pointer (consumed)
    func handlePointerMoved(to cgPoint: CGPoint) -> Bool {
        liveCurrentPoint = cgPoint
        hideSystemCursor()
        RegionSelectionView.invisibleCursor.set()
        updateOverlays(globalCGPoint: cgPoint)
        return true
    }

    /// Press: copies the color in the color picker, otherwise starts a drag (consumed)
    func handleLeftMouseDown(_ event: CGEvent) -> Bool {
        if activeMode == .colorPicker {
            copyCurrentColorPickerValue()
            return true
        }
        let cgPoint = event.location
        liveStartPoint = cgPoint
        liveCurrentPoint = cgPoint
        liveIsDragging = true
        isFullDisplayModifierHeld = event.flags.contains(fullDisplayModifier)
        updateOverlays(globalCGPoint: cgPoint)
        return true
    }

    /// Release: copies the color in the color picker, otherwise completes the drag (consumed)
    func handleLeftMouseUp(_ event: CGEvent) -> Bool {
        if activeMode == .colorPicker {
            copyCurrentColorPickerValue()
            return true
        }
        guard let start = endLiveDrag() else { return true }
        completeGesture(start: start, end: event.location, flags: event.flags)
        return true
    }

    /// Ends the drag in progress and returns its start point, or nil when no drag is in progress
    func endLiveDrag() -> CGPoint? {
        guard liveIsDragging, let start = liveStartPoint else { return nil }
        liveIsDragging = false
        liveCurrentPoint = nil
        liveStartPoint = nil
        return start
    }

    /// A finished gesture measures in ruler mode, otherwise captures the region, clicked window or display
    func completeGesture(start: CGPoint, end: CGPoint, flags: CGEventFlags) {
        if activeMode == .ruler {
            finishRuler(start: start, end: end)
            return
        }
        performLiveCapture(startCG: start, endCG: end, clickedWindow: clickedWindow(start: start, end: end, flags: flags))
    }

    func finishRuler(start: CGPoint, end: CGPoint) {
        let measurement = Self.rulerClipboardText(startCG: start, endCG: end)
        copyToPasteboard(measurement)
        showNotification("Ruler copied: \(measurement)")
        finish(with: nil, measurement: measurement, colorHex: nil)
    }

    /// A click (no real drag) captures the window under the cursor unless the full-display modifier is held
    func clickedWindow(start: CGPoint, end: CGPoint, flags: CGEventFlags) -> CaptureService.WindowInfo? {
        let modifierHeld = flags.contains(fullDisplayModifier)
        guard Self.isWindowClick(supportsWindowClick: supportsWindowClick, start, end, modifierHeld: modifierHeld) else { return nil }
        return CaptureService.window(at: start, in: onScreenWindows())
    }

    static func isWindowClick(supportsWindowClick: Bool, _ start: CGPoint, _ end: CGPoint, modifierHeld: Bool) -> Bool {
        supportsWindowClick && !isRegionSelection(start, end) && !modifierHeld
    }

    /// Tracks the full-display modifier and redraws when it changes. Never swallows modifier changes.
    func handleFlagsChanged(_ flags: CGEventFlags) -> Bool {
        let held = flags.contains(fullDisplayModifier)
        guard held != isFullDisplayModifierHeld else { return false }
        isFullDisplayModifierHeld = held
        redrawAtLivePoint()
        return false
    }

    private func redrawAtLivePoint() {
        if let point = liveCurrentPoint {
            updateOverlays(globalCGPoint: point)
        }
    }

    // MARK: - Window Click Helpers

    /// Area and OCR selections capture the clicked window; ruler and color picker do not
    private var supportsWindowClick: Bool {
        activeMode == .area || activeMode == .ocr
    }

    /// Whether two CG points span a region selection rather than a click
    static func isRegionSelection(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) >= minimumRegionSize && abs(a.y - b.y) >= minimumRegionSize
    }

    /// Re-reads the on-screen window list at most every `windowListRefreshInterval` while hovering
    private func refreshSessionWindowsIfStale() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - sessionWindowsFetchedAt >= Self.windowListRefreshInterval else { return }
        sessionWindowsFetchedAt = now
        sessionWindows = onScreenWindows()
    }

    /// The window a click at the current state would capture, in CG global space, or nil
    func highlightedWindowBounds(at globalCGPoint: CGPoint) -> CGRect? {
        guard supportsWindowClick, !isFullDisplayModifierHeld, let anchor = windowClickAnchor(for: globalCGPoint) else { return nil }
        return CaptureService.window(at: anchor, in: sessionWindows)?.bounds
    }

    /// While dragging, the press point (nil once the drag spans a region); while hovering, the pointer itself
    private func windowClickAnchor(for globalCGPoint: CGPoint) -> CGPoint? {
        guard liveIsDragging, let start = liveStartPoint else {
            refreshSessionWindowsIfStale()
            return globalCGPoint
        }
        return Self.isRegionSelection(start, globalCGPoint) ? nil : start
    }

    private func copyToPasteboard(_ text: String) {
        writePasteboard(text)
    }

    /// Copies the current color picker value to the pasteboard, displays HUD, and finishes session.
    public func copyCurrentColorPickerValue() {
        guard isSelecting, activeMode == .colorPicker else { return }
        guard let hex = pickedColorHex() else {
            finish(with: nil)
            return
        }
        copyToPasteboard(hex)
        showNotification("Color copied: \(hex)")
        finish(with: nil, measurement: nil, colorHex: hex)
    }

    /// The color under the pointer, or the last value shown when sampling fails
    func pickedColorHex() -> String? {
        sampleColorAtGlobalPoint(currentPointerLocation())?.hex ?? currentColorPickerValue
    }

    /// The live pointer position in CG global space
    func currentPointerLocation() -> CGPoint {
        liveCurrentPoint ?? CGEvent(source: nil)?.location ?? .zero
    }

    // MARK: - Screen Lookup

    static func screenNumber(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    static func displayID(of screen: NSScreen?) -> CGDirectDisplayID {
        screen.flatMap { screenNumber(of: $0) } ?? CGMainDisplayID()
    }

    static func fallbackScreen() -> NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    /// The screen containing a CG point, else the main (or first) screen
    static func screen(containingCGPoint point: CGPoint) -> NSScreen? {
        CaptureService.shared.screen(containingCGPoint: point) ?? fallbackScreen()
    }

    /// Height of the primary display, or `fallback` when no screen is connected
    static func primaryScreenHeight(fallback: CGFloat) -> CGFloat {
        NSScreen.screens.first?.frame.height ?? fallback
    }

    // MARK: - Live Color Sampling

    typealias LiveSampleResult = (hex: String, rgb: (r: Int, g: Int, b: Int), color: NSColor, patch: CGImage?)

    /// Captures a live pixel patch and center color around a global CoreGraphics point.
    public func sampleLiveColorAndPatch(at globalCGPoint: CGPoint) -> (hex: String, rgb: (r: Int, g: Int, b: Int), color: NSColor, patch: CGImage?)? {
        let captureRect = Self.liveCaptureRect(around: globalCGPoint)
        let targetScreen = Self.screen(containingCGPoint: globalCGPoint)
        guard let image = liveCaptureImage(captureRect, screen: targetScreen) else { return nil }

        let scaleX = CGFloat(image.width) / captureRect.width
        let scaleY = CGFloat(image.height) / captureRect.height
        let centerPixelX = Self.pixelIndex(coordinate: globalCGPoint.x, origin: captureRect.origin.x, scale: scaleX, count: image.width)
        let centerPixelY = Self.pixelIndex(coordinate: globalCGPoint.y, origin: captureRect.origin.y, scale: scaleY, count: image.height)

        let patch = Self.patch(from: image, centerX: centerPixelX, centerY: centerPixelY)
        guard let sampled = extractColor(from: image, x: centerPixelX, y: centerPixelY) else { return nil }

        currentColorPickerValue = sampled.hex
        return (hex: sampled.hex, rgb: sampled.rgb, color: Self.srgbColor(sampled.rgb), patch: patch)
    }

    /// 17x17 pt capture rect centred on the pixel under the point
    static func liveCaptureRect(around point: CGPoint) -> CGRect {
        let halfPoints: CGFloat = 8.0
        return CGRect(
            x: floor(point.x) - halfPoints,
            y: floor(point.y) - halfPoints,
            width: halfPoints * 2 + 1,
            height: halfPoints * 2 + 1
        )
    }

    static func srgbColor(_ rgb: (r: Int, g: Int, b: Int)) -> NSColor {
        NSColor(
            srgbRed: CGFloat(rgb.r) / 255.0,
            green: CGFloat(rgb.g) / 255.0,
            blue: CGFloat(rgb.b) / 255.0,
            alpha: 1.0
        )
    }

    /// 1. Live capture from the window list (which excludes our overlay panels because sharingType == .none),
    /// 2. falling back to a display rect capture
    func liveCaptureImage(_ captureRect: CGRect, screen: NSScreen?) -> CGImage? {
        windowListImage(captureRect) ?? screen.flatMap { displayFallbackImage(captureRect, on: $0) }
    }

    private func displayFallbackImage(_ captureRect: CGRect, on screen: NSScreen) -> CGImage? {
        let displayRect = Self.displayLocalRect(
            captureRect,
            screenFrame: screen.frame,
            primaryHeight: Self.primaryScreenHeight(fallback: screen.frame.height)
        )
        return displayRectImage(Self.displayID(of: screen), displayRect)
    }

    /// Converts a global CG rect to the display-local CG rect of the screen with the given AppKit frame
    static func displayLocalRect(_ globalRect: CGRect, screenFrame: NSRect, primaryHeight: CGFloat) -> CGRect {
        let screenTop = primaryHeight - screenFrame.maxY
        return CGRect(
            x: globalRect.origin.x - screenFrame.minX,
            y: globalRect.origin.y - screenTop,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    static let patchSize = 9

    /// The 9x9 pixel patch centred on (centerX, centerY); near the image edge the missing pixels are dark grey
    static func patch(from image: CGImage, centerX: Int, centerY: Int) -> CGImage? {
        let cropRect = CGRect(x: centerX - 4, y: centerY - 4, width: patchSize, height: patchSize)
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        if imageBounds.contains(cropRect) {
            return image.cropping(to: cropRect)
        }
        return paddedPatch(from: image, cropRect: cropRect, imageBounds: imageBounds) ?? image.cropping(to: cropRect)
    }

    static func paddedPatch(from image: CGImage, cropRect: CGRect, imageBounds: CGRect) -> CGImage? {
        guard let (visible, croppedPart) = visiblePart(of: image, cropRect: cropRect, imageBounds: imageBounds),
              let patchCtx = rgbaContext(width: patchSize, height: patchSize) else { return nil }
        patchCtx.interpolationQuality = .none
        patchCtx.setFillColor(CGColor(gray: 0.12, alpha: 1.0))
        patchCtx.fill(CGRect(x: 0, y: 0, width: patchSize, height: patchSize))
        let localX = visible.minX - cropRect.minX
        let localTop = visible.minY - cropRect.minY
        let drawY = CGFloat(patchSize) - localTop - visible.height
        patchCtx.draw(croppedPart, in: CGRect(x: localX, y: drawY, width: visible.width, height: visible.height))
        return patchCtx.makeImage()
    }

    /// The part of `cropRect` inside the image, and its pixels; nil when the crop misses the image.
    /// (A null intersection is also empty.)
    static func visiblePart(of image: CGImage, cropRect: CGRect, imageBounds: CGRect) -> (rect: CGRect, image: CGImage)? {
        let visible = cropRect.intersection(imageBounds)
        guard !visible.isEmpty, let croppedPart = image.cropping(to: visible) else { return nil }
        return (visible, croppedPart)
    }

    /// 8-bit sRGB RGBA bitmap context (premultiplied, big-endian), nil for an empty size
    static func rgbaContext(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
    }

    private func startLiveColorPickerTimer() {
        colorPickerRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
            self?.refreshLiveColorPicker()
        }
        RunLoop.main.add(timer, forMode: .common)
        colorPickerRefreshTimer = timer
    }

    private func stopLiveColorPickerTimer() {
        colorPickerRefreshTimer?.invalidate()
        colorPickerRefreshTimer = nil
    }

    /// Minimum spacing of mouse-driven live color samples (120 Hz)
    static let mouseColorSampleInterval: TimeInterval = 1.0 / 120.0
    var lastMouseColorSampleTime: TimeInterval = 0

    /// Timer tick: repaints only when the pixels under the loupe (or the sampled point) actually changed
    func refreshLiveColorPicker() {
        guard isSelecting, activeMode == .colorPicker, updateLiveColorSample(at: currentPointerLocation()) else { return }
        overlayViews.forEach { $0.refreshLiveSample() }
    }

    /// Selection views of the session's overlay panels
    var overlayViews: [RegionSelectionView] {
        overlayPanels.compactMap { $0.contentView as? RegionSelectionView }
    }

    /// Takes one live sample at `point` and caches it for drawing.
    /// Returns true when the sample differs from the cached one (a redraw is needed).
    @discardableResult
    func updateLiveColorSample(at point: CGPoint) -> Bool {
        let sample = sampleLiveColorAndPatch(at: point).map { Self.makeLiveSample($0, at: point) }
        let previous = liveColorSample
        liveColorSample = sample
        return Self.liveSampleChanged(from: previous, to: sample)
    }

    static func makeLiveSample(_ live: LiveSampleResult, at point: CGPoint) -> LiveColorSample {
        let normalizedPatch = live.patch.flatMap { Self.normalizedPatch($0) }
        return LiveColorSample(
            point: point,
            hex: live.hex,
            rgb: live.rgb,
            color: live.color,
            patch: normalizedPatch?.image ?? live.patch,
            patchBytes: normalizedPatch?.bytes ?? []
        )
    }

    /// Whether replacing `old` with `new` changes what the loupe shows
    static func liveSampleChanged(from old: LiveColorSample?, to new: LiveColorSample?) -> Bool {
        guard let old = old, let new = new else { return (old == nil) != (new == nil) }
        return old.differs(from: new)
    }

    /// Redraws a patch into its own small RGBA buffer: the cached sample then does not retain the
    /// whole capture, and its bytes can be compared cheaply between ticks
    static func normalizedPatch(_ patch: CGImage) -> (image: CGImage, bytes: [UInt8])? {
        let width = patch.width, height = patch.height
        guard let ctx = rgbaContext(width: width, height: height) else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: width, height: height))
        return snapshot(of: ctx)
    }

    /// Image and raw RGBA bytes of an `rgbaContext`; nil for a context without a bitmap
    static func snapshot(of ctx: CGContext) -> (image: CGImage, bytes: [UInt8])? {
        guard let data = ctx.data, let image = ctx.makeImage() else { return nil }
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: ctx.width * ctx.height * 4))
        return (image, bytes)
    }

    // MARK: - Pure helpers (unit tested)

    /// Index of the pixel covering `coordinate` in an image whose pixel 0 starts at `origin`
    /// (points) with `scale` pixels per point. Pixel i covers [origin + i/scale, origin + (i+1)/scale),
    /// so this must floor: rounding picks the neighbour once the cursor is past a pixel's midpoint.
    static func pixelIndex(coordinate: CGFloat, origin: CGFloat, scale: CGFloat, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let raw = ((coordinate - origin) * scale).rounded(.down)
        guard raw.isFinite else { return 0 }
        return max(0, min(Int(raw), count - 1))
    }

    /// Ruler text shared by the on-screen badge and the clipboard (backing pixels, like the badge)
    static func rulerMeasurementText(dxPoints: CGFloat, dyPoints: CGFloat, scale: CGFloat) -> String {
        let dx = abs(dxPoints) * scale
        let dy = abs(dyPoints) * scale
        return String(format: "W: %.0f px  H: %.0f px  Dist: %.1f px", dx, dy, hypot(dx, dy))
    }

    /// Ruler position text shared by badge and clipboard: pixels from the display's top-left corner
    static func rulerPositionText(xPoints: CGFloat, yPointsFromTop: CGFloat, scale: CGFloat) -> String {
        let x = Int((xPoints * scale).rounded())
        let y = Int((yPointsFromTop * scale).rounded())
        return "X: \(x) px  Y: \(y) px"
    }

    /// Clipboard text for a finished ruler gesture in global CG coordinates; matches what the badge showed
    static func rulerClipboardText(
        startCG: CGPoint,
        endCG: CGPoint,
        screenFrame: NSRect,
        primaryHeight: CGFloat,
        scale: CGFloat
    ) -> String {
        let dx = endCG.x - startCG.x
        let dy = endCG.y - startCG.y
        if abs(dx) < 2 && abs(dy) < 2 {
            let displayTop = primaryHeight - screenFrame.maxY
            return rulerPositionText(xPoints: endCG.x - screenFrame.minX, yPointsFromTop: endCG.y - displayTop, scale: scale)
        }
        return rulerMeasurementText(dxPoints: dx, dyPoints: dy, scale: scale)
    }

    /// Clipboard text for a ruler gesture, measured on the screen where it ended
    static func rulerClipboardText(startCG: CGPoint, endCG: CGPoint) -> String {
        let screen = screen(containingCGPoint: endCG)
        return rulerClipboardText(
            startCG: startCG,
            endCG: endCG,
            screenFrame: screen?.frame ?? .zero,
            primaryHeight: primaryScreenHeight(fallback: 0),
            scale: screen?.backingScaleFactor ?? 1
        )
    }

    public func sampleColorAtGlobalPoint(_ globalCGPoint: CGPoint) -> (hex: String, rgb: (r: Int, g: Int, b: Int))? {
        if let live = sampleLiveColorAndPatch(at: globalCGPoint) {
            return (live.hex, live.rgb)
        }
        guard let screen = Self.screen(containingCGPoint: globalCGPoint), let image = displaySnapshot(of: screen) else { return nil }
        let pixel = Self.displayPixel(
            for: globalCGPoint,
            screenFrame: screen.frame,
            primaryHeight: Self.primaryScreenHeight(fallback: screen.frame.height),
            imageWidth: image.width,
            imageHeight: image.height
        )
        return extractColor(from: image, x: pixel.x, y: pixel.y)
    }

    /// The session snapshot of the screen's display, else a fresh full-display capture
    func displaySnapshot(of screen: NSScreen) -> CGImage? {
        let displayID = Self.displayID(of: screen)
        return screenSnapshots[displayID] ?? fullDisplayImage(displayID)
    }

    /// Pixel of a full-display image (of the screen with AppKit frame `screenFrame`) under a global CG point
    static func displayPixel(
        for globalCGPoint: CGPoint,
        screenFrame: NSRect,
        primaryHeight: CGFloat,
        imageWidth: Int,
        imageHeight: Int
    ) -> (x: Int, y: Int) {
        let screenTop = primaryHeight - screenFrame.maxY
        let localX = globalCGPoint.x - screenFrame.minX
        let localY = globalCGPoint.y - screenTop
        let scaleX = CGFloat(imageWidth) / screenFrame.width
        let scaleY = CGFloat(imageHeight) / screenFrame.height
        return (
            pixelIndex(coordinate: localX, origin: 0, scale: scaleX, count: imageWidth),
            pixelIndex(coordinate: localY, origin: 0, scale: scaleY, count: imageHeight)
        )
    }

    static func isPixel(x: Int, y: Int, insideImageOfWidth width: Int, height: Int) -> Bool {
        x >= 0 && x < width && y >= 0 && y < height
    }

    public func extractColor(from image: CGImage, x: Int, y: Int) -> (hex: String, rgb: (r: Int, g: Int, b: Int))? {
        guard Self.isPixel(x: x, y: y, insideImageOfWidth: image.width, height: image.height),
              let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        return Self.pixelRGB(of: cropped).map { (hex: Self.hexString($0), rgb: $0) }
    }

    /// sRGB components of a (1x1) image's pixel
    static func pixelRGB(of cropped: CGImage) -> (r: Int, g: Int, b: Int)? {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    static func hexString(_ rgb: (r: Int, g: Int, b: Int)) -> String {
        String(format: "#%02X%02X%02X", rgb.r, rgb.g, rgb.b)
    }

    /// Update mouse coordinates and selection rect on all screen overlays.
    func updateOverlays(globalCGPoint: NSPoint) {
        if !isCursorHidden {
            hideSystemCursor()
        }
        RegionSelectionView.invisibleCursor.set()

        sampleLiveColorIfMoved(to: globalCGPoint)

        let screenHeight = sessionPrimaryHeight
        let windowCGBounds = highlightedWindowBounds(at: globalCGPoint)
        let selection = liveSelection

        for view in overlayViews {
            let screenFrame = view.targetScreen.frame
            view.externalUpdate(
                mousePoint: Self.localMousePoint(globalCGPoint, screenFrame: screenFrame, primaryHeight: screenHeight),
                isDragging: liveIsDragging,
                selectionStart: selection.map { Self.localPoint($0.start, screenFrame: screenFrame, primaryHeight: screenHeight) },
                selectionCurrent: selection.map { Self.localPoint($0.current, screenFrame: screenFrame, primaryHeight: screenHeight) },
                windowHighlight: windowCGBounds.map { Self.localRect($0, screenFrame: screenFrame, primaryHeight: screenHeight) }
            )
        }
    }

    /// Color picker: sample here; draw() only renders the cached sample. A 500-1000 Hz mouse would otherwise trigger a
    /// window-server capture per event: sample at most at display rate and only when the pixel under the
    /// cursor changed. A skipped final position is picked up by the 30 Hz refresh timer.
    private func sampleLiveColorIfMoved(to globalCGPoint: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        guard activeMode == .colorPicker,
              Self.shouldResample(previous: liveColorSample?.point, point: globalCGPoint, elapsed: now - lastMouseColorSampleTime)
        else { return }
        lastMouseColorSampleTime = now
        updateLiveColorSample(at: globalCGPoint)
    }

    /// A new sample is due when the pointer moved to another pixel and the sampling interval has passed
    static func shouldResample(previous: CGPoint?, point: CGPoint, elapsed: TimeInterval) -> Bool {
        let samePixel = previous.map { isSamePixel($0, point) } ?? false
        return !samePixel && elapsed >= mouseColorSampleInterval
    }

    static func isSamePixel(_ a: CGPoint, _ b: CGPoint) -> Bool {
        floor(a.x) == floor(b.x) && floor(a.y) == floor(b.y)
    }

    /// The live drag in CG global space, while dragging
    var liveSelection: (start: CGPoint, current: CGPoint)? {
        guard liveIsDragging, let start = liveStartPoint, let current = liveCurrentPoint else { return nil }
        return (start, current)
    }

    /// Converts a global CG point to view coordinates of the overlay on the screen with AppKit frame `screenFrame`
    static func localPoint(_ cgPoint: CGPoint, screenFrame: NSRect, primaryHeight: CGFloat) -> NSPoint {
        NSPoint(
            x: cgPoint.x - screenFrame.origin.x,
            y: (primaryHeight - cgPoint.y) - screenFrame.origin.y
        )
    }

    /// The pointer in view coordinates when it is on that screen, else nil. Containment is tested in CG space:
    /// the top row (CG y == 0) maps to AppKit y == frame.maxY, which NSRect.contains excludes
    static func localMousePoint(_ cgPoint: CGPoint, screenFrame: NSRect, primaryHeight: CGFloat) -> NSPoint? {
        let isOnThisScreen = CaptureService.cgDisplayRect(for: screenFrame, primaryHeight: primaryHeight).contains(cgPoint)
        return isOnThisScreen ? localPoint(cgPoint, screenFrame: screenFrame, primaryHeight: primaryHeight) : nil
    }

    /// Converts a global CG rect to view coordinates of the overlay on the screen with AppKit frame `screenFrame`
    static func localRect(_ cgRect: CGRect, screenFrame: NSRect, primaryHeight: CGFloat) -> NSRect {
        NSRect(
            x: cgRect.minX - screenFrame.origin.x,
            y: (primaryHeight - cgRect.maxY) - screenFrame.origin.y,
            width: cgRect.width,
            height: cgRect.height
        )
    }

    /// Where a finished live selection is captured: the target screen and the selection in its view coordinates
    struct LiveCaptureTarget {
        let screen: NSScreen
        let primaryHeight: CGFloat
        let displayID: CGDirectDisplayID
        let selection: NSRect

        var screenFrame: NSRect { screen.frame }
        var isRegion: Bool { RegionSelectionCoordinator.isRegionRect(selection) }
    }

    static func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) / 2.0, y: (a.y + b.y) / 2.0)
    }

    /// The screen containing a CG point, else the main (or first) screen, else a detached screen
    static func captureScreen(containingCGPoint point: CGPoint) -> NSScreen {
        screen(containingCGPoint: point) ?? NSScreen()
    }

    static func liveCaptureTarget(startCG: CGPoint, endCG: CGPoint, screen: NSScreen, primaryHeight: CGFloat) -> LiveCaptureTarget {
        let frame = screen.frame
        let selection = CaptureService.shared.normalizedRect(
            from: localPoint(startCG, screenFrame: frame, primaryHeight: primaryHeight),
            to: localPoint(endCG, screenFrame: frame, primaryHeight: primaryHeight)
        )
        return LiveCaptureTarget(screen: screen, primaryHeight: primaryHeight, displayID: displayID(of: screen), selection: selection)
    }

    /// Whether a selection rect (view coordinates) is large enough to count as a region rather than a click
    static func isRegionRect(_ rect: NSRect) -> Bool {
        rect.width >= minimumRegionSize && rect.height >= minimumRegionSize
    }

    /// A clicked window's bounds in view coordinates, clipped to the display; nil when there is none or it is a sliver
    static func clickedWindowRect(_ bounds: CGRect?, screenFrame: NSRect, primaryHeight: CGFloat) -> NSRect? {
        guard let bounds = bounds else { return nil }
        let rect = localRect(bounds, screenFrame: screenFrame, primaryHeight: primaryHeight)
            .intersection(NSRect(origin: .zero, size: screenFrame.size))
        return isRegionRect(rect) ? rect : nil
    }

    /// Region reported to a region-selection caller: the clicked window, else the selection, else the whole display
    static func regionRect(selection: NSRect, clickedWindowBounds: CGRect?, screenFrame: NSRect, primaryHeight: CGFloat) -> NSRect {
        clickedWindowRect(clickedWindowBounds, screenFrame: screenFrame, primaryHeight: primaryHeight)
            ?? (isRegionRect(selection) ? selection : NSRect(origin: .zero, size: screenFrame.size))
    }

    /// On mouse release: hide overlays, take a clean screenshot of the display, and crop to selection.
    func performLiveCapture(startCG: NSPoint, endCG: NSPoint, clickedWindow: CaptureService.WindowInfo? = nil) {
        let target = Self.liveCaptureTarget(
            startCG: startCG,
            endCG: endCG,
            screen: Self.captureScreen(containingCGPoint: Self.midpoint(startCG, endCG)),
            primaryHeight: Self.primaryScreenHeight(fallback: 0)
        )

        hideOverlaysForCapture()

        if let regHandler = regionCompletionHandler {
            deliverRegion(target, clickedWindow: clickedWindow, to: regHandler)
            return
        }

        runCapture(on: target.screen) { [weak self] in
            self?.capture(target, clickedWindow: clickedWindow)
        }
    }

    /// Hides the overlays immediately before the screen capture and gives the cursor back
    private func hideOverlaysForCapture() {
        for panel in overlayPanels {
            panel.orderOut(nil)
        }
        CATransaction.flush()

        // Give the cursor back on release; the capture below never includes the live cursor
        showSystemCursor()
    }

    private func deliverRegion(
        _ target: LiveCaptureTarget,
        clickedWindow: CaptureService.WindowInfo?,
        to handler: (SelectedRegionInfo?) -> Void
    ) {
        regionCompletionHandler = nil
        finish(with: nil)
        let rect = Self.regionRect(
            selection: target.selection,
            clickedWindowBounds: clickedWindow?.bounds,
            screenFrame: target.screenFrame,
            primaryHeight: target.primaryHeight
        )
        handler(SelectedRegionInfo(rect: rect, screen: target.screen, displayID: target.displayID))
    }

    /// Area captures with a delay run after a countdown; everything else captures right away
    static func usesCountdown(delay: Int, mode: CaptureOverlayMode) -> Bool {
        delay > 0 && mode == .area
    }

    private func runCapture(on screen: NSScreen, _ captureAction: @escaping () -> Void) {
        guard Self.usesCountdown(delay: activeDelaySeconds, mode: activeMode) else {
            captureAction()
            return
        }
        releaseInputForCountdown()
        startCountdown(activeDelaySeconds, screen, captureAction, { [weak self] in
            self?.finish(with: nil)
        })
    }

    /// Removes the event tap, hotkeys and key monitor and restores the system cursor so the user can
    /// interact freely during the countdown
    private func releaseInputForCountdown() {
        removeHotKeys()
        removeEventTap()
        removeLocalKeyMonitor()
        showSystemCursor()
        NSCursor.unhide()
        NSCursor.arrow.set()
        CGDisplayShowCursor(kCGNullDirectDisplay)
    }

    /// A real drag captures the region; a click captures the clicked window, else the whole display
    func capture(_ target: LiveCaptureTarget, clickedWindow: CaptureService.WindowInfo?) {
        if target.isRegion {
            captureSelectedRegion(target)
            return
        }
        guard let window = clickedWindow else {
            captureFullDisplay(target)
            return
        }
        captureClickedWindow(window, target: target)
    }

    private func captureClickedWindow(_ window: CaptureService.WindowInfo, target: LiveCaptureTarget) {
        let isOCR = activeMode == .ocr
        recordLastCapture(LastCaptureRecord(mode: .window(windowID: window.id, screenFrame: target.screenFrame, isOCR: isOCR)))
        let image = windowCaptureImage(window.id, isOCR: isOCR)
        if image == nil {
            NSLog("Window capture failed for window %u", window.id)
        }
        // Never substitute a full-display image for a failed window capture
        finish(with: image)
    }

    /// The cursor is never composited into OCR input
    private func windowCaptureImage(_ windowID: CGWindowID, isOCR: Bool) -> CGImage? {
        isOCR ? captureWindowImage(windowID) : captureWindowImageWithCursor(windowID, includeCursor())
    }

    private func captureSelectedRegion(_ target: LiveCaptureTarget) {
        recordLastCapture(LastCaptureRecord(mode: Self.regionRecordMode(isOCR: activeMode == .ocr, target)))
        let image = captureRegionImage(target.displayID, target.selection, target.screenFrame.size)
            .flatMap { cursorComposited($0, on: target.screen, cropRect: target.selection) }
        if image == nil {
            NSLog("Region capture failed for selection %@", NSStringFromRect(target.selection))
        }
        // Never substitute a full-display image for a failed region capture
        finish(with: image)
    }

    /// Click without drag captures the full display
    private func captureFullDisplay(_ target: LiveCaptureTarget) {
        recordLastCapture(LastCaptureRecord(mode: Self.fullDisplayRecordMode(isOCR: activeMode == .ocr, target)))
        let image = fullDisplayImage(target.displayID)
            .flatMap { cursorComposited($0, on: target.screen, cropRect: nil) }
        finish(with: image)
    }

    /// The image with the cursor composited when the setting asks for it
    private func cursorComposited(_ image: CGImage, on screen: NSScreen, cropRect: NSRect?) -> CGImage? {
        includeCursor() ? compositeCursor(image, screen, cropRect) : image
    }

    static func regionRecordMode(isOCR: Bool, _ target: LiveCaptureTarget) -> LastCaptureRecord.Mode {
        isOCR
            ? .ocr(rect: target.selection, screenFrame: target.screenFrame, displayID: target.displayID)
            : .region(rect: target.selection, screenFrame: target.screenFrame, displayID: target.displayID)
    }

    static func fullDisplayRecordMode(isOCR: Bool, _ target: LiveCaptureTarget) -> LastCaptureRecord.Mode {
        isOCR
            ? .ocr(rect: NSRect(origin: .zero, size: target.screenFrame.size), screenFrame: target.screenFrame, displayID: target.displayID)
            : .fullscreen
    }

    // MARK: - HotKey Handling (Escape & Tab)

    private func installHotKeys() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.hotKeyEventHandler,
            1,
            &eventType,
            selfPtr,
            &escapeEventHandlerRef
        )

        if status == noErr {
            RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                escapeHotKeyID,
                GetApplicationEventTarget(),
                0,
                &escapeHotKeyRef
            )

            if activeMode == .colorPicker {
                RegisterEventHotKey(
                    UInt32(kVK_Tab),
                    0,
                    tabHotKeyID,
                    GetApplicationEventTarget(),
                    0,
                    &tabHotKeyRef
                )
            }
        }
    }

    /// Carbon hot key handler: forwards the pressed hot key to the coordinator on the main queue
    static let hotKeyEventHandler: EventHandlerUPP = { (_, theEvent, userData) -> OSStatus in
        guard let userData = userData, let hotKeyID = pressedHotKeyID(theEvent) else { return noErr }
        let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async {
            coordinator.handleHotKey(id: hotKeyID)
        }
        return noErr
    }

    /// The hot key ID carried by a hot key event, or nil when the event has none
    static func pressedHotKeyID(_ event: EventRef?) -> UInt32? {
        var hkID = EventHotKeyID()
        let paramStatus = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkID
        )
        return paramStatus == noErr ? hkID.id : nil
    }

    /// Escape (id 99) cancels the session; Tab (id 98) copies the color picker value
    func handleHotKey(id: UInt32) {
        switch id {
        case escapeHotKeyID.id:
            finish(with: nil)
        case tabHotKeyID.id:
            copyCurrentColorPickerValue()
        default:
            break
        }
    }

    private func removeHotKeys() {
        if let ref = escapeHotKeyRef {
            UnregisterEventHotKey(ref)
            escapeHotKeyRef = nil
        }
        if let ref = tabHotKeyRef {
            UnregisterEventHotKey(ref)
            tabHotKeyRef = nil
        }
        if let handler = escapeEventHandlerRef {
            RemoveEventHandler(handler)
            escapeEventHandlerRef = nil
        }
    }

    // MARK: - Geometry & Cropping Helpers

    private func normalizedRect(from p1: NSPoint, to p2: NSPoint) -> NSRect {
        CaptureService.shared.normalizedRect(from: p1, to: p2)
    }

    private func cropImage(_ image: CGImage, to selRect: NSRect, in viewSize: NSSize) -> CGImage? {
        CaptureService.shared.cropImage(image, to: selRect, in: viewSize)
    }
}

// MARK: - Overlay Panel Subclass

private final class RegionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        sharingType = .none
    }
}

// MARK: - Region Selection View

final class RegionSelectionView: NSView {
    fileprivate(set) var targetScreen: NSScreen
    private(set) var mode: CaptureOverlayMode
    private(set) var screenImage: CGImage?

    /// Everything the overlay draws from, as last pushed by the coordinator
    struct OverlayState: Equatable {
        var currentMousePoint: NSPoint?
        var isDragging = false
        var startPoint: NSPoint?
        var currentPoint: NSPoint?
        /// Bounds of the window a click would capture, in view coordinates (may extend past this screen)
        var windowHighlight: NSRect?
    }

    private(set) var state = OverlayState()

    private var startPoint: NSPoint? { state.startPoint }
    private var currentPoint: NSPoint? { state.currentPoint }
    private var currentMousePoint: NSPoint? { state.currentMousePoint }
    private var isDragging: Bool { state.isDragging }
    private var windowHighlight: NSRect? { state.windowHighlight }

    /// The point the crosshair, badges and loupe follow: the drag's current point, else the pointer
    var activePoint: NSPoint? { currentPoint ?? currentMousePoint }

    /// Start and current point of the drag in progress
    var dragSelection: (start: NSPoint, current: NSPoint)? {
        guard isDragging, let start = startPoint, let current = currentPoint else { return nil }
        return (start, current)
    }

    init(
        frame frameRect: NSRect,
        screen: NSScreen,
        mode: CaptureOverlayMode = .area,
        screenImage: CGImage? = nil
    ) {
        self.targetScreen = screen
        self.mode = mode
        self.screenImage = screenImage
        super.init(frame: frameRect)
        wantsLayer = true

        let cursorTracking = NSTrackingArea(
            rect: .zero,
            options: [.cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(cursorTracking)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Prepares a pooled view for a new session
    func configure(screen: NSScreen, mode: CaptureOverlayMode, screenImage: CGImage?) {
        targetScreen = screen
        self.mode = mode
        self.screenImage = screenImage
        needsDisplay = true
    }

    /// Clears the session state and releases the color picker snapshot while the panel is pooled
    func reset() {
        state = OverlayState()
        screenImage = nil
        needsDisplay = true
    }

    /// Bounds check matching `CaptureService.cgDisplayRect` containment: half-open [minX, maxX) and [minY, maxY)
    /// in CG space, i.e. x in [minX, maxX) and y in (minY, maxY] in AppKit. The top row (CG y == 0 -> AppKit
    /// y == bounds.maxY) is inside; the right column and bottom row belong to the neighbouring display, which
    /// matters because a drag's current point is sent to every screen's overlay unclipped.
    func containsPoint(_ pt: NSPoint) -> Bool {
        !bounds.isEmpty && Self.isWithinColumns(pt.x, of: bounds) && Self.isWithinRows(pt.y, of: bounds)
    }

    /// x in [minX, maxX)
    static func isWithinColumns(_ x: CGFloat, of rect: NSRect) -> Bool {
        x >= rect.minX && x < rect.maxX
    }

    /// y in (minY, maxY]: AppKit rows of the half-open CG range
    static func isWithinRows(_ y: CGFloat, of rect: NSRect) -> Bool {
        y > rect.minY && y <= rect.maxY
    }

    /// Triggers a repaint of the color picker loupe and badge when the underlying live screen changes
    func refreshLiveSample() {
        liveSampleDirtyRects().forEach { setNeedsDisplay($0) }
    }

    /// Areas to repaint for a new live sample: only in color picker mode, while the pointer is on this screen
    func liveSampleDirtyRects() -> [NSRect] {
        guard mode == .colorPicker, let pt = activePoint, containsPoint(pt) else { return [] }
        return dirtyRects()
    }

    // MARK: - External Updates from Event Tap

    func externalUpdate(
        mousePoint: NSPoint?,
        isDragging dragging: Bool,
        selectionStart: NSPoint?,
        selectionCurrent: NSPoint?,
        windowHighlight highlight: NSRect? = nil
    ) {
        let newState = OverlayState(
            currentMousePoint: mousePoint,
            isDragging: dragging,
            startPoint: selectionStart,
            currentPoint: selectionCurrent,
            windowHighlight: highlight
        )
        guard newState != state else { return }

        // Repaint only what changed: the previous and the new crosshair/badge/marquee areas
        let oldDirty = dirtyRects()
        state = newState
        for rect in oldDirty + dirtyRects() {
            setNeedsDisplay(rect)
        }
    }

    /// Bounds of everything drawn for the current state. Badges and the loupe sit next to the
    /// active point (flipped or clamped at screen edges), so a fixed neighbourhood covers them.
    func dirtyRects() -> [NSRect] {
        activePointDirtyRects() + selectionDirtyRects() + windowHighlightDirtyRects()
    }

    private func activePointDirtyRects() -> [NSRect] {
        guard let pt = activePoint else { return [] }
        let reach = Self.dirtyReach(for: mode)
        let around = NSRect(x: pt.x - reach.width, y: pt.y - reach.height, width: reach.width * 2, height: reach.height * 2)
        guard mode == .ruler else { return [around] }
        // Full-screen alignment guidelines
        return [
            around,
            NSRect(x: 0, y: round(pt.y) - 2, width: bounds.width, height: 4),
            NSRect(x: round(pt.x) - 2, y: 0, width: 4, height: bounds.height)
        ]
    }

    private func selectionDirtyRects() -> [NSRect] {
        guard let drag = dragSelection else { return [] }
        return [normalizedRect(from: drag.start, to: drag.current).insetBy(dx: -6, dy: -6)]
    }

    private func windowHighlightDirtyRects() -> [NSRect] {
        guard let visible = windowHighlight?.insetBy(dx: -4, dy: -4).intersection(bounds),
              !visible.isNull, !visible.isEmpty else { return [] }
        return [visible]
    }

    /// Half-extent around the active point that covers everything drawn there in each mode:
    /// area/OCR: crosshair (32pt) + number badge; ruler: pill badge (~260pt wide);
    /// color picker: 135pt loupe + 46pt badge placed 22pt away (either side), plus shadow
    static func dirtyReach(for mode: CaptureOverlayMode) -> NSSize {
        switch mode {
        case .area, .ocr: return NSSize(width: 110, height: 50)
        case .ruler: return NSSize(width: 320, height: 80)
        case .colorPicker: return NSSize(width: 220, height: 240)
        }
    }

    override var acceptsFirstResponder: Bool { false }

    // MARK: - Transparent Native Cursor

    static let invisibleCursor: NSCursor = {
        let size = NSSize(width: 1, height: 1)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.clear.set()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    override func resetCursorRects() {
        super.resetCursorRects()
        discardCursorRects()
        addCursorRect(bounds, cursor: Self.invisibleCursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        Self.invisibleCursor.set()
    }

    // MARK: - Drawing & Rendering

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawMode(in: context)
    }

    private func drawMode(in context: CGContext) {
        switch mode {
        case .ruler:
            drawRuler(in: context)
        case .colorPicker:
            drawColorPicker(in: context)
        default: // .area, .ocr
            drawAreaAndOCR(in: context, isOCR: mode == .ocr)
        }
    }

    // MARK: - Area & OCR Modes

    /// Colors (and badge tag) of the area and OCR overlays
    struct AreaPalette {
        let highlightFill: CGColor
        let highlightStroke: CGColor
        let marqueeFill: CGColor
        let marqueeOuterStroke: CGColor
        let marqueeInnerStroke: CGColor
        let ringColor: CGColor?
        let tag: String?
    }

    static let areaPalette = AreaPalette(
        highlightFill: CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.16),
        highlightStroke: CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.90),
        // Bright luminous translucent highlight, vibrant macOS accent outer border, bright pure white inner border
        marqueeFill: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22),
        marqueeOuterStroke: CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.90),
        marqueeInnerStroke: CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0),
        ringColor: nil,
        tag: nil
    )

    static let ocrPalette = AreaPalette(
        highlightFill: CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.16),
        highlightStroke: CGColor(red: 0.58, green: 0.20, blue: 0.92, alpha: 0.90),
        // Lavender translucent highlight, vibrant violet outer border, bright lavender inner border
        marqueeFill: CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.18),
        marqueeOuterStroke: CGColor(red: 0.58, green: 0.20, blue: 0.92, alpha: 0.95),
        marqueeInnerStroke: CGColor(red: 0.85, green: 0.70, blue: 1.0, alpha: 1.0),
        ringColor: CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.90),
        tag: "OCR"
    )

    static func palette(isOCR: Bool) -> AreaPalette {
        isOCR ? ocrPalette : areaPalette
    }

    private func drawAreaAndOCR(in context: CGContext, isOCR: Bool) {
        let palette = Self.palette(isOCR: isOCR)
        // 0. Window a click would capture
        drawWindowHighlight(in: context, palette: palette)
        // 1. Selection Marquee
        drawSelectionMarquee(in: context, palette: palette)
        // 2. Precision reticle crosshair cursor
        drawAreaReticle(in: context, palette: palette)
    }

    private func drawWindowHighlight(in context: CGContext, palette: AreaPalette) {
        guard let highlight = windowHighlight, highlight.intersects(bounds) else { return }
        context.saveGState()
        let path = CGPath(roundedRect: highlight.insetBy(dx: 1, dy: 1), cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.addPath(path)
        context.setFillColor(palette.highlightFill)
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(palette.highlightStroke)
        context.setLineWidth(2)
        context.strokePath()
        context.restoreGState()
    }

    private func drawSelectionMarquee(in context: CGContext, palette: AreaPalette) {
        guard let drag = dragSelection else { return }
        let selRect = normalizedRect(from: drag.start, to: drag.current)
        guard selRect.width > 0 && selRect.height > 0 else { return }
        context.saveGState()

        context.setFillColor(palette.marqueeFill)
        context.fill(selRect)

        // Outer border (1.5pt)
        context.setStrokeColor(palette.marqueeOuterStroke)
        context.setLineWidth(1.5)
        context.stroke(selRect.insetBy(dx: -0.75, dy: -0.75))

        // Inner border (1.0pt)
        context.setStrokeColor(palette.marqueeInnerStroke)
        context.setLineWidth(1.0)
        context.stroke(selRect)
        context.restoreGState()

        drawSelectionDimensionsBadge(start: drag.start, current: drag.current, in: context, tag: palette.tag)
    }

    private func drawAreaReticle(in context: CGContext, palette: AreaPalette) {
        guard let pt = activePoint, containsPoint(pt) else { return }
        drawPrecisionCrosshair(at: pt, in: context, ringColorOverride: palette.ringColor)

        if !isDragging {
            drawCoordinateBadge(at: pt, in: context, tag: palette.tag)
        }
    }

    // MARK: - Ruler Mode

    private func drawRuler(in context: CGContext) {
        guard let pt = activePoint, containsPoint(pt) else { return }

        // 1. Full-screen alignment guidelines
        drawRulerGuidelines(at: pt, in: context)

        // 2. Measurement Vector & Rect
        if let drag = dragSelection {
            drawRulerMeasurement(start: drag.start, current: drag.current, in: context)
        } else {
            drawPrecisionCrosshair(at: pt, in: context)
            let text = RegionSelectionCoordinator.rulerPositionText(
                xPoints: pt.x,
                yPointsFromTop: bounds.height - pt.y,
                scale: targetScreen.backingScaleFactor
            )
            drawPillBadge(text: text, at: pt, in: context)
        }
    }

    private func drawRulerGuidelines(at pt: NSPoint, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.45))
        context.setLineWidth(1.0)
        let dashes: [CGFloat] = [4.0, 3.0]
        context.setLineDash(phase: 0, lengths: dashes)

        // Horizontal guideline
        context.move(to: CGPoint(x: 0, y: round(pt.y)))
        context.addLine(to: CGPoint(x: bounds.width, y: round(pt.y)))

        // Vertical guideline
        context.move(to: CGPoint(x: round(pt.x), y: 0))
        context.addLine(to: CGPoint(x: round(pt.x), y: bounds.height))
        context.strokePath()
        context.restoreGState()
    }

    private func drawRulerMeasurement(start: NSPoint, current: NSPoint, in context: CGContext) {
        let selRect = normalizedRect(from: start, to: current)
        guard selRect.width > 0 && selRect.height > 0 else { return }
        context.saveGState()

        // Light blue box fill
        context.setFillColor(CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.12))
        context.fill(selRect)

        // Perimeter stroke
        context.setStrokeColor(CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.85))
        context.setLineWidth(1.0)
        context.stroke(selRect)

        // Diagonal measurement vector
        context.setStrokeColor(CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.95))
        context.setLineWidth(1.5)
        context.move(to: CGPoint(x: start.x, y: start.y))
        context.addLine(to: CGPoint(x: current.x, y: current.y))
        context.strokePath()

        // Endpoint circles
        context.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
        context.fillEllipse(in: CGRect(x: start.x - 3.0, y: start.y - 3.0, width: 6.0, height: 6.0))
        context.fillEllipse(in: CGRect(x: current.x - 3.0, y: current.y - 3.0, width: 6.0, height: 6.0))

        context.restoreGState()

        let text = RegionSelectionCoordinator.rulerMeasurementText(
            dxPoints: current.x - start.x,
            dyPoints: current.y - start.y,
            scale: targetScreen.backingScaleFactor
        )
        drawPillBadge(text: text, at: current, in: context)
    }

    // MARK: - Color Picker Mode

    static let loupeDiameter: CGFloat = 135.0
    static let pickerBadgeSize = NSSize(width: 176.0, height: 46.0)

    /// Loupe circle and color badge rects for a pointer at `pt`: up-right of the pointer, flipped to the
    /// other side near the right/top edges and clamped to the margin
    static func loupeLayout(at pt: NSPoint, in bounds: NSRect) -> (loupe: CGRect, badge: CGRect) {
        let diameter = loupeDiameter
        let badgeWidth = pickerBadgeSize.width
        let badgeHeight = pickerBadgeSize.height
        let gap: CGFloat = 8.0

        let maxW = max(diameter, badgeWidth)
        let totalHeight = diameter + gap + badgeHeight
        let originX = loupeOrigin(point: pt.x, extent: maxW, limit: bounds.width)
        let originY = loupeOrigin(point: pt.y, extent: totalHeight, limit: bounds.height)

        let loupeX = originX + (maxW - diameter) / 2.0
        let loupe = CGRect(x: loupeX, y: originY + gap + badgeHeight, width: diameter, height: diameter)
        let badge = CGRect(x: originX + (maxW - badgeWidth) / 2.0, y: originY, width: badgeWidth, height: badgeHeight)
        return (loupe, badge)
    }

    /// One axis of the loupe placement: `offset` past the point, before it when that would cross the far margin
    static func loupeOrigin(point: CGFloat, extent: CGFloat, limit: CGFloat) -> CGFloat {
        let offset: CGFloat = 22.0
        let margin: CGFloat = 12.0
        var origin = point + offset
        if origin + extent > limit - margin {
            origin = point - extent - offset
        }
        if origin < margin {
            origin = margin
        }
        return origin
    }

    private func drawColorPicker(in context: CGContext) {
        guard let pt = activePoint, containsPoint(pt) else { return }

        // 1. Precision Center Reticle at cursor location
        drawColorPickerReticle(at: pt, in: context)

        // 2. Geometry & Dynamic Positioning
        let layout = Self.loupeLayout(at: pt, in: bounds)

        // 3. Loupe Floating Drop Shadow
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: CGColor(gray: 0, alpha: 0.55))
        context.setFillColor(CGColor(gray: 0.10, alpha: 1.0))
        context.fillEllipse(in: layout.loupe)
        context.restoreGState()

        // 4. Sample Data
        let readout = pickerReadout(at: pt)

        // 5. Draw Magnified 9x9 Pixel Grid
        drawLoupeGrid(in: layout.loupe, readout: readout, context: context)

        // 6. Loupe Outer Bezel Rings (multi-tier precision border)
        drawLoupeBezel(around: layout.loupe, in: context)

        // 7. Color Info Pill Badge
        drawColorPickerBadge(
            rect: layout.badge,
            color: readout.color,
            hex: readout.hex,
            rgbText: readout.rgbText,
            in: context
        )
    }

    private func drawColorPickerReticle(at pt: NSPoint, in context: CGContext) {
        context.saveGState()
        let r = round(pt.x)
        let ry = round(pt.y)

        // Outer subtle drop shadow for crosshair ticks
        context.setShadow(offset: CGSize(width: 0, height: -0.5), blur: 2.0, color: CGColor(gray: 0.0, alpha: 0.75))

        // Crosshair tick marks (outer dark, inner white)
        context.setStrokeColor(CGColor(gray: 0.0, alpha: 0.85))
        context.setLineWidth(2.5)
        context.move(to: CGPoint(x: r - 9, y: ry))
        context.addLine(to: CGPoint(x: r - 4, y: ry))
        context.move(to: CGPoint(x: r + 4, y: ry))
        context.addLine(to: CGPoint(x: r + 9, y: ry))
        context.move(to: CGPoint(x: r, y: ry - 9))
        context.addLine(to: CGPoint(x: r, y: ry - 4))
        context.move(to: CGPoint(x: r, y: ry + 4))
        context.addLine(to: CGPoint(x: r, y: ry + 9))
        context.strokePath()

        context.setStrokeColor(CGColor(gray: 1.0, alpha: 1.0))
        context.setLineWidth(1.2)
        context.move(to: CGPoint(x: r - 9, y: ry))
        context.addLine(to: CGPoint(x: r - 4, y: ry))
        context.move(to: CGPoint(x: r + 4, y: ry))
        context.addLine(to: CGPoint(x: r + 9, y: ry))
        context.move(to: CGPoint(x: r, y: ry - 9))
        context.addLine(to: CGPoint(x: r, y: ry - 4))
        context.move(to: CGPoint(x: r, y: ry + 4))
        context.addLine(to: CGPoint(x: r, y: ry + 9))
        context.strokePath()

        // Target reticle ring around target pixel
        let reticleRect = CGRect(x: r - 4.5, y: ry - 4.5, width: 9.0, height: 9.0)
        context.setStrokeColor(CGColor(gray: 0.0, alpha: 0.85))
        context.setLineWidth(2.5)
        context.strokeEllipse(in: reticleRect)
        context.setStrokeColor(CGColor(gray: 1.0, alpha: 1.0))
        context.setLineWidth(1.2)
        context.strokeEllipse(in: reticleRect)
        context.restoreGState()
    }

    /// What the loupe and badge show
    struct PickerReadout {
        var color = NSColor.black
        var hex = "#000000"
        var rgbText = "rgb(0, 0, 0)"
        var patch: CGImage?
    }

    static func rgbText(_ rgb: (r: Int, g: Int, b: Int)) -> String {
        "rgb(\(rgb.r), \(rgb.g), \(rgb.b))"
    }

    /// The coordinator's live sample, else a sample of this view's snapshot, else black
    func pickerReadout(at pt: NSPoint) -> PickerReadout {
        if let sample = RegionSelectionCoordinator.shared.liveColorSample {
            RegionSelectionCoordinator.shared.currentColorPickerValue = sample.hex
            return PickerReadout(color: sample.color, hex: sample.hex, rgbText: Self.rgbText(sample.rgb), patch: sample.patch)
        }
        guard let img = screenImage else { return PickerReadout() }
        return snapshotReadout(img, at: pt)
    }

    private func snapshotReadout(_ img: CGImage, at pt: NSPoint) -> PickerReadout {
        let scaleX = CGFloat(img.width) / bounds.width
        let scaleY = CGFloat(img.height) / bounds.height
        let imgX = RegionSelectionCoordinator.pixelIndex(coordinate: pt.x, origin: 0, scale: scaleX, count: img.width)
        let imgY = RegionSelectionCoordinator.pixelIndex(coordinate: bounds.height - pt.y, origin: 0, scale: scaleY, count: img.height)
        var readout = PickerReadout()
        if let sampled = RegionSelectionCoordinator.shared.extractColor(from: img, x: imgX, y: imgY) {
            readout.hex = sampled.hex
            readout.rgbText = Self.rgbText(sampled.rgb)
            readout.color = RegionSelectionCoordinator.srgbColor(sampled.rgb)
            RegionSelectionCoordinator.shared.currentColorPickerValue = sampled.hex
        }
        let cropRect = CGRect(x: imgX - 4, y: imgY - 4, width: 9, height: 9)
        readout.patch = img.cropping(to: cropRect)
        return readout
    }

    /// Specular gloss arc on the loupe's upper hemisphere
    private static let loupeGlossGradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
        colors: [CGColor(gray: 1.0, alpha: 0.16), CGColor(gray: 1.0, alpha: 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )

    private func drawLoupeGrid(in loupeCircleRect: CGRect, readout: PickerReadout, context: CGContext) {
        let cellSize = Self.loupeDiameter / 9.0
        context.saveGState()
        context.addEllipse(in: loupeCircleRect)
        context.clip()

        if let patch = readout.patch {
            context.interpolationQuality = .none
            context.draw(patch, in: loupeCircleRect)
        } else {
            context.setFillColor(readout.color.cgColor)
            context.fill(loupeCircleRect)
        }

        // Gridlines
        context.setStrokeColor(CGColor(gray: 1.0, alpha: 0.16))
        context.setLineWidth(0.75)
        for i in 1..<9 {
            let cellOffset = CGFloat(i) * cellSize
            context.move(to: CGPoint(x: loupeCircleRect.minX + cellOffset, y: loupeCircleRect.minY))
            context.addLine(to: CGPoint(x: loupeCircleRect.minX + cellOffset, y: loupeCircleRect.maxY))
            context.move(to: CGPoint(x: loupeCircleRect.minX, y: loupeCircleRect.minY + cellOffset))
            context.addLine(to: CGPoint(x: loupeCircleRect.maxX, y: loupeCircleRect.minY + cellOffset))
        }
        context.strokePath()

        // Center pixel target highlight (cell 4, 4)
        let centerCell = CGRect(
            x: loupeCircleRect.minX + 4.0 * cellSize,
            y: loupeCircleRect.minY + 4.0 * cellSize,
            width: cellSize,
            height: cellSize
        )
        context.setStrokeColor(CGColor(gray: 0.0, alpha: 0.85))
        context.setLineWidth(2.4)
        context.stroke(centerCell.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(CGColor(gray: 1.0, alpha: 1.0))
        context.setLineWidth(1.4)
        context.stroke(centerCell.insetBy(dx: 0.5, dy: 0.5))

        // Specular gloss arc on upper hemisphere
        if let glossGradient = Self.loupeGlossGradient {
            context.drawLinearGradient(
                glossGradient,
                start: CGPoint(x: loupeCircleRect.midX, y: loupeCircleRect.maxY),
                end: CGPoint(x: loupeCircleRect.midX, y: loupeCircleRect.midY),
                options: []
            )
        }
        context.restoreGState()
    }

    private func drawLoupeBezel(around loupeCircleRect: CGRect, in context: CGContext) {
        context.saveGState()
        context.setStrokeColor(CGColor(gray: 0.0, alpha: 0.70))
        context.setLineWidth(3.5)
        context.strokeEllipse(in: loupeCircleRect.insetBy(dx: -0.75, dy: -0.75))
        context.setStrokeColor(CGColor(gray: 1.0, alpha: 0.96))
        context.setLineWidth(2.5)
        context.strokeEllipse(in: loupeCircleRect)
        context.setStrokeColor(CGColor(gray: 0.0, alpha: 0.25))
        context.setLineWidth(0.8)
        context.strokeEllipse(in: loupeCircleRect.insetBy(dx: 1.2, dy: 1.2))
        context.restoreGState()
    }

    // MARK: - Precision Minimalist Reticle Crosshair Cursor

    private static let crosshairColorSpace = CGColorSpaceCreateDeviceRGB()

    private static let crosshairCasingGradient: CGGradient? = {
        let casingComponents: [CGFloat] = [
            1.00, 1.00, 1.00, 0.16,
            1.00, 1.00, 1.00, 0.16,
            1.00, 1.00, 1.00, 0.00
        ]
        let locations: [CGFloat] = [0.0, 0.5, 1.0]
        return CGGradient(colorSpace: crosshairColorSpace, colorComponents: casingComponents, locations: locations, count: 3)
    }()

    private static let crosshairStrokeGradient: CGGradient? = {
        let strokeComponents: [CGFloat] = [
            0.20, 0.20, 0.20, 1.00,
            0.20, 0.20, 0.20, 1.00,
            0.20, 0.20, 0.20, 0.00
        ]
        let locations: [CGFloat] = [0.0, 0.5, 1.0]
        return CGGradient(colorSpace: crosshairColorSpace, colorComponents: strokeComponents, locations: locations, count: 3)
    }()

    private func drawPrecisionCrosshair(
        at point: NSPoint,
        in context: CGContext,
        size: CGFloat = 32.0,
        ringColorOverride: CGColor? = nil
    ) {
        let cx = round(point.x)
        let cy = round(point.y)
        let lineHalf = size * 0.375

        let circleDiameter = size * 0.46
        let circleRadius = circleDiameter / 2.0
        let circleStrokeWidth = max(0.65, size * 0.02)
        let crosshairStrokeWidth = max(1.0, size * 0.03)

        context.saveGState()

        let circleRect = CGRect(
            x: cx - circleRadius,
            y: cy - circleRadius,
            width: circleDiameter,
            height: circleDiameter
        )

        let circleFillColor = CGColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 0.12)
        context.setFillColor(circleFillColor)
        context.fillEllipse(in: circleRect)

        let circleOutlineColor = ringColorOverride ?? CGColor(red: 0.20, green: 0.20, blue: 0.20, alpha: 0.50)
        context.setStrokeColor(circleOutlineColor)
        context.setLineWidth(circleStrokeWidth)
        context.strokeEllipse(in: circleRect)

        drawCrosshairArms(cx: cx, cy: cy, lineHalf: lineHalf, strokeWidth: crosshairStrokeWidth, in: context)

        context.restoreGState()
    }

    struct CrosshairArm {
        let outer: CGPoint
        let inner: CGPoint
        let strokeRect: CGRect
        let casingRect: CGRect
    }

    /// Gradient-cased crosshair arms (needs both gradients)
    private func drawCrosshairArms(cx: CGFloat, cy: CGFloat, lineHalf: CGFloat, strokeWidth: CGFloat, in context: CGContext) {
        guard let casingGradient = Self.crosshairCasingGradient,
              let strokeGradient = Self.crosshairStrokeGradient else { return }
        let arms = Self.crosshairArms(cx: cx, cy: cy, lineHalf: lineHalf, strokeWidth: strokeWidth)
        Self.drawArms(arms, clip: \.casingRect, gradient: casingGradient, in: context)
        Self.drawArms(arms, clip: \.strokeRect, gradient: strokeGradient, in: context)
    }

    /// Left, right, bottom and top arms around (cx, cy), leaving a small gap at the centre
    static func crosshairArms(cx: CGFloat, cy: CGFloat, lineHalf: CGFloat, strokeWidth crosshairStrokeWidth: CGFloat) -> [CrosshairArm] {
        let centerGap: CGFloat = 0.5
        let armLength = lineHalf - centerGap
        let casingWidth = crosshairStrokeWidth + 1.8
        return [
            CrosshairArm(
                outer: CGPoint(x: cx - lineHalf, y: cy),
                inner: CGPoint(x: cx - centerGap, y: cy),
                strokeRect: CGRect(x: cx - lineHalf, y: cy - crosshairStrokeWidth / 2.0, width: armLength, height: crosshairStrokeWidth),
                casingRect: CGRect(x: cx - lineHalf, y: cy - casingWidth / 2.0, width: armLength, height: casingWidth)
            ),
            CrosshairArm(
                outer: CGPoint(x: cx + lineHalf, y: cy),
                inner: CGPoint(x: cx + centerGap, y: cy),
                strokeRect: CGRect(x: cx + centerGap, y: cy - crosshairStrokeWidth / 2.0, width: armLength, height: crosshairStrokeWidth),
                casingRect: CGRect(x: cx + centerGap, y: cy - casingWidth / 2.0, width: armLength, height: casingWidth)
            ),
            CrosshairArm(
                outer: CGPoint(x: cx, y: cy - lineHalf),
                inner: CGPoint(x: cx, y: cy - centerGap),
                strokeRect: CGRect(x: cx - crosshairStrokeWidth / 2.0, y: cy - lineHalf, width: crosshairStrokeWidth, height: armLength),
                casingRect: CGRect(x: cx - casingWidth / 2.0, y: cy - lineHalf, width: casingWidth, height: armLength)
            ),
            CrosshairArm(
                outer: CGPoint(x: cx, y: cy + lineHalf),
                inner: CGPoint(x: cx, y: cy + centerGap),
                strokeRect: CGRect(x: cx - crosshairStrokeWidth / 2.0, y: cy + centerGap, width: crosshairStrokeWidth, height: armLength),
                casingRect: CGRect(x: cx - casingWidth / 2.0, y: cy + centerGap, width: casingWidth, height: armLength)
            )
        ]
    }

    /// Draws `gradient` along each arm, clipped to the arm's rect at `clip`
    private static func drawArms(_ arms: [CrosshairArm], clip: KeyPath<CrosshairArm, CGRect>, gradient: CGGradient, in context: CGContext) {
        for arm in arms {
            context.saveGState()
            context.clip(to: arm[keyPath: clip])
            context.drawLinearGradient(gradient, start: arm.outer, end: arm.inner, options: [])
            context.restoreGState()
        }
    }

    // MARK: - Live Numbers Rendering

    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 8.0, weight: .semibold)

    private static let numberAttributes: [NSAttributedString.Key: Any] = {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.white.withAlphaComponent(0.85)
        shadow.shadowOffset = NSSize(width: 1.0, height: -1.0)
        shadow.shadowBlurRadius = 0.5

        return [
            .font: numberFont,
            .foregroundColor: NSColor(srgbRed: 0.20, green: 0.20, blue: 0.20, alpha: 1.0),
            .shadow: shadow
        ]
    }()

    private func measureNumberBadge(top: String, bottom: String) -> NSSize {
        let topSize = (top as NSString).size(withAttributes: Self.numberAttributes)
        let bottomSize = (bottom as NSString).size(withAttributes: Self.numberAttributes)
        let width = max(topSize.width, bottomSize.width) + 1.0
        return NSSize(width: ceil(width), height: 16.0)
    }

    private func drawNumberBadge(
        top: String,
        bottom: String,
        at origin: NSPoint,
        alignment: NSTextAlignment,
        in context: CGContext,
        tag: String? = nil
    ) {
        let font = Self.numberFont
        let attributes = Self.numberAttributes

        let finalTop = tag != nil ? "[\(tag!)] \(top)" : top

        let topWidth = (finalTop as NSString).size(withAttributes: attributes).width
        let bottomWidth = (bottom as NSString).size(withAttributes: attributes).width
        let maxWidth = max(topWidth, bottomWidth)

        let rowSpacing = font.capHeight + 3.0

        let topX: CGFloat
        let bottomX: CGFloat
        if alignment == .right {
            topX = origin.x + (maxWidth - topWidth)
            bottomX = origin.x + (maxWidth - bottomWidth)
        } else {
            topX = origin.x
            bottomX = origin.x
        }

        let bottomOrigin = NSPoint(x: round(bottomX), y: origin.y - 1.0)
        let topOrigin = NSPoint(x: round(topX), y: origin.y + rowSpacing - 1.0)

        (bottom as NSString).draw(at: bottomOrigin, withAttributes: attributes)
        (finalTop as NSString).draw(at: topOrigin, withAttributes: attributes)
    }

    // MARK: - Badge Placement

    /// Vertical badge origin: starts at `preferred`, moves to `above` when it would cross the bottom margin and to
    /// `below` when it would cross the top margin, then is clamped inside the margins and rounded
    static func badgeOriginY(preferred: CGFloat, above: CGFloat, below: CGFloat, height: CGFloat, limit: CGFloat, margin: CGFloat) -> CGFloat {
        var originY = preferred
        if originY < margin {
            originY = above
        }
        if originY + height > limit - margin {
            originY = below
        }
        return round(max(margin, min(originY, limit - height - margin)))
    }

    /// Horizontal badge origin: starts at `preferred`, moves to `left` when it would cross the right margin and to
    /// `right` when it would cross the left margin, then is clamped inside the margins and rounded
    static func badgeOriginX(preferred: CGFloat, left: CGFloat, right: CGFloat, width: CGFloat, limit: CGFloat, margin: CGFloat) -> CGFloat {
        var originX = preferred
        if originX + width > limit - margin {
            originX = left
        }
        if originX < margin {
            originX = right
        }
        return round(max(margin, min(originX, limit - width - margin)))
    }

    /// Number badges right of the cursor read left-aligned, badges left of it right-aligned
    static func badgeAlignment(originX: CGFloat, cursorX: CGFloat) -> NSTextAlignment {
        originX >= cursorX ? .left : .right
    }

    // MARK: - Live Coordinate Badge Next to Cursor (Hover Only)

    /// Pixel coordinates (from the display's top-left corner) shown next to the cursor, clamped to the display
    func coordinateBadgeTexts(at point: NSPoint) -> (top: String, bottom: String) {
        let scale = targetScreen.backingScaleFactor
        let maxPixelX = Int(bounds.width * scale)
        let maxPixelY = Int(bounds.height * scale)

        let curX = max(0, min(Int(round(point.x * scale)), maxPixelX))
        let curY = max(0, min(Int(round((bounds.height - point.y) * scale)), maxPixelY))
        return ("\(curX)", "\(curY)")
    }

    /// Origin of the coordinate badge: below-right of the cursor, flipped at the screen edges
    func coordinateBadgeOrigin(at point: NSPoint, textSize: NSSize) -> NSPoint {
        let xOffset: CGFloat = 8.0
        let visualGap: CGFloat = 1.0
        let margin: CGFloat = 8.0
        let inkHeight: CGFloat = 16.0
        let inkBottomOffset: CGFloat = 2.0

        let originX = Self.badgeOriginX(
            preferred: point.x + xOffset,
            left: point.x - textSize.width - xOffset,
            right: point.x + xOffset,
            width: textSize.width, limit: bounds.width, margin: margin
        )
        let originY = Self.badgeOriginY(
            preferred: point.y - inkHeight - visualGap,
            above: point.y + visualGap - inkBottomOffset,
            below: point.y - inkHeight - visualGap,
            height: inkHeight, limit: bounds.height, margin: margin
        )
        return NSPoint(x: originX, y: originY)
    }

    private func drawCoordinateBadge(at point: NSPoint, in context: CGContext, tag: String? = nil) {
        let texts = coordinateBadgeTexts(at: point)
        let textSize = measureNumberBadge(top: texts.top, bottom: texts.bottom)
        let origin = coordinateBadgeOrigin(at: point, textSize: textSize)
        let alignment = Self.badgeAlignment(originX: origin.x, cursorX: point.x)
        drawNumberBadge(top: texts.top, bottom: texts.bottom, at: origin, alignment: alignment, in: context, tag: tag)
    }

    // MARK: - Live Selection Dimensions Badge (Drag Only)

    /// Selection width and height in backing pixels
    func selectionDimensionTexts(start: NSPoint, current: NSPoint) -> (top: String, bottom: String) {
        let scale = targetScreen.backingScaleFactor
        let pixelWidth = Int(round(abs(current.x - start.x) * scale))
        let pixelHeight = Int(round(abs(current.y - start.y) * scale))
        return ("\(pixelWidth)", "\(pixelHeight)")
    }

    /// Origin of the dimensions badge: outside the corner being dragged, flipped at the screen edges
    func selectionDimensionsBadgeOrigin(start: NSPoint, current: NSPoint, textSize: NSSize) -> NSPoint {
        let xOffset: CGFloat = 8.0
        let visualGap: CGFloat = 1.0
        let margin: CGFloat = 8.0
        let inkHeight: CGFloat = 16.0
        let inkBottomOffset: CGFloat = 2.0

        let rightOfCursor = current.x + xOffset
        let leftOfCursor = current.x - textSize.width - xOffset
        let aboveCursor = current.y + visualGap - inkBottomOffset
        let belowCursor = current.y - inkHeight - visualGap
        let draggingRight = current.x >= start.x
        let draggingTop = current.y >= start.y

        let originX = Self.badgeOriginX(
            preferred: draggingRight ? rightOfCursor : leftOfCursor,
            left: leftOfCursor, right: rightOfCursor,
            width: textSize.width, limit: bounds.width, margin: margin
        )
        let originY = Self.badgeOriginY(
            preferred: draggingTop ? aboveCursor : belowCursor,
            above: aboveCursor, below: belowCursor,
            height: inkHeight, limit: bounds.height, margin: margin
        )
        return NSPoint(x: originX, y: originY)
    }

    private func drawSelectionDimensionsBadge(start: NSPoint, current: NSPoint, in context: CGContext, tag: String? = nil) {
        let texts = selectionDimensionTexts(start: start, current: current)
        let textSize = measureNumberBadge(top: texts.top, bottom: texts.bottom)
        let origin = selectionDimensionsBadgeOrigin(start: start, current: current, textSize: textSize)
        let alignment = Self.badgeAlignment(originX: origin.x, cursorX: current.x)
        drawNumberBadge(top: texts.top, bottom: texts.bottom, at: origin, alignment: alignment, in: context, tag: tag)
    }

    // MARK: - Pill Badge Helper

    /// Rect of a pill badge of `size` next to `point`: below-right, flipped at the screen edges
    func pillBadgeRect(at point: NSPoint, size: NSSize) -> CGRect {
        let offset: CGFloat = 12.0
        let margin: CGFloat = 8.0
        let originX = Self.badgeOriginX(
            preferred: point.x + offset,
            left: point.x - size.width - offset,
            right: point.x + offset,
            width: size.width, limit: bounds.width, margin: margin
        )
        let originY = Self.badgeOriginY(
            preferred: point.y - size.height - offset,
            above: point.y + offset,
            below: point.y - size.height - offset,
            height: size.height, limit: bounds.height, margin: margin
        )
        return CGRect(x: originX, y: originY, width: size.width, height: size.height)
    }

    private func drawPillBadge(text: String, at point: NSPoint, in context: CGContext) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        let attr: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attr)
        let rect = pillBadgeRect(at: point, size: NSSize(width: textSize.width + 16.0, height: textSize.height + 10.0))

        context.saveGState()
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        NSColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 0.92).setFill()
        path.fill()
        NSColor(white: 1.0, alpha: 0.22).setStroke()
        path.lineWidth = 1.0
        path.stroke()

        (text as NSString).draw(
            at: NSPoint(x: rect.minX + 8.0, y: rect.minY + 5.0),
            withAttributes: attr
        )
        context.restoreGState()
    }

    // MARK: - Color Picker Badge Helper

    private func drawColorPickerBadge(
        rect: CGRect,
        color: NSColor,
        hex: String,
        rgbText: String,
        in context: CGContext
    ) {
        context.saveGState()

        // Floating Shadow
        context.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: CGColor(gray: 0, alpha: 0.50))
        let badgePath = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        NSColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 0.95).setFill()
        badgePath.fill()
        context.restoreGState()

        context.saveGState()
        NSColor(white: 1.0, alpha: 0.18).setStroke()
        badgePath.lineWidth = 1.0
        badgePath.stroke()

        // Swatch (28x28 pt, rounded)
        let swatchRect = CGRect(x: rect.minX + 9, y: rect.minY + 9, width: 28, height: 28)
        let swatchPath = NSBezierPath(roundedRect: swatchRect, xRadius: 6, yRadius: 6)
        color.setFill()
        swatchPath.fill()
        NSColor(white: 1.0, alpha: 0.35).setStroke()
        swatchPath.lineWidth = 1.0
        swatchPath.stroke()

        // Text labels
        let textX = swatchRect.maxX + 10
        let hexFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
        let rgbFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)

        let hexAttr: [NSAttributedString.Key: Any] = [
            .font: hexFont,
            .foregroundColor: NSColor.white
        ]
        let rgbAttr: [NSAttributedString.Key: Any] = [
            .font: rgbFont,
            .foregroundColor: NSColor(white: 0.75, alpha: 1.0)
        ]

        let hexStr = (hex as NSString)
        let rgbStr = (rgbText as NSString)
        hexStr.draw(at: NSPoint(x: textX, y: rect.minY + 23), withAttributes: hexAttr)
        rgbStr.draw(at: NSPoint(x: textX, y: rect.minY + 8), withAttributes: rgbAttr)

        // Keycap hint on the right: "⇥"
        let keycapRect = CGRect(x: rect.maxX - 34, y: rect.minY + 14, width: 24, height: 18)
        let keycapPath = NSBezierPath(roundedRect: keycapRect, xRadius: 4.0, yRadius: 4.0)
        NSColor(white: 0.22, alpha: 0.95).setFill()
        keycapPath.fill()
        NSColor(white: 1.0, alpha: 0.25).setStroke()
        keycapPath.lineWidth = 0.75
        keycapPath.stroke()

        let tabAttr: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.0, weight: .medium),
            .foregroundColor: NSColor(white: 0.90, alpha: 1.0)
        ]
        let tabSymbol = "⇥" as NSString
        let tabSymbolSize = tabSymbol.size(withAttributes: tabAttr)
        tabSymbol.draw(
            at: NSPoint(
                x: keycapRect.midX - tabSymbolSize.width / 2.0,
                y: keycapRect.midY - tabSymbolSize.height / 2.0
            ),
            withAttributes: tabAttr
        )

        context.restoreGState()
    }

    // MARK: - Geometry Helpers

    private func normalizedRect(from p1: NSPoint, to p2: NSPoint) -> NSRect {
        let x = min(p1.x, p2.x)
        let y = min(p1.y, p2.y)
        let width = abs(p2.x - p1.x)
        let height = abs(p2.y - p1.y)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}
