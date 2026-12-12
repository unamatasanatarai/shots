import Foundation
import CoreGraphics
import AppKit

// MARK: - Smoothed Freehand Path

/// The smoothed path through a stroke's points (quad curves through the midpoints), cached so that
/// appending a point while drawing extends it instead of rebuilding the whole stroke
struct SmoothedStrokePath {
    private var curve: CGMutablePath?
    private var curvePointCount = 0

    mutating func reset() {
        curve = nil
        curvePointCount = 0
    }

    /// Path through two or more points
    mutating func path(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        if points.count == 2 {
            path.move(to: points[0])
            path.addLine(to: points[1])
            return path
        }
        path.addPath(extendedCurve(through: points))
        path.addLine(to: points[points.count - 1])
        return path
    }

    /// The cached curve extended with the points added since the last call
    private mutating func extendedCurve(through points: [CGPoint]) -> CGMutablePath {
        let curve = reusableCurve(startingAt: points[0], pointCount: points.count)
        for i in curvePointCount..<points.count {
            let mid = CGPoint(
                x: (points[i - 1].x + points[i].x) / 2.0,
                y: (points[i - 1].y + points[i].y) / 2.0
            )
            curve.addQuadCurve(to: mid, control: points[i - 1])
        }
        curvePointCount = points.count
        return curve
    }

    /// The cached curve, or a fresh one from `start` when there is none or the stroke lost points
    private mutating func reusableCurve(startingAt start: CGPoint, pointCount: Int) -> CGMutablePath {
        if let curve = curve, curvePointCount <= pointCount { return curve }
        let fresh = CGMutablePath()
        fresh.move(to: start)
        curve = fresh
        curvePointCount = 1
        return fresh
    }

    mutating func translate(by delta: CGPoint) {
        guard let current = curve else { return }
        var transform = CGAffineTransform(translationX: delta.x, y: delta.y)
        curve = current.mutableCopy(using: &transform)
    }
}

// MARK: - Stroke Geometry

/// Hit testing and bounds shared by the freehand pen and the highlighter
enum StrokeGeometry {
    /// The bounds of `points` grown by `padding` on every side; nil without points
    static func bounds(of points: [CGPoint], padding pad: CGFloat) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x
        var minY = first.y, maxY = first.y
        for p in points {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minY = min(minY, p.y)
            maxY = max(maxY, p.y)
        }
        return CGRect(x: minX - pad, y: minY - pad, width: maxX - minX + pad * 2, height: maxY - minY + pad * 2)
    }

    /// Squared distance from `point` to the segment a-b (to a when the segment is degenerate)
    static func segmentDistanceSq(from point: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        if lenSq < 0.001 {
            let px = point.x - a.x
            let py = point.y - a.y
            return px * px + py * py
        }
        let t = max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / lenSq))
        let px = point.x - (a.x + t * dx)
        let py = point.y - (a.y + t * dy)
        return px * px + py * py
    }

    /// True when `point` is within `threshold` of the polyline through `points` (of the dot when there is one)
    static func polylineContains(_ points: [CGPoint], point: CGPoint, threshold: CGFloat) -> Bool {
        guard let first = points.first else { return false }
        let thresholdSq = threshold * threshold
        if points.count == 1 {
            return segmentDistanceSq(from: point, first, first) <= thresholdSq
        }
        for i in 0..<(points.count - 1) where segmentDistanceSq(from: point, points[i], points[i + 1]) <= thresholdSq {
            return true
        }
        return false
    }
}

// MARK: - Pen Layer (Freehand)

