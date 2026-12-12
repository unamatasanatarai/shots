import Foundation
import CoreGraphics
import AppKit

public enum ShapeFillStyle: String, Codable {
    case outline
    case solid
    case striped
}

public enum LineStyle: String, Codable {
    case solid
    case dashed
    case dotted
}

// MARK: - Handle Geometry

/// Which sides of a rect a resize handle drags: x and y, -1 the min side, 1 the max side, 0 neither
typealias ShapeHandleSides = (x: Int, y: Int)
/// One axis of a rect: its min and max coordinates (unordered while dragging)
typealias ShapeSpan = (lo: CGFloat, hi: CGFloat)

/// The span lo...hi with its min side (side < 0) or max side (side > 0) moved to `v`; side 0 leaves it
func draggedSpan(_ lo: CGFloat, _ hi: CGFloat, side: Int, to v: CGFloat) -> ShapeSpan {
    if side < 0 { return (v, hi) }
    return side > 0 ? (lo, v) : (lo, hi)
}

/// A span of `length` around the center of `span`
func centeredSpan(_ span: ShapeSpan, length: CGFloat) -> ShapeSpan {
    let center = (span.lo + span.hi) / 2.0
    return (center - length / 2.0, center + length / 2.0)
}

/// The normalized rect of two spans, at least 4 points each way
func spanRect(_ xs: ShapeSpan, _ ys: ShapeSpan) -> CGRect {
    CGRect(
        x: min(xs.lo, xs.hi),
        y: min(ys.lo, ys.hi),
        width: max(abs(xs.hi - xs.lo), 4.0),
        height: max(abs(ys.hi - ys.lo), 4.0)
    )
}

// MARK: - Rectangle Layer

