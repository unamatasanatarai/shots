import Foundation
import AppKit
import Carbon

enum RegionSelectionTests {
    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("RegionSelection - Session key actions") { testSessionKeys() }
        testRunner("RegionSelection - Color picker copy") { testColorPickerCopy() }
        testRunner("RegionSelection - Hot key handler") { testHotKeys() }
        testRunner("RegionSelection - Event tap creation and callbacks") { testEventTap() }
        testRunner("RegionSelection - Background cursor private API lookup") { testBackgroundCursorLookup() }
        testRunner("RegionSelection - Panel pool") { testPanelPool() }
        testRunner("RegionSelection - Window click highlight") { testWindowHighlight() }
        testRunner("RegionSelection - Screen lookup helpers") { testScreenLookup() }
        testRunner("RegionSelection - Live color sampling") { testLiveSampling() }
        testRunner("RegionSelection - Live patch helpers") { testPatchHelpers() }
        testRunner("RegionSelection - Live sample caching") { testLiveSampleCaching() }
        testRunner("RegionSelection - Fallback color sampling") { testFallbackSampling() }
        testRunner("RegionSelection - Overlay coordinate mapping") { testOverlayMapping() }
        testRunner("RegionSelection - Overlay updates") { testUpdateOverlays() }
        testRunner("RegionSelection - View state and dirty rects") { testViewDirtyRects() }
        testRunner("RegionSelection - Badge placement") { testBadgePlacement() }
        testRunner("RegionSelection - Loupe layout and readout") { testLoupe() }
        testRunner("RegionSelection - Area, OCR, ruler and picker rendering") { testRendering() }
        testRunner("RegionSelection - Tap event dispatch") { testTapDispatch() }
        testRunner("RegionSelection - Tap gestures (drag, ruler, picker)") { testTapGestures() }
        testRunner("RegionSelection - Window click decision") { testWindowClickDecision() }
        testRunner("RegionSelection - Live capture region geometry") { testLiveCaptureGeometry() }
        testRunner("RegionSelection - Live capture delivers selected region") { testLiveCaptureRegionHandler() }
        testRunner("RegionSelection - Live capture of region, window and display") { testLiveCaptureKinds() }
        testRunner("RegionSelection - Live capture countdown") { testLiveCaptureCountdown() }
        testRunner("RegionSelection - Pixel and patch helpers") { testPixelHelpers() }
        testRunner("RegionSelection - View hit testing") { testViewContainsPoint() }
    }

    // MARK: - Helpers

    private static var screen: NSScreen { NSScreen.screens.first ?? NSScreen() }

    /// Solid image, optionally with one differently colored pixel at (x, y) counted from the top-left
    private static func solidImage(
        width: Int, height: Int, color: (CGFloat, CGFloat, CGFloat),
        dot: (x: Int, y: Int, color: (CGFloat, CGFloat, CGFloat))? = nil
    ) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let dot = dot {
            ctx.setFillColor(CGColor(srgbRed: dot.color.0, green: dot.color.1, blue: dot.color.2, alpha: 1))
            ctx.fill(CGRect(x: dot.x, y: height - 1 - dot.y, width: 1, height: 1))
        }
        return ctx.makeImage()!
    }

    private final class Recorder {
        var lastCaptures: [LastCaptureRecord] = []
        var windowCaptures: [(id: CGWindowID, includeCursor: Bool?)] = []
        var regionCaptures: [(CGDirectDisplayID, NSRect, NSSize)] = []
        var composites: [NSRect?] = []
        var countdowns: [(seconds: Int, onComplete: () -> Void, onCancel: () -> Void)] = []
        var windowListQueries = 0
        var pasteboard: [String] = []
        var notifications: [String] = []
        var windowListRects: [CGRect] = []
        var displayRequests: [(CGDirectDisplayID, CGRect)] = []
        var fullDisplayRequests: [CGDirectDisplayID] = []
    }

    /// Runs `body` with every screen capture and side effect replaced by recording fakes (all captures fail
    /// unless the test installs an image), and restores the shared coordinator afterwards
    private static func withCoordinator(_ body: (RegionSelectionCoordinator, Recorder) -> Void) {
        let c = RegionSelectionCoordinator.shared
        let saved = (
            c.windowListImage, c.displayRectImage, c.fullDisplayImage, c.writePasteboard, c.showNotification,
            c.isSelecting, c.activeMode, c.liveColorSample, c.currentColorPickerValue
        )
        let savedLive = (c.liveStartPoint, c.liveCurrentPoint, c.liveIsDragging, c.sessionWindows,
                         c.sessionWindowsFetchedAt, c.isFullDisplayModifierHeld, c.lastMouseColorSampleTime)
        let savedPanels = (c.overlayPanels, c.panelPool, c.screenSnapshots, c.sessionPrimaryHeight)
        let savedCapture = (c.captureWindowImage, c.captureWindowImageWithCursor, c.captureRegionImage, c.compositeCursor,
                            c.includeCursor, c.recordLastCapture, c.startCountdown, c.onScreenWindows)
        let savedSession = (c.completionHandler, c.regionCompletionHandler, c.activeDelaySeconds, c.fullDisplayModifier)
        let recorder = Recorder()
        c.captureWindowImage = { id in recorder.windowCaptures.append((id, nil)); return nil }
        c.captureWindowImageWithCursor = { id, cursor in recorder.windowCaptures.append((id, cursor)); return nil }
        c.captureRegionImage = { id, rect, size in recorder.regionCaptures.append((id, rect, size)); return nil }
        c.compositeCursor = { image, _, crop in recorder.composites.append(crop); return image }
        c.includeCursor = { false }
        c.recordLastCapture = { recorder.lastCaptures.append($0) }
        c.startCountdown = { seconds, _, done, cancel in recorder.countdowns.append((seconds, done, cancel)) }
        c.onScreenWindows = { recorder.windowListQueries += 1; return [] }
        c.completionHandler = nil
        c.regionCompletionHandler = nil
        c.activeDelaySeconds = 0
        c.fullDisplayModifier = .maskAlternate
        c.windowListImage = { rect in recorder.windowListRects.append(rect); return nil }
        c.displayRectImage = { id, rect in recorder.displayRequests.append((id, rect)); return nil }
        c.fullDisplayImage = { id in recorder.fullDisplayRequests.append(id); return nil }
        c.writePasteboard = { recorder.pasteboard.append($0) }
        c.showNotification = { recorder.notifications.append($0) }
        c.isSelecting = false
        c.liveColorSample = nil
        c.currentColorPickerValue = nil
        c.liveStartPoint = nil
        c.liveCurrentPoint = nil
        c.liveIsDragging = false
        c.overlayPanels = []
        c.screenSnapshots = [:]
        defer {
            c.windowListImage = saved.0
            c.displayRectImage = saved.1
            c.fullDisplayImage = saved.2
            c.writePasteboard = saved.3
            c.showNotification = saved.4
            c.isSelecting = saved.5
            c.activeMode = saved.6
            c.liveColorSample = saved.7
            c.currentColorPickerValue = saved.8
            c.liveStartPoint = savedLive.0
            c.liveCurrentPoint = savedLive.1
            c.liveIsDragging = savedLive.2
            c.sessionWindows = savedLive.3
            c.sessionWindowsFetchedAt = savedLive.4
            c.isFullDisplayModifierHeld = savedLive.5
            c.lastMouseColorSampleTime = savedLive.6
            c.overlayPanels = savedPanels.0
            c.panelPool = savedPanels.1
            c.screenSnapshots = savedPanels.2
            c.sessionPrimaryHeight = savedPanels.3
            c.captureWindowImage = savedCapture.0
            c.captureWindowImageWithCursor = savedCapture.1
            c.captureRegionImage = savedCapture.2
            c.compositeCursor = savedCapture.3
            c.includeCursor = savedCapture.4
            c.recordLastCapture = savedCapture.5
            c.startCountdown = savedCapture.6
            c.onScreenWindows = savedCapture.7
            c.completionHandler = savedSession.0
            c.regionCompletionHandler = savedSession.1
            c.activeDelaySeconds = savedSession.2
            c.fullDisplayModifier = savedSession.3
            c.showSystemCursor()
            NSCursor.arrow.set()
        }
        body(c, recorder)
    }

    /// 17x17 window-list capture whose centre pixel (8, 8) is `center` and the rest blue
    private static func liveImage(center: (CGFloat, CGFloat, CGFloat) = (1, 0, 0)) -> CGImage {
        solidImage(width: 17, height: 17, color: (0, 0, 1), dot: (8, 8, center))
    }

    private static func lightPanel(with view: NSView) -> NSPanel {
        // Sized like the view: setting a content view resizes it to the panel
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: view.frame.size), styleMask: [.borderless], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        return panel
    }

    private static func makeView(width: CGFloat = 400, height: CGFloat = 300, mode: CaptureOverlayMode = .area, image: CGImage? = nil) -> RegionSelectionView {
        RegionSelectionView(frame: NSRect(x: 0, y: 0, width: width, height: height), screen: screen, mode: mode, screenImage: image)
    }

    private static func sample(point: CGPoint = CGPoint(x: 1, y: 1), hex: String = "#FF0000", bytes: [UInt8] = [1, 2, 3, 4], patch: CGImage? = nil) -> RegionSelectionCoordinator.LiveColorSample {
        RegionSelectionCoordinator.LiveColorSample(
            point: point, hex: hex, rgb: (255, 0, 0), color: .red, patch: patch, patchBytes: bytes
        )
    }

    /// Renders the view into an RGBA bitmap; `pixel(x, y)` reads view coordinates (y up)
    private struct Rendering {
        let bytes: [UInt8]
        let width: Int
        let height: Int

        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let i = ((height - 1 - y) * width + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]), Int(bytes[i + 3]))
        }

        func ink(in rect: CGRect) -> Int {
            var count = 0
            for y in max(0, Int(rect.minY))..<min(height, Int(rect.maxY)) {
                for x in max(0, Int(rect.minX))..<min(width, Int(rect.maxX)) where pixel(x, y).a > 0 {
                    count += 1
                }
            }
            return count
        }

        var totalInk: Int { ink(in: CGRect(x: 0, y: 0, width: width, height: height)) }
    }

    private static func render(_ view: RegionSelectionView) -> Rendering {
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        return Rendering(bytes: bytes, width: width, height: height)
    }

    // MARK: - Keys

    static func testSessionKeys() {
        typealias C = RegionSelectionCoordinator
        for mode in CaptureOverlayMode.allCases {
            assert(C.sessionKeyAction(keyCode: 53, mode: mode) == .cancel, "Escape cancels in \(mode)")
            assert(C.sessionKeyAction(keyCode: 0, mode: mode) == nil, "A letter is not a session key in \(mode)")
        }
        for key: Int64 in [48, 36, 76, 49] {
            assert(C.sessionKeyAction(keyCode: key, mode: .colorPicker) == .copyColor, "Key \(key) copies the color")
            assert(C.sessionKeyAction(keyCode: key, mode: .area) == nil, "Key \(key) does nothing in area mode")
        }

        withCoordinator { c, recorder in
            c.activeMode = .area
            assert(!c.handleSessionKey(keyCode: 0), "Unhandled keys pass through")
            c.isSelecting = true
            assert(c.handleSessionKey(keyCode: 53), "Escape is handled")
            assert(!c.isSelecting, "Escape finishes the session")

            c.isSelecting = true
            c.activeMode = .colorPicker
            c.liveCurrentPoint = CGPoint(x: 100.5, y: 100.5)
            c.windowListImage = { _ in liveImage() }
            assert(c.handleSessionKey(keyCode: 48), "Tab is handled in the color picker")
            assert(!c.isSelecting, "Copying the color finishes the session")
            assert(recorder.pasteboard == ["#FF0000"], "Tab copies the sampled color, got \(recorder.pasteboard)")
            assert(recorder.notifications == ["Color copied: #FF0000"], "Copy shows a HUD, got \(recorder.notifications)")
        }
    }

    static func testColorPickerCopy() {
        withCoordinator { c, recorder in
            c.activeMode = .colorPicker
            c.currentColorPickerValue = "#ABCDEF"
            c.copyCurrentColorPickerValue()
            assert(recorder.pasteboard.isEmpty, "Nothing is copied outside a session")

            c.isSelecting = true
            c.activeMode = .area
            c.copyCurrentColorPickerValue()
            assert(recorder.pasteboard.isEmpty && c.isSelecting, "Area sessions ignore the color copy")

            // Sampling fails: the last shown value is copied
            c.activeMode = .colorPicker
            c.liveCurrentPoint = CGPoint(x: 10, y: 10)
            c.copyCurrentColorPickerValue()
            assert(recorder.pasteboard == ["#ABCDEF"], "Falls back to the last shown value, got \(recorder.pasteboard)")
            assert(!c.isSelecting, "Session finished")
            assert(recorder.fullDisplayRequests.count == 1, "Sampling fell back to a full-display capture")

            // Nothing sampled and nothing shown: the session just ends
            c.isSelecting = true
            c.activeMode = .colorPicker
            c.currentColorPickerValue = nil
            c.copyCurrentColorPickerValue()
            assert(recorder.pasteboard.count == 1, "Nothing new copied")
            assert(!c.isSelecting, "Session finished without a color")

            // Pointer location: the live point, else the system pointer
            c.liveCurrentPoint = CGPoint(x: 3, y: 4)
            assert(c.currentPointerLocation() == CGPoint(x: 3, y: 4), "Live point wins")
            c.liveCurrentPoint = nil
            let pointer = c.currentPointerLocation()
            assert(pointer.x.isFinite && pointer.y.isFinite, "System pointer location is used")
            c.currentColorPickerValue = "#111111"
            assert(c.pickedColorHex() == "#111111", "pickedColorHex falls back to the shown value")
        }
    }

    // MARK: - Hot keys

    private static func hotKeyEvent(id: UInt32?) -> EventRef? {
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event)
        if let id = id {
            var hotKeyID = EventHotKeyID(signature: 0x45534350, id: id)
            SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              MemoryLayout<EventHotKeyID>.size, &hotKeyID)
        }
        return event
    }

    static func testHotKeys() {
        typealias C = RegionSelectionCoordinator
        let escape = hotKeyEvent(id: 99)
        let bare = hotKeyEvent(id: nil)
        defer {
            if let e = escape { ReleaseEvent(e) }
            if let e = bare { ReleaseEvent(e) }
        }
        assert(C.pressedHotKeyID(escape) == 99, "Hot key ID is read from the event")
        assert(C.pressedHotKeyID(bare) == nil, "An event without a hot key ID yields nil")

        withCoordinator { c, recorder in
            c.isSelecting = true
            c.handleHotKey(id: 1)
            assert(c.isSelecting, "Unknown hot keys are ignored")
            c.handleHotKey(id: 99)
            assert(!c.isSelecting, "Escape hot key finishes the session")

            c.isSelecting = true
            c.activeMode = .colorPicker
            c.currentColorPickerValue = "#010203"
            c.liveCurrentPoint = .zero
            c.handleHotKey(id: 98)
            assert(recorder.pasteboard == ["#010203"], "Tab hot key copies the color")
            assert(!c.isSelecting, "Tab hot key finishes the session")

            // The Carbon handler forwards to the coordinator on the main queue
            let handler = C.hotKeyEventHandler
            assert(handler(nil, escape, nil) == noErr, "Handler without a coordinator is a no-op")
            c.isSelecting = true
            let userData = Unmanaged.passUnretained(c).toOpaque()
            assert(handler(nil, bare, userData) == noErr, "Handler ignores events without a hot key")
            assert(handler(nil, escape, userData) == noErr, "Handler accepts the Escape hot key")
            assert(c.isSelecting, "Handling is deferred to the main queue")
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            assert(!c.isSelecting, "Escape hot key ends the session once the main queue runs")
        }
    }

    // MARK: - Event tap

    static func testEventTap() {
        typealias C = RegionSelectionCoordinator
        let mask = C.tapEventsOfInterest
        for type in C.tapEventTypes {
            assert(mask & C.eventMask(for: type) != 0, "Mask includes \(type.rawValue)")
        }
        assert(mask & C.eventMask(for: .rightMouseDragged) == 0, "Mask excludes unrequested events")

        var calls: [(CGEventTapLocation, CGEventTapOptions, CGEventMask)] = []
        var prompts = 0
        var results: [CFMachPort?] = [nil, nil, nil]
        let factory: C.EventTapFactory = { location, _, options, eventMask, _, _ in
            calls.append((location, options, eventMask))
            return results[calls.count - 1]
        }

        // Nothing available: consuming taps fail, Accessibility is prompted, listen-only also fails
        assert(C.makeEventTap(userInfo: nil, create: factory, onConsumingUnavailable: { prompts += 1 }) == nil, "No tap")
        assert(calls.map { $0.0 } == [.cgSessionEventTap, .cghidEventTap, .cgAnnotatedSessionEventTap], "Tries session, HID, then annotated taps")
        assert(calls.map { $0.1 } == [.defaultTap, .defaultTap, .listenOnly], "Consuming taps first, listen-only last")
        assert(calls.allSatisfy { $0.2 == mask }, "Every tap uses the same event mask")
        assert(prompts == 1, "Accessibility is prompted once when consuming taps are unavailable")

        let port: CFMachPort = CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil)
        defer { CFMachPortInvalidate(port) }
        calls = []
        results = [port, nil, nil]
        assert(C.makeEventTap(userInfo: nil, create: factory, onConsumingUnavailable: { prompts += 1 }) === port, "Session tap is used")
        assert(calls.count == 1 && prompts == 1, "No fallback after the session tap succeeds")

        calls = []
        results = [nil, port, nil]
        assert(C.makeEventTap(userInfo: nil, create: factory, onConsumingUnavailable: { prompts += 1 }) === port, "HID tap is the second choice")
        assert(calls.count == 2 && prompts == 1, "HID tap avoids the listen-only fallback")

        calls = []
        results = [nil, nil, port]
        assert(C.makeEventTap(userInfo: nil, create: factory, onConsumingUnavailable: { prompts += 1 }) === port, "Listen-only tap is the fallback")
        assert(prompts == 2, "Fallback prompts for Accessibility")

        // Callbacks
        let proxy = OpaquePointer(bitPattern: 1)!
        let event = CGEvent(source: nil)!
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        withCoordinator { c, _ in
            let userInfo = Unmanaged.passUnretained(c).toOpaque()
            assert(C.consumingTapCallback(proxy, .scrollWheel, event, nil)?.takeUnretainedValue() === event, "No coordinator: pass through")
            assert(C.consumingTapCallback(proxy, .scrollWheel, event, userInfo)?.takeUnretainedValue() === event, "Idle coordinator passes events through")
            c.isSelecting = true
            assert(C.consumingTapCallback(proxy, .scrollWheel, event, userInfo) == nil, "Active session swallows scrolling")
            assert(C.consumingTapCallback(proxy, .rightMouseUp, event, userInfo) == nil, "Active session swallows right mouse up")
            assert(C.consumingTapCallback(proxy, .keyDown, key, userInfo)?.takeUnretainedValue() === key, "Unhandled keys pass through")
            assert(C.consumingTapCallback(proxy, .flagsChanged, event, userInfo) != nil, "Modifier changes are never swallowed")
            assert(C.consumingTapCallback(proxy, .tapDisabledByTimeout, event, userInfo) != nil, "Tap timeouts pass through")
            assert(C.listenOnlyTapCallback(proxy, .scrollWheel, event, userInfo)?.takeUnretainedValue() === event, "Listen-only tap always passes events")
            assert(C.listenOnlyTapCallback(proxy, .scrollWheel, event, nil)?.takeUnretainedValue() === event, "Listen-only tap without coordinator")
            assert(c.isSelecting, "None of these events ends the session")
        }
    }

    static func testBackgroundCursorLookup() {
        typealias C = RegionSelectionCoordinator
        assert(!C.setCursorInBackgroundProperty(lookup: { _ in nil }), "Missing private API is reported")
        let first = C.coreGraphicsSymbol("CGSSetConnectionProperty")
        assert(first != nil, "CoreGraphics symbol resolves")
        assert(!C.setCursorInBackgroundProperty(lookup: { $0 == "CGSSetConnectionProperty" ? first : nil }), "Both symbols are required")
        assert(C.coreGraphicsSymbol("NoSuchSymbolForShotsTests") == nil, "Unknown symbols resolve to nil")
        assert(C.setCursorInBackgroundProperty(lookup: C.coreGraphicsSymbol), "Property is set through the private API")
    }

    // MARK: - Panels

    static func testPanelPool() {
        withCoordinator { c, _ in
            let pooled = lightPanel(with: makeView())
            c.panelPool = [42: pooled]
            c.isSelecting = true
            c.purgePanelPoolIfIdle()
            assert(c.panelPool.count == 1, "An active session keeps the pool")
            c.isSelecting = false
            c.purgePanelPoolIfIdle()
            assert(c.panelPool.isEmpty, "An idle coordinator releases pooled panels")

            let screen = self.screen
            let displayID = RegionSelectionCoordinator.displayID(of: screen)
            c.activeMode = .ruler
            let created = c.overlayPanel(for: screen)
            assert(c.panelPool[displayID] === created, "New panels are pooled")
            assert(created.frame == screen.frame, "Panel covers the screen")
            assert(created.sharingType == .none && !created.canBecomeKey && !created.canBecomeMain, "Overlay never shares or takes focus")
            assert((created.contentView as? RegionSelectionView)?.mode == .ruler, "View starts in the session mode")

            c.activeMode = .ocr
            let reused = c.overlayPanel(for: screen)
            assert(reused === created, "A fitting pooled panel is reused")
            assert((reused.contentView as? RegionSelectionView)?.mode == .ocr, "Reused view is reconfigured")

            c.panelPool[displayID] = pooled // frame does not match the screen
            let replaced = c.overlayPanel(for: screen)
            assert(replaced !== pooled, "A pooled panel of the wrong size is replaced")

            c.panelPool[999_999] = pooled
            c.overlayPanels = []
            c.prepareOverlayPanels(for: [screen])
            assert(c.panelPool[999_999] == nil, "Pooled panels of disconnected displays are dropped")
            assert(c.overlayPanels.count == 1 && c.overlayPanels[0] === replaced, "One panel per screen")
            assert(c.overlayViews.count == 1, "Overlay views come from the panels")
        }
    }

    // MARK: - Window highlight

    static func testWindowHighlight() {
        withCoordinator { c, _ in
            let front = CaptureService.WindowInfo(id: 7, bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
            let back = CaptureService.WindowInfo(id: 8, bounds: CGRect(x: 0, y: 0, width: 600, height: 600))
            c.sessionWindows = [front, back]
            c.sessionWindowsFetchedAt = ProcessInfo.processInfo.systemUptime + 1000 // never stale
            c.isFullDisplayModifierHeld = false
            c.activeMode = .area
            assert(c.highlightedWindowBounds(at: CGPoint(x: 50, y: 50)) == front.bounds, "Hover highlights the frontmost window")
            assert(c.highlightedWindowBounds(at: CGPoint(x: 300, y: 300)) == back.bounds, "Hover finds windows behind")
            assert(c.highlightedWindowBounds(at: CGPoint(x: 5000, y: 5000)) == nil, "No window under the pointer")
            assert(c.sessionWindows.count == 2, "A fresh window list is not re-read")

            c.activeMode = .ocr
            assert(c.highlightedWindowBounds(at: CGPoint(x: 50, y: 50)) == front.bounds, "OCR supports window clicks")
            c.activeMode = .ruler
            assert(c.highlightedWindowBounds(at: CGPoint(x: 50, y: 50)) == nil, "Ruler never highlights windows")
            c.activeMode = .area
            c.isFullDisplayModifierHeld = true
            assert(c.highlightedWindowBounds(at: CGPoint(x: 50, y: 50)) == nil, "Full-display modifier disables the highlight")
            c.isFullDisplayModifierHeld = false

            c.liveIsDragging = true
            c.liveStartPoint = CGPoint(x: 50, y: 50)
            assert(c.highlightedWindowBounds(at: CGPoint(x: 300, y: 52)) == front.bounds, "A thin drag still clicks the window at the press point")
            assert(c.highlightedWindowBounds(at: CGPoint(x: 300, y: 300)) == nil, "A real drag selects a region")
            c.liveStartPoint = nil
            assert(c.highlightedWindowBounds(at: CGPoint(x: 300, y: 300)) == back.bounds, "Without a press point the pointer is used")
        }
    }

    // MARK: - Screens

    static func testScreenLookup() {
        typealias C = RegionSelectionCoordinator
        let screen = self.screen
        assert(C.displayID(of: nil) == CGMainDisplayID(), "No screen maps to the main display")
        assert(C.displayID(of: screen) == (C.screenNumber(of: screen) ?? CGMainDisplayID()), "Screen number is the display ID")
        let offScreen = C.screen(containingCGPoint: CGPoint(x: -100_000, y: -100_000))
        assert(offScreen?.frame == C.fallbackScreen()?.frame, "Off-screen points use the fallback screen")
        let primaryHeight = NSScreen.screens.first?.frame.height
        assert(C.primaryScreenHeight(fallback: -1) == (primaryHeight ?? -1), "Primary height comes from the first screen")

        // Ruler clipboard text measures on the screen where the gesture ended
        let start = CGPoint(x: screen.frame.minX + 10, y: 10)
        let end = CGPoint(x: screen.frame.minX + 110, y: 60)
        let target = C.screen(containingCGPoint: end)
        let expected = C.rulerClipboardText(
            startCG: start, endCG: end, screenFrame: target?.frame ?? .zero,
            primaryHeight: primaryHeight ?? 0, scale: target?.backingScaleFactor ?? 1
        )
        assert(C.rulerClipboardText(startCG: start, endCG: end) == expected, "Ruler clipboard text uses the end screen")
        assert(expected.hasPrefix("W: "), "A drag reports a measurement, got \(expected)")
    }

    // MARK: - Sampling

    static func testLiveSampling() {
        typealias C = RegionSelectionCoordinator
        withCoordinator { c, recorder in
            let point = CGPoint(x: 100.3, y: 200.7)
            assert(c.sampleLiveColorAndPatch(at: point) == nil, "No capture, no sample")
            assert(recorder.windowListRects == [C.liveCaptureRect(around: point)], "Window list capture is tried first")
            assert(C.liveCaptureRect(around: point) == CGRect(x: 92, y: 192, width: 17, height: 17), "17 pt rect around the pixel")
            assert(recorder.displayRequests.count == 1, "Display capture is the fallback")
            if let target = C.screen(containingCGPoint: point), let request = recorder.displayRequests.first {
                let expectedRect = C.displayLocalRect(
                    C.liveCaptureRect(around: point), screenFrame: target.frame,
                    primaryHeight: C.primaryScreenHeight(fallback: target.frame.height)
                )
                assert(request.0 == C.displayID(of: target) && request.1 == expectedRect, "Fallback captures the display-local rect")
            }

            c.windowListImage = { _ in liveImage() }
            guard let live = c.sampleLiveColorAndPatch(at: point) else {
                assertionFailure("Sample expected")
                return
            }
            assert(live.hex == "#FF0000" && live.rgb == (255, 0, 0), "Centre pixel is sampled, got \(live.hex)")
            assert(live.patch?.width == 9 && live.patch?.height == 9, "9x9 patch")
            assert(c.currentColorPickerValue == "#FF0000", "Sample becomes the current value")
            assert(live.color.redComponent == 1 && live.color.blueComponent == 0, "sRGB color matches the pixel")

            // Display fallback image when the window list fails
            c.windowListImage = { _ in nil }
            c.displayRectImage = { _, _ in liveImage(center: (0, 1, 0)) }
            assert(c.sampleLiveColorAndPatch(at: point)?.hex == "#00FF00", "Display capture fallback is sampled")
            assert(c.liveCaptureImage(.zero, screen: nil) == nil, "No screen, no display fallback")
        }

        // Pure geometry
        let secondary = NSRect(x: 1440, y: -200, width: 1920, height: 1080)
        let local = C.displayLocalRect(CGRect(x: 1500, y: 50, width: 17, height: 17), screenFrame: secondary, primaryHeight: 900)
        assert(local == CGRect(x: 60, y: 30, width: 17, height: 17), "Display-local rect on a secondary display, got \(local)")
        let color = C.srgbColor((r: 255, g: 0, b: 51))
        assert(abs(color.blueComponent - 0.2) < 0.001, "sRGB components scale to 0...1")
    }

    static func testPatchHelpers() {
        typealias C = RegionSelectionCoordinator
        let big = solidImage(width: 17, height: 17, color: (0, 0, 1), dot: (8, 8, (1, 0, 0)))
        let inner = C.patch(from: big, centerX: 8, centerY: 8)
        assert(inner?.width == 9 && inner?.height == 9, "Contained patch is a plain crop")
        assert(inner.flatMap { RegionSelectionCoordinator.shared.extractColor(from: $0, x: 4, y: 4)?.hex } == "#FF0000", "Patch centre is the sampled pixel")

        // Near the edge the missing pixels are padded dark grey
        let small = solidImage(width: 3, height: 3, color: (0, 1, 0))
        guard let padded = C.patch(from: small, centerX: 1, centerY: 1) else {
            assertionFailure("Padded patch expected")
            return
        }
        assert(padded.width == 9 && padded.height == 9, "Padded patch is 9x9")
        let corner = RegionSelectionCoordinator.shared.extractColor(from: padded, x: 0, y: 0)
        let centre = RegionSelectionCoordinator.shared.extractColor(from: padded, x: 4, y: 4)
        assert(centre?.hex == "#00FF00", "Visible pixels keep their color, got \(String(describing: centre?.hex))")
        if let rgb = corner?.rgb {
            assert(rgb.r == rgb.g && rgb.g == rgb.b && rgb.r < 60, "Padding is dark grey, got \(rgb)")
        }
        let outside = C.paddedPatch(from: small, cropRect: CGRect(x: 50, y: 50, width: 9, height: 9), imageBounds: CGRect(x: 0, y: 0, width: 3, height: 3))
        assert(outside == nil, "A crop that misses the image cannot be padded")

        assert(C.rgbaContext(width: 0, height: 4) == nil && C.rgbaContext(width: 4, height: 0) == nil, "Empty contexts are rejected")
        assert(C.rgbaContext(width: 2, height: 2) != nil, "RGBA context")
        if let normalized = C.normalizedPatch(small) {
            assert(normalized.image.width == 3 && normalized.bytes.count == 3 * 3 * 4, "Normalized patch keeps size")
            assert(Array(normalized.bytes[0..<4]) == [0, 255, 0, 255], "Normalized bytes are RGBA, got \(Array(normalized.bytes[0..<4]))")
        } else {
            assertionFailure("normalizedPatch failed")
        }

        assert(C.isPixel(x: 0, y: 0, insideImageOfWidth: 2, height: 2), "Origin is inside")
        assert(!C.isPixel(x: -1, y: 0, insideImageOfWidth: 2, height: 2), "x < 0 is outside")
        assert(!C.isPixel(x: 2, y: 0, insideImageOfWidth: 2, height: 2), "x == width is outside")
        assert(!C.isPixel(x: 0, y: -1, insideImageOfWidth: 2, height: 2), "y < 0 is outside")
        assert(!C.isPixel(x: 0, y: 2, insideImageOfWidth: 2, height: 2), "y == height is outside")
        assert(RegionSelectionCoordinator.shared.extractColor(from: small, x: 3, y: 0) == nil, "Out-of-range pixels have no color")
    }

    static func testLiveSampleCaching() {
        typealias C = RegionSelectionCoordinator
        let a = sample()
        assert(!C.liveSampleChanged(from: nil, to: nil), "No sample before or after")
        assert(C.liveSampleChanged(from: nil, to: a), "A first sample is a change")
        assert(C.liveSampleChanged(from: a, to: nil), "Losing the sample is a change")
        assert(!C.liveSampleChanged(from: a, to: sample()), "Identical samples are no change")
        assert(C.liveSampleChanged(from: a, to: sample(point: CGPoint(x: 2, y: 1))), "Moved point")
        assert(C.liveSampleChanged(from: a, to: sample(hex: "#000000")), "New color")
        assert(C.liveSampleChanged(from: a, to: sample(bytes: [9])), "Changed patch pixels")

        let patch = solidImage(width: 2, height: 2, color: (1, 1, 1))
        let withPatch = C.makeLiveSample((hex: "#FFFFFF", rgb: (255, 255, 255), color: .white, patch: patch), at: .zero)
        assert(withPatch.patchBytes.count == 16 && withPatch.patch?.width == 2, "Patch is normalized into its own buffer")
        let withoutPatch = C.makeLiveSample((hex: "#FFFFFF", rgb: (255, 255, 255), color: .white, patch: nil), at: .zero)
        assert(withoutPatch.patch == nil && withoutPatch.patchBytes.isEmpty, "No patch, no bytes")

        withCoordinator { c, _ in
            var image = liveImage()
            c.windowListImage = { _ in image }
            let point = CGPoint(x: 50.5, y: 60.5)
            assert(c.updateLiveColorSample(at: point), "First sample needs a redraw")
            assert(c.liveColorSample?.hex == "#FF0000", "Sample is cached")
            assert(!c.updateLiveColorSample(at: point), "Same pixels need no redraw")
            image = liveImage(center: (0, 1, 0))
            assert(c.updateLiveColorSample(at: point), "Changed pixels need a redraw")
            c.windowListImage = { _ in nil }
            assert(c.updateLiveColorSample(at: point), "Losing the sample needs a redraw")
            assert(c.liveColorSample == nil, "Cache cleared")
            assert(!c.updateLiveColorSample(at: point), "Still nothing to show")

            // Timer refresh: only during a color picker session
            c.windowListImage = { _ in liveImage() }
            c.liveCurrentPoint = point
            c.refreshLiveColorPicker()
            assert(c.liveColorSample == nil, "No refresh outside a session")
            c.isSelecting = true
            c.activeMode = .area
            c.refreshLiveColorPicker()
            assert(c.liveColorSample == nil, "No refresh in area mode")
            c.activeMode = .colorPicker
            let view = makeView(mode: .colorPicker)
            view.externalUpdate(mousePoint: NSPoint(x: 100, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
            c.overlayPanels = [lightPanel(with: view)]
            c.refreshLiveColorPicker()
            assert(c.liveColorSample?.point == point, "Timer refresh samples the live point")
            assert(!view.liveSampleDirtyRects().isEmpty, "Overlay repaints the loupe")
            c.refreshLiveColorPicker()
            assert(c.liveColorSample?.point == point, "Unchanged pixels keep the cached sample")
        }
    }

    static func testFallbackSampling() {
        typealias C = RegionSelectionCoordinator
        withCoordinator { c, recorder in
            let screen = self.screen
            let point = CGPoint(x: screen.frame.minX + 10, y: 10)
            assert(c.sampleColorAtGlobalPoint(point) == nil, "Nothing captured, no color")

            c.windowListImage = { _ in liveImage() }
            assert(c.sampleColorAtGlobalPoint(point)?.hex == "#FF0000", "Live sample is preferred")

            c.windowListImage = { _ in nil }
            c.fullDisplayImage = { id in recorder.fullDisplayRequests.append(id); return solidImage(width: 4, height: 4, color: (0, 1, 0)) }
            assert(c.sampleColorAtGlobalPoint(point)?.hex == "#00FF00", "Full display capture is the last resort")
            let target = C.screen(containingCGPoint: point)
            assert(recorder.fullDisplayRequests.last == C.displayID(of: target), "Capture of the screen under the point")

            c.screenSnapshots[C.displayID(of: target)] = solidImage(width: 4, height: 4, color: (0, 0, 1))
            assert(c.sampleColorAtGlobalPoint(point)?.hex == "#0000FF", "Session snapshot beats a new capture")
        }

        let primary = NSRect(x: 0, y: 0, width: 100, height: 50)
        let p = C.displayPixel(for: CGPoint(x: 10.5, y: 20.25), screenFrame: primary, primaryHeight: 50, imageWidth: 200, imageHeight: 100)
        assert(p.x == 21 && p.y == 40, "Retina pixel under the point, got \(p)")
        let below = NSRect(x: 100, y: -50, width: 100, height: 50)
        let q = C.displayPixel(for: CGPoint(x: 150, y: 60), screenFrame: below, primaryHeight: 50, imageWidth: 200, imageHeight: 100)
        assert(q.x == 100 && q.y == 20, "Pixel on a display below the primary, got \(q)")
    }

    // MARK: - Overlay updates

    static func testOverlayMapping() {
        typealias C = RegionSelectionCoordinator
        let primary = NSRect(x: 0, y: 0, width: 1440, height: 900)
        assert(C.localPoint(CGPoint(x: 100, y: 100), screenFrame: primary, primaryHeight: 900) == NSPoint(x: 100, y: 800), "CG to view flip")
        let secondary = NSRect(x: 1440, y: -200, width: 1920, height: 1080)
        assert(C.localPoint(CGPoint(x: 1500, y: 50), screenFrame: secondary, primaryHeight: 900) == NSPoint(x: 60, y: 1050), "Secondary display offset")
        assert(C.localMousePoint(CGPoint(x: 100, y: 0), screenFrame: primary, primaryHeight: 900) == NSPoint(x: 100, y: 900), "Top row belongs to the display")
        assert(C.localMousePoint(CGPoint(x: 1500, y: 50), screenFrame: primary, primaryHeight: 900) == nil, "Points on other displays are nil")
        let rect = C.localRect(CGRect(x: 10, y: 20, width: 100, height: 50), screenFrame: primary, primaryHeight: 900)
        assert(rect == NSRect(x: 10, y: 830, width: 100, height: 50), "CG rect to view rect, got \(rect)")

        assert(C.shouldResample(previous: nil, point: CGPoint(x: 1, y: 1), elapsed: 1), "First sample is due")
        assert(!C.shouldResample(previous: CGPoint(x: 1.2, y: 1.7), point: CGPoint(x: 1.9, y: 1.1), elapsed: 1), "Same pixel is not resampled")
        assert(!C.shouldResample(previous: CGPoint(x: 1, y: 1), point: CGPoint(x: 5, y: 1), elapsed: 0), "Throttled to the sampling interval")
        assert(C.shouldResample(previous: CGPoint(x: 1, y: 1), point: CGPoint(x: 1, y: 5), elapsed: 1), "New pixel after the interval")
        assert(C.isSamePixel(CGPoint(x: 3.9, y: 4.1), CGPoint(x: 3.1, y: 4.8)) && !C.isSamePixel(.zero, CGPoint(x: 0, y: 1)), "Pixel identity floors")

        withCoordinator { c, _ in
            c.liveIsDragging = false
            c.liveStartPoint = .zero
            c.liveCurrentPoint = CGPoint(x: 5, y: 5)
            assert(c.liveSelection == nil, "No selection while hovering")
            c.liveIsDragging = true
            assert(c.liveSelection?.start == .zero && c.liveSelection?.current == CGPoint(x: 5, y: 5), "Drag selection")
            c.liveCurrentPoint = nil
            assert(c.liveSelection == nil, "A drag needs both points")
        }
    }

    static func testUpdateOverlays() {
        typealias C = RegionSelectionCoordinator
        withCoordinator { c, _ in
            let screen = self.screen
            let frame = screen.frame
            let primaryHeight = C.primaryScreenHeight(fallback: frame.height)
            c.sessionPrimaryHeight = primaryHeight
            let view = RegionSelectionView(frame: NSRect(origin: .zero, size: frame.size), screen: screen, mode: .area)
            c.overlayPanels = [lightPanel(with: makeView()), lightPanel(with: view)]
            c.overlayPanels.insert(lightPanel(with: NSView()), at: 0) // non-overlay content is skipped
            let window = CaptureService.WindowInfo(id: 3, bounds: CGRect(x: frame.minX, y: 0, width: 500, height: 400))
            c.sessionWindows = [window]
            c.sessionWindowsFetchedAt = ProcessInfo.processInfo.systemUptime + 1000
            c.isFullDisplayModifierHeld = false
            c.activeMode = .area

            // Dragging a region
            let start = CGPoint(x: frame.minX + 10, y: 10)
            let current = CGPoint(x: frame.minX + 60, y: 40)
            c.liveIsDragging = true
            c.liveStartPoint = start
            c.liveCurrentPoint = current
            c.updateOverlays(globalCGPoint: current)
            let local = { (p: CGPoint) in C.localPoint(p, screenFrame: frame, primaryHeight: primaryHeight) }
            assert(view.state.currentMousePoint == local(current), "Pointer mapped into the view")
            assert(view.state.isDragging && view.state.startPoint == local(start) && view.state.currentPoint == local(current), "Drag mapped into the view")
            assert(view.state.windowHighlight == nil, "A region drag highlights no window")
            assert(!c.isCursorHidden, "Cursor is never hidden outside a session")

            // Hovering over a window
            c.liveIsDragging = false
            let hover = CGPoint(x: frame.minX + 20, y: 20)
            c.updateOverlays(globalCGPoint: hover)
            assert(view.state.startPoint == nil && !view.state.isDragging, "Hover clears the drag")
            assert(view.state.windowHighlight == C.localRect(window.bounds, screenFrame: frame, primaryHeight: primaryHeight), "Hover highlights the window")

            // Color picker samples on mouse moves, throttled per pixel
            var captures = 0
            c.windowListImage = { _ in captures += 1; return liveImage() }
            c.activeMode = .colorPicker
            c.lastMouseColorSampleTime = 0
            c.updateOverlays(globalCGPoint: hover)
            assert(captures == 1 && c.liveColorSample?.point == hover, "Mouse move samples the color")
            c.updateOverlays(globalCGPoint: CGPoint(x: hover.x + 0.3, y: hover.y))
            assert(captures == 1, "Same pixel is not captured again")
        }
    }

    // MARK: - View

    static func testViewDirtyRects() {
        let view = makeView()
        assert(view.dirtyRects().isEmpty && view.activePoint == nil, "Nothing drawn without a pointer")
        view.externalUpdate(mousePoint: NSPoint(x: 200, y: 150), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        let reach = RegionSelectionView.dirtyReach(for: .area)
        assert(view.dirtyRects() == [NSRect(x: 200 - reach.width, y: 150 - reach.height, width: reach.width * 2, height: reach.height * 2)], "Area repaints around the pointer")
        assert(view.liveSampleDirtyRects().isEmpty, "Only the color picker repaints for live samples")
        view.refreshLiveSample()

        let before = view.state
        view.externalUpdate(mousePoint: NSPoint(x: 200, y: 150), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        assert(view.state == before, "Unchanged updates are ignored")

        view.externalUpdate(
            mousePoint: NSPoint(x: 200, y: 150), isDragging: true,
            selectionStart: NSPoint(x: 100, y: 100), selectionCurrent: NSPoint(x: 200, y: 150),
            windowHighlight: NSRect(x: -50, y: -50, width: 100, height: 100)
        )
        assert(view.activePoint == NSPoint(x: 200, y: 150), "Drag current point is the active point")
        assert(view.dragSelection?.start == NSPoint(x: 100, y: 100), "Drag selection")
        let rects = view.dirtyRects()
        assert(rects.count == 3, "Pointer, marquee and window highlight, got \(rects)")
        assert(rects[1] == NSRect(x: 94, y: 94, width: 112, height: 62), "Marquee grows by 6pt, got \(rects[1])")
        assert(rects[2] == NSRect(x: 0, y: 0, width: 54, height: 54), "Highlight clipped to the view, got \(rects[2])")

        view.externalUpdate(mousePoint: nil, isDragging: false, selectionStart: nil, selectionCurrent: nil,
                            windowHighlight: NSRect(x: 1000, y: 1000, width: 10, height: 10))
        assert(view.dirtyRects().isEmpty, "Off-view highlights repaint nothing")
        assert(view.dragSelection == nil, "No drag")

        let ruler = makeView(mode: .ruler)
        ruler.externalUpdate(mousePoint: NSPoint(x: 10.4, y: 20.6), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        let rulerRects = ruler.dirtyRects()
        assert(rulerRects.count == 3, "Ruler adds full-screen guidelines")
        assert(rulerRects[1] == NSRect(x: 0, y: 19, width: 400, height: 4) && rulerRects[2] == NSRect(x: 8, y: 0, width: 4, height: 300), "Guidelines span the view")

        let picker = makeView(mode: .colorPicker)
        assert(picker.liveSampleDirtyRects().isEmpty, "No pointer, nothing to refresh")
        picker.externalUpdate(mousePoint: NSPoint(x: 500, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        assert(picker.liveSampleDirtyRects().isEmpty, "Pointer off this screen")
        picker.externalUpdate(mousePoint: NSPoint(x: 100, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        assert(picker.liveSampleDirtyRects() == picker.dirtyRects() && !picker.dirtyRects().isEmpty, "Loupe repaints for live samples")
        picker.refreshLiveSample()

        picker.reset()
        assert(picker.state == RegionSelectionView.OverlayState() && picker.screenImage == nil, "Reset clears the state")
    }

    static func testBadgePlacement() {
        typealias V = RegionSelectionView
        // X: preferred fits, crosses the right margin, crosses the left margin, clamped
        assert(V.badgeOriginX(preferred: 50, left: 10, right: 60, width: 20, limit: 200, margin: 8) == 50, "Preferred x fits")
        assert(V.badgeOriginX(preferred: 190, left: 150, right: 190, width: 20, limit: 200, margin: 8) == 150, "Flips left near the right edge")
        assert(V.badgeOriginX(preferred: 2, left: 2, right: 30, width: 20, limit: 200, margin: 8) == 30, "Flips right near the left edge")
        assert(V.badgeOriginX(preferred: 190, left: 185, right: 190, width: 20, limit: 200, margin: 8) == 172, "Clamped inside the margin")
        // Y: preferred fits, crosses the bottom margin, crosses the top margin, clamped
        assert(V.badgeOriginY(preferred: 50, above: 70, below: 50, height: 16, limit: 200, margin: 8) == 50, "Preferred y fits")
        assert(V.badgeOriginY(preferred: 2, above: 20, below: 2, height: 16, limit: 200, margin: 8) == 20, "Moves above near the bottom")
        assert(V.badgeOriginY(preferred: 190, above: 190, below: 150, height: 16, limit: 200, margin: 8) == 150, "Moves below near the top")
        assert(V.badgeOriginY(preferred: 0.4, above: 3.6, below: 0.4, height: 16, limit: 200, margin: 8) == 8, "Clamped and rounded")
        assert(V.badgeAlignment(originX: 10, cursorX: 5) == .left && V.badgeAlignment(originX: 1, cursorX: 5) == .right, "Alignment follows the side")

        let view = makeView()
        let scale = screen.backingScaleFactor
        let texts = view.coordinateBadgeTexts(at: NSPoint(x: 10.4, y: 290))
        assert(texts.top == "\(Int(round(10.4 * scale)))" && texts.bottom == "\(Int(round(10 * scale)))", "Pixel coordinates from the top-left")
        let clamped = view.coordinateBadgeTexts(at: NSPoint(x: -5, y: 400))
        assert(clamped.top == "0" && clamped.bottom == "0", "Coordinates clamp to the display")

        let size = NSSize(width: 20, height: 16)
        assert(view.coordinateBadgeOrigin(at: NSPoint(x: 100, y: 100), textSize: size) == NSPoint(x: 108, y: 83), "Below-right of the cursor")
        assert(view.coordinateBadgeOrigin(at: NSPoint(x: 390, y: 5), textSize: size) == NSPoint(x: 362, y: 8), "Flipped and clamped in the corner")

        let dims = view.selectionDimensionTexts(start: NSPoint(x: 10, y: 10), current: NSPoint(x: 60, y: 40))
        assert(dims.top == "\(Int(round(50 * scale)))" && dims.bottom == "\(Int(round(30 * scale)))", "Selection size in pixels")
        let s = NSPoint(x: 200, y: 150)
        assert(view.selectionDimensionsBadgeOrigin(start: s, current: NSPoint(x: 250, y: 200), textSize: size) == NSPoint(x: 258, y: 199), "Up-right drag")
        assert(view.selectionDimensionsBadgeOrigin(start: s, current: NSPoint(x: 150, y: 100), textSize: size) == NSPoint(x: 122, y: 83), "Down-left drag")
        assert(view.selectionDimensionsBadgeOrigin(start: s, current: NSPoint(x: 395, y: 298), textSize: size) == NSPoint(x: 367, y: 276), "Flipped at the top-right corner")
        assert(view.selectionDimensionsBadgeOrigin(start: s, current: NSPoint(x: 3, y: 3), textSize: size) == NSPoint(x: 11, y: 8), "Flipped at the bottom-left corner")

        let pill = NSSize(width: 100, height: 20)
        assert(view.pillBadgeRect(at: NSPoint(x: 100, y: 100), size: pill) == CGRect(x: 112, y: 68, width: 100, height: 20), "Pill below-right")
        assert(view.pillBadgeRect(at: NSPoint(x: 350, y: 10), size: pill) == CGRect(x: 238, y: 22, width: 100, height: 20), "Pill flipped near the bottom-right")
    }

    static func testLoupe() {
        typealias V = RegionSelectionView
        assert(V.loupeOrigin(point: 100, extent: 50, limit: 400) == 122, "Loupe sits past the pointer")
        assert(V.loupeOrigin(point: 380, extent: 50, limit: 400) == 308, "Loupe flips before the pointer near the edge")
        assert(V.loupeOrigin(point: 30, extent: 50, limit: 60) == 12, "Loupe clamps to the margin")
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let layout = V.loupeLayout(at: NSPoint(x: 100, y: 100), in: bounds)
        assert(layout.badge == CGRect(x: 122, y: 122, width: 176, height: 46), "Badge below the loupe, got \(layout.badge)")
        assert(layout.loupe == CGRect(x: 122 + 20.5, y: 122 + 54, width: 135, height: 135), "Loupe centred over the badge, got \(layout.loupe)")
        let flipped = V.loupeLayout(at: NSPoint(x: 950, y: 750), in: bounds)
        assert(flipped.badge.maxX < 950 && flipped.loupe.maxY < 750, "Flipped below-left near the top-right corner")

        assert(V.palette(isOCR: true).tag == "OCR" && V.palette(isOCR: false).tag == nil, "OCR badges are tagged")
        assert(V.palette(isOCR: true).ringColor != nil && V.palette(isOCR: false).ringColor == nil, "OCR rings are violet")
        assert(V.rgbText((r: 1, g: 2, b: 3)) == "rgb(1, 2, 3)", "rgb text")

        withCoordinator { c, _ in
            let none = makeView(mode: .colorPicker)
            assert(none.pickerReadout(at: NSPoint(x: 10, y: 10)).hex == "#000000", "No sample reads black")

            let snapshot = solidImage(width: 400, height: 300, color: (0, 0, 1), dot: (10, 290, (1, 0, 0)))
            let view = makeView(mode: .colorPicker, image: snapshot)
            let readout = view.pickerReadout(at: NSPoint(x: 10.5, y: 9.5))
            assert(readout.hex == "#FF0000" && readout.rgbText == "rgb(255, 0, 0)", "Snapshot pixel under the pointer, got \(readout.hex)")
            assert(readout.patch?.width == 9 && c.currentColorPickerValue == "#FF0000", "Snapshot patch and current value")

            c.liveColorSample = sample(hex: "#123456")
            let live = view.pickerReadout(at: NSPoint(x: 10.5, y: 9.5))
            assert(live.hex == "#123456" && c.currentColorPickerValue == "#123456", "Live sample wins over the snapshot")
        }
    }

    static func testRendering() {
        let view = makeView()
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = nil
        view.draw(view.bounds) // no context: nothing to draw into
        NSGraphicsContext.current = previous

        // Area: window highlight, marquee with dimensions, then hover with coordinates
        view.externalUpdate(mousePoint: nil, isDragging: false, selectionStart: nil, selectionCurrent: nil,
                            windowHighlight: NSRect(x: 20, y: 20, width: 100, height: 100))
        let area = render(view)
        let areaPixel = area.pixel(70, 70)
        assert(areaPixel.a > 0 && areaPixel.b > areaPixel.r, "Area highlight is blue, got \(areaPixel)")
        view.configure(screen: screen, mode: .ocr, screenImage: nil)
        let ocr = render(view)
        let ocrPixel = ocr.pixel(70, 70)
        assert(ocrPixel.a > 0 && ocrPixel.r > ocrPixel.g, "OCR highlight is violet, got \(ocrPixel)")

        for mode in [CaptureOverlayMode.area, .ocr] {
            view.configure(screen: screen, mode: mode, screenImage: nil)
            view.externalUpdate(mousePoint: NSPoint(x: 300, y: 200), isDragging: true,
                                selectionStart: NSPoint(x: 200, y: 100), selectionCurrent: NSPoint(x: 300, y: 200))
            let drag = render(view)
            assert(drag.ink(in: CGRect(x: 240, y: 140, width: 20, height: 20)) > 0, "\(mode) marquee is filled")
            view.externalUpdate(mousePoint: NSPoint(x: 300, y: 200), isDragging: true,
                                selectionStart: NSPoint(x: 300, y: 100), selectionCurrent: NSPoint(x: 300, y: 200))
            assert(render(view).ink(in: CGRect(x: 240, y: 140, width: 20, height: 20)) == 0, "\(mode) zero-width drag draws no marquee")
            view.externalUpdate(mousePoint: NSPoint(x: 100, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
            let hover = render(view)
            assert(hover.ink(in: CGRect(x: 96, y: 96, width: 8, height: 8)) > 0, "\(mode) crosshair drawn")
            assert(hover.ink(in: CGRect(x: 106, y: 80, width: 30, height: 18)) > 0, "\(mode) coordinate badge drawn")
            view.externalUpdate(mousePoint: NSPoint(x: 900, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
            assert(render(view).totalInk == 0, "\(mode) pointer off this screen draws nothing")
        }

        // Ruler: hover position, drag measurement, zero-height drag
        let ruler = makeView(mode: .ruler)
        assert(render(ruler).totalInk == 0, "Ruler without a pointer draws nothing")
        ruler.externalUpdate(mousePoint: NSPoint(x: 100, y: 100), isDragging: false, selectionStart: nil, selectionCurrent: nil)
        let rulerHover = render(ruler)
        assert(rulerHover.ink(in: CGRect(x: 0, y: 99, width: 50, height: 3)) > 0, "Horizontal guideline drawn")
        assert(rulerHover.ink(in: CGRect(x: 112, y: 60, width: 60, height: 25)) > 0, "Position pill drawn")
        ruler.externalUpdate(mousePoint: NSPoint(x: 200, y: 200), isDragging: true,
                             selectionStart: NSPoint(x: 100, y: 100), selectionCurrent: NSPoint(x: 200, y: 200))
        assert(render(ruler).ink(in: CGRect(x: 120, y: 160, width: 10, height: 10)) > 0, "Measurement box filled")
        ruler.externalUpdate(mousePoint: NSPoint(x: 200, y: 100), isDragging: true,
                             selectionStart: NSPoint(x: 100, y: 100), selectionCurrent: NSPoint(x: 200, y: 100))
        assert(render(ruler).ink(in: CGRect(x: 140, y: 140, width: 10, height: 10)) == 0, "Zero-height drag draws only guidelines")

        // Color picker: snapshot readout, live sample with patch, nothing (black)
        withCoordinator { c, _ in
            let snapshot = solidImage(width: 400, height: 300, color: (0, 1, 0))
            let picker = makeView(mode: .colorPicker, image: snapshot)
            assert(render(picker).totalInk == 0, "Picker without a pointer draws nothing")
            picker.externalUpdate(mousePoint: NSPoint(x: 100, y: 50), isDragging: false, selectionStart: nil, selectionCurrent: nil)
            let layout = RegionSelectionView.loupeLayout(at: NSPoint(x: 100, y: 50), in: picker.bounds)
            let green = render(picker).pixel(Int(layout.loupe.midX) - 3, Int(layout.loupe.midY) - 20)
            assert(green.g > 200 && green.r < 60, "Loupe magnifies the snapshot, got \(green)")

            c.liveColorSample = sample(hex: "#FF0000", patch: solidImage(width: 9, height: 9, color: (1, 0, 0)))
            let red = render(picker).pixel(Int(layout.loupe.midX) - 3, Int(layout.loupe.midY) - 20)
            assert(red.r > 200 && red.g < 60, "Loupe shows the live patch, got \(red)")

            c.liveColorSample = nil
            picker.configure(screen: screen, mode: .colorPicker, screenImage: nil)
            let black = render(picker).pixel(Int(layout.loupe.midX) - 3, Int(layout.loupe.midY) - 20)
            assert(black.a > 200 && black.r < 40 && black.g < 40, "No sample fills the loupe black, got \(black)")
        }
    }

    // MARK: - Tap events

    private static func mouseEvent(_ type: CGEventType, at point: CGPoint, flags: CGEventFlags = []) -> CGEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)!
        event.flags = flags
        return event
    }

    private static func keyEvent(_ keyCode: CGKeyCode) -> CGEvent {
        CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
    }

    static func testTapDispatch() {
        typealias C = RegionSelectionCoordinator
        assert(C.isTapDisabledEvent(.tapDisabledByTimeout) && C.isTapDisabledEvent(.tapDisabledByUserInput), "Tap disable events")
        assert(!C.isTapDisabledEvent(.mouseMoved), "Mouse moves are not tap disable events")

        withCoordinator { c, _ in
            let screen = self.screen
            let point = CGPoint(x: screen.frame.minX + 40, y: 30)
            let view = RegionSelectionView(frame: NSRect(origin: .zero, size: screen.frame.size), screen: screen, mode: .area)
            c.overlayPanels = [lightPanel(with: view)]
            c.sessionPrimaryHeight = C.primaryScreenHeight(fallback: screen.frame.height)
            c.sessionWindowsFetchedAt = ProcessInfo.processInfo.systemUptime + 1000
            c.activeMode = .area

            assert(!c.handleTapEvent(type: .tapDisabledByTimeout, event: mouseEvent(.mouseMoved, at: point)), "Tap re-enable passes through")
            assert(!c.handleTapEvent(type: .mouseMoved, event: mouseEvent(.mouseMoved, at: point)), "Idle coordinator passes events")
            assert(c.liveCurrentPoint == nil, "Idle coordinator does not track the pointer")

            c.isSelecting = true
            let local = C.localPoint(point, screenFrame: screen.frame, primaryHeight: c.sessionPrimaryHeight)
            assert(c.handleTapEvent(type: .mouseMoved, event: mouseEvent(.mouseMoved, at: point)), "Mouse moves are consumed")
            assert(c.liveCurrentPoint == point && view.state.currentMousePoint == local, "Mouse move updates the pointer and overlay")
            assert(c.isCursorHidden, "Mouse move during a session hides the cursor")
            let dragged = CGPoint(x: point.x + 5, y: point.y + 5)
            assert(c.handleTapEvent(type: .leftMouseDragged, event: mouseEvent(.leftMouseDragged, at: dragged)), "Drags are consumed")
            assert(c.liveCurrentPoint == dragged, "Drag updates the pointer")

            // Modifier changes are tracked and never swallowed
            c.liveCurrentPoint = point
            assert(!c.handleTapEvent(type: .flagsChanged, event: mouseEvent(.mouseMoved, at: point, flags: .maskAlternate)), "Flags pass through")
            assert(c.isFullDisplayModifierHeld, "Holding the modifier is tracked")
            assert(!c.handleFlagsChanged(.maskAlternate) && c.isFullDisplayModifierHeld, "Unchanged modifier is a no-op")
            c.liveCurrentPoint = nil
            assert(!c.handleFlagsChanged([]) && !c.isFullDisplayModifierHeld, "Releasing without a pointer is tracked")

            for type: CGEventType in [.scrollWheel, .rightMouseUp, .otherMouseDown] {
                assert(c.handleTapEvent(type: type, event: mouseEvent(.mouseMoved, at: point)), "Event \(type.rawValue) is swallowed")
            }
            assert(!c.handleTapEvent(type: .rightMouseDragged, event: mouseEvent(.mouseMoved, at: point)), "Unhandled types pass through")
            assert(!c.handleTapEvent(type: .keyDown, event: keyEvent(0)), "Unhandled keys pass through")
            assert(c.isSelecting, "None of these ends the session")
            assert(c.handleTapEvent(type: .keyDown, event: keyEvent(53)), "Escape is consumed")
            assert(!c.isSelecting, "Escape ends the session")

            c.isSelecting = true
            assert(c.handleTapEvent(type: .rightMouseDown, event: mouseEvent(.rightMouseDown, at: point)), "Right click is consumed")
            assert(!c.isSelecting && !c.isCursorHidden, "Right click cancels and restores the cursor")
        }
    }

    static func testTapGestures() {
        typealias C = RegionSelectionCoordinator
        withCoordinator { c, recorder in
            let screen = self.screen
            let start = CGPoint(x: screen.frame.minX + 10, y: 10)
            let end = CGPoint(x: screen.frame.minX + 110, y: 60)
            c.sessionWindowsFetchedAt = ProcessInfo.processInfo.systemUptime + 1000
            c.isSelecting = true
            c.activeMode = .ruler

            // Release without a press does nothing
            assert(c.handleTapEvent(type: .leftMouseUp, event: mouseEvent(.leftMouseUp, at: end)), "Stray release is consumed")
            assert(c.isSelecting && recorder.pasteboard.isEmpty, "Stray release keeps the session")
            assert(c.endLiveDrag() == nil, "No drag in progress")

            assert(c.handleTapEvent(type: .leftMouseDown, event: mouseEvent(.leftMouseDown, at: start, flags: .maskAlternate)), "Press is consumed")
            assert(c.liveIsDragging && c.liveStartPoint == start && c.liveCurrentPoint == start, "Press starts a drag")
            assert(c.isFullDisplayModifierHeld, "Press reads the full-display modifier")
            assert(c.handleTapEvent(type: .leftMouseUp, event: mouseEvent(.leftMouseUp, at: end)), "Release is consumed")
            let measurement = C.rulerClipboardText(startCG: start, endCG: end)
            assert(recorder.pasteboard == [measurement], "Ruler copies the measurement, got \(recorder.pasteboard)")
            assert(recorder.notifications == ["Ruler copied: \(measurement)"], "Ruler shows a HUD, got \(recorder.notifications)")
            assert(!c.isSelecting && !c.liveIsDragging && c.liveStartPoint == nil && c.liveCurrentPoint == nil, "Ruler ends the session")

            // Color picker: press and release both copy the color
            for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
                c.isSelecting = true
                c.activeMode = .colorPicker
                c.currentColorPickerValue = "#0A0B0C"
                c.liveCurrentPoint = start
                recorder.pasteboard = []
                assert(c.handleTapEvent(type: type, event: mouseEvent(type, at: start)), "Picker click \(type.rawValue) is consumed")
                assert(recorder.pasteboard == ["#0A0B0C"], "Picker click copies the color, got \(recorder.pasteboard)")
                assert(!c.isSelecting && !c.liveIsDragging, "Picker click ends the session without a drag")
            }

            // Area: a click on a window captures that window
            let window = CaptureService.WindowInfo(id: 21, bounds: CGRect(x: start.x - 5, y: start.y - 5, width: 50, height: 50))
            c.onScreenWindows = { recorder.windowListQueries += 1; return [window] }
            c.isSelecting = true
            c.activeMode = .area
            var delivered = 0
            c.completionHandler = { _ in delivered += 1 }
            _ = c.handleTapEvent(type: .leftMouseDown, event: mouseEvent(.leftMouseDown, at: start))
            assert(!c.isFullDisplayModifierHeld, "Press without the modifier")
            _ = c.handleTapEvent(type: .leftMouseUp, event: mouseEvent(.leftMouseUp, at: start))
            assert(recorder.windowCaptures.map { $0.id } == [21], "A click captures the window under the pointer")
            assert(delivered == 1 && !c.isSelecting, "Window capture finishes the session")
        }
    }

    static func testWindowClickDecision() {
        typealias C = RegionSelectionCoordinator
        let a = CGPoint(x: 10, y: 10)
        let near = CGPoint(x: 12, y: 300)
        let far = CGPoint(x: 100, y: 100)
        assert(C.isWindowClick(supportsWindowClick: true, a, near, modifierHeld: false), "Thin drag is a click")
        assert(!C.isWindowClick(supportsWindowClick: false, a, a, modifierHeld: false), "Unsupported mode")
        assert(!C.isWindowClick(supportsWindowClick: true, a, far, modifierHeld: false), "Region drag")
        assert(!C.isWindowClick(supportsWindowClick: true, a, a, modifierHeld: true), "Full-display modifier")

        withCoordinator { c, recorder in
            let window = CaptureService.WindowInfo(id: 4, bounds: CGRect(x: 0, y: 0, width: 50, height: 50))
            c.onScreenWindows = { recorder.windowListQueries += 1; return [window] }
            c.activeMode = .area
            assert(c.clickedWindow(start: a, end: a, flags: []) == window, "Click finds the window")
            assert(c.clickedWindow(start: CGPoint(x: 80, y: 80), end: CGPoint(x: 80, y: 80), flags: []) == nil, "No window under the click")
            assert(c.clickedWindow(start: a, end: a, flags: .maskAlternate) == nil, "Modifier captures the display")
            assert(c.clickedWindow(start: a, end: far, flags: []) == nil, "A drag selects a region")
            c.activeMode = .ocr
            assert(c.clickedWindow(start: a, end: a, flags: []) == window, "OCR clicks windows too")
            c.activeMode = .ruler
            assert(c.clickedWindow(start: a, end: a, flags: []) == nil, "Ruler never clicks windows")
            assert(recorder.windowListQueries == 3, "The window list is read only for window clicks")
        }
    }

    // MARK: - Live capture

    static func testLiveCaptureGeometry() {
        typealias C = RegionSelectionCoordinator
        let frame = NSRect(x: 1440, y: -200, width: 1920, height: 1080)
        let full = NSRect(origin: .zero, size: frame.size)
        let selection = NSRect(x: 10, y: 20, width: 100, height: 50)
        assert(C.isRegionRect(selection) && !C.isRegionRect(NSRect(x: 0, y: 0, width: 5, height: 50)), "Region size threshold")
        assert(!C.isRegionRect(NSRect(x: 0, y: 0, width: 50, height: 5)), "Both dimensions count")

        assert(C.clickedWindowRect(nil, screenFrame: frame, primaryHeight: 900) == nil, "No window")
        // CG window at x 1500, y 300 (top), 400x200: AppKit y = 900 - 500 = 400, local y = 400 + 200 = 600
        let bounds = CGRect(x: 1500, y: 300, width: 400, height: 200)
        assert(C.clickedWindowRect(bounds, screenFrame: frame, primaryHeight: 900) == NSRect(x: 60, y: 600, width: 400, height: 200), "Window mapped to view space")
        let overhanging = CGRect(x: 1400, y: 300, width: 44, height: 200)
        assert(C.clickedWindowRect(overhanging, screenFrame: frame, primaryHeight: 900) == nil, "Window clipped to a sliver is ignored")

        assert(C.regionRect(selection: selection, clickedWindowBounds: bounds, screenFrame: frame, primaryHeight: 900).origin == NSPoint(x: 60, y: 600), "Window wins")
        assert(C.regionRect(selection: selection, clickedWindowBounds: nil, screenFrame: frame, primaryHeight: 900) == selection, "Selection")
        assert(C.regionRect(selection: .zero, clickedWindowBounds: overhanging, screenFrame: frame, primaryHeight: 900) == full, "Click selects the display")

        assert(C.midpoint(CGPoint(x: 0, y: 10), CGPoint(x: 20, y: 30)) == CGPoint(x: 10, y: 20), "Midpoint")
        assert(C.captureScreen(containingCGPoint: CGPoint(x: -100_000, y: 0)).frame == C.fallbackScreen()?.frame, "Off-screen falls back")

        let screen = self.screen
        let target = C.liveCaptureTarget(startCG: CGPoint(x: screen.frame.minX + 110, y: 60), endCG: CGPoint(x: screen.frame.minX + 10, y: 10),
                                         screen: screen, primaryHeight: 1000)
        assert(target.selection == NSRect(x: 10, y: 940 - screen.frame.minY, width: 100, height: 50), "Selection in view space, got \(target.selection)")
        assert(target.isRegion && target.displayID == C.displayID(of: screen) && target.screenFrame == screen.frame, "Target screen")

        assert(C.usesCountdown(delay: 2, mode: .area), "Area delay counts down")
        assert(!C.usesCountdown(delay: 0, mode: .area) && !C.usesCountdown(delay: 2, mode: .ocr), "No countdown")

        let isOCR = C.regionRecordMode(isOCR: true, target)
        assert(isOCR == .ocr(rect: target.selection, screenFrame: screen.frame, displayID: target.displayID), "OCR region record")
        assert(C.fullDisplayRecordMode(isOCR: false, target) == .fullscreen, "Full display record")
        assert(C.fullDisplayRecordMode(isOCR: true, target) == .ocr(rect: NSRect(origin: .zero, size: screen.frame.size),
                                                                     screenFrame: screen.frame, displayID: target.displayID), "OCR full display record")
    }

    /// Start and end of a 100x50 pt drag on the first screen, and the target it captures
    private static func liveDrag() -> (start: CGPoint, end: CGPoint, target: RegionSelectionCoordinator.LiveCaptureTarget) {
        typealias C = RegionSelectionCoordinator
        let frame = screen.frame
        let start = CGPoint(x: frame.minX + 10, y: 10)
        let end = CGPoint(x: frame.minX + 110, y: 60)
        let target = C.liveCaptureTarget(startCG: start, endCG: end,
                                         screen: C.captureScreen(containingCGPoint: C.midpoint(start, end)),
                                         primaryHeight: C.primaryScreenHeight(fallback: 0))
        return (start, end, target)
    }

    static func testLiveCaptureRegionHandler() {
        withCoordinator { c, recorder in
            let drag = liveDrag()
            let target = drag.target
            var infos: [SelectedRegionInfo?] = []
            let panel = lightPanel(with: makeView())
            c.overlayPanels = [panel]
            c.isSelecting = true
            c.regionCompletionHandler = { infos.append($0) }
            c.performLiveCapture(startCG: drag.start, endCG: drag.end)
            assert(infos.count == 1 && infos[0]?.rect == target.selection, "Drag delivers the selection, got \(String(describing: infos.first))")
            assert(infos[0]?.displayID == target.displayID && infos[0]?.screen.frame == target.screenFrame, "Selection names the display")
            assert(!c.isSelecting && c.regionCompletionHandler == nil, "Session finished, handler consumed")
            assert(recorder.regionCaptures.isEmpty && recorder.lastCaptures.isEmpty, "Region selection captures nothing")
            assert(!panel.isVisible, "Overlays are hidden")

            // Click on a window: the window bounds
            let window = CaptureService.WindowInfo(id: 9, bounds: CGRect(x: drag.start.x, y: 100, width: 300, height: 200))
            c.isSelecting = true
            c.regionCompletionHandler = { infos.append($0) }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start, clickedWindow: window)
            let expected = RegionSelectionCoordinator.clickedWindowRect(window.bounds, screenFrame: target.screenFrame, primaryHeight: target.primaryHeight)
            assert(infos.count == 2 && infos[1]?.rect == expected && expected != nil, "Click selects the window")

            // Click on nothing: the whole display
            c.isSelecting = true
            c.regionCompletionHandler = { infos.append($0) }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            assert(infos.count == 3 && infos[2]?.rect == NSRect(origin: .zero, size: target.screenFrame.size), "Click selects the display")
        }
    }

    static func testLiveCaptureKinds() {
        withCoordinator { c, recorder in
            let drag = liveDrag()
            let target = drag.target
            let image = solidImage(width: 2, height: 2, color: (1, 1, 1))
            var delivered: [CGImage?] = []
            func begin(_ mode: CaptureOverlayMode) {
                c.isSelecting = true
                c.activeMode = mode
                c.completionHandler = { delivered.append($0) }
            }
            let window = CaptureService.WindowInfo(id: 7, bounds: CGRect(x: drag.start.x, y: 0, width: 300, height: 200))

            // Region with cursor: the window click is ignored for a real drag
            begin(.area)
            c.includeCursor = { true }
            c.captureRegionImage = { id, rect, size in recorder.regionCaptures.append((id, rect, size)); return image }
            c.performLiveCapture(startCG: drag.start, endCG: drag.end, clickedWindow: window)
            assert(recorder.regionCaptures.count == 1, "Region captured once")
            if let request = recorder.regionCaptures.first {
                assert(request.0 == target.displayID && request.1 == target.selection && request.2 == target.screenFrame.size, "Region request")
            }
            assert(recorder.composites == [target.selection], "Cursor composited onto the crop")
            assert(delivered.count == 1 && delivered[0] === image && !c.isSelecting, "Region image delivered")
            assert(recorder.lastCaptures.map { $0.mode } == [.region(rect: target.selection, screenFrame: target.screenFrame, displayID: target.displayID)], "Region recorded")
            assert(recorder.windowCaptures.isEmpty, "No window capture for a drag")

            // OCR region that fails: no cursor, nil delivered
            begin(.ocr)
            c.includeCursor = { false }
            c.captureRegionImage = { _, _, _ in nil }
            c.performLiveCapture(startCG: drag.start, endCG: drag.end)
            assert(delivered.count == 2 && delivered[1] == nil, "Failed region delivers nil")
            assert(recorder.lastCaptures.last?.mode == .ocr(rect: target.selection, screenFrame: target.screenFrame, displayID: target.displayID), "OCR region recorded")
            assert(recorder.composites.count == 1, "No cursor without the setting")

            // Window clicks: area includes the cursor setting, OCR never does
            begin(.area)
            c.includeCursor = { true }
            c.captureWindowImageWithCursor = { id, cursor in recorder.windowCaptures.append((id, cursor)); return image }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start, clickedWindow: window)
            assert(recorder.windowCaptures.count == 1 && recorder.windowCaptures[0].id == 7 && recorder.windowCaptures[0].includeCursor == true, "Area window capture")
            assert(delivered.count == 3 && delivered[2] === image, "Window image delivered")
            assert(recorder.lastCaptures.last?.mode == .window(windowID: 7, screenFrame: target.screenFrame, isOCR: false), "Window recorded")
            begin(.ocr)
            c.performLiveCapture(startCG: drag.start, endCG: drag.start, clickedWindow: window)
            assert(recorder.windowCaptures.count == 2 && recorder.windowCaptures[1].includeCursor == nil, "OCR window capture has no cursor")
            assert(delivered.count == 4 && delivered[3] == nil, "Failed window capture delivers nil")
            assert(recorder.lastCaptures.last?.mode == .window(windowID: 7, screenFrame: target.screenFrame, isOCR: true), "OCR window recorded")

            // Click on nothing: the full display
            begin(.area)
            c.fullDisplayImage = { id in recorder.fullDisplayRequests.append(id); return image }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            assert(recorder.fullDisplayRequests == [target.displayID], "Full display captured")
            assert(recorder.composites.count == 2 && recorder.composites[1] == nil, "Cursor composited onto the whole display")
            assert(delivered.count == 5 && delivered[4] === image, "Display image delivered")
            assert(recorder.lastCaptures.last?.mode == .fullscreen, "Fullscreen recorded")
            begin(.ocr)
            c.fullDisplayImage = { _ in nil }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            assert(delivered.count == 6 && delivered[5] == nil && recorder.composites.count == 2, "Failed display capture delivers nil")
            assert(recorder.lastCaptures.last?.mode == C.fullDisplayRecordMode(isOCR: true, target), "OCR display recorded")
        }
    }

    private typealias C = RegionSelectionCoordinator

    static func testLiveCaptureCountdown() {
        withCoordinator { c, recorder in
            let drag = liveDrag()
            let image = solidImage(width: 2, height: 2, color: (0, 0, 0))
            c.fullDisplayImage = { _ in image }
            var delivered: [CGImage?] = []
            c.isSelecting = true
            c.activeMode = .area
            c.activeDelaySeconds = 3
            c.completionHandler = { delivered.append($0) }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            assert(recorder.countdowns.map { $0.seconds } == [3], "Countdown started with the delay")
            assert(c.isSelecting && recorder.lastCaptures.isEmpty && delivered.isEmpty, "Capture waits for the countdown")
            recorder.countdowns[0].onComplete()
            assert(delivered.count == 1 && delivered[0] === image && !c.isSelecting, "Capture runs when the countdown ends")
            assert(c.activeDelaySeconds == 0, "Delay reset")

            c.isSelecting = true
            c.activeDelaySeconds = 2
            c.completionHandler = { delivered.append($0) }
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            recorder.countdowns[1].onCancel()
            assert(!c.isSelecting && delivered.count == 2 && delivered[1] == nil, "Cancelled countdown captures nothing")
            assert(recorder.lastCaptures.count == 1, "Nothing recorded on cancel")

            c.isSelecting = true
            c.activeMode = .ocr
            c.activeDelaySeconds = 2
            c.performLiveCapture(startCG: drag.start, endCG: drag.start)
            assert(recorder.countdowns.count == 2 && recorder.lastCaptures.count == 2, "OCR captures immediately")
        }
    }

    // MARK: - Pixel helpers

    static func testPixelHelpers() {
        let image = solidImage(width: 3, height: 3, color: (0, 0, 1))
        assert(C.visiblePart(of: image, cropRect: CGRect(x: 50, y: 50, width: 9, height: 9), imageBounds: CGRect(x: 0, y: 0, width: 3, height: 3)) == nil, "Disjoint crop")
        let part = C.visiblePart(of: image, cropRect: CGRect(x: -4, y: -4, width: 9, height: 9), imageBounds: CGRect(x: 0, y: 0, width: 3, height: 3))
        assert(part?.rect == CGRect(x: 0, y: 0, width: 3, height: 3) && part?.image.width == 3, "Visible part of an edge crop")

        let pdfData = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 4, height: 4)
        if let consumer = CGDataConsumer(data: pdfData as CFMutableData), let pdf = CGContext(consumer: consumer, mediaBox: &box, nil) {
            assert(C.snapshot(of: pdf) == nil, "Contexts without a bitmap have no snapshot")
        }
        if let ctx = C.rgbaContext(width: 2, height: 1) {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
            let snap = C.snapshot(of: ctx)
            assert(snap?.bytes == [255, 0, 0, 255, 255, 0, 0, 255] && snap?.image.width == 2, "Bitmap snapshot bytes")
        }

        assert(C.pixelRGB(of: image).map { [$0.r, $0.g, $0.b] } == [0, 0, 255], "Pixel RGB of a blue image")
    }

    static func testViewContainsPoint() {
        let view = makeView(width: 100, height: 50)
        assert(view.containsPoint(NSPoint(x: 0, y: 50)), "Top-left corner (CG row 0) is inside")
        assert(!view.containsPoint(NSPoint(x: 100, y: 25)), "Right column belongs to the neighbour")
        assert(!view.containsPoint(NSPoint(x: -1, y: 25)), "Left of the view")
        assert(!view.containsPoint(NSPoint(x: 50, y: 0)), "Bottom row belongs to the neighbour")
        assert(!view.containsPoint(NSPoint(x: 50, y: 51)), "Above the view")
        assert(!makeView(width: 0, height: 0).containsPoint(.zero), "Empty view contains nothing")
    }
}
