import Foundation
import CoreGraphics
import AppKit

public final class ArrowLayer: AnnotationLayer {
    public let id: UUID
    public let type: LayerType = .arrow
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String {
        didSet { _cachedStrokeColor = nil }
    }
    public var strokeWidth: CGFloat {
        didSet { invalidateCache() }
    }

    public var start: CGPoint {
        didSet { invalidateCache() }
    }
    public var control: CGPoint { // Midpoint quadratic Bezier control point
        didSet { invalidateCache() }
    }
    public var end: CGPoint {
        didSet { invalidateCache() }
    }
    public var headType: ArrowHeadType {
        didSet { invalidateCache() }
    }

    public var relativeControl: (u: CGFloat, v: CGFloat) = (u: 0.5, v: 0.0)

    /// The bend handle: the curve's midpoint, always on the arrow. The Bezier `control` point itself sits
    /// off the curve (twice as far from the chord), so it is never shown and never grows the canvas.
    public var bendHandle: CGPoint {
        CGPoint(
            x: 0.25 * start.x + 0.5 * control.x + 0.25 * end.x,
            y: 0.25 * start.y + 0.5 * control.y + 0.25 * end.y
        )
    }

    /// The control point that puts the curve's midpoint at `point`
    public func control(forBendHandleAt point: CGPoint) -> CGPoint {
        CGPoint(
            x: 2.0 * point.x - (start.x + end.x) / 2.0,
            y: 2.0 * point.y - (start.y + end.y) / 2.0
        )
    }

    // MARK: - Fast Performance Caches
    private var _cachedBoundingBox: CGRect?
    private var _cachedPath: CGPath?
    private var _cachedStrokeColor: CGColor?

    @inline(__always)
    private func invalidateCache() {
        _cachedBoundingBox = nil
        _cachedPath = nil
    }

    public init(
        id: UUID = UUID(),
        start: CGPoint,
        control: CGPoint? = nil,
        end: CGPoint,
        color: String = "#FF3B30",
        strokeWidth: CGFloat = 4.0,
        headType: ArrowHeadType = .filled,
        zIndex: Int = 0
    ) {
        self.id = id
        self.start = start
        self.end = end
        let initialControl = control ?? CGPoint(x: (start.x + end.x) / 2.0, y: (start.y + end.y) / 2.0)
        self.control = initialControl
        self.color = color
        self.strokeWidth = strokeWidth
        self.headType = headType
        self.zIndex = zIndex
        self.updateRelativeControl()
    }

    public func updateRelativeControl() {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lenSq = dx * dx + dy * dy
        if lenSq > 0.001 {
            let u = ((control.x - start.x) * dx + (control.y - start.y) * dy) / lenSq
            let v = ((control.y - start.y) * dx - (control.x - start.x) * dy) / lenSq
            relativeControl = (u: u, v: v)
        } else {
            relativeControl = (u: 0.5, v: 0.0)
        }
    }