public final class RectangleLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .rectangle
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String
    public var strokeWidth: CGFloat {
        didSet { _cachedBoundingBox = nil }
    }

    public var rect: CGRect {
        didSet { _cachedBoundingBox = nil }
    }
    public var cornerRadius: CGFloat {
        didSet { _cachedBoundingBox = nil }
    }
    public var fillStyle: ShapeFillStyle

    private var _cachedBoundingBox: CGRect?

    public init(
        id: UUID = UUID(),
        rect: CGRect,
        cornerRadius: CGFloat = 6.0,
        color: String = "#FF3B30",
        strokeWidth: CGFloat = 4.0,
        fillStyle: ShapeFillStyle = .outline,
        zIndex: Int = 0
    ) {
        self.id = id
        self.rect = rect
        self.cornerRadius = cornerRadius
        self.color = color
        self.strokeWidth = strokeWidth
        self.fillStyle = fillStyle
        self.zIndex = zIndex
    }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        let padding = strokeWidth / 2.0 + 8.0
        let box = rect.insetBy(dx: -padding, dy: -padding)
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        guard getBoundingBox().contains(point) else { return false }
        // Solid and striped shapes are grabbable anywhere inside; outlines only near the border
        if fillStyle != .outline {
            return rect.standardized.contains(point)
        }
        return ringContains(rect, point: point, catchment: max(10.0, strokeWidth + 6.0))
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        guard getBoundingBox().insetBy(dx: -12, dy: -12).contains(point) else { return nil }
        let handles = getHandlePoints()
        let hitRadius = max(radius, 10.0)
        let hitRadiusSq = hitRadius * hitRadius

        // Resize only by grabbing the white dots (circular handle points)
        for (i, hp) in handles.enumerated() {
            let dx = point.x - hp.x
            let dy = point.y - hp.y
            if dx * dx + dy * dy <= hitRadiusSq {
                return i
            }
        }
        return nil
    }

    public func getHandlePoints() -> [CGPoint] {
        let minX = rect.minX, midX = rect.midX, maxX = rect.maxX
        let minY = rect.minY, midY = rect.midY, maxY = rect.maxY
        return [
            CGPoint(x: minX, y: minY), // 0: Top-Left (or BL in flipped)
            CGPoint(x: midX, y: minY), // 1: Top-Center
            CGPoint(x: maxX, y: minY), // 2: Top-Right
            CGPoint(x: maxX, y: midY), // 3: Mid-Right
            CGPoint(x: maxX, y: maxY), // 4: Bottom-Right
            CGPoint(x: midX, y: maxY), // 5: Bottom-Center
            CGPoint(x: minX, y: maxY), // 6: Bottom-Left
            CGPoint(x: minX, y: midY)  // 7: Mid-Left
        ]
    }

    public func move(by delta: CGPoint) {
        rect.origin.x += delta.x
        rect.origin.y += delta.y
        _cachedBoundingBox = nil
    }

    /// The sides each handle drags (see `getHandlePoints`): x and y, -1 the min side, 1 the max side, 0 neither
    static let handleSides: [ShapeHandleSides] = [
        (-1, -1), (0, -1), (1, -1), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0)
    ]

    /// `rect` with the sides of handle `index` dragged to `point`, normalized and at least 4 points each way
    static func resizedRect(_ rect: CGRect, handle index: Int, to point: CGPoint) -> CGRect {
        let sides: ShapeHandleSides = handleSides.indices.contains(index) ? handleSides[index] : (0, 0)
        let xs = draggedSpan(rect.minX, rect.maxX, side: sides.x, to: point.x)
        let ys = draggedSpan(rect.minY, rect.maxY, side: sides.y, to: point.y)
        return spanRect(xs, ys)
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        rect = Self.resizedRect(rect, handle: index, to: point)
        _cachedBoundingBox = nil
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        context.saveGState()

        // Subtle natural shadow for depth and crispness
        context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)

        let strokeCGColor = FastColor.shared.cgColor(hex: color)

        let effectiveRadius = max(0.0, min(cornerRadius, min(rect.width / 2.0, rect.height / 2.0)))
        let path = CGPath(roundedRect: rect, cornerWidth: effectiveRadius, cornerHeight: effectiveRadius, transform: nil)
        context.addPath(path)

        switch fillStyle {
        case .outline:
            context.setStrokeColor(strokeCGColor)
            context.setLineWidth(strokeWidth)
            context.strokePath()

        case .solid:
            context.setFillColor(FastColor.shared.cgColor(hex: color, alpha: 0.25))
            context.fillPath()
            context.addPath(path)
            context.setStrokeColor(strokeCGColor)
            context.setLineWidth(strokeWidth)
            context.strokePath()

        case .striped:
            context.saveGState()
            context.addPath(path)
            context.clip()

            // Draw diagonal stripes
            context.setStrokeColor(FastColor.shared.cgColor(hex: color, alpha: 0.35))
            context.setLineWidth(max(2.0, strokeWidth * 0.75))
            let spacing: CGFloat = 12.0
            let start = rect.minX - rect.height
            let end = rect.maxX + rect.height
            var x = start
            while x < end {
                context.move(to: CGPoint(x: x, y: rect.minY))
                context.addLine(to: CGPoint(x: x + rect.height, y: rect.maxY))
                x += spacing
            }
            context.strokePath()
            context.restoreGState()

            // Outer border
            context.addPath(path)
            context.setStrokeColor(strokeCGColor)
            context.setLineWidth(strokeWidth)
            context.strokePath()
        }

        context.restoreGState()
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        RectangleLayer(
            id: newID,
            rect: rect,
            cornerRadius: cornerRadius,
            color: color,
            strokeWidth: strokeWidth,
            fillStyle: fillStyle,
            zIndex: zIndex
        )
    }
}

// MARK: - Ellipse Layer

