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

    public private(set) var activeMode: CaptureOverlayMode = .area
    public private(set) var activeDelaySeconds: Int = 0
    private var overlayPanels: [NSPanel] = []
    /// Overlay panels kept between sessions (one per display) so starting a selection skips window creation
    private var panelPool: [CGDirectDisplayID: NSPanel] = [:]
    /// Pooled panels hold full-screen backing stores: they are released after a while without captures
    private var panelPoolPurge: DispatchWorkItem?
    private static let panelPoolLifetime: TimeInterval = 30
    /// internal(set) so tests can simulate an active session without showing overlay windows
    public internal(set) var isSelecting = false
    private var completionHandler: ((CGImage?) -> Void)?
    private var regionCompletionHandler: ((SelectedRegionInfo?) -> Void)?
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
    }
    private(set) var liveColorSample: LiveColorSample?
    /// Primary display height captured when the session starts (avoids NSScreen.screens per mouse move)
    private var sessionPrimaryHeight: CGFloat = 0
    private var screenSnapshots: [CGDirectDisplayID: CGImage] = [:]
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
    private var liveStartPoint: NSPoint?
    private var liveCurrentPoint: NSPoint?
    private var liveIsDragging = false
    private var isCursorHidden = false

    /// Click-to-capture-window state (area and OCR modes). Windows are listed front to back in CG space.
    private var sessionWindows: [CaptureService.WindowInfo] = []
    private var sessionWindowsFetchedAt: TimeInterval = 0
    private static let windowListRefreshInterval: TimeInterval = 0.25
    /// Modifier that turns a click into a full-display capture, read from settings at session start
    private var fullDisplayModifier: CGEventFlags = .maskAlternate
    private var isFullDisplayModifierHeld = false
    /// A selection smaller than this (in either dimension) counts as a click
    static let minimumRegionSize: CGFloat = 6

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
        guard PermissionsManager.shared.ensurePermissions(for: "\(mode.rawValue) Selection") else {
            completion(nil)
            return
        }
        guard !isSelecting else {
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
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }

        // Install global hotkeys so Escape cancels and Tab copies color immediately without needing window focus
        installHotKeys()

        // Local monitor for Escape, Tab, Return, Enter and Space
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53 { // Escape
                self.finish(with: nil)
                return nil
            }
            if self.activeMode == .colorPicker && (event.keyCode == 48 || event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49) { // Tab, Return, Enter, Space
                self.copyCurrentColorPickerValue()
                return nil
            }
            return event
        }

        overlayPanels.removeAll()
        screenSnapshots.removeAll()
        liveColorSample = nil
        sessionPrimaryHeight = screens.first?.frame.height ?? 0

        fullDisplayModifier = AppSettings.shared.fullDisplayClickModifier.cgFlag
        isFullDisplayModifierHeld = CGEventSource.flagsState(.combinedSessionState).contains(fullDisplayModifier)
        sessionWindows = []
        sessionWindowsFetchedAt = 0
        if supportsWindowClick {
            refreshSessionWindowsIfStale()
        }

        panelPoolPurge?.cancel()
        panelPoolPurge = nil

        // Drop pooled panels of displays that are gone
        let connectedIDs = Set(screens.compactMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID })
        panelPool = panelPool.filter { connectedIDs.contains($0.key) }

        for screen in screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID()
            let snapshot: CGImage? = nil

            if let pooled = panelPool[displayID], pooled.frame == screen.frame,
               let pooledView = pooled.contentView as? RegionSelectionView {
                pooledView.configure(screen: screen, mode: activeMode, screenImage: snapshot)
                overlayPanels.append(pooled)
                continue
            }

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

            let selectionView = RegionSelectionView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                screen: screen,
                mode: activeMode,
                screenImage: snapshot
            )

            panel.contentView = selectionView
            panelPool[displayID] = panel
            overlayPanels.append(panel)
        }

        // Install consuming event tap to intercept and swallow mouse clicks/drags
        installEventTap()

        let initialCGLocation = CGEvent(source: nil)?.location ?? CGPoint.zero
        liveCurrentPoint = initialCGLocation
        if activeMode == .colorPicker {
            updateLiveColorSample(at: initialCGLocation)
        }
        updateOverlays(globalCGPoint: initialCGLocation)

        // Show transparent overlays without stealing key focus or deactivating frontmost app
        for panel in overlayPanels {
            panel.orderFrontRegardless()
        }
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

        if let monitor = localKeyDownMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyDownMonitor = nil
        }

        for panel in overlayPanels {
            panel.orderOut(nil)
            (panel.contentView as? RegionSelectionView)?.reset()
        }
        overlayPanels.removeAll()
        screenSnapshots.removeAll()
        let purge = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isSelecting else { return }
            self.panelPool.removeAll()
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

    // MARK: - Cursor Visibility Management

    private static var hasEnabledBackgroundCursor = false

    /// Enables cursor manipulation from background connections via CoreGraphics private API.
    /// This allows Shots to hide the system cursor and set custom cursors without activating
    /// or stealing key window status, preserving open context menus and submenus in other apps.
    private static func enableBackgroundCursorControl() {
        guard !hasEnabledBackgroundCursor else { return }
        hasEnabledBackgroundCursor = true

        typealias CGSSetConnectionPropertyFunc = @convention(c) (Int32, Int32, CFString, CFBoolean) -> Int32
        typealias CGSDefaultConnectionFunc = @convention(c) () -> Int32

        let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
        let fallbackHandle = UnsafeMutableRawPointer(bitPattern: -2)

        let setPropSym = (handle != nil ? dlsym(handle, "CGSSetConnectionProperty") : nil) ?? dlsym(fallbackHandle, "CGSSetConnectionProperty")
        let defaultConnSym = (handle != nil ? dlsym(handle, "_CGSDefaultConnection") : nil) ?? dlsym(fallbackHandle, "_CGSDefaultConnection")

        guard let setProp = setPropSym, let defaultConn = defaultConnSym else { return }

        let setConnectionProperty = unsafeBitCast(setProp, to: CGSSetConnectionPropertyFunc.self)
        let defaultConnection = unsafeBitCast(defaultConn, to: CGSDefaultConnectionFunc.self)

        let cid = defaultConnection()
        _ = setConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }

    private func hideSystemCursor() {
        guard isSelecting, !isCursorHidden else { return }
        isCursorHidden = true

        Self.enableBackgroundCursorControl()

        CGDisplayHideCursor(kCGNullDirectDisplay)
        for screen in NSScreen.screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID()
            CGDisplayHideCursor(displayID)
        }
        NSCursor.hide()
        RegionSelectionView.invisibleCursor.push()
        RegionSelectionView.invisibleCursor.set()
    }

    private func showSystemCursor() {
        guard isCursorHidden else {
            NSCursor.arrow.set()
            return
        }
        isCursorHidden = false

        for screen in NSScreen.screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID()
            CGDisplayShowCursor(displayID)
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
        func eventMask(for type: CGEventType) -> CGEventMask {
            CGEventMask(1) << type.rawValue
        }

        let eventsOfInterest: CGEventMask =
            eventMask(for: .mouseMoved) |
            eventMask(for: .leftMouseDown) |
            eventMask(for: .leftMouseDragged) |
            eventMask(for: .leftMouseUp) |
            eventMask(for: .rightMouseDown) |
            eventMask(for: .rightMouseUp) |
            eventMask(for: .otherMouseDown) |
            eventMask(for: .scrollWheel) |
            eventMask(for: .keyDown) |
            eventMask(for: .flagsChanged)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let tapCallback: CGEventTapCallBack = { (_, type, event, userInfo) -> Unmanaged<CGEvent>? in
            guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
            let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userInfo).takeUnretainedValue()
            let shouldConsume = coordinator.handleTapEvent(type: type, event: event)
            return shouldConsume ? nil : Unmanaged.passUnretained(event)
        }

        // Try .cgSessionEventTap first (swallows app dispatch while preserving system pointer motion)
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventsOfInterest,
            callback: tapCallback,
            userInfo: selfPtr
        ) ?? CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventsOfInterest,
            callback: tapCallback,
            userInfo: selfPtr
        ) {
            eventTap = tap
        } else {
            NSLog("Shots: Consuming event tap unavailable. Prompting Accessibility permission and falling back to listen-only.")
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)

            guard let tap = CGEvent.tapCreate(
                tap: .cgAnnotatedSessionEventTap,
                place: .tailAppendEventTap,
                options: .listenOnly,
                eventsOfInterest: eventsOfInterest,
                callback: { (_, type, event, userInfo) -> Unmanaged<CGEvent>? in
                    guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
                    let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userInfo).takeUnretainedValue()
                    _ = coordinator.handleTapEvent(type: type, event: event)
                    return Unmanaged.passUnretained(event)
                },
                userInfo: selfPtr
            ) else {
                return
            }
            eventTap = tap
        }

        guard let tap = eventTap else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        tapRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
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
    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Bool {
        // Automatically recover if macOS disables the event tap due to timeout or user input
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        // The tap can still deliver events queued before it was removed; ignore them
        // so they cannot re-hide the cursor after the session has finished.
        guard isSelecting else { return false }

        let cgPoint = event.location

        switch type {
        case .mouseMoved:
            liveCurrentPoint = cgPoint
            if !isCursorHidden {
                hideSystemCursor()
            }
            RegionSelectionView.invisibleCursor.set()
            updateOverlays(globalCGPoint: cgPoint)
            return true // consume

        case .leftMouseDragged:
            liveCurrentPoint = cgPoint
            if !isCursorHidden {
                hideSystemCursor()
            }
            RegionSelectionView.invisibleCursor.set()
            updateOverlays(globalCGPoint: cgPoint)
            return true // consume

        case .leftMouseDown:
            if activeMode == .colorPicker {
                copyCurrentColorPickerValue()
                return true
            }

            liveStartPoint = cgPoint
            liveCurrentPoint = cgPoint
            liveIsDragging = true
            isFullDisplayModifierHeld = event.flags.contains(fullDisplayModifier)
            updateOverlays(globalCGPoint: cgPoint)
            return true // consume

        case .leftMouseUp:
            if activeMode == .colorPicker {
                if isSelecting {
                    copyCurrentColorPickerValue()
                }
                return true
            }

            guard liveIsDragging, let start = liveStartPoint else { return true }
            let end = cgPoint
            liveIsDragging = false
            liveCurrentPoint = nil
            liveStartPoint = nil

            if activeMode == .ruler {
                let measurement = Self.rulerClipboardText(startCG: start, endCG: end)
                copyToPasteboard(measurement)
                OCRNotificationController.shared.show(snippet: "Ruler copied: \(measurement)")
                finish(with: nil, measurement: measurement, colorHex: nil)
                return true
            }

            // A click (no real drag) captures the window under the cursor unless the full-display modifier is held
            var clickedWindow: CaptureService.WindowInfo?
            if supportsWindowClick && !Self.isRegionSelection(start, end) && !event.flags.contains(fullDisplayModifier) {
                clickedWindow = CaptureService.window(at: start, in: CaptureService.shared.onScreenWindows())
            }
            performLiveCapture(startCG: start, endCG: end, clickedWindow: clickedWindow)
            return true // consume

        case .flagsChanged:
            let held = event.flags.contains(fullDisplayModifier)
            if held != isFullDisplayModifierHeld {
                isFullDisplayModifierHeld = held
                if let point = liveCurrentPoint {
                    updateOverlays(globalCGPoint: point)
                }
            }
            return false // never swallow modifier changes

        case .rightMouseDown:
            finish(with: nil)
            return true // consume

        case .scrollWheel, .rightMouseUp, .otherMouseDown:
            return true // consume

        case .keyDown:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == 53 { // Escape
                finish(with: nil)
                return true
            }
            if activeMode == .colorPicker && (keyCode == 48 || keyCode == 36 || keyCode == 76 || keyCode == 49) { // Tab, Return, Enter, Space
                copyCurrentColorPickerValue()
                return true
            }
            return false

        default:
            return false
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
        sessionWindows = CaptureService.shared.onScreenWindows()
    }

    /// The window a click at the current state would capture, in CG global space, or nil
    private func highlightedWindowBounds(at globalCGPoint: CGPoint) -> CGRect? {
        guard supportsWindowClick, !isFullDisplayModifierHeld else { return nil }
        let anchor: CGPoint
        if liveIsDragging, let start = liveStartPoint {
            guard !Self.isRegionSelection(start, globalCGPoint) else { return nil }
            anchor = start
        } else {
            refreshSessionWindowsIfStale()
            anchor = globalCGPoint
        }
        return CaptureService.window(at: anchor, in: sessionWindows)?.bounds
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Copies the current color picker value to the pasteboard, displays HUD, and finishes session.
    public func copyCurrentColorPickerValue() {
        guard isSelecting, activeMode == .colorPicker else { return }
        let currentCG = liveCurrentPoint ?? CGEvent(source: nil)?.location ?? .zero
        let sampled = sampleColorAtGlobalPoint(currentCG)
        let hex = sampled?.hex ?? currentColorPickerValue
        if let hex = hex {
            copyToPasteboard(hex)
            OCRNotificationController.shared.show(snippet: "Color copied: \(hex)")
            finish(with: nil, measurement: nil, colorHex: hex)
        } else {
            finish(with: nil)
        }
    }

    /// Captures a live pixel patch and center color around a global CoreGraphics point.
    public func sampleLiveColorAndPatch(at globalCGPoint: CGPoint) -> (hex: String, rgb: (r: Int, g: Int, b: Int), color: NSColor, patch: CGImage?)? {
        let halfPoints: CGFloat = 8.0
        let captureRect = CGRect(
            x: floor(globalCGPoint.x) - halfPoints,
            y: floor(globalCGPoint.y) - halfPoints,
            width: halfPoints * 2 + 1,
            height: halfPoints * 2 + 1
        )

        let targetScreen = CaptureService.shared.screen(containingCGPoint: globalCGPoint)
            ?? NSScreen.main ?? NSScreen.screens.first
        let displayID = targetScreen.flatMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        } ?? CGMainDisplayID()

        // 1. Live capture from window list (which excludes our overlay panels because sharingType == .none)
        let capturedImage = CGWindowListCreateImage(
            captureRect,
            .optionOnScreenOnly,
            kCGNullWindowID,
            .bestResolution
        )

        // 2. Fallback to display rect capture if needed
        let rawImage: CGImage? = capturedImage ?? {
            guard let screen = targetScreen else { return nil }
            let screenFrame = screen.frame
            let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
            let screenTop = primaryHeight - screenFrame.maxY
            let localX = captureRect.origin.x - screenFrame.minX
            let localY = captureRect.origin.y - screenTop
            let displayRect = CGRect(x: localX, y: localY, width: captureRect.width, height: captureRect.height)
            return CGDisplayCreateImage(displayID, rect: displayRect)
        }()

        guard let image = rawImage else { return nil }

        let scaleX = CGFloat(image.width) / captureRect.width
        let scaleY = CGFloat(image.height) / captureRect.height

        let centerPixelX = Self.pixelIndex(coordinate: globalCGPoint.x, origin: captureRect.origin.x, scale: scaleX, count: image.width)
        let centerPixelY = Self.pixelIndex(coordinate: globalCGPoint.y, origin: captureRect.origin.y, scale: scaleY, count: image.height)

        let patchWidth = 9
        let patchHeight = 9
        let cropRect = CGRect(x: centerPixelX - 4, y: centerPixelY - 4, width: patchWidth, height: patchHeight)
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)

        let patch: CGImage?
        if imageBounds.contains(cropRect) {
            patch = image.cropping(to: cropRect)
        } else {
            let visible = cropRect.intersection(imageBounds)
            if !visible.isNull, !visible.isEmpty, let croppedPart = image.cropping(to: visible),
               let patchCtx = CGContext(
                   data: nil,
                   width: patchWidth,
                   height: patchHeight,
                   bitsPerComponent: 8,
                   bytesPerRow: patchWidth * 4,
                   space: Self.sRGBColorSpace,
                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
               ) {
                patchCtx.interpolationQuality = .none
                patchCtx.setFillColor(CGColor(gray: 0.12, alpha: 1.0))
                patchCtx.fill(CGRect(x: 0, y: 0, width: patchWidth, height: patchHeight))
                let localX = visible.minX - cropRect.minX
                let localTop = visible.minY - cropRect.minY
                let drawY = CGFloat(patchHeight) - localTop - visible.height
                patchCtx.draw(croppedPart, in: CGRect(x: localX, y: drawY, width: visible.width, height: visible.height))
                patch = patchCtx.makeImage()
            } else {
                patch = image.cropping(to: cropRect)
            }
        }

        guard let sampled = extractColor(from: image, x: centerPixelX, y: centerPixelY) else { return nil }

        let color = NSColor(
            srgbRed: CGFloat(sampled.rgb.r) / 255.0,
            green: CGFloat(sampled.rgb.g) / 255.0,
            blue: CGFloat(sampled.rgb.b) / 255.0,
            alpha: 1.0
        )

        currentColorPickerValue = sampled.hex
        return (hex: sampled.hex, rgb: sampled.rgb, color: color, patch: patch)
    }

    private func startLiveColorPickerTimer() {
        colorPickerRefreshTimer?.invalidate()
        let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
            guard let self = self, self.isSelecting, self.activeMode == .colorPicker else { return }
            self.refreshLiveColorPicker()
        }
        RunLoop.main.add(timer, forMode: .common)
        colorPickerRefreshTimer = timer
    }

    private func stopLiveColorPickerTimer() {
        colorPickerRefreshTimer?.invalidate()
        colorPickerRefreshTimer = nil
    }

    /// Minimum spacing of mouse-driven live color samples (120 Hz)
    private static let mouseColorSampleInterval: TimeInterval = 1.0 / 120.0
    private var lastMouseColorSampleTime: TimeInterval = 0

    private func refreshLiveColorPicker() {
        guard isSelecting, activeMode == .colorPicker else { return }
        let point = liveCurrentPoint ?? CGEvent(source: nil)?.location ?? .zero
        // Repaint only when the pixels under the loupe (or the sampled point) actually changed
        guard updateLiveColorSample(at: point) else { return }
        for panel in overlayPanels {
            guard let view = panel.contentView as? RegionSelectionView else { continue }
            view.refreshLiveSample()
        }
    }

    /// Takes one live sample at `point` and caches it for drawing.
    /// Returns true when the sample differs from the cached one (a redraw is needed).
    @discardableResult
    func updateLiveColorSample(at point: CGPoint) -> Bool {
        guard let live = sampleLiveColorAndPatch(at: point) else {
            let changed = liveColorSample != nil
            liveColorSample = nil
            return changed
        }
        let normalizedPatch = live.patch.flatMap { Self.normalizedPatch($0) }
        let sample = LiveColorSample(
            point: point,
            hex: live.hex,
            rgb: live.rgb,
            color: live.color,
            patch: normalizedPatch?.image ?? live.patch,
            patchBytes: normalizedPatch?.bytes ?? []
        )
        let previous = liveColorSample
        liveColorSample = sample
        guard let old = previous else { return true }
        return old.point != sample.point || old.hex != sample.hex || old.patchBytes != sample.patchBytes
    }

    /// Redraws a patch into its own small RGBA buffer: the cached sample then does not retain the
    /// whole capture, and its bytes can be compared cheaply between ticks
    private static func normalizedPatch(_ patch: CGImage) -> (image: CGImage, bytes: [UInt8])? {
        let width = patch.width, height = patch.height
        guard width > 0, height > 0 else { return nil }
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else { return nil }
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data, let image = ctx.makeImage() else { return nil }
        let bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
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

    private static func rulerClipboardText(startCG: CGPoint, endCG: CGPoint) -> String {
        let screen = CaptureService.shared.screen(containingCGPoint: endCG) ?? NSScreen.main ?? NSScreen.screens.first
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return rulerClipboardText(
            startCG: startCG,
            endCG: endCG,
            screenFrame: screen?.frame ?? .zero,
            primaryHeight: primaryHeight,
            scale: screen?.backingScaleFactor ?? 1
        )
    }

    public func sampleColorAtGlobalPoint(_ globalCGPoint: CGPoint) -> (hex: String, rgb: (r: Int, g: Int, b: Int))? {
        if let live = sampleLiveColorAndPatch(at: globalCGPoint) {
            return (live.hex, live.rgb)
        }
        let targetScreen = CaptureService.shared.screen(containingCGPoint: globalCGPoint)
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return nil }
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) ?? CGMainDisplayID()

        let screenImage = screenSnapshots[displayID] ?? CGDisplayCreateImage(displayID)
        guard let image = screenImage else { return nil }

        let screenFrame = screen.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screenFrame.height
        let screenTop = primaryHeight - screenFrame.maxY

        let localX = globalCGPoint.x - screenFrame.minX
        let localY = globalCGPoint.y - screenTop

        let scaleX = CGFloat(image.width) / screenFrame.width
        let scaleY = CGFloat(image.height) / screenFrame.height

        let pixelX = Self.pixelIndex(coordinate: localX, origin: 0, scale: scaleX, count: image.width)
        let pixelY = Self.pixelIndex(coordinate: localY, origin: 0, scale: scaleY, count: image.height)

        return extractColor(from: image, x: pixelX, y: pixelY)
    }

    public func extractColor(from image: CGImage, x: Int, y: Int) -> (hex: String, rgb: (r: Int, g: Int, b: Int))? {
        guard x >= 0 && x < image.width && y >= 0 && y < image.height else { return nil }
        guard let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }

        var pixel: [UInt8] = [0, 0, 0, 0]
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: Self.sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let r = Int(pixel[0])
        let g = Int(pixel[1])
        let b = Int(pixel[2])
        let hex = String(format: "#%02X%02X%02X", r, g, b)
        return (hex: hex, rgb: (r, g, b))
    }

    /// Update mouse coordinates and selection rect on all screen overlays.
    private func updateOverlays(globalCGPoint: NSPoint) {
        if !isCursorHidden {
            hideSystemCursor()
        }
        RegionSelectionView.invisibleCursor.set()

        let screenHeight = sessionPrimaryHeight
        let appKitGlobal = NSPoint(x: globalCGPoint.x, y: screenHeight - globalCGPoint.y)

        if activeMode == .colorPicker {
            // Sample here; draw() only renders the cached sample. A 500-1000 Hz mouse would otherwise trigger a
            // window-server capture per event: sample at most at display rate and only when the pixel under the
            // cursor changed. A skipped final position is picked up by the 30 Hz refresh timer.
            let now = ProcessInfo.processInfo.systemUptime
            let samePixel = liveColorSample.map {
                floor($0.point.x) == floor(globalCGPoint.x) && floor($0.point.y) == floor(globalCGPoint.y)
            } ?? false
            if !samePixel && now - lastMouseColorSampleTime >= Self.mouseColorSampleInterval {
                lastMouseColorSampleTime = now
                updateLiveColorSample(at: globalCGPoint)
            }
        }

        let windowCGBounds = highlightedWindowBounds(at: globalCGPoint)

        for panel in overlayPanels {
            guard let view = panel.contentView as? RegionSelectionView else { continue }
            let screenFrame = view.targetScreen.frame

            // Containment in CG space: the top row (CG y == 0) maps to AppKit y == frame.maxY,
            // which NSRect.contains excludes
            let isOnThisScreen = CaptureService.cgDisplayRect(for: screenFrame, primaryHeight: screenHeight)
                .contains(globalCGPoint)
            let localPt: NSPoint? = isOnThisScreen ? NSPoint(
                x: appKitGlobal.x - screenFrame.origin.x,
                y: appKitGlobal.y - screenFrame.origin.y
            ) : nil

            var localStart: NSPoint?
            var localCurrent: NSPoint?

            if liveIsDragging, let startCG = liveStartPoint, let curCG = liveCurrentPoint {
                localStart = NSPoint(
                    x: startCG.x - screenFrame.origin.x,
                    y: (screenHeight - startCG.y) - screenFrame.origin.y
                )
                localCurrent = NSPoint(
                    x: curCG.x - screenFrame.origin.x,
                    y: (screenHeight - curCG.y) - screenFrame.origin.y
                )
            }

            let localWindowRect = windowCGBounds.map {
                NSRect(
                    x: $0.minX - screenFrame.origin.x,
                    y: (screenHeight - $0.maxY) - screenFrame.origin.y,
                    width: $0.width,
                    height: $0.height
                )
            }

            view.externalUpdate(
                mousePoint: localPt,
                isDragging: liveIsDragging,
                selectionStart: localStart,
                selectionCurrent: localCurrent,
                windowHighlight: localWindowRect
            )
        }
    }

    /// On mouse release: hide overlays, take a clean screenshot of the display, and crop to selection.
    private func performLiveCapture(startCG: NSPoint, endCG: NSPoint, clickedWindow: CaptureService.WindowInfo? = nil) {
        let midX = (startCG.x + endCG.x) / 2.0
        let midY = (startCG.y + endCG.y) / 2.0

        let targetScreen = CaptureService.shared.screen(containingCGPoint: CGPoint(x: midX, y: midY))
            ?? NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        let screenFrame = targetScreen.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0

        let localStart = NSPoint(
            x: startCG.x - screenFrame.origin.x,
            y: (primaryHeight - startCG.y) - screenFrame.origin.y
        )
        let localEnd = NSPoint(
            x: endCG.x - screenFrame.origin.x,
            y: (primaryHeight - endCG.y) - screenFrame.origin.y
        )

        let selRect = normalizedRect(from: localStart, to: localEnd)
        let viewSize = screenFrame.size

        // Hide overlays immediately before screen capture
        for panel in overlayPanels {
            panel.orderOut(nil)
        }
        CATransaction.flush()

        // Give the cursor back on release; the capture below never includes the live cursor
        showSystemCursor()

        let displayID = (targetScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
            ?? CGMainDisplayID()

        if let regHandler = regionCompletionHandler {
            regionCompletionHandler = nil
            finish(with: nil)
            let fullRect = NSRect(origin: .zero, size: screenFrame.size)
            var chosenRect = (selRect.width >= 6 && selRect.height >= 6) ? selRect : fullRect
            if let window = clickedWindow {
                // A clicked window selects its bounds, clipped to the display the click landed on
                let windowRect = NSRect(
                    x: window.bounds.minX - screenFrame.origin.x,
                    y: (primaryHeight - window.bounds.maxY) - screenFrame.origin.y,
                    width: window.bounds.width,
                    height: window.bounds.height
                ).intersection(fullRect)
                if windowRect.width >= 6 && windowRect.height >= 6 {
                    chosenRect = windowRect
                }
            }
            regHandler(SelectedRegionInfo(rect: chosenRect, screen: targetScreen, displayID: displayID))
            return
        }

        let delay = self.activeDelaySeconds
        let isRegion = (selRect.width >= 6 && selRect.height >= 6)

        let captureAction = { [weak self] in
            guard let self = self else { return }
            if !isRegion, let window = clickedWindow {
                let isOCR = self.activeMode == .ocr
                CaptureManager.shared.lastCapture = LastCaptureRecord(
                    mode: .window(windowID: window.id, screenFrame: screenFrame, isOCR: isOCR)
                )
                // The cursor is never composited into OCR input
                let image = isOCR
                    ? CaptureService.shared.captureWindow(window.id)
                    : CaptureService.shared.captureWindowWithCursor(window.id, includeCursor: AppSettings.shared.includeCursor)
                if image == nil {
                    NSLog("Window capture failed for window %u", window.id)
                }
                // Never substitute a full-display image for a failed window capture
                self.finish(with: image)
            } else if isRegion {
                let mode: LastCaptureRecord.Mode = (self.activeMode == .ocr)
                    ? .ocr(rect: selRect, screenFrame: screenFrame, displayID: displayID)
                    : .region(rect: selRect, screenFrame: screenFrame, displayID: displayID)
                CaptureManager.shared.lastCapture = LastCaptureRecord(mode: mode)
                var cropped = CaptureService.shared.captureRegion(displayID: displayID, selRect: selRect, in: viewSize)
                if AppSettings.shared.includeCursor, let validCrop = cropped {
                    cropped = CaptureService.shared.compositeCursor(
                        on: validCrop,
                        screen: targetScreen,
                        cropRect: selRect
                    )
                }
                if cropped == nil {
                    NSLog("Region capture failed for selection %@", NSStringFromRect(selRect))
                }
                // Never substitute a full-display image for a failed region capture
                self.finish(with: cropped)
            } else {
                let fullDisplayRect = NSRect(origin: .zero, size: screenFrame.size)
                let mode: LastCaptureRecord.Mode = (self.activeMode == .ocr)
                    ? .ocr(rect: fullDisplayRect, screenFrame: screenFrame, displayID: displayID)
                    : .fullscreen
                CaptureManager.shared.lastCapture = LastCaptureRecord(mode: mode)
                // Click without drag captures full display
                var fullImage = CGDisplayCreateImage(displayID)
                if AppSettings.shared.includeCursor, let validFull = fullImage {
                    fullImage = CaptureService.shared.compositeCursor(on: validFull, screen: targetScreen)
                }
                self.finish(with: fullImage)
            }
        }

        if delay > 0 && activeMode == .area {
            // Remove event tap, hotkeys, and restore system mouse cursor so the user can interact freely during countdown
            removeHotKeys()
            removeEventTap()
            if let monitor = localKeyDownMonitor {
                NSEvent.removeMonitor(monitor)
                localKeyDownMonitor = nil
            }
            showSystemCursor()
            NSCursor.unhide()
            NSCursor.arrow.set()
            CGDisplayShowCursor(kCGNullDirectDisplay)

            CountdownHUDController.shared.startCountdown(seconds: delay, screen: targetScreen, onComplete: {
                captureAction()
            }, onCancel: { [weak self] in
                self?.finish(with: nil)
            })
        } else {
            captureAction()
        }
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
            { (_, theEvent, userData) -> OSStatus in
                guard let userData = userData else { return noErr }
                var hkID = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    theEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                if paramStatus == noErr {
                    if hkID.id == 99 { // Escape
                        DispatchQueue.main.async {
                            let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userData).takeUnretainedValue()
                            coordinator.finish(with: nil)
                        }
                    } else if hkID.id == 98 { // Tab
                        DispatchQueue.main.async {
                            let coordinator = Unmanaged<RegionSelectionCoordinator>.fromOpaque(userData).takeUnretainedValue()
                            coordinator.copyCurrentColorPickerValue()
                        }
                    }
                }
                return noErr
            },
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
    fileprivate private(set) var targetScreen: NSScreen
    fileprivate private(set) var mode: CaptureOverlayMode
    fileprivate private(set) var screenImage: CGImage?

    private var startPoint: NSPoint?
    private var currentPoint: NSPoint?
    private var currentMousePoint: NSPoint?
    private var isDragging = false
    /// Bounds of the window a click would capture, in view coordinates (may extend past this screen)
    private var windowHighlight: NSRect?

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
        startPoint = nil
        currentPoint = nil
        currentMousePoint = nil
        isDragging = false
        windowHighlight = nil
        screenImage = nil
        needsDisplay = true
    }

    /// Bounds check matching `CaptureService.cgDisplayRect` containment: half-open [minX, maxX) and [minY, maxY)
    /// in CG space, i.e. x in [minX, maxX) and y in (minY, maxY] in AppKit. The top row (CG y == 0 -> AppKit
    /// y == bounds.maxY) is inside; the right column and bottom row belong to the neighbouring display, which
    /// matters because a drag's current point is sent to every screen's overlay unclipped.
    func containsPoint(_ pt: NSPoint) -> Bool {
        !bounds.isEmpty &&
        pt.x >= bounds.minX && pt.x < bounds.maxX &&
        pt.y > bounds.minY && pt.y <= bounds.maxY
    }

    /// Triggers a repaint of the color picker loupe and badge when the underlying live screen changes
    func refreshLiveSample() {
        guard mode == .colorPicker else { return }
        guard let pt = currentPoint ?? currentMousePoint, containsPoint(pt) else { return }
        for rect in dirtyRects() {
            setNeedsDisplay(rect)
        }
    }

    // MARK: - External Updates from Event Tap

    func externalUpdate(
        mousePoint: NSPoint?,
        isDragging dragging: Bool,
        selectionStart: NSPoint?,
        selectionCurrent: NSPoint?,
        windowHighlight highlight: NSRect? = nil
    ) {
        let changed = (currentMousePoint != mousePoint) ||
                      (isDragging != dragging) ||
                      (startPoint != selectionStart) ||
                      (currentPoint != selectionCurrent) ||
                      (windowHighlight != highlight)
        guard changed else { return }

        // Repaint only what changed: the previous and the new crosshair/badge/marquee areas
        let oldDirty = dirtyRects()
        currentMousePoint = mousePoint
        isDragging = dragging
        startPoint = selectionStart
        currentPoint = selectionCurrent
        windowHighlight = highlight
        for rect in oldDirty + dirtyRects() {
            setNeedsDisplay(rect)
        }
    }

    /// Bounds of everything drawn for the current state. Badges and the loupe sit next to the
    /// active point (flipped or clamped at screen edges), so a fixed neighbourhood covers them.
    private func dirtyRects() -> [NSRect] {
        var rects: [NSRect] = []
        if let pt = currentPoint ?? currentMousePoint {
            let reach = Self.dirtyReach(for: mode)
            rects.append(NSRect(x: pt.x - reach.width, y: pt.y - reach.height, width: reach.width * 2, height: reach.height * 2))
            if mode == .ruler {
                // Full-screen alignment guidelines
                rects.append(NSRect(x: 0, y: round(pt.y) - 2, width: bounds.width, height: 4))
                rects.append(NSRect(x: round(pt.x) - 2, y: 0, width: 4, height: bounds.height))
            }
        }
        if isDragging, let start = startPoint, let current = currentPoint {
            rects.append(normalizedRect(from: start, to: current).insetBy(dx: -6, dy: -6))
        }
        if let highlight = windowHighlight {
            let visible = highlight.insetBy(dx: -4, dy: -4).intersection(bounds)
            if !visible.isNull && !visible.isEmpty {
                rects.append(visible)
            }
        }
        return rects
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

        switch mode {
        case .area:
            drawAreaAndOCR(in: context, isOCR: false)
        case .ocr:
            drawAreaAndOCR(in: context, isOCR: true)
        case .ruler:
            drawRuler(in: context)
        case .colorPicker:
            drawColorPicker(in: context)
        }
    }

    // MARK: - Area & OCR Modes

    private func drawAreaAndOCR(in context: CGContext, isOCR: Bool) {
        // 0. Window a click would capture
        if let highlight = windowHighlight, highlight.intersects(bounds) {
            context.saveGState()
            let path = CGPath(roundedRect: highlight.insetBy(dx: 1, dy: 1), cornerWidth: 10, cornerHeight: 10, transform: nil)
            context.addPath(path)
            context.setFillColor(isOCR
                ? CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.16)
                : CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.16))
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(isOCR
                ? CGColor(red: 0.58, green: 0.20, blue: 0.92, alpha: 0.90)
                : CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.90))
            context.setLineWidth(2)
            context.strokePath()
            context.restoreGState()
        }

        // 1. Selection Marquee
        if isDragging, let start = startPoint, let current = currentPoint {
            let selRect = normalizedRect(from: start, to: current)
            if selRect.width > 0 && selRect.height > 0 {
                context.saveGState()

                if isOCR {
                    // Lavender translucent highlight
                    context.setFillColor(CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.18))
                    context.fill(selRect)

                    // Vibrant violet outer border (1.5pt)
                    context.setStrokeColor(CGColor(red: 0.58, green: 0.20, blue: 0.92, alpha: 0.95))
                    context.setLineWidth(1.5)
                    context.stroke(selRect.insetBy(dx: -0.75, dy: -0.75))

                    // Bright lavender inner border (1.0pt)
                    context.setStrokeColor(CGColor(red: 0.85, green: 0.70, blue: 1.0, alpha: 1.0))
                    context.setLineWidth(1.0)
                    context.stroke(selRect)
                } else {
                    // Bright luminous translucent highlight
                    context.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
                    context.fill(selRect)

                    // Vibrant macOS accent outer border (1.5pt)
                    context.setStrokeColor(CGColor(red: 0.12, green: 0.58, blue: 1.0, alpha: 0.90))
                    context.setLineWidth(1.5)
                    context.stroke(selRect.insetBy(dx: -0.75, dy: -0.75))

                    // Bright pure white inner border (1.0pt)
                    context.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
                    context.setLineWidth(1.0)
                    context.stroke(selRect)
                }
                context.restoreGState()

                let tag: String? = isOCR ? "OCR" : nil
                drawSelectionDimensionsBadge(start: start, current: current, in: context, tag: tag)
            }
        }

        // 2. Precision reticle crosshair cursor
        let activePoint = currentPoint ?? currentMousePoint
        if let pt = activePoint, containsPoint(pt) {
            let ringColor = isOCR ? CGColor(red: 0.66, green: 0.33, blue: 0.97, alpha: 0.90) : nil
            drawPrecisionCrosshair(at: pt, in: context, ringColorOverride: ringColor)

            if !isDragging {
                let tag: String? = isOCR ? "OCR" : nil
                drawCoordinateBadge(at: pt, in: context, tag: tag)
            }
        }
    }

    // MARK: - Ruler Mode

    private func drawRuler(in context: CGContext) {
        let activePoint = currentPoint ?? currentMousePoint
        guard let pt = activePoint, containsPoint(pt) else { return }

        // 1. Full-screen alignment guidelines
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

        // 2. Measurement Vector & Rect
        if isDragging, let start = startPoint, let current = currentPoint {
            let selRect = normalizedRect(from: start, to: current)
            if selRect.width > 0 && selRect.height > 0 {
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

    // MARK: - Color Picker Mode

    private func drawColorPicker(in context: CGContext) {
        let activePoint = currentPoint ?? currentMousePoint
        guard let pt = activePoint, containsPoint(pt) else { return }

        // 1. Precision Center Reticle at cursor location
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

        // 2. Geometry & Dynamic Positioning
        let diameter: CGFloat = 135.0
        let cellSize = diameter / 9.0
        let badgeWidth: CGFloat = 176.0
        let badgeHeight: CGFloat = 46.0
        let gap: CGFloat = 8.0
        let offset: CGFloat = 22.0
        let margin: CGFloat = 12.0

        let maxW = max(diameter, badgeWidth)
        var originX = pt.x + offset
        var originY = pt.y + offset

        if originX + maxW > bounds.width - margin {
            originX = pt.x - maxW - offset
        }
        if originX < margin {
            originX = margin
        }

        let totalHeight = diameter + gap + badgeHeight
        if originY + totalHeight > bounds.height - margin {
            originY = pt.y - totalHeight - offset
        }
        if originY < margin {
            originY = margin
        }

        let loupeX = originX + (maxW - diameter) / 2.0
        let loupeCircleRect = CGRect(x: loupeX, y: originY + gap + badgeHeight, width: diameter, height: diameter)
        let badgeRect = CGRect(x: originX + (maxW - badgeWidth) / 2.0, y: originY, width: badgeWidth, height: badgeHeight)

        // 3. Loupe Floating Drop Shadow
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -6), blur: 16, color: CGColor(gray: 0, alpha: 0.55))
        context.setFillColor(CGColor(gray: 0.10, alpha: 1.0))
        context.fillEllipse(in: loupeCircleRect)
        context.restoreGState()

        // 4. Sample Data
        var centerColor = NSColor.black
        var centerHex = "#000000"
        var centerRGB = "rgb(0, 0, 0)"
        var patchImage: CGImage?

        if let sample = RegionSelectionCoordinator.shared.liveColorSample {
            centerHex = sample.hex
            centerRGB = "rgb(\(sample.rgb.r), \(sample.rgb.g), \(sample.rgb.b))"
            centerColor = sample.color
            patchImage = sample.patch
            RegionSelectionCoordinator.shared.currentColorPickerValue = sample.hex
        } else if let img = screenImage {
            let scaleX = CGFloat(img.width) / bounds.width
            let scaleY = CGFloat(img.height) / bounds.height
            let imgX = RegionSelectionCoordinator.pixelIndex(coordinate: pt.x, origin: 0, scale: scaleX, count: img.width)
            let imgY = RegionSelectionCoordinator.pixelIndex(coordinate: bounds.height - pt.y, origin: 0, scale: scaleY, count: img.height)
            if let sampled = RegionSelectionCoordinator.shared.extractColor(from: img, x: imgX, y: imgY) {
                centerHex = sampled.hex
                centerRGB = "rgb(\(sampled.rgb.r), \(sampled.rgb.g), \(sampled.rgb.b))"
                centerColor = NSColor(
                    srgbRed: CGFloat(sampled.rgb.r) / 255.0,
                    green: CGFloat(sampled.rgb.g) / 255.0,
                    blue: CGFloat(sampled.rgb.b) / 255.0,
                    alpha: 1.0
                )
                RegionSelectionCoordinator.shared.currentColorPickerValue = sampled.hex
            }
            let cropRect = CGRect(x: imgX - 4, y: imgY - 4, width: 9, height: 9)
            patchImage = img.cropping(to: cropRect)
        }

        // 5. Draw Magnified 9x9 Pixel Grid
        context.saveGState()
        context.addEllipse(in: loupeCircleRect)
        context.clip()

        if let patch = patchImage {
            context.interpolationQuality = .none
            context.draw(patch, in: loupeCircleRect)
        } else {
            context.setFillColor(centerColor.cgColor)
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
        if let glossGradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            colors: [CGColor(gray: 1.0, alpha: 0.16), CGColor(gray: 1.0, alpha: 0.0)] as CFArray,
            locations: [0.0, 1.0]
        ) {
            context.drawLinearGradient(
                glossGradient,
                start: CGPoint(x: loupeCircleRect.midX, y: loupeCircleRect.maxY),
                end: CGPoint(x: loupeCircleRect.midX, y: loupeCircleRect.midY),
                options: []
            )
        }
        context.restoreGState()

        // 6. Loupe Outer Bezel Rings (multi-tier precision border)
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

        // 7. Color Info Pill Badge
        drawColorPickerBadge(
            rect: badgeRect,
            color: centerColor,
            hex: centerHex,
            rgbText: centerRGB,
            in: context
        )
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

        let centerGap: CGFloat = 0.5
        let armLength = lineHalf - centerGap
        let casingWidth = crosshairStrokeWidth + 1.8

        if let casingGradient = Self.crosshairCasingGradient,
           let strokeGradient = Self.crosshairStrokeGradient {
            struct CrosshairArm {
                let outer: CGPoint
                let inner: CGPoint
                let strokeRect: CGRect
                let casingRect: CGRect
            }

            let arms: [CrosshairArm] = [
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

            for arm in arms {
                context.saveGState()
                context.clip(to: arm.casingRect)
                context.drawLinearGradient(casingGradient, start: arm.outer, end: arm.inner, options: [])
                context.restoreGState()
            }

            for arm in arms {
                context.saveGState()
                context.clip(to: arm.strokeRect)
                context.drawLinearGradient(strokeGradient, start: arm.outer, end: arm.inner, options: [])
                context.restoreGState()
            }
        }

        context.restoreGState()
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

    // MARK: - Live Coordinate Badge Next to Cursor (Hover Only)

    private func drawCoordinateBadge(at point: NSPoint, in context: CGContext, tag: String? = nil) {
        let scaleX = targetScreen.backingScaleFactor
        let scaleY = targetScreen.backingScaleFactor
        let maxPixelX = Int(bounds.width * scaleX)
        let maxPixelY = Int(bounds.height * scaleY)

        let curX = max(0, min(Int(round(point.x * scaleX)), maxPixelX))
        let curY = max(0, min(Int(round((bounds.height - point.y) * scaleY)), maxPixelY))

        let topText = "\(curX)"
        let bottomText = "\(curY)"
        let textSize = measureNumberBadge(top: topText, bottom: bottomText)

        let xOffset: CGFloat = 8.0
        let visualGap: CGFloat = 1.0
        let margin: CGFloat = 8.0

        let inkHeight: CGFloat = 16.0
        let inkBottomOffset: CGFloat = 2.0

        var originX = point.x + xOffset
        var originY = point.y - inkHeight - visualGap

        if originY < margin {
            originY = point.y + visualGap - inkBottomOffset
        }
        if originY + inkHeight > bounds.height - margin {
            originY = point.y - inkHeight - visualGap
        }
        if originX + textSize.width > bounds.width - margin {
            originX = point.x - textSize.width - xOffset
        }
        if originX < margin {
            originX = point.x + xOffset
        }

        originX = round(max(margin, min(originX, bounds.width - textSize.width - margin)))
        originY = round(max(margin, min(originY, bounds.height - inkHeight - margin)))

        let isRightOfCursor = originX >= point.x
        let alignment: NSTextAlignment = isRightOfCursor ? .left : .right

        drawNumberBadge(top: topText, bottom: bottomText, at: NSPoint(x: originX, y: originY), alignment: alignment, in: context, tag: tag)
    }

    // MARK: - Live Selection Dimensions Badge (Drag Only)

    private func drawSelectionDimensionsBadge(start: NSPoint, current: NSPoint, in context: CGContext, tag: String? = nil) {
        let scaleX = targetScreen.backingScaleFactor
        let scaleY = targetScreen.backingScaleFactor

        let pixelWidth = Int(round(abs(current.x - start.x) * scaleX))
        let pixelHeight = Int(round(abs(current.y - start.y) * scaleY))

        let topText = "\(pixelWidth)"
        let bottomText = "\(pixelHeight)"
        let textSize = measureNumberBadge(top: topText, bottom: bottomText)

        let xOffset: CGFloat = 8.0
        let visualGap: CGFloat = 1.0
        let margin: CGFloat = 8.0

        let curX = current.x
        let curY = current.y
        let startX = start.x
        let startY = start.y

        let draggingRight = curX >= startX
        let draggingTop = curY >= startY

        let inkHeight: CGFloat = 16.0
        let inkBottomOffset: CGFloat = 2.0

        var originX: CGFloat = draggingRight ? (curX + xOffset) : (curX - textSize.width - xOffset)
        var originY: CGFloat = draggingTop ? (curY + visualGap - inkBottomOffset) : (curY - inkHeight - visualGap)

        if originY < margin {
            originY = curY + visualGap - inkBottomOffset
        }
        if originY + inkHeight > bounds.height - margin {
            originY = curY - inkHeight - visualGap
        }
        if originX + textSize.width > bounds.width - margin {
            originX = curX - textSize.width - xOffset
        }
        if originX < margin {
            originX = curX + xOffset
        }

        originX = round(max(margin, min(originX, bounds.width - textSize.width - margin)))
        originY = round(max(margin, min(originY, bounds.height - inkHeight - margin)))

        let isRightOfCursor = originX >= curX
        let alignment: NSTextAlignment = isRightOfCursor ? .left : .right

        drawNumberBadge(top: topText, bottom: bottomText, at: NSPoint(x: originX, y: originY), alignment: alignment, in: context, tag: tag)
    }

    // MARK: - Pill Badge Helper

    private func drawPillBadge(text: String, at point: NSPoint, in context: CGContext) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        let attr: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let textSize = (text as NSString).size(withAttributes: attr)
        let pillWidth = textSize.width + 16.0
        let pillHeight = textSize.height + 10.0

        let offset: CGFloat = 12.0
        let margin: CGFloat = 8.0

        var originX = point.x + offset
        var originY = point.y - pillHeight - offset

        if originY < margin {
            originY = point.y + offset
        }
        if originY + pillHeight > bounds.height - margin {
            originY = point.y - pillHeight - offset
        }
        if originX + pillWidth > bounds.width - margin {
            originX = point.x - pillWidth - offset
        }
        if originX < margin {
            originX = point.x + offset
        }

        let rect = CGRect(
            x: round(max(margin, min(originX, bounds.width - pillWidth - margin))),
            y: round(max(margin, min(originY, bounds.height - pillHeight - margin))),
            width: pillWidth,
            height: pillHeight
        )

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
