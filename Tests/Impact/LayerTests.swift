import Foundation
import AppKit
import Vision

enum LayerTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) throws {
        if !condition { throw Failure(description: "line \(line): \(message())") }
    }

    private static func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 0.001) -> Bool {
        abs(a - b) <= tolerance
    }

    private static func near(_ a: CGRect, _ b: CGRect, _ tolerance: CGFloat = 0.001) -> Bool {
        near(a.minX, b.minX, tolerance) && near(a.minY, b.minY, tolerance)
            && near(a.width, b.width, tolerance) && near(a.height, b.height, tolerance)
    }

    private static func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.001) -> Bool {
        near(a.x, b.x, tolerance) && near(a.y, b.y, tolerance)
    }

    // MARK: - Bitmap helpers

    /// An sRGB RGBA bitmap filled with `background` (y up, as Core Graphics draws)
    private final class Bitmap {
        let width: Int
        let height: Int
        let context: CGContext

        init(width: Int = 120, height: Int = 90, background: CGColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)) {
            self.width = width
            self.height = height
            context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(background)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }

        /// RGBA bytes of the pixel at user-space (x, y)
        func pixel(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let data = context.data!.assumingMemoryBound(to: UInt8.self)
            let i = ((height - 1 - y) * width + x) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]), Int(data[i + 3]))
        }

        /// A hash of every byte, to tell whether anything was drawn
        var digest: Int {
            let data = context.data!.assumingMemoryBound(to: UInt8.self)
            var h = 5381
            for k in 0..<(width * height * 4) { h = (h &* 33) ^ Int(data[k]) }
            return h
        }
    }

    /// A 10x10 checkerboard of colored cells
    private static func checkerImage(width: Int = 120, height: Int = 90) -> CGImage {
        let bitmap = Bitmap(width: width, height: height)
        for y in stride(from: 0, to: height, by: 10) {
            for x in stride(from: 0, to: width, by: 10) {
                let odd = (x / 10 + y / 10) % 2 == 1
                bitmap.context.setFillColor(odd ? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1) : CGColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1))
                bitmap.context.fill(CGRect(x: x, y: y, width: 10, height: 10))
            }
        }
        return bitmap.context.makeImage()!
    }

    private static func grayImage() -> CGImage {
        let ctx = CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 20, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: 0.5, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        return ctx.makeImage()!
    }

    private static func elementTypes(_ path: CGPath) -> [CGPathElementType] {
        var types: [CGPathElementType] = []
        path.applyWithBlock { types.append($0.pointee.type) }
        return types
    }

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        runColorAndShapeTests(testRunner: testRunner)
        runStrokeTests(testRunner: testRunner)
        runArrowCalloutCounterTests(testRunner: testRunner)
        runDimensionTests(testRunner: testRunner)
        runFilterGeometryTests(testRunner: testRunner)
        runFilterRenderingTests(testRunner: testRunner)
    }

    // MARK: - Colors, rectangles, ellipses

    private static func runColorAndShapeTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Layers - hex parsing reads six digits after an optional #") {
            try expect(FastColor.hexValue24("#FF3B30") == 0xFF3B30, "with #")
            try expect(FastColor.hexValue24("ff3b30") == 0xFF3B30, "lowercase without #")
            try expect(FastColor.hexValue24("#1234567") == 0x123456, "extra digits ignored")
            try expect(FastColor.hexValue24("#ABC") == nil, "short form unsupported")
            try expect(FastColor.hexValue24("#12345G") == nil, "invalid digit")
            try expect(FastColor.hexValue24("") == nil && FastColor.hexValue24("#") == nil, "empty")
            let red = FastColor.parseRGB(from: "#FF0080")
            try expect(red.r == 1.0 && red.g == 0.0 && near(red.b, 128.0 / 255.0), "components \(red)")
            let fallback = FastColor.parseRGB(from: "nope")
            try expect(fallback.r == 1.0 && fallback.g == 0.2 && fallback.b == 0.2, "fallback red")
        }

        testRunner("Layers - border ring hit test treats tiny rects as solid") {
            let r = CGRect(x: 0, y: 0, width: 100, height: 100)
            try expect(ringContains(r, point: CGPoint(x: 0, y: 50), catchment: 10), "on the border")
            try expect(ringContains(r, point: CGPoint(x: -9, y: 50), catchment: 10), "just outside the border")
            try expect(!ringContains(r, point: CGPoint(x: 50, y: 50), catchment: 10), "hollow center")
            try expect(!ringContains(r, point: CGPoint(x: -11, y: 50), catchment: 10), "beyond the catchment")
            try expect(ringContains(CGRect(x: 0, y: 0, width: 10, height: 10), point: CGPoint(x: 5, y: 5), catchment: 10), "tiny rect center")
            try expect(ringContains(CGRect(x: 100, y: 100, width: -100, height: -100), point: CGPoint(x: 0, y: 50), catchment: 10), "negative size is standardized")
        }

        testRunner("Layers - span helpers drag, center and normalize") {
            try expect(draggedSpan(0, 10, side: -1, to: 4) == (4, 10), "min side")
            try expect(draggedSpan(0, 10, side: 1, to: 4) == (0, 4), "max side")
            try expect(draggedSpan(0, 10, side: 0, to: 4) == (0, 10), "untouched")
            try expect(centeredSpan((0, 10), length: 4) == (3, 7), "centered")
            try expect(spanRect((10, 0), (5, 6)) == CGRect(x: 0, y: 5, width: 10, height: 4), "normalized with a 4pt minimum")
        }

        testRunner("Layers - rectangle handles resize their sides") {
            let r = CGRect(x: 10, y: 20, width: 100, height: 50)
            let cases: [(Int, CGPoint, CGRect)] = [
                (0, CGPoint(x: 0, y: 0), CGRect(x: 0, y: 0, width: 110, height: 70)),
                (1, CGPoint(x: 999, y: 0), CGRect(x: 10, y: 0, width: 100, height: 70)),
                (2, CGPoint(x: 150, y: 0), CGRect(x: 10, y: 0, width: 140, height: 70)),
                (3, CGPoint(x: 150, y: 999), CGRect(x: 10, y: 20, width: 140, height: 50)),
                (4, CGPoint(x: 150, y: 100), CGRect(x: 10, y: 20, width: 140, height: 80)),
                (5, CGPoint(x: 999, y: 100), CGRect(x: 10, y: 20, width: 100, height: 80)),
                (6, CGPoint(x: 0, y: 100), CGRect(x: 0, y: 20, width: 110, height: 80)),
                (7, CGPoint(x: 0, y: 999), CGRect(x: 0, y: 20, width: 110, height: 50)),
                (9, CGPoint(x: 0, y: 0), r),
                (-1, CGPoint(x: 0, y: 0), r),
                (4, CGPoint(x: 0, y: 0), CGRect(x: 0, y: 0, width: 10, height: 20)), // dragged past the opposite corner
                (3, CGPoint(x: 11, y: 0), CGRect(x: 10, y: 20, width: 4, height: 50)) // minimum width
            ]
            for (handle, point, expected) in cases {
                let got = RectangleLayer.resizedRect(r, handle: handle, to: point)
                try expect(got == expected, "handle \(handle): \(got) != \(expected)")
            }
            let layer = RectangleLayer(rect: r, strokeWidth: 4)
            let before = layer.getBoundingBox()
            layer.updateHandle(index: 4, to: CGPoint(x: 210, y: 120))
            try expect(layer.rect == CGRect(x: 10, y: 20, width: 200, height: 100), "layer rect \(layer.rect)")
            try expect(layer.getBoundingBox().width > before.width, "bounding box refreshed")
        }

        testRunner("Layers - rectangle hit test: filled anywhere, outlines near the border") {
            let outline = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 100, height: 100), strokeWidth: 4, fillStyle: .outline)
            try expect(outline.contains(point: CGPoint(x: 0, y: 50)), "border")
            try expect(!outline.contains(point: CGPoint(x: 50, y: 50)), "outline center")
            try expect(!outline.contains(point: CGPoint(x: 300, y: 300)), "far away")
            for style in [ShapeFillStyle.solid, .striped] {
                let filled = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 100, height: 100), fillStyle: style)
                try expect(filled.contains(point: CGPoint(x: 50, y: 50)), "\(style) center")
                try expect(!filled.contains(point: CGPoint(x: -5, y: 50)), "\(style) outside the rect")
            }
            let tiny = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10))
            try expect(tiny.contains(point: CGPoint(x: 5, y: 5)), "tiny outline center")
        }

        testRunner("Layers - rectangle draws outline, solid and striped fills") {
            let rect = CGRect(x: 20, y: 20, width: 80, height: 50)
            func render(_ style: ShapeFillStyle) -> Bitmap {
                let bitmap = Bitmap()
                RectangleLayer(rect: rect, cornerRadius: 0, color: "#FF0000", strokeWidth: 4, fillStyle: style).draw(in: bitmap.context, scale: 1)
                return bitmap
            }
            let outline = render(.outline)
            let edge = outline.pixel(20, 45)
            try expect(edge.r > 200 && edge.g < 80, "outline edge is red \(edge)")
            try expect(outline.pixel(60, 45) == (255, 255, 255, 255), "outline center untouched")

            let solid = render(.solid)
            let tint = solid.pixel(60, 45)
            try expect(tint.r > 200 && tint.g < 230 && tint.g > 120, "solid center tinted \(tint)")

            let striped = render(.striped)
            var stripes = 0, clear = 0
            for x in 30..<90 {
                let p = striped.pixel(x, 45)
                if p.g < 240 { stripes += 1 } else { clear += 1 }
            }
            try expect(stripes > 0 && clear > 0, "stripes alternate (\(stripes) striped, \(clear) clear)")
        }

        testRunner("Layers - ellipse hit test and ring math") {
            try expect(EllipseLayer.ellipseValue(dx: 3, dy: 4, rx: 6, ry: 8) == 0.5, "normalized value")
            try expect(EllipseLayer.ellipseRingContains(dx: 50, dy: 0, rx: 50, ry: 30, catchment: 10), "on the outline")
            try expect(!EllipseLayer.ellipseRingContains(dx: 0, dy: 0, rx: 50, ry: 30, catchment: 10), "hollow center")
            try expect(!EllipseLayer.ellipseRingContains(dx: 70, dy: 0, rx: 50, ry: 30, catchment: 10), "outside the catchment")
            try expect(EllipseLayer.ellipseRingContains(dx: 0, dy: 0, rx: 8, ry: 30, catchment: 10), "too thin for a hollow center")

            let outline = EllipseLayer(rect: CGRect(x: 0, y: 0, width: 100, height: 60), strokeWidth: 4)
            try expect(outline.contains(point: CGPoint(x: 100, y: 30)), "outline edge")
            try expect(!outline.contains(point: CGPoint(x: 50, y: 30)), "outline center")
            try expect(!outline.contains(point: CGPoint(x: 500, y: 30)), "far away")
            let solid = EllipseLayer(rect: CGRect(x: 0, y: 0, width: 100, height: 60), fillStyle: .solid)
            try expect(solid.contains(point: CGPoint(x: 50, y: 30)), "solid center")
            try expect(!solid.contains(point: CGPoint(x: 2, y: 2)), "solid corner outside the oval")
            let flat = EllipseLayer(rect: CGRect(x: 0, y: 0, width: 0, height: 60))
            try expect(!flat.contains(point: CGPoint(x: 0, y: 30)), "zero width")
        }

        testRunner("Layers - ellipse handles resize one side; circles stay round") {
            let r = CGRect(x: 0, y: 0, width: 100, height: 50)
            let cases: [(Int, CGPoint, Bool, CGRect)] = [
                (0, CGPoint(x: 999, y: -10), false, CGRect(x: 0, y: -10, width: 100, height: 60)),
                (1, CGPoint(x: 120, y: 999), false, CGRect(x: 0, y: 0, width: 120, height: 50)),
                (0, CGPoint(x: 999, y: -10), true, CGRect(x: 20, y: -10, width: 60, height: 60)),
                (1, CGPoint(x: 120, y: 999), true, CGRect(x: 0, y: -35, width: 120, height: 120)),
                (2, CGPoint(x: 999, y: 80), true, CGRect(x: 10, y: 0, width: 80, height: 80)),
                (3, CGPoint(x: -20, y: 999), true, CGRect(x: -20, y: -35, width: 120, height: 120)),
                (7, CGPoint(x: -20, y: 999), true, r)
            ]
            for (handle, point, circle, expected) in cases {
                let got = EllipseLayer.resizedRect(r, handle: handle, to: point, perfectCircle: circle)
                try expect(got == expected, "handle \(handle) circle \(circle): \(got) != \(expected)")
            }
            let layer = EllipseLayer(rect: r, isPerfectCircle: true)
            layer.updateHandle(index: 2, to: CGPoint(x: 0, y: 80))
            try expect(layer.rect == CGRect(x: 10, y: 0, width: 80, height: 80), "layer rect \(layer.rect)")
        }
    }

    // MARK: - Pen and highlighter

    private static func runStrokeTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Layers - smoothed stroke path extends and rebuilds its curve") {
            var smoothed = SmoothedStrokePath()
            let line = smoothed.path(through: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0)])
            try expect(elementTypes(line) == [.moveToPoint, .addLineToPoint], "two points draw a line")
            let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0), CGPoint(x: 20, y: 10), CGPoint(x: 30, y: 0)]
            let three = smoothed.path(through: Array(pts.prefix(3)))
            try expect(elementTypes(three) == [.moveToPoint, .addQuadCurveToPoint, .addQuadCurveToPoint, .addLineToPoint], "three points: \(elementTypes(three))")
            let four = smoothed.path(through: pts)
            try expect(elementTypes(four).filter { $0 == .addQuadCurveToPoint }.count == 3, "extended by one curve")
            try expect(near(four.currentPoint, CGPoint(x: 30, y: 0)), "ends on the last point")
            // Fewer points than the cached curve: rebuilt from scratch, same as a fresh path
            let shrunk = smoothed.path(through: Array(pts.prefix(3)))
            var fresh = SmoothedStrokePath()
            try expect(shrunk == fresh.path(through: Array(pts.prefix(3))), "rebuilt curve matches a fresh one")
            smoothed.translate(by: CGPoint(x: 5, y: 5))
            let moved = smoothed.path(through: Array(pts.prefix(3)).map { CGPoint(x: $0.x + 5, y: $0.y + 5) })
            try expect(near(moved.boundingBoxOfPath, shrunk.boundingBoxOfPath.offsetBy(dx: 5, dy: 5)), "translated curve")
        }

        testRunner("Layers - stroke geometry bounds and distances") {
            try expect(StrokeGeometry.bounds(of: [], padding: 2) == nil, "no points")
            let b = StrokeGeometry.bounds(of: [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: -5), CGPoint(x: 4, y: 20)], padding: 2)
            try expect(b == CGRect(x: -2, y: -7, width: 14, height: 29), "bounds \(String(describing: b))")
            let a = CGPoint(x: 0, y: 0), e = CGPoint(x: 10, y: 0)
            try expect(StrokeGeometry.segmentDistanceSq(from: CGPoint(x: 5, y: 3), a, e) == 9, "perpendicular")
            try expect(StrokeGeometry.segmentDistanceSq(from: CGPoint(x: 13, y: 4), a, e) == 25, "past the end")
            try expect(StrokeGeometry.segmentDistanceSq(from: CGPoint(x: -3, y: 4), a, e) == 25, "before the start")
            try expect(StrokeGeometry.segmentDistanceSq(from: CGPoint(x: 3, y: 4), a, a) == 25, "degenerate segment")
            let poly = [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
            try expect(StrokeGeometry.polylineContains(poly, point: CGPoint(x: 105, y: 50), threshold: 6), "near the last segment")
            try expect(!StrokeGeometry.polylineContains(poly, point: CGPoint(x: 50, y: 50), threshold: 6), "away from all segments")
            try expect(!StrokeGeometry.polylineContains([], point: .zero, threshold: 6), "no points")
            try expect(StrokeGeometry.polylineContains([CGPoint(x: 1, y: 1)], point: CGPoint(x: 4, y: 5), threshold: 5), "dot within")
            try expect(!StrokeGeometry.polylineContains([CGPoint(x: 1, y: 1)], point: CGPoint(x: 5, y: 5), threshold: 5), "dot outside")
        }

        testRunner("Layers - pen bounds, hit test and point editing") {
            let empty = PenLayer()
            try expect(empty.getBoundingBox() == .zero && !empty.contains(point: .zero), "empty pen")
            let pen = PenLayer(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], strokeWidth: 4)
            let box = pen.getBoundingBox()
            try expect(box == CGRect(x: -10, y: -10, width: 120, height: 20), "padded by stroke + 6: \(box)")
            try expect(pen.getBoundingBox() == box, "cached")
            try expect(pen.contains(point: CGPoint(x: 50, y: 9)), "within 10pt of the stroke")
            try expect(!pen.contains(point: CGPoint(x: 50, y: 11)), "too far")
            pen.appendPoint(CGPoint(x: 100, y: 50))
            try expect(pen.getBoundingBox().maxY == 60, "append extends the bounds")
            try expect(pen.contains(point: CGPoint(x: 100, y: 40)), "new segment is hit")
            pen.updateHandle(index: 2, to: CGPoint(x: 0, y: 80))
            try expect(pen.points[2] == CGPoint(x: 0, y: 80) && pen.getBoundingBox().maxY == 90, "point moved")
            pen.updateHandle(index: 3, to: .zero)
            pen.updateHandle(index: -1, to: .zero)
            try expect(pen.points.count == 3 && pen.points[0] == .zero && pen.points[2] == CGPoint(x: 0, y: 80), "out of range ignored")
            let dot = PenLayer(points: [CGPoint(x: 5, y: 5)])
            try expect(dot.contains(point: CGPoint(x: 10, y: 10)) && !dot.contains(point: CGPoint(x: 14, y: 14)), "dot")
        }

        testRunner("Layers - highlighter bounds, hit test and point editing") {
            let empty = HighlighterLayer()
            try expect(empty.getBoundingBox() == .zero && !empty.contains(point: .zero), "empty highlighter")
            let hl = HighlighterLayer(points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], strokeWidth: 20)
            try expect(hl.getBoundingBox() == CGRect(x: -14, y: -14, width: 128, height: 28), "padded by half the width + 4")
            try expect(hl.contains(point: CGPoint(x: 50, y: 13)), "within 14pt")
            try expect(hl.contains(point: CGPoint(x: 50, y: -13.9)), "within 14pt above")
            try expect(!hl.contains(point: CGPoint(x: 113, y: 13)), "inside the box, past the cap")
            hl.updateHandle(index: 1, to: CGPoint(x: 0, y: 100))
            try expect(hl.points[1] == CGPoint(x: 0, y: 100) && hl.getBoundingBox().maxY == 114, "point moved")
            hl.updateHandle(index: 2, to: .zero)
            try expect(hl.points.count == 2 && hl.points[1] == CGPoint(x: 0, y: 100), "out of range ignored")
            let dot = HighlighterLayer(points: [CGPoint(x: 5, y: 5)], strokeWidth: 20)
            try expect(dot.contains(point: CGPoint(x: 15, y: 5)) && !dot.contains(point: CGPoint(x: 15, y: 15)), "dot")
        }

        testRunner("Layers - highlighter ink: white painted normally, colors multiplied") {
            let white = HighlighterLayer.stroke(forHex: "#FFFFFF")
            try expect(white.isWhite && white.color.alpha == 0.55, "white")
            try expect(HighlighterLayer.stroke(forHex: "#F0F0F0").isWhite, "near white")
            let gray = HighlighterLayer.stroke(forHex: "#E0E0E0")
            try expect(!gray.isWhite && gray.color.alpha == 0.40, "light gray is ink")
            let yellow = HighlighterLayer.stroke(forHex: "#FFCC00")
            try expect(!yellow.isWhite && yellow.color.alpha == 0.40, "yellow")

            let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let onBlack = Bitmap(background: black)
            let yellowLine = HighlighterLayer(points: [CGPoint(x: 10, y: 30), CGPoint(x: 100, y: 30)], color: "#FFCC00", strokeWidth: 20)
            yellowLine.draw(in: onBlack.context, scale: 1)
            yellowLine.draw(in: onBlack.context, scale: 1) // cached ink
            try expect(onBlack.pixel(50, 30) == (0, 0, 0, 255), "multiplied over black stays black \(onBlack.pixel(50, 30))")

            let whiteDot = HighlighterLayer(points: [CGPoint(x: 50, y: 60)], color: "#FFFFFF", strokeWidth: 20)
            let dotBitmap = Bitmap(background: black)
            whiteDot.draw(in: dotBitmap.context, scale: 1)
            let p = dotBitmap.pixel(50, 60)
            try expect(p.r > 120 && p.r < 160 && p.r == p.g, "white dot painted at 55% \(p)")
            try expect(dotBitmap.pixel(50, 80) == (0, 0, 0, 255), "outside the dot")

            let onWhite = Bitmap()
            yellowLine.draw(in: onWhite.context, scale: 1)
            let y = onWhite.pixel(50, 30)
            try expect(y.r == 255 && y.b < 170 && y.b > 140, "yellow over white \(y)")
            let before = onWhite.digest
            HighlighterLayer().draw(in: onWhite.context, scale: 1)
            try expect(onWhite.digest == before, "no points draw nothing")
        }
    }

    // MARK: - Arrow, callout, counter

    private static func runArrowCalloutCounterTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Layers - arrow too short or non-finite has no outline") {
            let short = ArrowLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 2, y: 3))
            try expect(short.pathForArrow().isEmpty, "short arrow")
            try expect(short.pathForArrow() === short.pathForArrow(), "empty path cached")
            try expect(short.getBoundingBox().width >= 32, "bounds fall back to the points")
            let infinite = ArrowLayer(start: .zero, end: CGPoint(x: CGFloat.infinity, y: 0))
            try expect(infinite.pathForArrow().isEmpty, "infinite length")
        }

        testRunner("Layers - arrow outline: single head tapers, double head has two") {
            let standard = ArrowLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 200, y: 0), strokeWidth: 4, headType: .filled)
            let path = standard.pathForArrow()
            try expect(!path.isEmpty && path === standard.pathForArrow(), "cached outline")
            try expect(path.contains(CGPoint(x: 100, y: 0)) && path.contains(CGPoint(x: 195, y: 0)), "shaft and head")
            try expect(path.contains(CGPoint(x: 170, y: 12)), "barb near the end")
            try expect(!path.contains(CGPoint(x: 30, y: 12)), "narrow tail")
            try expect(!path.contains(CGPoint(x: 100, y: 30)), "beside the shaft")
            try expect(near(path.boundingBoxOfPath.maxX, 200), "tip at the end")

            let double = ArrowLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 200, y: 0), strokeWidth: 4, headType: .biDirectional)
            let both = double.pathForArrow()
            try expect(both.contains(CGPoint(x: 30, y: 12)) && both.contains(CGPoint(x: 170, y: -12)), "heads at both ends")
            try expect(both.contains(CGPoint(x: 100, y: 0)) && !both.contains(CGPoint(x: 100, y: 12)), "thin middle")
            try expect(near(both.boundingBoxOfPath.minX, 0) && near(both.boundingBoxOfPath.maxX, 200), "tips at both ends")

            let curved = ArrowLayer(start: CGPoint(x: 0, y: 0), control: CGPoint(x: 100, y: -100), end: CGPoint(x: 200, y: 0), headType: .standard)
            try expect(curved.pathForArrow().boundingBoxOfPath.minY < -40, "follows the bend")
            try expect(curved.pathForArrow().contains(curved.bendHandle), "bend handle on the outline")
        }

        testRunner("Layers - arrow dimensions scale with length") {
            let single = ArrowLayer.ArrowDimensions(arcLength: 200, strokeWidth: 4, biDirectional: false)
            let double = ArrowLayer.ArrowDimensions(arcLength: 200, strokeWidth: 4, biDirectional: true)
            try expect(near(single.headWidth, single.headLength * 1.16), "head proportions")
            try expect(single.shaftStartWidth < single.shaftEndWidth, "single head tapers")
            try expect(double.shaftStartWidth == double.shaftEndWidth, "double head is even")
            let tiny = ArrowLayer.ArrowDimensions(arcLength: 20, strokeWidth: 4, biDirectional: true)
            try expect(near(tiny.headLength, 20 * 0.35), "short arrows cap the head by length: \(tiny.headLength)")
            let long = ArrowLayer.ArrowDimensions(arcLength: 5000, strokeWidth: 4, biDirectional: false)
            try expect(long.headLength <= 43.0 && long.headLength > 42.0, "long arrows reach the maximum head")
        }

        testRunner("Layers - callout keeps the beak edge when the text grows") {
            func check(tipOffset: (CGRect) -> CGPoint, edge: (CGRect) -> CGFloat, name: String) throws {
                let c = CalloutLayer(text: "Hi", origin: CGPoint(x: 200, y: 200), tailTip: .zero)
                c.tailTip = tipOffset(c.bodyRect)
                let before = c.bodyRect
                let tip = c.tailTip
                c.text = "A considerably longer line of text\nwith a second line"
                let after = c.bodyRect
                try expect(after.width > before.width && after.height > before.height, "\(name): body grew")
                try expect(near(edge(after), edge(before)), "\(name): edge stayed \(edge(before)) -> \(edge(after))")
                try expect(c.tailTip == tip, "\(name): tip never moves")
            }
            try check(tipOffset: { CGPoint(x: $0.midX, y: $0.maxY + 40) }, edge: { $0.maxY }, name: "bottom")
            try check(tipOffset: { CGPoint(x: $0.midX, y: $0.minY - 40) }, edge: { $0.minY }, name: "top")
            try check(tipOffset: { CGPoint(x: $0.maxX + 200, y: $0.midY) }, edge: { $0.maxX }, name: "right")
            try check(tipOffset: { CGPoint(x: $0.minX - 200, y: $0.midY) }, edge: { $0.minX }, name: "left")

            let same = CalloutLayer(text: "a", origin: CGPoint(x: 10, y: 10), tailTip: CGPoint(x: 0, y: -100))
            let origin = same.origin
            same.text = "b" // both narrower than the minimum width: same size, so the body stays
            try expect(near(same.origin, origin), "same size keeps the origin")
        }

        testRunner("Layers - callout shoulder leads and outline") {
            let ahead = CalloutLayer.shoulderLeads(tipU: 100, b1: 40, b2: 60, base: 20, fillet: 5)
            try expect(near(ahead.0, 18.2) && ahead.1 == 5, "tip ahead \(ahead)")
            let farAhead = CalloutLayer.shoulderLeads(tipU: 200, b1: 40, b2: 60, base: 20, fillet: 5)
            try expect(farAhead.0 == 25, "lead capped at the base \(farAhead)")
            let behind = CalloutLayer.shoulderLeads(tipU: 10, b1: 40, b2: 60, base: 20, fillet: 5)
            try expect(behind.0 == 5 && near(behind.1, 16), "tip behind \(behind)")
            let within = CalloutLayer.shoulderLeads(tipU: 50, b1: 40, b2: 60, base: 20, fillet: 5)
            try expect(within.0 == 7.5 && within.1 == 7.5, "tip within \(within)")

            for tip in [CGPoint(x: 400, y: 30), CGPoint(x: 0, y: 200), CGPoint(x: 120, y: -150)] {
                let c = CalloutLayer(text: "Note", origin: CGPoint(x: 100, y: 0), tailTip: tip)
                let path = c.pathForCallout()
                try expect(path === c.pathForCallout(), "cached")
                try expect(path.contains(CGPoint(x: c.bodyRect.midX, y: c.bodyRect.midY)), "body inside")
                let box = path.boundingBoxOfPath
                try expect(box.insetBy(dx: -2, dy: -2).contains(tip), "beak reaches the tip \(tip) in \(box)")
            }
        }

        testRunner("Layers - callout tip dragged inside the body is pushed out") {
            let frame = CGRect(x: 0, y: 0, width: 100, height: 50)
            try expect(CalloutLayer.tipPushedOut(of: frame, from: CGPoint(x: 50, y: 45), gap: 8) == CGPoint(x: 50, y: 58), "bottom")
            try expect(CalloutLayer.tipPushedOut(of: frame, from: CGPoint(x: 50, y: 3), gap: 8) == CGPoint(x: 50, y: -8), "top")
            try expect(CalloutLayer.tipPushedOut(of: frame, from: CGPoint(x: 2, y: 25), gap: 8) == CGPoint(x: -8, y: 25), "left")
            try expect(CalloutLayer.tipPushedOut(of: frame, from: CGPoint(x: 97, y: 25), gap: 8) == CGPoint(x: 108, y: 25), "right")

            let c = CalloutLayer(text: "Note", origin: CGPoint(x: 0, y: 0), tailTip: CGPoint(x: 20, y: 100))
            c.updateHandle(index: 1, to: CGPoint(x: 500, y: 500))
            try expect(c.tailTip == CGPoint(x: 20, y: 100), "only handle 0 exists")
            c.updateHandle(index: 0, to: CGPoint(x: 300, y: 300))
            try expect(c.tailTip == CGPoint(x: 300, y: 300), "outside the body: placed as is")
            let body = c.bodyRect
            c.updateHandle(index: 0, to: CGPoint(x: body.midX, y: body.maxY - 1))
            try expect(c.tailTip == CGPoint(x: body.midX, y: body.maxY + CalloutLayer.minBeakLength), "pushed below \(c.tailTip)")
        }

        testRunner("Layers - counter hit test covers the badge and its pointer") {
            let counter = CounterLayer(center: CGPoint(x: 100, y: 100), radius: 16)
            try expect(counter.contains(point: CGPoint(x: 100, y: 100)), "center")
            try expect(counter.contains(point: CGPoint(x: 119, y: 100)), "within the 4pt margin")
            try expect(!counter.contains(point: CGPoint(x: 121, y: 100)), "inside the box, outside the badge")
            try expect(!counter.contains(point: CGPoint(x: 300, y: 300)), "far away")
            let angle = counter.pointerAngle
            let alongPointer = CGPoint(x: 100 + 22 * cos(angle), y: 100 + 22 * sin(angle))
            try expect(counter.contains(point: alongPointer), "on the pointer, beyond the circle margin")
        }
    }

    // MARK: - Ruler badge

    private static func runDimensionTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Layers - ruler badge centered on long rulers, beside short ones") {
            let pill = CGSize(width: 40, height: 16)
            let long = DimensionLayer.badgeRect(pill: pill, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 200, y: 0))
            try expect(long == CGRect(x: 80, y: -8, width: 40, height: 16), "centered \(long)")

            let s = CGPoint(x: 100, y: 100), e = CGPoint(x: 110, y: 100)
            try expect(DimensionLayer.badgeRect(pill: pill, start: s, end: e) == CGRect(x: 85, y: 73, width: 40, height: 16), "above without bounds")
            let below = DimensionLayer.badgeRect(pill: pill, start: s, end: e, within: CGRect(x: 0, y: 80, width: 300, height: 300))
            try expect(below == CGRect(x: 85, y: 111, width: 40, height: 16), "below when above is cut off \(below)")
            let slid = DimensionLayer.badgeRect(pill: pill, start: s, end: e, within: CGRect(x: 90, y: 0, width: 300, height: 300))
            try expect(slid == CGRect(x: 90, y: 73, width: 40, height: 16), "slid inside \(slid)")
            let best = DimensionLayer.badgeRect(pill: pill, start: s, end: e, within: CGRect(x: 80, y: 60, width: 20, height: 20))
            try expect(best == CGRect(x: 49, y: 64, width: 40, height: 16), "most visible when nothing fits \(best)")
            let empty = DimensionLayer.badgeRect(pill: pill, start: s, end: e, within: .zero)
            try expect(empty == CGRect(x: 85, y: 73, width: 40, height: 16), "empty bounds ignored")

            let vertical = DimensionLayer.badgeRect(pill: pill, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 100, y: 108))
            try expect(vertical == CGRect(x: 111, y: 96, width: 40, height: 16), "right of a vertical ruler \(vertical)")
            let dot = DimensionLayer.badgeRect(pill: pill, start: s, end: s)
            try expect(dot == CGRect(x: 80, y: 73, width: 40, height: 16), "zero length treated as horizontal \(dot)")

            try expect(DimensionLayer.absoluteDirection(dx: 3, dy: -4, length: 5) == CGPoint(x: 0.6, y: 0.8), "folded direction")
            try expect(DimensionLayer.absoluteDirection(dx: 0, dy: 0, length: 0) == CGPoint(x: 1, y: 0), "degenerate")
            let candidates = DimensionLayer.sideCandidates(pill: pill, start: s, end: e, centered: CGRect(x: 85, y: 92, width: 40, height: 16))
            try expect(candidates.map { $0.1 } == [true, true, false, false], "above/below first for horizontal rulers")
        }
    }

    // MARK: - Filter geometry

    private static func runFilterGeometryTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Layers - filter rect hit test picks the topmost border") {
            let f = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 50, y: 50, width: 100, height: 100)], strokeWidth: 4)
            try expect(f.rectIndex(at: CGPoint(x: 0, y: 50)) == 0, "first border")
            try expect(f.rectIndex(at: CGPoint(x: 50, y: 50)) == 1, "shared corner: topmost wins")
            try expect(f.rectIndex(at: CGPoint(x: 25, y: 25)) == nil, "hollow center")
            try expect(f.rectIndex(at: CGPoint(x: 75, y: 75)) == nil, "inside both")
            try expect(f.contains(point: CGPoint(x: 150, y: 100)) && !f.contains(point: CGPoint(x: 400, y: 400)), "contains")
            let tiny = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)])
            try expect(tiny.rectIndex(at: CGPoint(x: 5, y: 5)) == 0, "tiny rect grabbable anywhere")
        }

        testRunner("Layers - filter move: selected or last rect with its text, else everything") {
            let a = CGRect(x: 0, y: 0, width: 50, height: 50), b = CGRect(x: 100, y: 0, width: 50, height: 50)
            let textA = CGRect(x: 10, y: 10, width: 20, height: 5), textB = CGRect(x: 110, y: 10, width: 20, height: 5)
            let f = FilterLayer(rects: [a, b], selectedRectIndex: 0)
            f.detectedTextRects = [textA, textB]
            f.move(by: CGPoint(x: 5, y: 7))
            try expect(f.rects == [a.offsetBy(dx: 5, dy: 7), b], "selected moved \(f.rects)")
            try expect(f.detectedTextRects == [textA.offsetBy(dx: 5, dy: 7), textB], "its text moved")

            let last = FilterLayer(rects: [a, b])
            last.move(by: CGPoint(x: 1, y: 1))
            try expect(last.rects == [a, b.offsetBy(dx: 1, dy: 1)], "last rect by default")

            let all = FilterLayer(rects: [a, b], selectedRectIndex: 5)
            all.detectedTextRects = [textA]
            all.move(by: CGPoint(x: 2, y: 0))
            try expect(all.rects == [a.offsetBy(dx: 2, dy: 0), b.offsetBy(dx: 2, dy: 0)], "stale selection moves all")
            try expect(all.detectedTextRects == [textA.offsetBy(dx: 2, dy: 0)], "and all text")
            let none = FilterLayer()
            none.move(by: CGPoint(x: 3, y: 3))
            try expect(none.rects.isEmpty && none.getBoundingBox() == .zero, "no rects")
        }

        testRunner("Layers - filter handles resize against the opposite corner") {
            let r = CGRect(x: 10, y: 20, width: 100, height: 50)
            let cases: [(Int, CGPoint, CGRect)] = [
                (0, CGPoint(x: 0, y: 0), CGRect(x: 0, y: 0, width: 110, height: 70)),
                (1, CGPoint(x: 999, y: 30), CGRect(x: 10, y: 30, width: 100, height: 40)),
                (2, CGPoint(x: 150, y: 10), CGRect(x: 10, y: 10, width: 140, height: 60)),
                (3, CGPoint(x: 5, y: 999), CGRect(x: 5, y: 20, width: 5, height: 50)),
                (4, CGPoint(x: 200, y: 100), CGRect(x: 10, y: 20, width: 190, height: 80)),
                (5, CGPoint(x: 999, y: 21), CGRect(x: 10, y: 20, width: 100, height: 4)),
                (6, CGPoint(x: 0, y: 100), CGRect(x: 0, y: 20, width: 110, height: 80)),
                (7, CGPoint(x: 50, y: 999), CGRect(x: 50, y: 20, width: 60, height: 50))
            ]
            for (handle, point, expected) in cases {
                let f = FilterLayer(rects: [r])
                f.updateHandle(index: handle, to: point)
                try expect(f.rects == [expected], "handle \(handle): \(f.rects) != \(expected)")
            }
            let two = FilterLayer(rects: [r, r])
            two.updateHandle(index: 8, to: .zero)
            try expect(two.rects == [r, CGRect(x: 0, y: 0, width: 110, height: 70)], "handle 8 is the second rect's first")
            two.updateHandle(index: 99, to: .zero)
            try expect(two.rects.count == 2 && two.rects[0] == r, "no such rect")
            try expect(FilterLayer.anchorCorner(of: r, handle: -1) == CGPoint(x: 110, y: 70), "unknown handle anchors bottom-right")
        }

        testRunner("Layers - spotlight hole paths and overlap detection") {
            try expect(FilterLayer.roundedPath(CGRect(x: 0, y: 0, width: 0, height: 5), cornerRadius: 6) == nil, "empty rect")
            let small = FilterLayer.roundedPath(CGRect(x: 0, y: 0, width: 10, height: 4), cornerRadius: 6)
            try expect(small?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 10, height: 4), "radius clamped to the rect")
            let holes = FilterLayer.holesPath([CGRect(x: 0, y: 0, width: 10, height: 10), CGRect(x: 0, y: 0, width: 0, height: 5), CGRect(x: 20, y: 20, width: 5, height: 5)], cornerRadius: 2)
            try expect(holes.contains(CGPoint(x: 5, y: 5)) && holes.contains(CGPoint(x: 22, y: 22)), "both holes")
            try expect(!holes.contains(CGPoint(x: 15, y: 15)), "gap between holes")

            let a = CGRect(x: 0, y: 0, width: 10, height: 10)
            try expect(!FilterLayer.hasOverlap([]) && !FilterLayer.hasOverlap([a]), "fewer than two")
            try expect(!FilterLayer.hasOverlap([a, a.offsetBy(dx: 20, dy: 0)]), "apart")
            try expect(FilterLayer.hasOverlap([a, a.offsetBy(dx: 5, dy: 5)]), "overlapping")
            try expect(FilterLayer.hasOverlap([a, a.offsetBy(dx: 50, dy: 0), a.offsetBy(dx: 55, dy: 0)]), "a later pair overlaps")
        }

        testRunner("Layers - filter areas, padding, crops and color spaces") {
            let f = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)])
            try expect(f.filterTargetRects == f.rects, "rects by default")
            f.isTextOnlyMode = true
            try expect(f.filterTargetRects == f.rects, "text-only before any text is found")
            f.detectedTextRects = [CGRect(x: 1, y: 1, width: 3, height: 3)]
            try expect(f.filterTargetRects == f.detectedTextRects, "found text")

            let image = CGRect(x: 0, y: 0, width: 100, height: 100)
            try expect(FilterLayer.filterableArea(of: CGRect(x: -10, y: -10, width: 12, height: 50), in: image) == nil, "too thin")
            try expect(FilterLayer.filterableArea(of: CGRect(x: -10, y: -10, width: 20, height: 20), in: image) == CGRect(x: 0, y: 0, width: 10, height: 10), "clipped")
            try expect(FilterLayer.paddedFilterRect(around: CGRect(x: 50, y: 50, width: 10, height: 10), in: image) == CGRect(x: 18, y: 18, width: 74, height: 74), "32pt margin")
            try expect(FilterLayer.paddedFilterRect(around: CGRect(x: 0, y: 0, width: 10, height: 10), in: image) == CGRect(x: 0, y: 0, width: 42, height: 42), "kept inside the image")

            let checker = checkerImage()
            try expect(FilterLayer.crop(checker, to: CGRect(x: 0, y: 0, width: 0.5, height: 10)) == nil, "sub-pixel crop")
            try expect(FilterLayer.crop(checker, to: CGRect(x: 0, y: 0, width: 30, height: 20))?.width == 30, "crop")
            try expect(FilterLayer.workingColorSpace(of: checker).name == CGColorSpace.sRGB, "own RGB space")
            try expect(FilterLayer.workingColorSpace(of: grayImage()).model == .rgb, "gray falls back to sRGB")

            let crop = FilterLayer.crop(checker, to: CGRect(x: 0, y: 0, width: 40, height: 40))!
            let mosaic = FilterLayer.pixelated(crop, size: CGSize(width: 40, height: 40), blockSize: 8, colorSpace: FilterLayer.workingColorSpace(of: crop))
            try expect(mosaic?.width == 5 && mosaic?.height == 5, "downscaled by the block size")
            let blur = FilterLayer.blurred(crop, size: CGSize(width: 40, height: 40), radius: 4, colorSpace: FilterLayer.workingColorSpace(of: crop))
            try expect(blur?.width == 40 && blur?.height == 40, "blur keeps the size")
        }

        testRunner("Layers - recognized text converted to image pixels and filtered by area") {
            let boxes = [CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1), CGRect(x: 0.8, y: 0.0, width: 0.1, height: 0.1)]
            let size = CGSize(width: 200, height: 100)
            let found = FilterLayer.textRects(normalizedBoxes: boxes, imageSize: size, within: [CGRect(x: 0, y: 0, width: 50, height: 50)])
            try expect(found.count == 1 && near(found[0], CGRect(x: 20, y: 10, width: 40, height: 10)), "top-left text kept \(found)")
            try expect(FilterLayer.textRects(normalizedBoxes: boxes, imageSize: size, within: []).isEmpty, "no areas")
            let request = VNRecognizeTextRequest()
            try expect(FilterLayer.detectedTextRects(from: request, error: nil, imageSize: size, within: []) == nil, "no results")
            let error = NSError(domain: "LayerTests", code: 1)
            try expect(FilterLayer.detectedTextRects(from: request, error: error, imageSize: size, within: []) == nil, "failed")

            let off = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)])
            var called = false
            off.performVisionTextDetection(in: checkerImage()) { called = true }
            try expect(called && off.detectedTextRects.isEmpty, "text-only off completes at once")
        }
    }

    // MARK: - Filter rendering

    private static func runFilterRenderingTests(testRunner: (String, () throws -> Void) -> Void) {
        let canvas = CGRect(x: 0, y: 0, width: 120, height: 90)

        testRunner("Layers - spotlight outlines only in spotlight mode") {
            let green = Bitmap()
            FilterLayer(rects: [CGRect(x: 20, y: 20, width: 60, height: 40), .zero], filterMode: .spotlight, color: "#00FF00", strokeWidth: 4, cornerRadius: 0)
                .draw(in: green.context, scale: 1)
            let edge = green.pixel(20, 40)
            try expect(edge.g > 200 && edge.r < 100, "green outline \(edge)")
            try expect(green.pixel(50, 40) == (255, 255, 255, 255), "inside untouched")

            let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let white = Bitmap(background: black)
            FilterLayer(rects: [CGRect(x: 20, y: 20, width: 60, height: 40)], filterMode: .spotlight, color: "", strokeWidth: 4, cornerRadius: 0)
                .draw(in: white.context, scale: 1)
            let w = white.pixel(20, 40)
            try expect(w.r > 200 && w.g > 200 && w.b > 200, "no color means white \(w)")

            let blur = Bitmap()
            let before = blur.digest
            FilterLayer(rects: [CGRect(x: 20, y: 20, width: 60, height: 40)], filterMode: .gaussian).draw(in: blur.context, scale: 1)
            try expect(blur.digest == before, "blur has no outline")
        }

        testRunner("Layers - spotlight mask darkens outside the holes, overlaps stay clear") {
            let apart = Bitmap()
            FilterLayer(rects: [CGRect(x: 10, y: 10, width: 30, height: 30), CGRect(x: 70, y: 40, width: 30, height: 30)], filterMode: .spotlight, cornerRadius: 0)
                .applyFilter(to: checkerImage(), canvasBounds: canvas, in: apart.context)
            try expect(apart.pixel(25, 25) == (255, 255, 255, 255) && apart.pixel(85, 55) == (255, 255, 255, 255), "holes clear")
            let dark = apart.pixel(55, 5)
            try expect(dark.r > 110 && dark.r < 145, "outside darkened by half \(dark)")

            let overlapping = Bitmap()
            FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40), CGRect(x: 30, y: 30, width: 40, height: 40)], filterMode: .spotlight, cornerRadius: 0)
                .applyFilter(to: checkerImage(), canvasBounds: canvas, in: overlapping.context)
            try expect(overlapping.pixel(40, 40) == (255, 255, 255, 255), "overlap not re-darkened")
            try expect(overlapping.pixel(20, 20) == (255, 255, 255, 255) && overlapping.pixel(60, 60) == (255, 255, 255, 255), "both holes clear")
            try expect(overlapping.pixel(100, 80).r < 145, "outside darkened")

            let none = Bitmap()
            let before = none.digest
            FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40)], filterMode: .spotlight).applyFilter(to: checkerImage(), canvasBounds: .zero, in: none.context)
            try expect(none.digest == before, "empty canvas draws nothing")
        }

        testRunner("Layers - blur and pixelate filter the area and reuse cached results") {
            let source = checkerImage()
            for mode in [FilterMode.pixelate, .gaussian] {
                let f = FilterLayer(rects: [CGRect(x: 500, y: 500, width: 20, height: 20), CGRect(x: 15, y: 15, width: 40, height: 30)], filterMode: mode, intensity: 8)
                let plain = Bitmap()
                plain.context.draw(source, in: canvas)
                let filtered = Bitmap()
                filtered.context.draw(source, in: canvas)
                f.applyFilter(to: source, canvasBounds: canvas, in: filtered.context)
                try expect(filtered.digest != plain.digest, "\(mode): the area changed")
                try expect(filtered.pixel(100, 80) == plain.pixel(100, 80), "\(mode): outside untouched")
                try expect(f.cachedFilterCount(from: source) == 1, "\(mode): one result cached (off-image rect skipped)")

                f.move(by: CGPoint(x: 2, y: 1)) // small nudge: still inside the padded result
                f.applyFilter(to: source, canvasBounds: canvas, in: filtered.context)
                try expect(f.cachedFilterCount(from: source) == 1, "\(mode): nudge reuses the cached result")
                f.intensity = 12
                f.applyFilter(to: source, canvasBounds: canvas, in: filtered.context)
                try expect(f.cachedFilterCount(from: source) == 2, "\(mode): new intensity filters again")
                f.dropCachedFilters(notFrom: checkerImage())
                try expect(f.cachedFilterCount(from: source) == 0, "\(mode): dropped")
            }
        }

        testRunner("Layers - filter cache evicts old results and replaces covered ones") {
            let wide = checkerImage(width: 1200, height: 60)
            let wideCanvas = CGRect(x: 0, y: 0, width: 1200, height: 60)
            let areas = (0..<10).map { CGRect(x: CGFloat($0) * 110 + 5, y: 20, width: 10, height: 10) }
            let f = FilterLayer(rects: areas, filterMode: .pixelate, intensity: 6)
            let bitmap = Bitmap(width: 1200, height: 60)
            f.applyFilter(to: wide, canvasBounds: wideCanvas, in: bitmap.context)
            try expect(f.cachedFilterCount(from: wide) == 8, "limited to 8 results: \(f.cachedFilterCount(from: wide))")
            try expect(f.cachedFilterBytes > 0, "bytes tracked")

            let covering = FilterLayer(rects: [CGRect(x: 5, y: 20, width: 10, height: 10)], filterMode: .pixelate, intensity: 6)
            covering.applyFilter(to: wide, canvasBounds: wideCanvas, in: bitmap.context)
            covering.rects = [CGRect(x: 0, y: 0, width: 200, height: 60)]
            covering.applyFilter(to: wide, canvasBounds: wideCanvas, in: bitmap.context)
            try expect(covering.cachedFilterCount(from: wide) == 1, "a covering result replaces the smaller one")
            covering.filterMode = .gaussian
            covering.applyFilter(to: wide, canvasBounds: wideCanvas, in: bitmap.context)
            try expect(covering.cachedFilterCount(from: wide) == 2, "another mode is cached separately")

            let textOnly = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 100, height: 60)], filterMode: .pixelate, isTextOnlyMode: true)
            textOnly.detectedTextRects = [CGRect(x: 600, y: 10, width: 30, height: 10)]
            textOnly.applyFilter(to: wide, canvasBounds: wideCanvas, in: bitmap.context)
            let clone = textOnly.clone(withID: UUID()) as? FilterLayer
            try expect(clone?.cachedFilterCount(from: wide) == 1, "text area filtered, cache shared with clones")
        }
    }
}