public final class EllipseLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .ellipse
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String
    public var strokeWidth: CGFloat {
        didSet { _cachedBoundingBox = nil }
    }

    public var rect: CGRect {
        didSet { _cachedBoundingBox = nil }
    }
    public var isPerfectCircle: Bool
    public var fillStyle: ShapeFillStyle

    private var _cachedBoundingBox: CGRect?

    public init(
        id: UUID = UUID(),
        rect: CGRect,
        isPerfectCircle: Bool = false,
        color: String = "#FF3B30",
        strokeWidth: CGFloat = 4.0,
        fillStyle: ShapeFillStyle = .outline,
        zIndex: Int = 0
    ) {
        self.id = id
        self.rect = rect
        self.isPerfectCircle = isPerfectCircle
        self.color = color
        self.strokeWidth = strokeWidth
        self.fillStyle = fillStyle
        self.zIndex = zIndex
    }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        let padding = strokeWidth / 2.0 + 8.0
        let box = rect.insetBy(dx: -padding, dy: -padding)
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        guard getBoundingBox().contains(point) else { return false }
        let stdRect = rect.standardized
        guard stdRect.width > 0 && stdRect.height > 0 else { return false }
        let dx = point.x - stdRect.midX
        let dy = point.y - stdRect.midY
        let rx = stdRect.width / 2.0
        let ry = stdRect.height / 2.0

        if fillStyle != .outline {
            return Self.ellipseValue(dx: dx, dy: dy, rx: rx, ry: ry) <= 1.0
        }
        // Outline oval: drag only from edge plus margin (catchment), never from the middle
        return Self.ellipseRingContains(dx: dx, dy: dy, rx: rx, ry: ry, catchment: max(10.0, strokeWidth + 6.0))
    }

    /// (dx/rx)² + (dy/ry)²: at most 1 inside the ellipse with radii rx, ry
    static func ellipseValue(dx: CGFloat, dy: CGFloat, rx: CGFloat, ry: CGFloat) -> CGFloat {
        let nx = dx / rx
        let ny = dy / ry
        return nx * nx + ny * ny
    }

    /// True within `catchment` of the ellipse outline; an ellipse too small for a hollow center counts as a whole
    static func ellipseRingContains(dx: CGFloat, dy: CGFloat, rx: CGFloat, ry: CGFloat, catchment: CGFloat) -> Bool {
        let insideOuter = ellipseValue(dx: dx, dy: dy, rx: rx + catchment, ry: ry + catchment) <= 1.0
        let rxInner = rx - catchment
        let ryInner = ry - catchment
        guard rxInner > 0 && ryInner > 0 else { return insideOuter }
        return insideOuter && ellipseValue(dx: dx, dy: dy, rx: rxInner, ry: ryInner) > 1.0
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        guard getBoundingBox().insetBy(dx: -12, dy: -12).contains(point) else { return nil }
        let handles = getHandlePoints()
        let hitRadius = max(radius, 10.0)
        let hitRadiusSq = hitRadius * hitRadius
        for (i, hp) in handles.enumerated() {
            let dx = point.x - hp.x
            let dy = point.y - hp.y
            if dx * dx + dy * dy <= hitRadiusSq {
                return i
            }
        }
        return nil
    }

    public func getHandlePoints() -> [CGPoint] {
        let minX = rect.minX, midX = rect.midX, maxX = rect.maxX
        let minY = rect.minY, midY = rect.midY, maxY = rect.maxY
        return [
            CGPoint(x: midX, y: minY), // 0: Top-Center (vertical resize)
            CGPoint(x: maxX, y: midY), // 1: Right-Center (horizontal resize)
            CGPoint(x: midX, y: maxY), // 2: Bottom-Center (vertical resize)
            CGPoint(x: minX, y: midY)  // 3: Left-Center (horizontal resize)
        ]
    }

    public func move(by delta: CGPoint) {
        rect.origin.x += delta.x
        rect.origin.y += delta.y
        _cachedBoundingBox = nil
    }

    /// The side each handle drags (top, right, bottom, left center): x and y, -1 the min side, 1 the max side
    static let handleSides: [ShapeHandleSides] = [(0, -1), (1, 0), (0, 1), (-1, 0)]

    /// `rect` with the side of handle `index` dragged to `point`. A perfect circle keeps the other axis
    /// centered and as long as the dragged one.
    static func resizedRect(_ rect: CGRect, handle index: Int, to point: CGPoint, perfectCircle: Bool) -> CGRect {
        let sides: ShapeHandleSides = handleSides.indices.contains(index) ? handleSides[index] : (0, 0)
        var xs = draggedSpan(rect.minX, rect.maxX, side: sides.x, to: point.x)
        var ys = draggedSpan(rect.minY, rect.maxY, side: sides.y, to: point.y)
        if perfectCircle {
            (xs, ys) = circleSpans(xs, ys, sides: sides)
        }
        return spanRect(xs, ys)
    }

    /// Makes the undragged axis as long as the dragged one, around its own center
    static func circleSpans(_ xs: ShapeSpan, _ ys: ShapeSpan, sides: ShapeHandleSides) -> (ShapeSpan, ShapeSpan) {
        if sides.y != 0 {
            return (centeredSpan(xs, length: abs(ys.hi - ys.lo)), ys)
        }
        return sides.x != 0 ? (xs, centeredSpan(ys, length: abs(xs.hi - xs.lo))) : (xs, ys)
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        rect = Self.resizedRect(rect, handle: index, to: point, perfectCircle: isPerfectCircle)
        _cachedBoundingBox = nil
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        context.saveGState()

        // Subtle natural shadow for depth and crispness
        context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)

        let strokeCGColor = FastColor.shared.cgColor(hex: color)

        let path = CGPath(ellipseIn: rect, transform: nil)
        context.addPath(path)

        if fillStyle == .solid {
            context.setFillColor(FastColor.shared.cgColor(hex: color, alpha: 0.25))
            context.fillPath()
            context.addPath(path)
        }

        context.setStrokeColor(strokeCGColor)
        context.setLineWidth(strokeWidth)
        context.strokePath()

        context.restoreGState()
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        EllipseLayer(
            id: newID,
            rect: rect,
            isPerfectCircle: isPerfectCircle,
            color: color,
            strokeWidth: strokeWidth,
            fillStyle: fillStyle,
            zIndex: zIndex
        )
    }
}

