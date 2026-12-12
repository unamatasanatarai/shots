import Foundation
import CoreGraphics
import AppKit
import os

// MARK: - Layer Types

public enum LayerType: String, Codable, CaseIterable {
    case select = "Select"
    case arrow = "Arrow"
    case arrowText = "Arrow + Text"
    case rectangle = "Rectangle"
    case ellipse = "Ellipse"
    case pen = "Pen"
    case line = "Line"
    case counter = "Counter"
    case dimension = "Ruler"
    case spotlight = "Spotlight"
    case blur = "Blur"
    case highlighter = "Highlighter"
    case callout = "Callout"
    case text = "Text"
}

// MARK: - Arrow Head Types

public enum ArrowHeadType: String, Codable {
    case standard
    case filled
    case biDirectional
}

// MARK: - Filter Modes

public enum FilterMode: String, Codable {
    case gaussian
    case pixelate
    case spotlight
}

// MARK: - Core Annotation Layer Protocol

public protocol AnnotationLayer: AnyObject {
    var id: UUID { get }
    var type: LayerType { get }
    var zIndex: Int { get set }
    var isVisible: Bool { get set }
    var color: String { get set } // Hex representation e.g. "#FF3B30"
    var strokeWidth: CGFloat { get set }

    /// Crucial for Elastic Canvas: calculates outer bounds including strokes, curves, and anchors
    func getBoundingBox() -> CGRect

    /// Hit test against layer geometry for selection
    func contains(point: CGPoint) -> Bool

    /// Control handle hit testing (returns handle index if hit)
    func hitTestHandle(point: CGPoint, radius: CGFloat) -> Int?

    /// Translates layer by delta vector
    func move(by delta: CGPoint)

    /// Moves a specific control handle
    func updateHandle(index: Int, to point: CGPoint)

    /// Renders vector content into CGContext
    func draw(in context: CGContext, scale: CGFloat)

    /// Clones layer under the given id (copy, cut, paste and duplicate need fresh ids)
    func clone(withID newID: UUID) -> AnnotationLayer
}

// MARK: - Text Editable Protocol

public protocol TextEditableLayer: AnnotationLayer {
    var text: String { get set }
    var textColor: NSColor { get }
    var isTextHidden: Bool { get set }
    var bodyRect: CGRect { get }
}

public extension AnnotationLayer {
    /// Clones layer keeping its id, for undo/redo snapshots
    func clone() -> AnnotationLayer {
        clone(withID: id)
    }

    func hitTestHandle(point: CGPoint) -> Int? {
        hitTestHandle(point: point, radius: 8.0)
    }
}

// MARK: - Color Hex & CGColor Performance Cache

public final class FastColor {
    public static let shared = FastColor()

    private var cgColorCache: [String: CGColor] = [:]
    private var nsColorCache: [String: NSColor] = [:]
    private let lock = NSLock()

    @inline(__always)
    private static func hexNibble(_ byte: UInt8) -> UInt32? {
        switch byte {
        case 48...57: return UInt32(byte - 48)       // '0'...'9'
        case 65...70: return UInt32(byte - 65 + 10)  // 'A'...'F'
        case 97...102: return UInt32(byte - 97 + 10) // 'a'...'f'
        default: return nil
        }
    }

    public static func parseRGB(from hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        guard let val = hexValue24(hex) else { return (1.0, 0.2, 0.2) }
        let r = CGFloat((val >> 16) & 0xFF) / 255.0
        let g = CGFloat((val >> 8) & 0xFF) / 255.0
        let b = CGFloat(val & 0xFF) / 255.0
        return (r, g, b)
    }

    /// The 24-bit value of the first six hex digits after an optional '#'; nil when fewer than six lead the string
    static func hexValue24(_ hex: String) -> UInt32? {
        let utf8 = hex.utf8
        let digits = utf8.first == 35 ? utf8.dropFirst() : utf8.dropFirst(0) // '#'
        var val: UInt32 = 0
        var count = 0
        for byte in digits.prefix(6) {
            guard let nibble = hexNibble(byte) else { return nil }
            val = (val << 4) | nibble
            count += 1
        }
        return count == 6 ? val : nil
    }

    public func cgColor(hex: String, alpha: CGFloat = 1.0) -> CGColor {
        let key = alpha == 1.0 ? hex : "\(hex)_\(alpha)"
        lock.lock()
        if let cached = cgColorCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let (r, g, b) = Self.parseRGB(from: hex)
        let color = CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)

        lock.lock()
        if cgColorCache.count > 256 { cgColorCache.removeAll(keepingCapacity: true) }
        cgColorCache[key] = color
        lock.unlock()
        return color
    }

    public func nsColor(hex: String, alpha: CGFloat = 1.0) -> NSColor {
        let key = alpha == 1.0 ? hex : "\(hex)_\(alpha)"
        lock.lock()
        if let cached = nsColorCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let (r, g, b) = Self.parseRGB(from: hex)
        let color = NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)

        lock.lock()
        if nsColorCache.count > 256 { nsColorCache.removeAll(keepingCapacity: true) }
        nsColorCache[key] = color
        lock.unlock()
        return color
    }
}

public extension NSColor {
    convenience init(hex: String, alpha: CGFloat = 1.0) {
        let (r, g, b) = FastColor.parseRGB(from: hex)
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return "#FF0000" }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}


/// The index of the handle nearest to `point` within `radius`. Handles of a short line/arrow/ruler overlap,
/// and taking the first match would grab the far end (the shape flips) instead of the one under the cursor
func nearestHandle(_ handles: [CGPoint], to point: CGPoint, radius: CGFloat) -> Int? {
    var best: (index: Int, distSq: CGFloat)?
    for (i, h) in handles.enumerated() {
        let d = (point.x - h.x) * (point.x - h.x) + (point.y - h.y) * (point.y - h.y)
        if d <= radius * radius, d < (best?.distSq ?? .infinity) { best = (i, d) }
    }
    return best?.index
}

/// True when `point` lies on the border band of `rect` (`catchment` points either side of its outline). A rect
/// too small to have a hollow center counts as a whole, so tiny shapes stay grabbable
func ringContains(_ rect: CGRect, point: CGPoint, catchment: CGFloat) -> Bool {
    let outer = rect.standardized.insetBy(dx: -catchment, dy: -catchment)
    let inner = rect.standardized.insetBy(dx: catchment, dy: catchment)
    if inner.width <= 0 || inner.height <= 0 {
        return outer.contains(point)
    }
    return outer.contains(point) && !inner.contains(point)
}