public final class PenLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .pen
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String {
        didSet { _cachedStrokeColor = nil }
    }
    public var strokeWidth: CGFloat {
        didSet { invalidateCache() }
    }

    public var points: [CGPoint] {
        didSet {
            if !isAppendingPoint { invalidateCache() }
        }
    }
    private var isAppendingPoint = false
    private var smoothedPath = SmoothedStrokePath()

    private var _cachedBoundingBox: CGRect?
    private var _cachedStrokeColor: CGColor?
    private var _cachedPath: CGPath?
    private var _cachedHoverPath: CGPath?

    @inline(__always)
    private func invalidateCache() {
        _cachedBoundingBox = nil
        _cachedPath = nil
        _cachedHoverPath = nil
        smoothedPath.reset()
    }

    public func pathForStroke() -> CGPath {
        if let cached = _cachedPath { return cached }
        let path = CGMutablePath()
        guard !points.isEmpty else {
            _cachedPath = path
            return path
        }
        if points.count == 1 {
            let p = points[0]
            path.addEllipse(in: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth))
            _cachedPath = path
            return path
        }
        let stroke = smoothedPath.path(through: points)
        _cachedPath = stroke
        return stroke
    }

    public func hoverOutlinePath() -> CGPath? {
        if let cached = _cachedHoverPath { return cached }
        guard !points.isEmpty else { return nil }
        if points.count == 1 {
            let p = points[0]
            let path = CGPath(ellipseIn: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth), transform: nil)
            _cachedHoverPath = path
            return path
        }
        let strokePath = pathForStroke()
        let stroked = strokePath.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
        _cachedHoverPath = stroked
        return stroked
    }

    public init(
        id: UUID = UUID(),
        points: [CGPoint] = [],
        color: String = "#FF3B30",
        strokeWidth: CGFloat = 4.0,
        zIndex: Int = 0
    ) {
        self.id = id
        self.points = points
        self.color = color
        self.strokeWidth = strokeWidth
        self.zIndex = zIndex
    }

    private var boundingBoxPadding: CGFloat { strokeWidth + 6.0 }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        guard let box = StrokeGeometry.bounds(of: points, padding: boundingBoxPadding) else { return .zero }
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        // No points: the bounding box is empty and contains nothing
        guard getBoundingBox().contains(point) else { return false }
        return StrokeGeometry.polylineContains(points, point: point, threshold: max(strokeWidth / 2.0 + 4.0, 10.0))
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        // Freehand pen strokes cannot be scaled, only moved (following highlighter rules).
        return nil
    }

    public func move(by delta: CGPoint) {
        // Translate the caches instead of rebuilding them: assigning points would invalidate them
        var transform = CGAffineTransform(translationX: delta.x, y: delta.y)
        let box = _cachedBoundingBox?.offsetBy(dx: delta.x, dy: delta.y)
        let path = _cachedPath?.copy(using: &transform)
        let hover = _cachedHoverPath?.copy(using: &transform)
        var smoothed = smoothedPath
        smoothed.translate(by: delta)

        points = points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }

        _cachedBoundingBox = box
        _cachedPath = path
        _cachedHoverPath = hover
        smoothedPath = smoothed
    }

    /// Adds a point while drawing: the smoothed path and the bounds are extended, not rebuilt
    public func appendPoint(_ point: CGPoint) {
        isAppendingPoint = true
        points.append(point)
        isAppendingPoint = false
        _cachedPath = nil
        _cachedHoverPath = nil
        if let box = _cachedBoundingBox {
            let pad = boundingBoxPadding
            _cachedBoundingBox = box.union(CGRect(x: point.x - pad, y: point.y - pad, width: pad * 2, height: pad * 2))
        }
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        if index >= 0 && index < points.count {
            points[index] = point
            invalidateCache()
        }
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        guard !points.isEmpty else { return }
        context.saveGState()

        // Subtle natural shadow for depth and crispness
        context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)

        let strokeColor = _cachedStrokeColor ?? {
            let c = FastColor.shared.cgColor(hex: color)
            _cachedStrokeColor = c
            return c
        }()

        if points.count == 1 {
            let p = points[0]
            context.setFillColor(strokeColor)
            context.fillEllipse(in: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth))
            context.restoreGState()
            return
        }

        context.setStrokeColor(strokeColor)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let path = pathForStroke()
        context.addPath(path)
        context.strokePath()

        context.restoreGState()
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        PenLayer(
            id: newID,
            points: points,
            color: color,
            strokeWidth: strokeWidth,
            zIndex: zIndex
        )
    }
}

// MARK: - Highlighter Layer