// MARK: - Line Layer

public final class LineLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .line
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String
    public var strokeWidth: CGFloat {
        didSet { _cachedBoundingBox = nil }
    }

    public var start: CGPoint {
        didSet { _cachedBoundingBox = nil }
    }
    public var end: CGPoint {
        didSet { _cachedBoundingBox = nil }
    }
    public var lineStyle: LineStyle

    private var _cachedBoundingBox: CGRect?

    public init(
        id: UUID = UUID(),
        start: CGPoint,
        end: CGPoint,
        color: String = "#FF3B30",
        strokeWidth: CGFloat = 4.0,
        lineStyle: LineStyle = .solid,
        zIndex: Int = 0
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.color = color
        self.strokeWidth = strokeWidth
        self.lineStyle = lineStyle
        self.zIndex = zIndex
    }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        let padding = strokeWidth / 2.0 + 8.0
        let minX = min(start.x, end.x) - padding
        let minY = min(start.y, end.y) - padding
        let maxX = max(start.x, end.x) + padding
        let maxY = max(start.y, end.y) + padding
        let box = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        guard getBoundingBox().contains(point) else { return false }
        let threshold = max(strokeWidth * 1.5, 10.0)
        let thresholdSq = threshold * threshold
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 0.001 {
            let px = point.x - start.x
            let py = point.y - start.y
            return px * px + py * py <= thresholdSq
        }
        let t = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lenSq))
        let projX = start.x + t * dx
        let projY = start.y + t * dy
        let px = point.x - projX
        let py = point.y - projY
        return px * px + py * py <= thresholdSq
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        nearestHandle([start, end], to: point, radius: max(radius, 10.0))
    }

    public func move(by delta: CGPoint) {
        start = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
        end = CGPoint(x: end.x + delta.x, y: end.y + delta.y)
        _cachedBoundingBox = nil
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        if index == 0 { start = point }
        else if index == 1 { end = point }
        _cachedBoundingBox = nil
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        context.saveGState()

        // Subtle natural shadow for depth and crispness
        context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)

        let strokeColor = FastColor.shared.cgColor(hex: color)
        context.setStrokeColor(strokeColor)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)

        switch lineStyle {
        case .solid:
            context.setLineDash(phase: 0, lengths: [])
        case .dashed:
            context.setLineDash(phase: 0, lengths: [strokeWidth * 3, strokeWidth * 2])
        case .dotted:
            context.setLineDash(phase: 0, lengths: [1, strokeWidth * 2])
            context.setLineCap(.round)
        }

        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()

        context.restoreGState()
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        LineLayer(
            id: newID,
            start: start,
            end: end,
            color: color,
            strokeWidth: strokeWidth,
            lineStyle: lineStyle,
            zIndex: zIndex
        )
    }
}
