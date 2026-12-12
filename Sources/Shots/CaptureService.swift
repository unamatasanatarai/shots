import Cocoa
import CoreGraphics

public final class CaptureService {
    public static let shared = CaptureService()
    private static let colorSpaceSRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init() {}

    // MARK: - Active Screen & Display Resolution

    /// Determines the active screen based on the current mouse location, falling back to NSScreen.main or screens.first.
    public func activeScreen() -> NSScreen? {
        let mouseLoc = NSEvent.mouseLocation
        if let screenWithMouse = screen(containing: mouseLoc) {
            return screenWithMouse
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    /// Retrieves the CGDirectDisplayID for an NSScreen.
    public func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        return screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    // MARK: - Multi-Display Coordinate Translation

    /// Converts an AppKit screen point (origin bottom-left of primary screen) to CoreGraphics coordinates (origin top-left of primary display).
    public func coreGraphicsPoint(from appKitPoint: NSPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    /// Converts a CoreGraphics point (origin top-left of primary display) to AppKit screen coordinates.
    public func appKitPoint(from cgPoint: CGPoint) -> NSPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
    }

    /// A screen's frame in CoreGraphics global space (origin top-left of the primary display).
    public static func cgDisplayRect(for appKitFrame: NSRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: appKitFrame.minX, y: primaryHeight - appKitFrame.maxY, width: appKitFrame.width, height: appKitFrame.height)
    }

    /// Index of the frame containing a CG point. Containment is evaluated in CG space (half-open
    /// [minY, maxY) with y growing down), so the top pixel row (CG y == 0, i.e. AppKit y == frame.maxY,
    /// which NSRect.contains excludes) belongs to its display.
    public static func indexOfFrame(containingCGPoint cgPoint: CGPoint, frames: [NSRect], primaryHeight: CGFloat) -> Int? {
        frames.firstIndex { cgDisplayRect(for: $0, primaryHeight: primaryHeight).contains(cgPoint) }
    }

    /// Finds which NSScreen contains the given AppKit point across all connected displays.
    /// AppKit points from mouse locations lie in (minY, maxY], so this is evaluated in CG space.
    public func screen(containing appKitPoint: NSPoint) -> NSScreen? {
        return screen(containingCGPoint: coreGraphicsPoint(from: appKitPoint))
    }

    /// Finds which NSScreen contains the given CoreGraphics point across all connected displays.
    public func screen(containingCGPoint cgPoint: CGPoint) -> NSScreen? {
        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 0
        return Self.indexOfFrame(containingCGPoint: cgPoint, frames: screens.map { $0.frame }, primaryHeight: primaryHeight)
            .map { screens[$0] }
    }

    // MARK: - Fullscreen Capture

    /// Captures the full display corresponding to the given display ID.
    public func captureFullscreen(displayID: CGDirectDisplayID) -> CGImage? {
        return CGDisplayCreateImage(displayID)
    }

    /// Captures the entire active display (where the mouse cursor is located).
    public func captureActiveFullscreen() -> DisplayShot? {
        captureActiveFullscreen(screen: activeScreen(), capture: { CGDisplayCreateImage($0) })
    }

    public typealias DisplayShot = (image: CGImage?, screen: NSScreen, displayID: CGDirectDisplayID)

    /// Same as above for a given active screen, with the display grabber injected
    func captureActiveFullscreen(screen: NSScreen?, capture: (CGDirectDisplayID) -> CGImage?) -> DisplayShot? {
        guard let screen = screen else {
            return Self.mainDisplayShot(main: NSScreen.main, capture: capture)
        }
        return Self.displayShot(of: screen, displayID: displayID(for: screen), capture: capture)
    }

    /// The main display, shown on the main screen (a blank screen object without screens)
    static func mainDisplayShot(main: NSScreen?, capture: (CGDirectDisplayID) -> CGImage?) -> DisplayShot {
        let mainDisplayID = CGMainDisplayID()
        return (capture(mainDisplayID), main ?? NSScreen(), mainDisplayID)
    }

    /// The screen's display (the main display when it has no ID); the main display's image when that capture fails
    static func displayShot(
        of screen: NSScreen, displayID: CGDirectDisplayID?, capture: (CGDirectDisplayID) -> CGImage?
    ) -> DisplayShot {
        let targetDisplayID = displayID ?? CGMainDisplayID()
        return (capture(targetDisplayID) ?? capture(CGMainDisplayID()), screen, targetDisplayID)
    }

    // MARK: - Region Capture

    /// Captures only the selected region of a display (selRect in view coordinates, origin bottom-left).
    /// Unlike capturing the full display and cropping, no full-display buffer is allocated or kept alive
    /// by the cropped image. Falls back to crop-from-full-display if the region capture fails.
    public func captureRegion(displayID: CGDirectDisplayID, selRect: NSRect, in viewSize: NSSize) -> CGImage? {
        captureRegion(
            selRect: selRect, in: viewSize,
            captureRect: { CGDisplayCreateImage(displayID, rect: $0) },
            captureDisplay: { CGDisplayCreateImage(displayID) }
        )
    }

    /// Region capture with injected display grabbers: `captureRect` grabs a rect of the display (points,
    /// origin top-left), `captureDisplay` the whole display (the fallback).
    func captureRegion(
        selRect: NSRect, in viewSize: NSSize,
        captureRect: (CGRect) -> CGImage?, captureDisplay: () -> CGImage?
    ) -> CGImage? {
        guard let displayRect = Self.displayRect(for: selRect, in: viewSize) else { return nil }
        // Whole points are captured; trackpad selections can be fractional, so the result is then cropped to
        // the exact pixels the full-display crop would give (the crop only retains this small capture)
        let pointRect = displayRect.integral
        if let captured = captureRect(pointRect) {
            return Self.crop(captured, capturedAt: pointRect, to: displayRect)
        }
        return captureDisplay().flatMap { cropImage($0, to: selRect, in: viewSize) }
    }

    /// The selection in display space (points relative to the display, origin top-left), clipped to the display
    static func displayRect(for selRect: NSRect, in viewSize: NSSize) -> CGRect? {
        guard hasArea(selRect, in: viewSize) else { return nil }
        return nonEmpty(CGRect(
            x: selRect.minX,
            y: viewSize.height - selRect.maxY,
            width: selRect.width,
            height: selRect.height
        ).intersection(CGRect(origin: .zero, size: viewSize)))
    }

    /// Both the view and the selection have a positive size
    static func hasArea(_ selRect: NSRect, in viewSize: NSSize) -> Bool {
        viewSize.width > 0 && viewSize.height > 0 && selRect.width > 0 && selRect.height > 0
    }

    /// The rect, or nil when it is null or empty
    static func nonEmpty(_ rect: CGRect) -> CGRect? {
        !rect.isNull && rect.width > 0 && rect.height > 0 ? rect : nil
    }

    /// Crops an image captured over the whole-point `pointRect` to the (possibly fractional) `displayRect`
    static func crop(_ captured: CGImage, capturedAt pointRect: CGRect, to displayRect: CGRect) -> CGImage {
        guard pointRect != displayRect else { return captured }
        let scaleX = CGFloat(captured.width) / pointRect.width
        let scaleY = CGFloat(captured.height) / pointRect.height
        let pixelRect = CGRect(
            x: (displayRect.minX - pointRect.minX) * scaleX,
            y: (displayRect.minY - pointRect.minY) * scaleY,
            width: displayRect.width * scaleX,
            height: displayRect.height * scaleY
        )
        return captured.cropping(to: pixelRect) ?? captured
    }

    // MARK: - Window Capture

    /// An on-screen window, with bounds in CoreGraphics global space (origin top-left of the primary display).
    public struct WindowInfo: Equatable {
        public let id: CGWindowID
        public let bounds: CGRect
    }

    /// Normal (layer 0) on-screen windows of other apps, front to back. Menu bar, Dock, desktop
    /// and Shots' own overlay panels are excluded.
    public func onScreenWindows() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return Self.windows(fromWindowList: list, excludingPID: ProcessInfo.processInfo.processIdentifier)
    }