public final class HighlighterLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .highlighter
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String {
        didSet {
            _cachedStrokeColor = nil
            _cachedIsWhite = nil
        }
    }
    public var strokeWidth: CGFloat {
        didSet { invalidateCache() }
    }

    public var points: [CGPoint] {
        didSet {
            if !isAppendingPoint { invalidateCache() }
        }
    }
    private var isAppendingPoint = false
    private var smoothedPath = SmoothedStrokePath()

    private var _cachedBoundingBox: CGRect?
    private var _cachedPath: CGPath?
    private var _cachedHoverPath: CGPath?
    private var _cachedStrokeColor: CGColor?
    private var _cachedIsWhite: Bool?

    @inline(__always)
    private func invalidateCache() {
        _cachedBoundingBox = nil
        _cachedPath = nil
        _cachedHoverPath = nil
        smoothedPath.reset()
    }

    public func pathForStroke() -> CGPath {
        if let cached = _cachedPath { return cached }
        let path = CGMutablePath()
        guard !points.isEmpty else {
            _cachedPath = path
            return path
        }
        if points.count == 1 {
            let p = points[0]
            path.addEllipse(in: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth))
            _cachedPath = path
            return path
        }
        let stroke = smoothedPath.path(through: points)
        _cachedPath = stroke
        return stroke
    }

    public func hoverOutlinePath() -> CGPath? {
        if let cached = _cachedHoverPath { return cached }
        guard !points.isEmpty else { return nil }
        if points.count == 1 {
            let p = points[0]
            let path = CGPath(ellipseIn: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth), transform: nil)
            _cachedHoverPath = path
            return path
        }
        let strokePath = pathForStroke()
        let stroked = strokePath.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
        _cachedHoverPath = stroked
        return stroked
    }

    public init(
        id: UUID = UUID(),
        points: [CGPoint] = [],
        color: String = "#FFCC00",
        strokeWidth: CGFloat = 20.0,
        zIndex: Int = 0
    ) {
        self.id = id
        self.points = points
        self.color = color
        self.strokeWidth = strokeWidth
        self.zIndex = zIndex
    }

    private var boundingBoxPadding: CGFloat { strokeWidth / 2.0 + 4.0 }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        guard let box = StrokeGeometry.bounds(of: points, padding: boundingBoxPadding) else { return .zero }
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        // No points: the bounding box is empty and contains nothing
        guard getBoundingBox().contains(point) else { return false }
        return StrokeGeometry.polylineContains(points, point: point, threshold: strokeWidth / 2.0 + 4.0)
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        // Highlighting cannot be scaled, only moved. No control handles.
        return nil
    }

    public func move(by delta: CGPoint) {
        // Translate the caches instead of rebuilding them: assigning points would invalidate them
        var transform = CGAffineTransform(translationX: delta.x, y: delta.y)
        let box = _cachedBoundingBox?.offsetBy(dx: delta.x, dy: delta.y)
        let path = _cachedPath?.copy(using: &transform)
        let hover = _cachedHoverPath?.copy(using: &transform)
        var smoothed = smoothedPath
        smoothed.translate(by: delta)

        points = points.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }

        _cachedBoundingBox = box
        _cachedPath = path
        _cachedHoverPath = hover
        smoothedPath = smoothed
    }

    /// Adds a point while drawing: the smoothed path and the bounds are extended, not rebuilt
    public func appendPoint(_ point: CGPoint) {
        isAppendingPoint = true
        points.append(point)
        isAppendingPoint = false
        _cachedPath = nil
        _cachedHoverPath = nil
        if let box = _cachedBoundingBox {
            let pad = boundingBoxPadding
            _cachedBoundingBox = box.union(CGRect(x: point.x - pad, y: point.y - pad, width: pad * 2, height: pad * 2))
        }
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        if index >= 0 && index < points.count {
            points[index] = point
            invalidateCache()
        }
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        guard !points.isEmpty else { return }
        context.saveGState()

        let (strokeColor, isWhite) = resolvedStroke()
        // White would vanish when multiplied: it is painted normally (and more opaque)
        context.setBlendMode(isWhite ? .normal : .multiply)

        if points.count == 1 {
            let p = points[0]
            context.setFillColor(strokeColor)
            context.fillEllipse(in: CGRect(x: p.x - strokeWidth / 2.0, y: p.y - strokeWidth / 2.0, width: strokeWidth, height: strokeWidth))
            context.restoreGState()
            return
        }

        context.setStrokeColor(strokeColor)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        let path = pathForStroke()
        context.addPath(path)
        context.strokePath()

        context.restoreGState()
    }

    /// The translucent stroke color and whether the ink is white, cached per color
    private func resolvedStroke() -> (color: CGColor, isWhite: Bool) {
        if let cachedColor = _cachedStrokeColor, let cachedWhite = _cachedIsWhite {
            return (cachedColor, cachedWhite)
        }
        let stroke = Self.stroke(forHex: color)
        _cachedIsWhite = stroke.isWhite
        _cachedStrokeColor = stroke.color
        return stroke
    }

    /// Highlighter ink for `hex`: 40% opaque, or 55% for (near) white, which is drawn without multiply
    static func stroke(forHex hex: String) -> (color: CGColor, isWhite: Bool) {
        let (r, g, b) = FastColor.parseRGB(from: hex)
        let white = (r > 0.90 && g > 0.90 && b > 0.90)
        let alpha: CGFloat = white ? 0.55 : 0.40
        return (CGColor(srgbRed: r, green: g, blue: b, alpha: alpha), white)
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        HighlighterLayer(
            id: newID,
            points: points,
            color: color,
            strokeWidth: strokeWidth,
            zIndex: zIndex
        )
    }
}