    // MARK: - Bounds Calculation

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        let box = computeBoundingBox()
        _cachedBoundingBox = box
        return box
    }

    /// The path's bounds padded around the ends and the bend handle; the padded points alone when the path is empty
    func computeBoundingBox() -> CGRect {
        let bounds = pathForArrow().boundingBoxOfPath
        let padding = max(strokeWidth * 2.0 + 8.0, 16.0)
        return Self.isDegenerate(bounds) ? handlesBox(padding: padding) : curveBox(bounds, padding: padding)
    }

    static func isDegenerate(_ bounds: CGRect) -> Bool {
        bounds.isNull || bounds.isEmpty || bounds.isInfinite
    }

    /// The box around start, end and the bend handle, at least `padding` from each
    private func handlesBox(padding: CGFloat) -> CGRect {
        let handle = bendHandle
        let minX = min(start.x, end.x, handle.x)
        let minY = min(start.y, end.y, handle.y)
        let maxX = max(start.x, end.x, handle.x)
        let maxY = max(start.y, end.y, handle.y)
        return CGRect(
            x: minX - padding,
            y: minY - padding,
            width: max(padding * 2, maxX - minX + padding * 2),
            height: max(padding * 2, maxY - minY + padding * 2)
        )
    }

    /// `bounds` padded, grown to cover a padded square around start, end and the bend handle
    private func curveBox(_ bounds: CGRect, padding: CGFloat) -> CGRect {
        var b = bounds.insetBy(dx: -padding, dy: -padding)
        b = b.union(CGRect(x: start.x - padding, y: start.y - padding, width: padding * 2, height: padding * 2))
        b = b.union(CGRect(x: end.x - padding, y: end.y - padding, width: padding * 2, height: padding * 2))
        let handle = bendHandle // on the curve: covers its handle without reaching into empty space
        return b.union(CGRect(x: handle.x - padding, y: handle.y - padding, width: padding * 2, height: padding * 2))
    }

    public func contains(point: CGPoint) -> Bool {
        guard getBoundingBox().contains(point) else { return false }
        let path = pathForArrow()
        if path.contains(point) { return true }
        let tolerance = max(strokeWidth, 8.0)
        let stroked = path.copy(strokingWithWidth: tolerance * 2.0, lineCap: .round, lineJoin: .round, miterLimit: 10.0)
        return stroked.contains(point)
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        nearestHandle([start, bendHandle, end], to: point, radius: radius)
    }

    public func move(by delta: CGPoint) {
        start = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
        control = CGPoint(x: control.x + delta.x, y: control.y + delta.y)
        end = CGPoint(x: end.x + delta.x, y: end.y + delta.y)
        invalidateCache()
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        switch index {
        case 0:
            start = point
            control = controlKeepingRelativeBend()
        case 1:
            control = control(forBendHandleAt: point)
            updateRelativeControl()
        case 2:
            end = point
            control = controlKeepingRelativeBend()
        default:
            break
        }
        invalidateCache()
    }

    /// The control point at `relativeControl` in the frame of the current start-end chord
    func controlKeepingRelativeBend() -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        return CGPoint(
            x: start.x + relativeControl.u * dx - relativeControl.v * dy,
            y: start.y + relativeControl.u * dy + relativeControl.v * dx
        )
    }

    // MARK: - Drawing

    /// The stroke color, cached per color
    private var resolvedStrokeColor: CGColor {
        _cachedStrokeColor ?? {
            let c = FastColor.shared.cgColor(hex: color)
            _cachedStrokeColor = c
            return c
        }()
    }

    /// The squared start-to-end distance
    private var chordLengthSq: CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        return dx * dx + dy * dy
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        guard chordLengthSq > 16.0 else { return }

        let path = pathForArrow()
        guard !path.isEmpty else { return }

        context.saveGState()

        let strokeColor = resolvedStrokeColor

        context.setFillColor(strokeColor)
        context.setStrokeColor(strokeColor)
        context.setLineWidth(1.8)
        context.setLineJoin(.round)
        context.setLineCap(.round)

        // Subtle natural shadow for depth and crispness
        context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)

        context.addPath(path)
        context.drawPath(using: .fillStroke)

        context.restoreGState()
    }

    public func pathForArrow() -> CGPath {
        if let cached = _cachedPath { return cached }
        // Too short to draw, or a non-finite length (the arc length check)
        let arcLength = drawableArcLength
        let path = arcLength > 4.0 ? headedPath(arcLength: arcLength) : CGMutablePath()
        _cachedPath = path
        return path
    }

    /// The curve's length; 0 when the chord is 4 points or shorter
    private var drawableArcLength: CGFloat {
        chordLengthSq > 16.0 ? approximateArcLength() : 0.0
    }

    /// The arrow outline for a curve `arcLength` long, with one head or two
    private func headedPath(arcLength: CGFloat) -> CGPath {
        let biDirectional = headType == .biDirectional
        let dims = ArrowDimensions(arcLength: arcLength, strokeWidth: strokeWidth, biDirectional: biDirectional)
        return biDirectional ? biDirectionalPath(dims) : singleHeadPath(dims)
    }

    /// Arrowhead and shaft sizes for a given curve length and stroke width
    struct ArrowDimensions {
        let arcLength: CGFloat
        let headLength: CGFloat
        let headWidth: CGFloat
        let shaftStartWidth: CGFloat
        let shaftEndWidth: CGFloat

        init(arcLength: CGFloat, strokeWidth: CGFloat, biDirectional: Bool) {
            let scale = max(0.5, strokeWidth / 4.0)
            let maxHeadLength: CGFloat = 43.0 * scale

            // Head length smoothly scales with arrow length up to maxHeadLength
            let targetHeadLength = min(
                maxHeadLength,
                max(8.0 * scale, maxHeadLength * (1.0 - exp(-pow(arcLength / (90.0 * scale), 0.7))))
            )
            let maxHeadRatio: CGFloat = biDirectional ? 0.35 : 0.38
            let headLength = min(arcLength * maxHeadRatio, targetHeadLength)
            self.arcLength = arcLength
            self.headLength = headLength
            // Equilateral triangle arrowhead (apex angle ≈ 60 degrees, base ≈ 1.16 * L)
            self.headWidth = headLength * 1.16

            // Shaft end width at arrowhead base
            let shaftEndWidth = max(3.0 * scale, headLength * 0.38)
            self.shaftEndWidth = shaftEndWidth
            // Shaft start width at tail (gentle taper for short arrows, reaching ~53% on long arrows)
            let taperFactor = min(0.85, max(0.53, 0.85 - 0.32 * min(1.0, arcLength / 350.0)))
            self.shaftStartWidth = biDirectional ? shaftEndWidth : max(2.5 * scale, shaftEndWidth * taperFactor)
        }
    }

    /// The four corners where an arrowhead meets the shaft: barbs (head width) and shaft edges (shaft end width)
    private struct HeadBase {
        let leftBarb: CGPoint
        let rightBarb: CGPoint
        let shaftLeft: CGPoint
        let shaftRight: CGPoint

        /// The head base `headLength` back from `tip` along the unit direction `t` (pointing at the tip)
        init(tip: CGPoint, tangent t: CGPoint, dims: ArrowDimensions) {
            let normal = CGPoint(x: -t.y, y: t.x)
            let center = CGPoint(x: tip.x - t.x * dims.headLength, y: tip.y - t.y * dims.headLength)
            let halfHeadW = dims.headWidth / 2.0
            let halfEndW = dims.shaftEndWidth / 2.0
            leftBarb = CGPoint(x: center.x + normal.x * halfHeadW, y: center.y + normal.y * halfHeadW)
            rightBarb = CGPoint(x: center.x - normal.x * halfHeadW, y: center.y - normal.y * halfHeadW)
            shaftLeft = CGPoint(x: center.x + normal.x * halfEndW, y: center.y + normal.y * halfEndW)
            shaftRight = CGPoint(x: center.x - normal.x * halfEndW, y: center.y - normal.y * halfEndW)
        }
    }

    /// Unit tangent of the curve at `t`
    private func unitTangent(at t: CGFloat) -> CGPoint {
        let angle = tangentAt(t: t)
        return CGPoint(x: cos(angle), y: sin(angle))
    }

    /// Approximate arc length along the quadratic Bezier curve
    private func approximateArcLength() -> CGFloat {
        let sampleSteps = 32
        var arcLength: CGFloat = 0.0
        var prevPt = start
        for i in 1...sampleSteps {
            let t = CGFloat(i) / CGFloat(sampleSteps)
            let pt = pointOnCurve(t: t)
            arcLength += hypot(pt.x - prevPt.x, pt.y - prevPt.y)
            prevPt = pt
        }
        return arcLength
    }

    /// The right and left shaft edges between `tStart` and `tEnd`: the given end points plus 23 samples
    /// between them, `width(frac)` wide at fraction `frac` of the way
    private func shaftEdges(
        tStart: CGFloat, tEnd: CGFloat,
        from startEdge: (right: CGPoint, left: CGPoint), to endEdge: (right: CGPoint, left: CGPoint),
        width: (CGFloat) -> CGFloat
    ) -> (right: [CGPoint], left: [CGPoint]) {
        let shaftSteps = 24
        var rightShaftPts: [CGPoint] = [startEdge.right]
        var leftShaftPts: [CGPoint] = [startEdge.left]
        rightShaftPts.reserveCapacity(shaftSteps + 1)
        leftShaftPts.reserveCapacity(shaftSteps + 1)

        for i in 1..<shaftSteps {
            let frac = CGFloat(i) / CGFloat(shaftSteps)
            let t = tStart + (tEnd - tStart) * frac
            let pt = pointOnCurve(t: t)
            let tan = tangentAt(t: t)
            let nx = -sin(tan)
            let ny = cos(tan)

            let h = width(frac) / 2.0
            rightShaftPts.append(CGPoint(x: pt.x - nx * h, y: pt.y - ny * h))
            leftShaftPts.append(CGPoint(x: pt.x + nx * h, y: pt.y + ny * h))
        }
        rightShaftPts.append(endEdge.right)
        leftShaftPts.append(endEdge.left)
        return (rightShaftPts, leftShaftPts)
    }

    /// Bidirectional: arrowhead at start and arrowhead at end, the shaft narrowest in the middle
    private func biDirectionalPath(_ dims: ArrowDimensions) -> CGPath {
        let endHead = HeadBase(tip: end, tangent: unitTangent(at: 1.0), dims: dims)
        let startTan = unitTangent(at: 0.0)
        let startHead = HeadBase(tip: start, tangent: CGPoint(x: -startTan.x, y: -startTan.y), dims: dims)
        // Seen from the start tip, its left and right swap
        let shaftLeftStart = startHead.shaftRight
        let shaftRightStart = startHead.shaftLeft

        let tHeadStart = min(0.40, dims.headLength / dims.arcLength)
        let tHeadEnd = max(tHeadStart + 0.05, 1.0 - (dims.headLength / dims.arcLength))
        let edges = shaftEdges(
            tStart: tHeadStart, tEnd: tHeadEnd,
            from: (shaftRightStart, shaftLeftStart), to: (endHead.shaftRight, endHead.shaftLeft)
        ) { frac in
            let u = abs(frac - 0.5) * 2.0
            return dims.shaftStartWidth * 0.7 + (dims.shaftEndWidth - dims.shaftStartWidth * 0.7) * u
        }

        let path = CGMutablePath()
        path.move(to: endHead.rightBarb)
        path.addLine(to: end)
        path.addLine(to: endHead.leftBarb)
        path.addLine(to: endHead.shaftLeft)
        for pt in edges.left.dropLast().reversed() {
            path.addLine(to: pt)
        }
        path.addLine(to: shaftLeftStart)
        path.addLine(to: startHead.rightBarb)
        path.addLine(to: start)
        path.addLine(to: startHead.leftBarb)
        path.addLine(to: shaftRightStart)
        for pt in edges.right.dropFirst() {
            path.addLine(to: pt)
        }
        path.addLine(to: endHead.shaftRight)
        path.closeSubpath()
        return path
    }

    /// Standard/Filled: flat tail at start, arrowhead at end, the shaft widening toward the head
    private func singleHeadPath(_ dims: ArrowDimensions) -> CGPath {
        let endHead = HeadBase(tip: end, tangent: unitTangent(at: 1.0), dims: dims)
        let startTan = unitTangent(at: 0.0)
        let halfStartW = dims.shaftStartWidth / 2.0
        // Normal at start: (-ty, tx)
        let shaftRightStart = CGPoint(x: start.x + startTan.y * halfStartW, y: start.y - startTan.x * halfStartW)
        let shaftLeftStart = CGPoint(x: start.x - startTan.y * halfStartW, y: start.y + startTan.x * halfStartW)

        let tEnd = max(0.05, 1.0 - (dims.headLength / dims.arcLength))
        let edges = shaftEdges(
            tStart: 0.0, tEnd: tEnd,
            from: (shaftRightStart, shaftLeftStart), to: (endHead.shaftRight, endHead.shaftLeft)
        ) { frac in
            dims.shaftStartWidth + (dims.shaftEndWidth - dims.shaftStartWidth) * frac
        }

        let path = CGMutablePath()
        path.move(to: shaftRightStart)
        for pt in edges.right.dropFirst() {
            path.addLine(to: pt)
        }
        path.addLine(to: endHead.rightBarb)
        path.addLine(to: end)
        path.addLine(to: endHead.leftBarb)
        path.addLine(to: endHead.shaftLeft)
        for pt in edges.left.dropLast().reversed() {
            path.addLine(to: pt)
        }
        // Flat butt cap at tail connects shaftLeftStart back to shaftRightStart
        path.closeSubpath()
        return path
    }

    // MARK: - Math Helpers

    private func pointOnCurve(t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        let u2 = u * u
        let ut2 = 2.0 * u * t
        let t2 = t * t
        let x = u2 * start.x + ut2 * control.x + t2 * end.x
        let y = u2 * start.y + ut2 * control.y + t2 * end.y
        return CGPoint(x: x, y: y)
    }

    private func tangentAt(t: CGFloat) -> CGFloat {
        // Derivative: B'(t) = 2(1-t)(control - start) + 2t(end - control)
        let u = 1.0 - t
        let dx = 2 * u * (control.x - start.x) + 2 * t * (end.x - control.x)
        let dy = 2 * u * (control.y - start.y) + 2 * t * (end.y - control.y)
        if dx * dx + dy * dy < 0.000001 {
            return atan2(end.y - start.y, end.x - start.x)
        }
        return atan2(dy, dx)
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        let cloned = ArrowLayer(
            id: newID,
            start: start,
            control: control,
            end: end,
            color: color,
            strokeWidth: strokeWidth,
            headType: headType,
            zIndex: zIndex
        )
        cloned.relativeControl = relativeControl
        return cloned
    }
}