    /// Parses CGWindowListCopyWindowInfo output (kept separate so it can be tested with synthetic lists).
    static func windows(fromWindowList list: [[String: Any]], excludingPID ownPID: pid_t) -> [WindowInfo] {
        list.compactMap { windowInfo(from: $0, excludingPID: ownPID) }
    }

    /// One window list entry, or nil when it is not a capturable window
    static func windowInfo(from info: [String: Any], excludingPID ownPID: pid_t) -> WindowInfo? {
        guard isCapturableWindow(info, excludingPID: ownPID),
              let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let bounds = windowBounds(in: info).flatMap(atLeastOnePoint) else { return nil }
        return WindowInfo(id: id, bounds: bounds)
    }

    /// The rect, or nil when it is narrower or shorter than one point
    static func atLeastOnePoint(_ rect: CGRect) -> CGRect? {
        rect.width >= 1 && rect.height >= 1 ? rect : nil
    }

    /// A normal-layer, visible window of another process
    static func isCapturableWindow(_ info: [String: Any], excludingPID ownPID: pid_t) -> Bool {
        (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
            && (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != ownPID
            && ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0
    }

    /// A window list entry's bounds (CG global space)
    static func windowBounds(in info: [String: Any]) -> CGRect? {
        guard let dict = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dict)
    }

    /// Frontmost window containing a CG point in a front-to-back list.
    public static func window(at cgPoint: CGPoint, in windows: [WindowInfo]) -> WindowInfo? {
        windows.first { $0.bounds.contains(cgPoint) }
    }

    /// Captures a single window (even where other windows overlap it), without its shadow.
    /// Returns nil when the window no longer exists.
    public func captureWindow(_ windowID: CGWindowID) -> CGImage? {
        Self.usableWindowImage(CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, [.boundsIgnoreFraming, .bestResolution]))
    }

    /// The window image, or nil when it is missing or degenerate (1 px or less: the window is gone)
    static func usableWindowImage(_ image: CGImage?) -> CGImage? {
        guard let image = image, image.width > 1, image.height > 1 else { return nil }
        return image
    }

    /// Current bounds of a window in CG global space, or nil when it is gone.
    public func bounds(ofWindow windowID: CGWindowID) -> CGRect? {
        Self.firstWindowBounds(in: CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]])
    }

    /// Bounds of the first entry of a window list
    static func firstWindowBounds(in list: [[String: Any]]?) -> CGRect? {
        list?.first.flatMap(windowBounds(in:))
    }

    /// Captures a window and, if enabled, composites the cursor where it overlaps the window.
    public func captureWindowWithCursor(_ windowID: CGWindowID, includeCursor: Bool) -> CGImage? {
        captureWindowWithCursor(
            windowID, includeCursor: includeCursor,
            capture: captureWindow(_:), windowBounds: bounds(ofWindow:),
            composite: { self.cursorComposited(on: $0, windowBounds: $1) }
        )
    }

    /// Same as above with injected window capture, bounds lookup and cursor compositing
    func captureWindowWithCursor(
        _ windowID: CGWindowID, includeCursor: Bool,
        capture: (CGWindowID) -> CGImage?, windowBounds: (CGWindowID) -> CGRect?,
        composite: (CGImage, CGRect) -> CGImage
    ) -> CGImage? {
        guard let image = capture(windowID) else { return nil }
        guard includeCursor, let cgBounds = windowBounds(windowID) else { return image }
        return composite(image, cgBounds)
    }

    /// Composites the cursor onto a window image whose window has `cgBounds` (CG global space)
    func cursorComposited(
        on image: CGImage, windowBounds cgBounds: CGRect,
        mouseLocation: NSPoint = NSEvent.mouseLocation, cursor: NSCursor = NSCursor.current
    ) -> CGImage {
        let center = CGPoint(x: cgBounds.midX, y: cgBounds.midY)
        guard let screen = screenOrMain(containingCGPoint: center) else { return image }
        // compositeCursor takes a screen plus a crop rect local to it (AppKit, origin bottom-left)
        let local = Self.screenLocalRect(ofCGRect: cgBounds, primaryHeight: Self.primaryScreenHeight, screenFrame: screen.frame)
        return compositeCursor(on: image, screen: screen, cropRect: local, mouseLocation: mouseLocation, cursor: cursor) ?? image
    }

    /// The screen containing a CG point, else the main screen
    func screenOrMain(containingCGPoint cgPoint: CGPoint) -> NSScreen? {
        screen(containingCGPoint: cgPoint) ?? NSScreen.main
    }

    /// Height of the primary display (0 without screens)
    static var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? 0
    }

    /// A CG global rect as an AppKit rect relative to a screen's origin
    static func screenLocalRect(ofCGRect cgRect: CGRect, primaryHeight: CGFloat, screenFrame: NSRect) -> NSRect {
        let appKitRect = NSRect(x: cgRect.minX, y: primaryHeight - cgRect.maxY, width: cgRect.width, height: cgRect.height)
        return appKitRect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
    }

    // MARK: - Area & Region Cropping

    /// Normalizes two arbitrary points into a positive width/height NSRect.
    public func normalizedRect(from p1: NSPoint, to p2: NSPoint) -> NSRect {
        let x = min(p1.x, p2.x)
        let y = min(p1.y, p2.y)
        let width = abs(p2.x - p1.x)
        let height = abs(p2.y - p1.y)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// Crops a full display CGImage to the selected screen region, handling Retina scale and coordinate flipping.
    public func cropImage(_ image: CGImage, to selRect: NSRect, in viewSize: NSSize) -> CGImage? {
        guard Self.hasArea(selRect, in: viewSize) else { return nil }

        let scaleX = CGFloat(image.width) / viewSize.width
        let scaleY = CGFloat(image.height) / viewSize.height

        let cropX = selRect.minX * scaleX
        let cropY = (viewSize.height - selRect.maxY) * scaleY
        let cropW = selRect.width * scaleX
        let cropH = selRect.height * scaleY

        // Intersect with the image: clamping only the origin would keep the full width/height
        // and return pixels outside the selection
        guard let cropRect = Self.nonEmpty(CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))) else { return nil }
        return image.cropping(to: cropRect)
    }

    // MARK: - Cursor Compositing

    /// Overlays the mouse cursor onto a captured CGImage if within bounds, respecting screen coordinates and Retina scale.
    public func compositeCursor(
        on baseImage: CGImage,
        screen: NSScreen,
        cropRect: NSRect? = nil,
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        cursor: NSCursor = NSCursor.current
    ) -> CGImage? {
        guard let effectiveCursor = Self.drawableCursor(cursor) else {
            return baseImage
        }

        let targetLogicalRect = Self.targetLogicalRect(screenFrame: screen.frame, cropRect: cropRect)

        // Check if cursor location is inside the captured rectangle
        guard targetLogicalRect.contains(mouseLocation) else {
            return baseImage
        }

        return Self.drawCursor(effectiveCursor, at: mouseLocation, in: targetLogicalRect, over: baseImage)
    }

    /// Draws the cursor where the mouse is within the captured rectangle (the base image when drawing fails)
    static func drawCursor(_ cursor: NSCursor, at mouseLocation: NSPoint, in targetLogicalRect: NSRect, over baseImage: CGImage) -> CGImage {
        let pixelRect = cursorPixelRect(
            mouseLocation: mouseLocation, targetLogicalRect: targetLogicalRect,
            pixelSize: CGSize(width: baseImage.width, height: baseImage.height),
            cursorSize: cursor.image.size, hotSpot: cursor.hotSpot
        )
        return draw(cursor.image, in: pixelRect, over: baseImage) ?? baseImage
    }

    /// The cursor to draw: an (almost) image-less cursor is replaced by the arrow; nil when nothing can be drawn
    static func drawableCursor(_ cursor: NSCursor) -> NSCursor? {
        let effective = isPlaceholderSize(cursor.image.size) ? NSCursor.arrow : cursor
        return hasPositiveSize(effective.image.size) ? effective : nil
    }

    static func isPlaceholderSize(_ size: NSSize) -> Bool {
        size.width <= 1 && size.height <= 1
    }

    static func hasPositiveSize(_ size: NSSize) -> Bool {
        size.width > 0 && size.height > 0
    }

    /// The captured rectangle in global AppKit coordinates: the crop rect (local to the screen) or the whole screen
    static func targetLogicalRect(screenFrame: NSRect, cropRect: NSRect?) -> NSRect {
        cropRect.map {
            NSRect(
                x: screenFrame.origin.x + $0.origin.x,
                y: screenFrame.origin.y + $0.origin.y,
                width: $0.width,
                height: $0.height
            )
        } ?? screenFrame
    }

    /// Where the cursor image lands in the captured image's pixels (origin bottom-left)
    static func cursorPixelRect(
        mouseLocation: NSPoint, targetLogicalRect: NSRect, pixelSize: CGSize, cursorSize: NSSize, hotSpot: NSPoint
    ) -> CGRect {
        // Compute cursor position in target pixel coordinates
        let scaleX = pixelSize.width / targetLogicalRect.width
        let scaleY = pixelSize.height / targetLogicalRect.height

        // Logical position relative to bottom-left of targetLogicalRect
        let cursorLogicalX = (mouseLocation.x - targetLogicalRect.origin.x) - hotSpot.x
        let cursorLogicalY = (mouseLocation.y - targetLogicalRect.origin.y) - (cursorSize.height - hotSpot.y)

        return CGRect(
            x: cursorLogicalX * scaleX,
            y: cursorLogicalY * scaleY,
            width: cursorSize.width * scaleX,
            height: cursorSize.height * scaleY
        )
    }

    /// The capture's colour space when it is RGB, else sRGB
    static func rgbColorSpace(of image: CGImage) -> CGColorSpace {
        image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CaptureService.colorSpaceSRGB
    }

    /// Draws the base image and the cursor image over it; nil when no bitmap context could be made
    private static func draw(_ cursorImage: NSImage, in cursorPixelRect: CGRect, over baseImage: CGImage) -> CGImage? {
        let width = baseImage.width
        let height = baseImage.height
        // Keep the capture's color space and native BGRA layout: drawing the base is then a plain copy
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: rgbColorSpace(of: baseImage),
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Draw the base image
        context.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        if let cursorCGImage = cursorImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            context.draw(cursorCGImage, in: cursorPixelRect)
        }

        return context.makeImage()
    }
}
