import Foundation
import AppKit

enum CanvasTests {
    // MARK: - Helpers

    private static func makeImage(width: Int = 400, height: Int = 300) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 40, width: 120, height: 80))
        return ctx.makeImage()!
    }

    /// A canvas in an offscreen window that is never ordered front (events map to canvas points)
    private final class Harness {
        let doc: EditorDocument
        let canvas: EditorCanvasView
        let window: NSWindow

        init(width: Int = 400, height: Int = 300) {
            doc = EditorDocument(image: CanvasTests.makeImage(width: width, height: height))
            canvas = EditorCanvasView(document: doc)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled],
                              backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
            window.contentView = content
            content.addSubview(canvas)
        }

        func location(_ p: CGPoint) -> NSPoint {
            let origin = doc.activeCanvasBounds.origin
            return canvas.convert(NSPoint(x: p.x - origin.x, y: p.y - origin.y), to: nil)
        }

        func mouse(_ type: NSEvent.EventType, _ p: CGPoint, clickCount: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: location(p), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: clickCount, pressure: type == .leftMouseUp ? 0.0 : 1.0)!
        }

        func key(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: isRepeat, keyCode: code)!
        }

        /// Press, optional drag steps, release
        func drag(_ points: [CGPoint]) {
            canvas.mouseDown(with: mouse(.leftMouseDown, points[0]))
            for p in points.dropFirst() {
                canvas.mouseDragged(with: mouse(.leftMouseDragged, p))
            }
            canvas.mouseUp(with: mouse(.leftMouseUp, points[points.count - 1]))
        }

        func click(_ p: CGPoint) {
            drag([p])
        }

        /// Draws the canvas overlay into a bitmap with a flipped CTM, like the real flipped view
        func render() -> [UInt8] {
            let w = Int(canvas.bounds.width), h = Int(canvas.bounds.height)
            var data = [UInt8](repeating: 0, count: w * h * 4)
            data.withUnsafeMutableBytes { buf in
                let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.translateBy(x: 0, y: CGFloat(h))
                ctx.scaleBy(x: 1, y: -1)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                canvas.drawAnnotations(canvas.bounds)
                NSGraphicsContext.restoreGraphicsState()
            }
            return data
        }

        /// Alpha at a canvas point of a render (canvas origin assumed at 0,0)
        func alpha(_ data: [UInt8], _ x: Int, _ y: Int) -> UInt8 {
            data[(y * Int(canvas.bounds.width) + x) * 4 + 3]
        }

        func close() {
            canvas.endCalloutEditingIfNeeded()
            window.close()
        }
    }

    private final class FakeSession: CalloutEditingSession {
        var ends = 0
        var reverts = 0
        func endCalloutEditing() { ends += 1 }
        func revertCalloutSession() { reverts += 1 }
    }

    private static func cmdKey(_ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = [.command], window: NSWindow? = nil) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    private static func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.001) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
    }

    private static func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.001 && abs(a.minY - b.minY) < 0.001 && abs(a.width - b.width) < 0.001 && abs(a.height - b.height) < 0.001
    }

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        runCalloutTextViewTests(testRunner)
        runPointerAndToolTests(testRunner)
        runDrawingTests(testRunner)
        runCreationTests(testRunner)
        runCursorTests(testRunner)
        runCropTests(testRunner)
        runKeyboardTests(testRunner)
        runEditingSessionTests(testRunner)
        runGestureGeometryTests(testRunner)
        runPressTests(testRunner)
        runDragTests(testRunner)
        runZoomTests(testRunner)
        runPlumbingTests(testRunner)
    }

    // MARK: - CalloutTextView

    @MainActor
    private static func runCalloutTextViewTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Callout editor maps keys to edit commands") {
            typealias C = CalloutTextView
            assert(C.editCommand(key: "z", isShift: false) == .revertSession)
            assert(C.editCommand(key: "z", isShift: true) == C.EditCommand.none)
            assert(C.editCommand(key: "c", isShift: false) == .copy)
            assert(C.editCommand(key: "x", isShift: false) == .cut)
            assert(C.editCommand(key: "v", isShift: false) == .paste)
            assert(C.editCommand(key: "a", isShift: false) == .selectAll)
            assert(C.editCommand(key: "c", isShift: true) == nil, "⇧⌘C is not copy")
            assert(C.editCommand(key: "q", isShift: false) == nil)
            for key in ["=", "+", "-", "_", "0", "1", "o"] {
                assert(C.editCommand(key: key, isShift: false) == .forwardToPanel, "\(key) goes to the panel")
                assert(C.editCommand(key: key, isShift: true) == .forwardToPanel, "⇧\(key) goes to the panel")
            }
        }

        testRunner("Canvas - Callout editor reads only plain ⌘ shortcuts from events") {
            assert(CalloutTextView.editCommand(for: cmdKey("c", 8)) == .copy)
            assert(CalloutTextView.editCommand(for: cmdKey("Z", 6, [.command, .shift])) == CalloutTextView.EditCommand.none)
            assert(CalloutTextView.editCommand(for: cmdKey("c", 8, [.command, .control])) == nil)
            assert(CalloutTextView.editCommand(for: cmdKey("c", 8, [.command, .option])) == nil)
            assert(CalloutTextView.editCommand(for: cmdKey("c", 8, [])) == nil)
        }

        testRunner("Canvas - Focused callout editor performs select all and session undo") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let editor = CalloutTextView()
            editor.frame = NSRect(x: 0, y: 0, width: 150, height: 40)
            window.contentView?.addSubview(editor)
            let session = FakeSession()
            editor.session = session
            editor.string = "hello"
            editor.setSelectedRange(NSRange(location: 5, length: 0))
            assert(window.makeFirstResponder(editor))

            assert(editor.performKeyEquivalent(with: cmdKey("a", 0, window: window)))
            assert(editor.selectedRange() == NSRange(location: 0, length: 5), "⌘A selects all text")

            assert(editor.performKeyEquivalent(with: cmdKey("z", 6, window: window)))
            assert(session.reverts == 1, "⌘Z reverts the whole session")
            assert(editor.performKeyEquivalent(with: cmdKey("z", 6, [.command, .shift], window: window)))
            assert(session.reverts == 1, "⇧⌘Z is swallowed without redo")

            // Zoom keys outside an editor panel are left to the default handling
            _ = editor.performKeyEquivalent(with: cmdKey("0", 29, window: window))
            assert(session.reverts == 1)

            // Not focused: the editor ignores the shortcut
            let other = NSView(frame: NSRect(x: 0, y: 60, width: 10, height: 10))
            window.contentView?.addSubview(other)
            editor.setSelectedRange(NSRange(location: 2, length: 0))
            assert(window.makeFirstResponder(nil))
            _ = editor.performKeyEquivalent(with: cmdKey("a", 0, window: window))
            assert(editor.selectedRange() == NSRange(location: 2, length: 0), "An unfocused editor does not select all")
            _ = editor.performKeyEquivalent(with: cmdKey("z", 6, window: window))
            assert(session.reverts == 1)
            window.close()
        }
    }

    // MARK: - Pointer tracking and tool changes

    @MainActor
    private static func runPointerAndToolTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Pointer point shifts with the elastic canvas origin") {
            assert(EditorCanvasView.shift(CGPoint(x: 10, y: 20), from: .zero, to: CGPoint(x: -30, y: -5)) == CGPoint(x: -20, y: 15))

            let doc = EditorDocument(image: makeImage())
            let canvas = EditorCanvasView(document: doc)
            // No window: the stored point is shifted by the origin delta
            canvas.mouseEntered(with: NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 100, y: 100), modifierFlags: [], timestamp: 0,
                                                         windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!)
            guard let before = canvas.currentMouseCanvasPoint else {
                throw NSError(domain: "CanvasTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "mouseEntered must track the pointer"])
            }
            let oldOrigin = doc.activeCanvasBounds.origin
            canvas.canvasBoundsDidChange()
            assert(canvas.currentMouseCanvasPoint == before, "An unchanged origin leaves the pointer alone")

            doc.addLayer(RectangleLayer(rect: CGRect(x: -80, y: -60, width: 30, height: 30)))
            let newOrigin = doc.activeCanvasBounds.origin
            assert(newOrigin.x < oldOrigin.x && newOrigin.y < oldOrigin.y, "A layer past the top-left grows the canvas")
            assert(canvas.currentMouseCanvasPoint == EditorCanvasView.shift(before, from: oldOrigin, to: newOrigin))
        }

        testRunner("Canvas - Pointer remap with a window follows the gesture or the live pointer") {
            let h = Harness()
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 50, y: 50)))
            // Mid-gesture the stored point only shifts
            h.doc.activeTool = .rectangle
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 50, y: 50)))
            let before = h.canvas.currentMouseCanvasPoint!
            let oldOrigin = h.doc.activeCanvasBounds.origin
            h.doc.layers.append(RectangleLayer(rect: CGRect(x: -80, y: -60, width: 30, height: 30)))
            h.doc.computeElasticBounds()
            let newOrigin = h.doc.activeCanvasBounds.origin
            assert(h.canvas.currentMouseCanvasPoint == EditorCanvasView.shift(before, from: oldOrigin, to: newOrigin))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 50, y: 50)))
            // At rest the live pointer decides: inside the visible canvas or nothing
            h.canvas.canvasBoundsDidChange()
            if let p = h.canvas.currentMouseCanvasPoint {
                assert(h.doc.activeCanvasBounds.insetBy(dx: -1, dy: -1).contains(p), "A live pointer maps inside the canvas")
            }
            h.close()
        }

        testRunner("Canvas - Tool change clears the crop selection and ends text editing for non-text tools") {
            assert(EditorCanvasView.isTextTool(.callout) && EditorCanvasView.isTextTool(.text) && EditorCanvasView.isTextTool(.arrowText))
            assert(!EditorCanvasView.isTextTool(.rectangle) && !EditorCanvasView.isTextTool(.select))

            let h = Harness()
            h.canvas.setCropSelection(CGRect(x: 10, y: 10, width: 100, height: 100))
            h.canvas.activeToolDidChange(.select)
            assert(h.canvas.cropSelection != nil, "Select keeps the crop selection")
            h.doc.activeTool = .rectangle
            assert(h.canvas.cropSelection == nil, "Another tool removes the crop selection")

            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Hi")
            h.doc.layers.append(callout)
            h.canvas.beginCalloutEditing(callout, isNew: false)
            h.doc.activeTool = .text
            assert(h.canvas.isEditingCallout, "Switching to a text tool keeps the session")
            h.doc.activeTool = .arrow
            assert(!h.canvas.isEditingCallout, "Switching to another tool ends the session")
            assert(h.doc.activeTool == .arrow && h.doc.selectedLayerIDs.isEmpty, "The chosen tool stays, nothing selected")
            assert(callout.text == "Hi" && !callout.isTextHidden)
            h.close()
        }

        testRunner("Canvas - Shift state follows modifier changes") {
            let h = Harness()
            h.canvas.updateShiftState(true)
            assert(h.canvas.isShiftPressed, "Shift is tracked without a gesture")
            h.canvas.updateShiftState(true)
            assert(h.canvas.isShiftPressed)
            h.canvas.activeCreatingLayer = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10))
            let flags = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber,
                                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56)!
            h.canvas.flagsChanged(with: flags)
            assert(!h.canvas.isShiftPressed, "Releasing shift mid-gesture is tracked")
            h.canvas.activeCreatingLayer = nil
            h.close()
        }
    }

    // MARK: - Drawing

    @MainActor
    private static func runDrawingTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Blur filter and spotlight helpers") {
            let visible = CGRect(x: 0, y: 0, width: 200, height: 200)
            let blur = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 50, height: 50)], filterMode: .gaussian)
            let pixelate = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 50, height: 50)], filterMode: .pixelate)
            let spot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 50, height: 50)], filterMode: .spotlight, cornerRadius: 3)
            let far = FilterLayer(rects: [CGRect(x: 500, y: 500, width: 50, height: 50)], filterMode: .gaussian)
            let hidden = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 50, height: 50)], filterMode: .gaussian)
            hidden.isVisible = false
            let rect = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 50, height: 50))
            assert(EditorCanvasView.visibleBlurFilter(blur, in: visible) === blur)
            assert(EditorCanvasView.visibleBlurFilter(spot, in: visible) == nil)
            assert(EditorCanvasView.visibleBlurFilter(far, in: visible) == nil)
            assert(EditorCanvasView.visibleBlurFilter(hidden, in: visible) == nil)
            assert(EditorCanvasView.visibleBlurFilter(rect, in: visible) == nil)
            assert(EditorCanvasView.isBlurFilter(blur) && EditorCanvasView.isBlurFilter(pixelate))
            assert(!EditorCanvasView.isBlurFilter(spot) && !EditorCanvasView.isBlurFilter(rect))

            assert(EditorCanvasView.spotlight(spot, adding: nil) === spot)
            let combined = EditorCanvasView.spotlight(spot, adding: CGRect(x: 100, y: 100, width: 20, height: 20))
            assert(combined !== spot && combined.rects.count == 2 && spot.rects.count == 1, "Adding a hole makes a copy")
            assert(combined.filterMode == .spotlight && combined.cornerRadius == 3)
        }

        testRunner("Canvas - Live spotlight and vector layer order") {
            let h = Harness()
            h.canvas.activeCreatingLayer = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)], filterMode: .gaussian)
            assert(h.canvas.liveSpotlight == nil)
            let live = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)], filterMode: .spotlight)
            h.canvas.activeCreatingLayer = live
            assert(h.canvas.liveSpotlight === live)

            let top = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 40), zIndex: 3)
            let bottom = EllipseLayer(rect: CGRect(x: 20, y: 20, width: 40, height: 40), zIndex: 1)
            let hidden = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 40))
            hidden.isVisible = false
            let offscreen = RectangleLayer(rect: CGRect(x: 300, y: 250, width: 40, height: 40))
            let draggedBlur = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40)], filterMode: .gaussian)
            let draggedSpot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40)], filterMode: .spotlight)
            h.doc.layers = [top, bottom, hidden, offscreen, draggedBlur, draggedSpot]
            let line = LineLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 30, y: 30), zIndex: 2)
            h.canvas.activeCreatingLayer = line
            h.canvas.activeDraggingLayer = draggedBlur
            var ids = h.canvas.vectorLayersToDraw(visibleRect: CGRect(x: 0, y: 0, width: 100, height: 100)).map { $0.id }
            assert(ids == [draggedSpot.id, bottom.id, line.id, top.id], "Visible layers by zIndex, live included, dragged blur skipped")
            h.canvas.activeDraggingLayer = draggedSpot
            h.canvas.activeCreatingLayer = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)], filterMode: .pixelate)
            ids = h.canvas.vectorLayersToDraw(visibleRect: CGRect(x: 0, y: 0, width: 100, height: 100)).map { $0.id }
            assert(ids == [draggedBlur.id, draggedSpot.id, bottom.id, top.id], "A live blur is not a vector layer")
            h.canvas.activeCreatingLayer = nil
            h.canvas.activeDraggingLayer = nil
            h.close()
        }

        testRunner("Canvas - Rendering draws layers, spotlight overlays and blur highlights") {
            let h = Harness(width: 200, height: 200)
            let empty = h.render()
            assert(!empty.contains(where: { $0 != 0 }), "Nothing to draw leaves the overlay transparent")

            // Live blur: a translucent highlight inside its rect only
            h.canvas.activeCreatingLayer = FilterLayer(rects: [CGRect(x: 50, y: 50, width: 100, height: 100), .zero], filterMode: .gaussian)
            var px = h.render()
            assert(h.alpha(px, 100, 100) > 0 && h.alpha(px, 10, 10) == 0, "A live blur shows a highlight over its area")
            h.canvas.activeCreatingLayer = nil

            // Blur being moved: highlight instead of the blurred image
            let blur = FilterLayer(rects: [CGRect(x: 50, y: 50, width: 100, height: 100)], filterMode: .gaussian)
            h.doc.layers = [blur]
            h.canvas.activeDraggingLayer = blur
            px = h.render()
            assert(h.alpha(px, 100, 100) > 0 && h.alpha(px, 10, 10) == 0)
            h.canvas.activeDraggingLayer = nil
            px = h.render()
            assert(h.alpha(px, 100, 100) > 0, "A blur filter draws its blurred image")

            // Live spotlight with no spotlight layer: dims around the hole
            h.doc.layers = []
            h.canvas.activeCreatingLayer = FilterLayer(rects: [CGRect(x: 50, y: 50, width: 100, height: 100)], filterMode: .spotlight)
            px = h.render()
            assert(h.alpha(px, 10, 10) > 0, "The live spotlight dims outside its hole")

            // Existing spotlight combined with the live hole
            let spot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 30, height: 30)], filterMode: .spotlight)
            h.doc.layers = [spot]
            px = h.render()
            assert(h.alpha(px, 190, 190) > 0 && spot.rects.count == 1, "Combining draws a copy, the layer keeps its holes")
            h.canvas.activeCreatingLayer = nil
            px = h.render()
            assert(h.alpha(px, 190, 190) > 0)

            // Spotlight tool with no spotlight yet: the empty overlay dims everything
            h.doc.activeTool = .spotlight
            h.doc.layers = []
            px = h.render()
            assert(h.alpha(px, 100, 100) > 0, "The spotlight tool dims the whole canvas")
            h.doc.activeTool = .select
            h.close()
        }

        testRunner("Canvas - Rendering selection handles, hover outline and brush preview") {
            let h = Harness(width: 200, height: 200)
            let text = TextLayer(text: "Hi", center: CGPoint(x: 100, y: 150))
            let counter = CounterLayer(center: CGPoint(x: 150, y: 50))
            let arrow = ArrowLayer(start: CGPoint(x: 20, y: 100), end: CGPoint(x: 80, y: 100))
            h.doc.layers = [text, counter, arrow]
            let plain = h.render()
            h.doc.selectedLayerIDs = [text.id, counter.id, arrow.id]
            let selected = h.render()
            assert(plain != selected, "Selection handles are drawn")

            h.doc.selectedLayerIDs = []
            h.canvas.hoverOutlineLayer = arrow
            assert(h.canvas.hoverOutlineTarget(selectedLayers: []) === arrow)
            assert(h.canvas.hoverOutlineTarget(selectedLayers: [arrow]) == nil, "A selected layer gets handles, not a hover outline")
            let hovered = h.render()
            assert(hovered != plain, "The hover outline is drawn")
            arrow.isVisible = false
            assert(h.canvas.hoverOutlineTarget(selectedLayers: []) == nil)
            arrow.isVisible = true
            h.canvas.hoverOutlineLayer = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10))
            assert(h.canvas.hoverOutlineTarget(selectedLayers: []) == nil, "A layer no longer in the document has no outline")
            h.canvas.hoverOutlineLayer = nil

            // Brush outline follows the pointer with the pen tool
            h.doc.layers = []
            h.doc.activeTool = .pen
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 60, y: 60)))
            var px = h.render()
            assert(h.alpha(px, 60, 60) > 0, "The pen shows its brush outline at the pointer")
            h.canvas.activeCreatingLayer = PenLayer(points: [CGPoint(x: 0, y: 0)])
            px = h.render()
            assert(h.alpha(px, 60, 60) == 0, "No brush outline while drawing")
            h.canvas.activeCreatingLayer = nil
            h.doc.activeTool = .highlighter
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 120, y: 120)))
            px = h.render()
            assert(h.alpha(px, 120, 120) > 0 && h.alpha(px, 60, 60) == 0, "The outline moves with the pointer")
            h.canvas.mouseExited(with: h.mouse(.mouseMoved, CGPoint(x: 120, y: 120)))
            assert(h.canvas.currentMouseCanvasPoint == nil)
            px = h.render()
            assert(h.alpha(px, 120, 120) == 0, "No outline once the pointer left")
            h.doc.activeTool = .select
            h.close()
        }

        testRunner("Canvas - Handle points per layer kind") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 20))
            let ellipse = EllipseLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 20))
            let spot = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10), CGRect(x: 50, y: 50, width: 10, height: 10)],
                                   filterMode: .spotlight, selectedRectIndex: 1)
            let blur = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)], filterMode: .gaussian)
            let arrow = ArrowLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 40, y: 0))
            let line = LineLayer(start: CGPoint(x: 1, y: 2), end: CGPoint(x: 3, y: 4))
            let dim = DimensionLayer(start: CGPoint(x: 5, y: 6), end: CGPoint(x: 7, y: 8))
            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Hi")
            let counter = CounterLayer(center: CGPoint(x: 50, y: 50))
            assert(h.canvas.handlePoints(for: rect) == rect.getHandlePoints())
            assert(h.canvas.handlePoints(for: ellipse) == ellipse.getHandlePoints())
            assert(h.canvas.handlePoints(for: spot) == spot.getHandlePointsForSelected() && spot.getHandlePointsForSelected().count == 8)
            assert(h.canvas.handlePoints(for: blur) == blur.getHandlePoints())
            assert(h.canvas.handlePoints(for: arrow) == [arrow.start, arrow.bendHandle, arrow.end])
            assert(h.canvas.handlePoints(for: line) == [line.start, line.end])
            assert(h.canvas.handlePoints(for: dim) == [dim.start, dim.end])
            assert(h.canvas.handlePoints(for: TextLayer(text: "a", center: .zero)).isEmpty)
            assert(h.canvas.handlePoints(for: PenLayer(points: [.zero])).isEmpty)
            assert(h.canvas.handlePoints(for: HighlighterLayer(points: [.zero])).isEmpty)
            assert(h.canvas.handlePoints(for: callout) == [callout.tailTip])
            assert(h.canvas.handlePoints(for: counter) == EditorCanvasView.boxHandlePoints(counter.getBoundingBox()))
            h.doc.layers = [callout]
            h.canvas.beginCalloutEditing(callout, isNew: false)
            assert(h.canvas.handlePoints(for: callout).isEmpty, "The edited callout hides its handle")
            h.close()
        }

        testRunner("Canvas - Hover paths per layer kind") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 20), cornerRadius: 50)
            let rectPath = h.canvas.hoverPath(for: rect)!
            assert(near(rectPath.boundingBox, rect.rect), "Rounded rect outline (radius clamped)")
            assert(near(h.canvas.hoverPath(for: EllipseLayer(rect: CGRect(x: 0, y: 0, width: 30, height: 10)))!.boundingBox, CGRect(x: 0, y: 0, width: 30, height: 10)))
            let line = h.canvas.hoverPath(for: LineLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 20, y: 10)))!
            assert(near(line.boundingBox, CGRect(x: 0, y: 0, width: 20, height: 10)))
            let dim = h.canvas.hoverPath(for: DimensionLayer(start: CGPoint(x: 0, y: 50), end: CGPoint(x: 100, y: 50)))!
            assert(near(dim.boundingBox, CGRect(x: 0, y: 43, width: 100, height: 14)), "The ruler outline includes its end ticks")
            let counter = CounterLayer(center: CGPoint(x: 50, y: 50))
            assert(h.canvas.hoverPath(for: counter) != nil)
            let arrow = ArrowLayer(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 50, y: 0))
            assert(h.canvas.hoverPath(for: arrow) != nil)
            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Hi")
            assert(h.canvas.hoverPath(for: callout) != nil)
            let text = TextLayer(text: "Hi", center: CGPoint(x: 100, y: 100))
            assert(near(h.canvas.hoverPath(for: text)!.boundingBox, text.bodyRect))
            assert(h.canvas.hoverPath(for: PenLayer(points: [CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 30)])) != nil)
            let hl = HighlighterLayer(points: [CGPoint(x: 0, y: 0), CGPoint(x: 30, y: 30)])
            assert(EditorCanvasView.freehandHoverPath(hl) == nil || h.canvas.hoverPath(for: hl) != nil)
            assert(EditorCanvasView.isFreehand(hl) && !EditorCanvasView.isFreehand(text))
            assert(EditorCanvasView.strokeHoverPath(text) == nil && EditorCanvasView.shapeHoverPath(text) == nil)
            assert(EditorCanvasView.textHoverPath(rect) == nil)

            // Filters: blur never, spotlight its holes (just the hovered one when it has several)
            assert(h.canvas.hoverPath(for: FilterLayer(rects: [CGRect(x: 0, y: 0, width: 10, height: 10)], filterMode: .gaussian)) == nil)
            let spot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40), CGRect(x: 200, y: 200, width: 40, height: 40), .zero],
                                   filterMode: .spotlight)
            assert(near(h.canvas.hoverPath(for: spot)!.boundingBox, CGRect(x: 10, y: 10, width: 230, height: 230)), "No pointer: every hole")
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 201, y: 220)))
            assert(near(h.canvas.hoverPath(for: spot)!.boundingBox, CGRect(x: 200, y: 200, width: 40, height: 40)), "The hole whose border is under the pointer")
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 120, y: 120)))
            assert(near(h.canvas.hoverPath(for: spot)!.boundingBox, CGRect(x: 10, y: 10, width: 230, height: 230)), "Between holes: all of them")
            assert(h.canvas.hoverPath(for: FilterLayer(rects: [.zero], filterMode: .spotlight)) == nil, "Empty holes draw nothing")
            assert(EditorCanvasView.roundedRectPath(CGRect(x: 0, y: 0, width: 10, height: 4), cornerRadius: -3).boundingBox == CGRect(x: 0, y: 0, width: 10, height: 4))
            h.close()
        }
    }

    // MARK: - Creating layers (mouse-up)

    @MainActor
    private static func runCreationTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Creation size rules per layer kind") {
            typealias V = EditorCanvasView
            assert(!V.isValidCreationSize(ArrowLayer(start: .zero, end: CGPoint(x: 9, y: 0))))
            assert(V.isValidCreationSize(ArrowLayer(start: .zero, end: CGPoint(x: 6, y: 8))))
            assert(!V.isValidCreationSize(RectangleLayer(rect: CGRect(x: 0, y: 0, width: 5, height: 50))))
            assert(V.isValidCreationSize(RectangleLayer(rect: CGRect(x: 0, y: 0, width: 6, height: 6))))
            assert(!V.isValidCreationSize(EllipseLayer(rect: CGRect(x: 0, y: 0, width: 50, height: 5))))
            assert(V.isValidCreationSize(EllipseLayer(rect: CGRect(x: 0, y: 0, width: 6, height: 6))))
            assert(!V.isValidCreationSize(LineLayer(start: .zero, end: CGPoint(x: 5, y: 0))))
            assert(V.isValidCreationSize(LineLayer(start: .zero, end: CGPoint(x: 6, y: 0))))
            assert(!V.isValidCreationSize(DimensionLayer(start: .zero, end: .zero)))
            assert(V.isValidCreationSize(DimensionLayer(start: .zero, end: CGPoint(x: 1, y: 0))))
            assert(!V.isValidCreationSize(FilterLayer(rects: [], filterMode: .gaussian)))
            assert(!V.isValidCreationSize(FilterLayer(rects: [CGRect(x: 0, y: 0, width: 5, height: 9)], filterMode: .gaussian)))
            assert(V.isValidCreationSize(FilterLayer(rects: [CGRect(x: 0, y: 0, width: 6, height: 6)], filterMode: .spotlight)))
            assert(!V.isValidCreationSize(PenLayer(points: [])))
            assert(V.isValidCreationSize(PenLayer(points: [.zero])))
            assert(!V.isValidCreationSize(HighlighterLayer(points: [])))
            assert(V.isValidCreationSize(HighlighterLayer(points: [.zero])))
            assert(V.isValidCreationSize(CounterLayer(center: .zero)), "Kinds without a rule are always kept")
            assert(V.distanceSquared(CGPoint(x: 1, y: 1), CGPoint(x: 4, y: 5)) == 25)
        }

        testRunner("Canvas - Arrow text box sits behind the arrow start") {
            let c = EditorCanvasView.arrowTextCenter(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 200, y: 100), bodySize: CGSize(width: 40, height: 20))
            assert(near(c, CGPoint(x: 68, y: 100)), "Half width plus a 12 pt gap to the left")
            let v = EditorCanvasView.arrowTextCenter(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 100, y: 0), bodySize: CGSize(width: 40, height: 20))
            assert(near(v, CGPoint(x: 100, y: 122)), "Half height plus the gap below an upward arrow")
        }

        testRunner("Canvas - Mouse-up commits shapes, drops tiny ones, adds counters") {
            let h = Harness()
            h.doc.activeTool = .rectangle
            h.drag([CGPoint(x: 50, y: 50), CGPoint(x: 52, y: 52)])
            assert(h.doc.layers.isEmpty && h.canvas.activeCreatingLayer == nil, "A tiny rectangle is dropped")
            h.drag([CGPoint(x: 50, y: 50), CGPoint(x: 80, y: 70), CGPoint(x: 120, y: 100)])
            assert(h.doc.layers.count == 1 && h.doc.layers[0] is RectangleLayer, "A drawn rectangle is kept")
            assert(h.doc.selectedLayerIDs == [h.doc.layers[0].id], "and selected")

            h.doc.activeTool = .counter
            let step = h.doc.counterStep
            h.click(CGPoint(x: 300, y: 200))
            let counter = h.doc.layers.last as? CounterLayer
            assert(counter != nil && h.doc.counterStep == counter!.value + 1 && h.doc.counterStep >= step)
            assert(h.doc.selectedLayerIDs == [counter!.id])
            h.close()
        }

        testRunner("Canvas - Mouse-up starts editing new callouts and text boxes") {
            let h = Harness()
            h.doc.activeTool = .text
            h.click(CGPoint(x: 200, y: 150))
            assert(h.doc.layers.last is TextLayer && h.canvas.isEditingCallout, "A text click opens an editor")
            h.canvas.endCalloutEditing()
            assert(h.doc.layers.isEmpty, "An empty new text box is removed when editing ends")

            h.doc.activeTool = .callout
            h.click(CGPoint(x: 200, y: 150))
            assert(h.doc.layers.last is CalloutLayer && h.canvas.isEditingCallout)
            h.canvas.calloutEditor?.insertText("Note", replacementRange: NSRange(location: NSNotFound, length: 0))
            h.canvas.endCalloutEditing()
            assert((h.doc.layers.last as? CalloutLayer)?.text == "Note")
            h.close()
        }

        testRunner("Canvas - Arrow + Text keeps the arrow and opens a text box") {
            let h = Harness()
            h.doc.activeTool = .arrowText
            h.drag([CGPoint(x: 100, y: 100), CGPoint(x: 101, y: 100), CGPoint(x: 103, y: 100)])
            assert(h.doc.layers.isEmpty, "A short arrow is dropped")
            h.drag([CGPoint(x: 200, y: 150), CGPoint(x: 250, y: 150), CGPoint(x: 300, y: 150)])
            assert(h.doc.layers.count == 2 && h.doc.layers[0] is ArrowLayer, "The arrow is kept")
            guard let text = h.doc.layers[1] as? TextLayer else {
                throw NSError(domain: "CanvasTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Arrow + Text must add a text box"])
            }
            let arrow = h.doc.layers[0] as! ArrowLayer
            let expected = EditorCanvasView.arrowTextCenter(start: arrow.start, end: arrow.end, bodySize: TextLayer.bodySize(for: ""))
            assert(h.canvas.isEditingCallout && near(CGPoint(x: text.bodyRect.midX, y: text.bodyRect.midY), expected, 1.0),
                   "Editing a text box placed beyond the arrow start, away from its end")
            assert(h.canvas.activeCreatingLayer == nil && h.canvas.activeDraggingLayer == nil)
            h.canvas.calloutEditor?.insertText("Label", replacementRange: NSRange(location: NSNotFound, length: 0))
            h.canvas.endCalloutEditing()
            h.doc.undo()
            assert(h.doc.layers.isEmpty, "Arrow and text undo as one step")
            h.close()
        }

        testRunner("Canvas - Spotlight holes join one spotlight; a click cancels the tool") {
            let h = Harness()
            h.doc.activeTool = .spotlight
            h.doc.layers = []
            h.drag([CGPoint(x: 20, y: 20), CGPoint(x: 60, y: 60), CGPoint(x: 80, y: 80)])
            guard let spot = h.doc.layers.first as? FilterLayer, spot.filterMode == .spotlight else {
                throw NSError(domain: "CanvasTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "A spotlight must be added"])
            }
            assert(spot.rects.count == 1 && spot.selectedRectIndex == 0)
            h.doc.activeTool = .spotlight
            h.drag([CGPoint(x: 200, y: 150), CGPoint(x: 260, y: 200), CGPoint(x: 300, y: 250)])
            assert(h.doc.layers.count == 1 && spot.rects.count == 2 && spot.selectedRectIndex == 1, "The second hole joins the spotlight")
            assert(h.doc.selectedLayerIDs == [spot.id])
            h.doc.activeTool = .spotlight
            h.click(CGPoint(x: 150, y: 250))
            assert(h.doc.activeTool == .select, "A click without a hole cancels the spotlight tool")
            assert(spot.rects.count == 2)
            h.close()
        }

        testRunner("Canvas - A press that never drags leaves no undo step") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 100, height: 80))
            h.doc.addLayer(rect)
            h.doc.selectedLayerIDs = []
            h.click(CGPoint(x: 100, y: 52))
            assert(h.doc.selectedLayerIDs == [rect.id], "The click selects")
            h.doc.undo()
            assert(h.doc.layers.isEmpty, "Undo goes straight back past the click to before the layer")
            h.close()
        }
    }

    // MARK: - Cursors

    @MainActor
    private static func runCursorTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Cursor tables for tools and handles") {
            typealias V = EditorCanvasView
            assert(V.cursorRectCursor(for: .select) === NSCursor.arrow)
            assert(V.cursorRectCursor(for: .callout) === NSCursor.iBeam)
            assert(V.cursorRectCursor(for: .text) === NSCursor.crosshair)
            assert(V.defaultCursor(for: .select) === NSCursor.arrow)
            assert(V.defaultCursor(for: .text) === NSCursor.iBeam && V.defaultCursor(for: .callout) === NSCursor.iBeam)
            assert(V.defaultCursor(for: .rectangle) === NSCursor.crosshair)
            let box: [NSCursor] = [.sleekResizeDiagonalNWSE, .sleekResizeUpDown, .sleekResizeDiagonalNESW, .sleekResizeLeftRight]
            for i in 0..<8 {
                assert(V.boxHandleCursor(i) === box[i % 4])
                assert(V.cursorForCropHandle(i) === box[i % 4])
            }
            assert(V.boxHandleCursor(-1) === NSCursor.sleekResizeDiagonalNWSE)
            assert(V.cursorForCropHandle(8) === NSCursor.sleekResizeLeftRight && V.cursorForCropHandle(-1) === NSCursor.sleekResizeLeftRight)
            assert(V.ellipseHandleCursor(0) === NSCursor.sleekResizeUpDown && V.ellipseHandleCursor(2) === NSCursor.sleekResizeUpDown)
            assert(V.ellipseHandleCursor(1) === NSCursor.sleekResizeLeftRight && V.ellipseHandleCursor(3) === NSCursor.sleekResizeLeftRight)
            assert(V.ellipseHandleCursor(7) === NSCursor.sleekResizeUpDown)
            assert(V.cursor(for: .handle(2)) === NSCursor.sleekResizeDiagonalNESW)
            assert(V.cursor(for: .inside) === NSCursor.sleekMove && V.cursor(for: .outside) === NSCursor.arrow)
            assert(V.cursor(for: .annotation) == nil)
        }

        testRunner("Canvas - Directional resize cursor follows the line angle") {
            typealias V = EditorCanvasView
            assert(V.directionalResizeCursor(from: .zero, to: CGPoint(x: 10, y: 0)) === NSCursor.sleekResizeLeftRight)
            assert(V.directionalResizeCursor(from: CGPoint(x: 10, y: 0), to: .zero) === NSCursor.sleekResizeLeftRight, "Reversed lines share the axis")
            assert(V.directionalResizeCursor(from: .zero, to: CGPoint(x: 0, y: 10)) === NSCursor.sleekResizeUpDown)
            assert(V.directionalResizeCursor(from: .zero, to: CGPoint(x: 10, y: 10)) === NSCursor.sleekResizeDiagonalNWSE)
            assert(V.directionalResizeCursor(from: .zero, to: CGPoint(x: 10, y: -10)) === NSCursor.sleekResizeDiagonalNESW)
            assert(V.directionalResizeCursor(from: .zero, to: CGPoint(x: -10, y: 10)) === NSCursor.sleekResizeDiagonalNESW)
            assert(V.normalizedAxisDegrees(-100) == 80 && V.normalizedAxisDegrees(100) == -80 && V.normalizedAxisDegrees(270) == 90)
            assert(V.normalizedAxisDegrees(-90) == -90 && V.normalizedAxisDegrees(45) == 45)
            assert(V.axisCursor(forDegrees: 22.5) === NSCursor.sleekResizeLeftRight)
            assert(V.axisCursor(forDegrees: -22.5) === NSCursor.sleekResizeDiagonalNESW)
            assert(V.axisCursor(forDegrees: 67.5) === NSCursor.sleekResizeDiagonalNWSE)
            assert(V.axisCursor(forDegrees: 67.6) === NSCursor.sleekResizeUpDown)
            assert(V.axisCursor(forDegrees: -67.5) === NSCursor.sleekResizeUpDown)
            assert(V.axisCursor(forDegrees: -40) === NSCursor.sleekResizeDiagonalNESW)
            assert(V.axisCursor(forDegrees: .nan) === NSCursor.sleekResizeDiagonalNESW)
            let line = LineLayer(start: .zero, end: CGPoint(x: 0, y: 10))
            assert(V.endpoints(of: line)! == (CGPoint.zero, CGPoint(x: 0, y: 10)))
            assert(V.endpoints(of: ArrowLayer(start: .zero, end: CGPoint(x: 4, y: 4))) != nil)
            assert(V.endpoints(of: DimensionLayer(start: .zero, end: CGPoint(x: 4, y: 0))) != nil)
            assert(V.endpoints(of: RectangleLayer(rect: .zero)) == nil)
        }

        testRunner("Canvas - Handle cursors per layer kind") {
            let h = Harness()
            assert(h.canvas.cursorForHandle(on: RectangleLayer(rect: .zero), handleIndex: 9) === NSCursor.sleekResizeUpDown, "Index wraps per rect")
            assert(h.canvas.cursorForHandle(on: FilterLayer(rects: [], filterMode: .spotlight), handleIndex: 2) === NSCursor.sleekResizeDiagonalNESW)
            assert(h.canvas.cursorForHandle(on: EllipseLayer(rect: .zero), handleIndex: 3) === NSCursor.sleekResizeLeftRight)
            assert(h.canvas.cursorForHandle(on: LineLayer(start: .zero, end: CGPoint(x: 0, y: 9)), handleIndex: 0) === NSCursor.sleekResizeUpDown)
            assert(h.canvas.cursorForHandle(on: ArrowLayer(start: .zero, end: CGPoint(x: 9, y: 0)), handleIndex: 1) === NSCursor.sleekResizeLeftRight)
            assert(h.canvas.cursorForHandle(on: DimensionLayer(start: .zero, end: CGPoint(x: 9, y: 9)), handleIndex: 0) === NSCursor.sleekResizeDiagonalNWSE)
            assert(h.canvas.cursorForHandle(on: CounterLayer(center: .zero), handleIndex: 0) === NSCursor.sleekMove)
            h.close()
        }

        testRunner("Canvas - Pointer cursor from panning, editing, crop and layers") {
            let h = Harness()
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 10)) === NSCursor.arrow, "Select tool over nothing")
            h.doc.activeTool = .callout
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 10)) === NSCursor.iBeam)
            h.doc.activeTool = .rectangle
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 10)) === NSCursor.crosshair)
            h.canvas.resetCursorRects()

            // Right-button pan
            let right = NSEvent.mouseEvent(with: .rightMouseDown, location: h.location(CGPoint(x: 10, y: 10)), modifierFlags: [], timestamp: 0,
                                           windowNumber: h.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            h.canvas.rightMouseDown(with: right)
            assert(h.canvas.isRightPanning && h.canvas.cursor(at: CGPoint(x: 10, y: 10)) === NSCursor.closedHand)
            h.canvas.rightMouseUp(with: right)
            assert(!h.canvas.isRightPanning)

            // Layers: body, selected handle, hovered handle, dragging
            h.doc.activeTool = .select
            let rect = RectangleLayer(rect: CGRect(x: 100, y: 100, width: 100, height: 60))
            let line = LineLayer(start: CGPoint(x: 300, y: 50), end: CGPoint(x: 300, y: 150))
            h.doc.layers = [rect, line]
            assert(h.canvas.cursor(at: CGPoint(x: 150, y: 100)) === NSCursor.sleekMove, "Over a layer border")
            h.doc.selectedLayerIDs = [rect.id]
            assert(h.canvas.cursor(at: CGPoint(x: 100, y: 100)) === NSCursor.sleekResizeDiagonalNWSE, "On the selected rect's corner handle")
            h.canvas.hoveredLayer = line
            assert(h.canvas.cursor(at: CGPoint(x: 300, y: 50)) === NSCursor.sleekResizeUpDown, "On the hovered line's end handle")
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 250)) === NSCursor.sleekMove, "A hovered layer means move")
            h.canvas.hoveredLayer = nil
            h.canvas.activeDraggingLayer = rect
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 250)) === NSCursor.sleekMove, "Dragging a body keeps the move cursor")
            h.canvas.activeDraggingLayer = nil
            rect.fillStyle = .solid
            h.doc.selectedLayerIDs = [rect.id]
            assert(h.canvas.cursor(at: CGPoint(x: 150, y: 130)) === NSCursor.sleekMove)
            assert(h.canvas.cursor(at: CGPoint(x: 10, y: 250)) === NSCursor.arrow)

            // Crop selection
            h.doc.layers = [rect]
            h.doc.selectedLayerIDs = []
            h.canvas.setCropSelection(CGRect(x: 20, y: 20, width: 300, height: 250))
            assert(h.canvas.cursor(at: CGPoint(x: 20, y: 20)) === NSCursor.sleekResizeDiagonalNWSE, "Crop corner handle")
            assert(h.canvas.cursor(at: CGPoint(x: 60, y: 220)) === NSCursor.sleekMove, "Inside the crop selection")
            assert(h.canvas.cursor(at: CGPoint(x: 380, y: 290)) === NSCursor.arrow, "Outside the crop selection")
            assert(h.canvas.cursor(at: CGPoint(x: 150, y: 130)) === NSCursor.sleekMove, "An annotation inside keeps its own cursor")
            h.canvas.clearCropSelection()

            // Editing session: text cursor over the body only
            let callout = CalloutLayer(tip: CGPoint(x: 300, y: 250), text: "Hello")
            h.doc.layers.append(callout)
            h.canvas.beginCalloutEditing(callout, isNew: false)
            h.canvas.resetCursorRects()
            assert(h.canvas.cursor(at: CGPoint(x: callout.bodyRect.midX, y: callout.bodyRect.midY)) === NSCursor.iBeam)
            assert(h.canvas.cursor(at: CGPoint(x: 5, y: 5)) === NSCursor.arrow)
            h.close()
        }
    }

    // MARK: - Crop

    @MainActor
    private static func runCropTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Crop geometry helpers") {
            typealias V = EditorCanvasView
            let r = CGRect(x: 10, y: 20, width: 100, height: 50)
            let p = CGPoint(x: 0, y: 0)
            assert(V.resize(r, handle: 0, to: p) == CGRect(x: 0, y: 0, width: 110, height: 70))
            assert(V.resize(r, handle: 1, to: p) == CGRect(x: 10, y: 0, width: 100, height: 70))
            assert(V.resize(r, handle: 2, to: CGPoint(x: 200, y: 0)) == CGRect(x: 10, y: 0, width: 190, height: 70))
            assert(V.resize(r, handle: 3, to: CGPoint(x: 200, y: 0)) == CGRect(x: 10, y: 20, width: 190, height: 50))
            assert(V.resize(r, handle: 4, to: CGPoint(x: 200, y: 100)) == CGRect(x: 10, y: 20, width: 190, height: 80))
            assert(V.resize(r, handle: 5, to: CGPoint(x: 200, y: 100)) == CGRect(x: 10, y: 20, width: 100, height: 80))
            assert(V.resize(r, handle: 6, to: CGPoint(x: 0, y: 100)) == CGRect(x: 0, y: 20, width: 110, height: 80))
            assert(V.resize(r, handle: 7, to: p) == CGRect(x: 0, y: 20, width: 110, height: 50))
            assert(V.resize(r, handle: 42, to: p) == CGRect(x: 0, y: 20, width: 110, height: 50), "Unknown handles drag the left edge")
            assert(V.resize(r, handle: 4, to: CGPoint(x: 0, y: 0)) == CGRect(x: 0, y: 0, width: 10, height: 20), "Handles may cross over")
            assert(V.rect(from: CGPoint(x: 5, y: 9), to: CGPoint(x: 1, y: 2)) == CGRect(x: 1, y: 2, width: 4, height: 7))
            assert(V.clamp(CGPoint(x: -5, y: 500), to: CGRect(x: 0, y: 0, width: 100, height: 100)) == CGPoint(x: 0, y: 100))
            let canvas = CGRect(x: 0, y: 0, width: 100, height: 100)
            assert(V.move(CGRect(x: 10, y: 10, width: 20, height: 20), by: CGPoint(x: 200, y: -50), within: canvas) == CGRect(x: 80, y: 0, width: 20, height: 20))
            assert(V.move(CGRect(x: 10, y: 10, width: 20, height: 20), by: CGPoint(x: 5, y: 5), within: canvas) == CGRect(x: 15, y: 15, width: 20, height: 20))
            assert(V.cropLabelLines(for: CGRect(x: 0, y: 0, width: 99.6, height: 20.2)) == ["100×20px", "↩ to crop"])
        }

        testRunner("Canvas - Crop hit testing") {
            let h = Harness()
            let sel = CGRect(x: 50, y: 50, width: 200, height: 150)
            assert(h.canvas.cropHit(at: CGPoint(x: 50, y: 50), in: sel) == .handle(0))
            assert(h.canvas.cropHit(at: CGPoint(x: 250, y: 125), in: sel) == .handle(3))
            assert(h.canvas.cropHit(at: CGPoint(x: 150, y: 125), in: sel) == .inside)
            assert(h.canvas.cropHit(at: CGPoint(x: 300, y: 250), in: sel) == .outside)
            assert(h.canvas.cropHit(at: CGPoint(x: 52, y: 85), in: sel) == .inside, "Near the edge but no handle")
            let rect = RectangleLayer(rect: CGRect(x: 100, y: 100, width: 50, height: 50))
            h.doc.layers = [rect]
            assert(h.canvas.cropHit(at: CGPoint(x: 100, y: 120), in: sel) == .annotation)
            h.doc.selectedLayerIDs = [rect.id]
            assert(h.canvas.cropHit(at: CGPoint(x: 150, y: 150), in: sel) == .annotation, "The selected layer's handle")
            // A small selection: its middle always moves it
            let small = CGRect(x: 100, y: 100, width: 12, height: 12)
            h.doc.layers = []
            assert(h.canvas.cropHandle(at: CGPoint(x: 106, y: 106), in: small) == nil)
            assert(h.canvas.cropHit(at: CGPoint(x: 106, y: 106), in: small) == .inside)
            assert(h.canvas.cropHandle(at: CGPoint(x: 101, y: 101), in: small) == 0)
            h.close()
        }

        testRunner("Canvas - Crop gestures draw, resize and move the selection") {
            let h = Harness()
            // A click on empty canvas draws nothing
            h.click(CGPoint(x: 100, y: 100))
            assert(h.canvas.cropSelection == nil)
            h.drag([CGPoint(x: 100, y: 100), CGPoint(x: 101, y: 101)])
            assert(h.canvas.cropSelection == nil, "Under 3 pt the press stays a click")
            // Drawing: rendered with the frame while dragging (no handles), kept on release
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 100, y: 100)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 150, y: 130)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 200, y: 180)))
            assert(h.canvas.cropSelection == CGRect(x: 100, y: 100, width: 100, height: 80))
            let drawing = h.render()
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 200, y: 180)))
            assert(h.canvas.cropSelection == CGRect(x: 100, y: 100, width: 100, height: 80))
            let done = h.render()
            assert(h.alpha(done, 10, 10) > 0 && h.alpha(done, 150, 120) == 0, "Dimmed outside, clear inside")
            assert(drawing != done, "Handles appear once the selection is drawn")

            // Resize from the bottom-right handle, past the canvas edge (clamped)
            h.drag([CGPoint(x: 200, y: 180), CGPoint(x: 300, y: 250), CGPoint(x: 900, y: 900)])
            assert(h.canvas.cropSelection == CGRect(x: 100, y: 100, width: 300, height: 200))
            // Move from inside, stopping at the canvas edge
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 200, y: 200)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 150, y: 150)))
            assert(h.canvas.cursor(at: CGPoint(x: 150, y: 150)) === NSCursor.sleekMove, "Moving keeps the move cursor")
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: -500, y: 190)))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: -500, y: 190)))
            assert(h.canvas.cropSelection == CGRect(x: 0, y: 90, width: 300, height: 200))

            // A press outside removes it; a too-small new one is dropped on release
            h.canvas.setCropSelection(CGRect(x: 10, y: 10, width: 50, height: 50))
            h.drag([CGPoint(x: 300, y: 250), CGPoint(x: 302, y: 254), CGPoint(x: 302, y: 252)])
            assert(h.canvas.cropSelection == nil, "A selection too small to crop to is dropped")
            assert(!h.canvas.clearCropSelection(), "Nothing left to clear")
            h.close()
        }
    }

    // MARK: - Keyboard

    @MainActor
    private static func runKeyboardTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Shortcut tables") {
            typealias V = EditorCanvasView
            assert(V.commandShortcut(chars: "z", isShift: false) == .undo && V.commandShortcut(chars: "Z", isShift: true) == .redo)
            assert(V.commandShortcut(chars: "s", isShift: false) == .save && V.commandShortcut(chars: "S", isShift: true) == .save)
            assert(V.commandShortcut(chars: "c", isShift: false) == .copy && V.commandShortcut(chars: "C", isShift: false) == nil)
            assert(V.commandShortcut(chars: "x", isShift: false) == .cut && V.commandShortcut(chars: "v", isShift: false) == .paste)
            assert(V.commandShortcut(chars: "d", isShift: false) == .duplicate)
            assert(V.commandShortcut(chars: "=", isShift: false) == .zoomIn && V.commandShortcut(chars: "+", isShift: true) == .zoomIn)
            assert(V.commandShortcut(chars: "-", isShift: false) == .zoomOut && V.commandShortcut(chars: "_", isShift: true) == .zoomOut)
            assert(V.commandShortcut(chars: "1", isShift: false) == .scaleToFit && V.commandShortcut(chars: "0", isShift: false) == .resetZoom)
            assert(V.commandShortcut(chars: "q", isShift: false) == nil && V.commandShortcut(chars: "", isShift: false) == nil)
            assert(V.toolShortcut(key: "a", isShift: true) == .arrowText && V.toolShortcut(key: "a", isShift: false) == .arrow)
            assert(V.toolShortcut(key: "v", isShift: true) == .select && V.toolShortcut(key: "q", isShift: false) == nil)
            assert(V.nudgeDelta(keyCode: 123, isShift: false) == CGPoint(x: -1, y: 0))
            assert(V.nudgeDelta(keyCode: 124, isShift: true) == CGPoint(x: 10, y: 0))
            assert(V.nudgeDelta(keyCode: 125, isShift: false) == CGPoint(x: 0, y: 1))
            assert(V.nudgeDelta(keyCode: 126, isShift: true) == CGPoint(x: 0, y: -10))
            assert(V.nudgeDelta(keyCode: 0, isShift: false) == nil)
        }

        testRunner("Canvas - Single keys select tools") {
            let h = Harness()
            let keys: [(String, UInt16, LayerType)] = [
                ("a", 0, .arrow), ("l", 37, .line), ("r", 15, .rectangle), ("c", 8, .counter), ("p", 35, .pen), ("h", 4, .highlighter),
                ("b", 11, .blur), ("o", 31, .ellipse), ("m", 46, .dimension), ("t", 17, .callout), ("x", 7, .text), ("s", 1, .spotlight),
                ("v", 9, .select)
            ]
            for (chars, code, tool) in keys {
                h.canvas.keyDown(with: h.key(chars, code))
                assert(h.doc.activeTool == tool, "\(chars) selects \(tool)")
            }
            h.canvas.keyDown(with: h.key("A", 0, [.shift]))
            assert(h.doc.activeTool == .arrowText, "⇧A selects Arrow + Text")
            h.canvas.keyDown(with: h.key(" ", 49))
            h.canvas.keyUp(with: h.key(" ", 49))
            h.canvas.keyDown(with: h.key("\t", 48))
            assert(h.doc.activeTool == .arrowText, "Space and Tab do not change the tool")
            h.close()
        }

        testRunner("Canvas - ⌘ shortcuts undo, redo, duplicate, cut and paste") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 60, height: 40))
            h.doc.addLayer(rect)
            h.canvas.keyDown(with: h.key("z", 6, [.command]))
            assert(h.doc.layers.isEmpty, "⌘Z undoes")
            h.canvas.keyDown(with: h.key("Z", 6, [.command, .shift]))
            assert(h.doc.layers.count == 1, "⇧⌘Z redoes")
            h.doc.selectedLayerIDs = [h.doc.layers[0].id]
            h.canvas.keyDown(with: h.key("d", 2, [.command]))
            assert(h.doc.layers.count == 2, "⌘D duplicates")
            h.canvas.keyDown(with: h.key("x", 7, [.command]))
            assert(h.doc.layers.count == 1, "⌘X cuts")
            h.canvas.keyDown(with: h.key("v", 9, [.command]))
            assert(h.doc.layers.count == 2, "⌘V pastes")
            for (chars, code) in [("s", UInt16(1)), ("=", 24), ("-", 27), ("1", 18), ("0", 29)] {
                h.canvas.keyDown(with: h.key(chars, code, [.command]))
            }
            assert(h.doc.layers.count == 2, "Window shortcuts without an editor panel change nothing")
            h.close()
        }

        testRunner("Canvas - Arrow keys nudge the selection") {
            let h = Harness()
            assert(!h.canvas.nudgeSelectedLayers(keyCode: 123, isShift: false), "Nothing selected")
            let rect = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 60, height: 40))
            h.doc.addLayer(rect)
            assert(!h.canvas.nudgeSelectedLayers(keyCode: 0, isShift: false), "Not an arrow key")
            h.canvas.keyDown(with: h.key("", 124))
            assert(rect.rect.origin == CGPoint(x: 51, y: 50))
            h.canvas.keyDown(with: h.key("", 125, [.shift]))
            assert(rect.rect.origin == CGPoint(x: 51, y: 60))
            let serial = h.doc.snapshotSerial
            h.canvas.keyDown(with: h.key("", 126, [], isRepeat: true))
            assert(rect.rect.origin == CGPoint(x: 51, y: 59) && h.doc.snapshotSerial == serial, "Key repeats share one undo step")
            h.close()
        }

        testRunner("Canvas - Delete removes a spotlight hole or the selection") {
            let h = Harness()
            let spot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40), CGRect(x: 100, y: 100, width: 40, height: 40)],
                                   filterMode: .spotlight, selectedRectIndex: 1)
            h.doc.layers = [spot]
            h.doc.selectedLayerIDs = [spot.id]
            h.canvas.keyDown(with: h.key("\u{7F}", 51))
            assert(h.doc.layers.count == 1 && spot.rects == [CGRect(x: 10, y: 10, width: 40, height: 40)] && spot.selectedRectIndex == 0)
            h.canvas.keyDown(with: h.key("\u{7F}", 51))
            assert(h.doc.layers.isEmpty, "The last hole removes the spotlight")
            let badIndex = FilterLayer(rects: [.zero, CGRect(x: 0, y: 0, width: 9, height: 9)], filterMode: .spotlight, selectedRectIndex: 5)
            let rect = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 60, height: 40))
            h.doc.layers = [badIndex, rect]
            h.doc.selectedLayerIDs = [rect.id]
            h.canvas.keyDown(with: h.key("\u{7F}", 51))
            assert(h.doc.layers.count == 1 && h.doc.layers[0] === badIndex, "A selected shape is deleted")
            h.doc.selectedLayerIDs = [badIndex.id]
            h.canvas.keyDown(with: h.key("\u{7F}", 51))
            assert(h.doc.layers.isEmpty, "A spotlight without a valid selected hole is removed whole")
            h.close()
        }

        testRunner("Canvas - Escape unwinds editing, crop, gestures, selection, then closes") {
            let h = Harness()
            var closes = 0
            h.canvas.onCloseRequested = { closes += 1 }

            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Hi")
            h.doc.layers = [callout]
            h.canvas.beginCalloutEditing(callout, isNew: false)
            h.canvas.keyDown(with: h.key("\u{1B}", 53))
            assert(!h.canvas.isEditingCallout && closes == 0, "Esc ends text editing first")

            h.doc.activeTool = .rectangle
            h.canvas.setCropSelection(CGRect(x: 10, y: 10, width: 100, height: 100))
            h.canvas.handleEscapeKey()
            assert(h.canvas.cropSelection == nil && h.doc.activeTool == .rectangle, "Then the crop selection, nothing else")

            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 200, y: 200)))
            assert(h.canvas.activeCreatingLayer != nil)
            h.canvas.cancelOperation(nil)
            assert(h.canvas.activeCreatingLayer == nil && h.doc.activeTool == .select, "A shape being drawn is dropped, back to Select")

            let rect = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 60, height: 40))
            h.doc.addLayer(rect)
            let serial = h.doc.snapshotSerial
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 80, y: 50)))
            assert(h.canvas.activeDraggingLayer === rect && h.doc.snapshotSerial == serial + 1)
            h.canvas.handleEscapeKey()
            assert(h.canvas.activeDraggingLayer == nil && h.doc.selectedLayerIDs.isEmpty, "A press is cancelled and the selection cleared")
            h.doc.undo()
            assert(!h.doc.layers.contains(where: { $0.id == rect.id }), "The cancelled press left no undo step")

            h.doc.layers = [rect]
            h.doc.selectedLayerIDs = [rect.id]
            h.canvas.handleEscapeKey()
            assert(h.doc.selectedLayerIDs.isEmpty && closes == 0, "Then the selection")
            h.canvas.handleEscapeKey()
            assert(closes == 1 && !h.window.isVisible, "Nothing left: the editor closes")
            h.close()
        }

        testRunner("Canvas - Return crops to the selection") {
            let h = Harness()
            h.canvas.setCropSelection(CGRect(x: 10, y: 20, width: 100, height: 50))
            h.canvas.keyDown(with: h.key("\r", 36))
            assert(h.doc.originalImageBounds.size == CGSize(width: 100, height: 50), "Enter crops")
            assert(h.canvas.cropSelection == nil)
            h.close()
        }
    }

    // MARK: - Text editing sessions

    @MainActor
    private static func runEditingSessionTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Window activation rule for the editor") {
            assert(!EditorCanvasView.needsActivation(isVisible: false, isKey: false, appIsActive: false))
            assert(!EditorCanvasView.needsActivation(isVisible: true, isKey: true, appIsActive: true))
            assert(EditorCanvasView.needsActivation(isVisible: true, isKey: false, appIsActive: true))
            assert(EditorCanvasView.needsActivation(isVisible: true, isKey: true, appIsActive: false))
        }

        testRunner("Canvas - Editing opens a focused editor with the caret placed") {
            let h = Harness()
            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Hello")
            h.doc.layers = [callout]
            h.canvas.mouseMoved(with: h.mouse(.mouseMoved, CGPoint(x: 5, y: 5)))
            h.canvas.beginCalloutEditing(callout, isNew: false)
            guard let editor = h.canvas.calloutEditor else {
                throw NSError(domain: "CanvasTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Editing must open an editor"])
            }
            assert(editor.string == "Hello" && callout.isTextHidden && h.doc.selectedLayerIDs == [callout.id])
            assert(editor.selectedRange() == NSRange(location: 5, length: 0), "Caret at the end")
            assert(h.window.firstResponder === editor, "The editor takes the keyboard")
            let origin = h.doc.activeCanvasBounds.origin
            assert(editor.frame == callout.bodyRect.offsetBy(dx: -origin.x, dy: -origin.y), "Laid over the body")

            // Reopening at a point puts the caret at the clicked character
            h.canvas.beginCalloutEditing(callout, isNew: false, caretAt: CGPoint(x: callout.bodyRect.minX + 1, y: callout.bodyRect.midY))
            let caret = h.canvas.calloutEditor!.selectedRange().location
            assert(caret <= 1, "Caret near the clicked start")
            assert(editor.superview == nil && editor.session == nil, "The previous editor is detached")
            h.canvas.endCalloutEditing()
            assert(h.window.firstResponder === h.canvas, "Focus returns to the canvas")
            assert(!callout.isTextHidden && h.doc.selectedLayerIDs == [callout.id] && h.doc.activeTool == .select)
            h.close()
        }

        testRunner("Canvas - Finishing a session commits changes as one undo step") {
            let h = Harness()
            let callout = CalloutLayer(tip: CGPoint(x: 100, y: 100), text: "Old")
            h.doc.layers = [callout]
            h.canvas.beginCalloutEditing(callout, isNew: false)
            h.canvas.endCalloutEditing()
            assert(!h.doc.isModified, "An unchanged session changes nothing")

            h.doc.activeTool = .rectangle
            h.canvas.beginCalloutEditing(callout, isNew: false)
            h.canvas.calloutEditor?.string = "New"
            h.canvas.endCalloutEditing()
            assert(callout.text == "New" && h.doc.isModified && h.doc.activeTool == .select)
            h.doc.undo()
            assert((h.doc.layers.first as? CalloutLayer)?.text == "Old", "Undo restores the old text")

            // Clearing an existing callout's text removes it, as one undo step
            guard let restored = h.doc.layers.first as? CalloutLayer else {
                throw NSError(domain: "CanvasTests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Undo must restore the callout"])
            }
            h.canvas.beginCalloutEditing(restored, isNew: false)
            h.canvas.calloutEditor?.string = ""
            h.canvas.endCalloutEditing()
            assert(h.doc.layers.isEmpty && h.doc.selectedLayerIDs.isEmpty)
            h.doc.undo()
            assert(h.doc.layers.count == 1)

            // A new layer appended without a snapshot and left empty is removed without an undo step
            let fresh = TextLayer(center: CGPoint(x: 200, y: 200))
            let pre = h.doc.layers.map { $0.clone() }
            h.doc.layers.append(fresh)
            h.canvas.beginCalloutEditing(fresh, isNew: true, preSession: pre)
            h.canvas.endCalloutEditing()
            assert(h.doc.layers.count == 1 && !h.doc.layers.contains(where: { $0.id == fresh.id }))
            h.close()
        }
    }

    // MARK: - Gesture geometry

    private final class MockPinch: NSEvent {
        let delta: CGFloat
        let location: NSPoint
        init(delta: CGFloat, location: NSPoint = NSPoint(x: 100, y: 100)) {
            self.delta = delta
            self.location = location
            super.init()
        }
        required init?(coder: NSCoder) { fatalError() }
        override var magnification: CGFloat { delta }
        override var locationInWindow: NSPoint { location }
        override var type: NSEvent.EventType { .magnify }
    }

    private static func scrollEvent(lines: Int32, pixels: Bool = false, command: Bool = true) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: pixels ? .pixel : .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)!
        cg.flags = command ? .maskCommand : []
        return NSEvent(cgEvent: cg)!
    }

    @MainActor
    private static func runGestureGeometryTests(_ testRunner: (String, () throws -> Void) -> Void) {
        typealias V = EditorCanvasView
        let initial = CGRect(x: 100, y: 100, width: 200, height: 100) // x 100...300, y 100...200

        testRunner("Canvas - Box handles resize from the opposite corner or edge") {
            assert(near(V.boxResize(initial, handle: 0, to: CGPoint(x: 50, y: 60)), CGRect(x: 50, y: 60, width: 250, height: 140)))
            assert(near(V.boxResize(initial, handle: 1, to: CGPoint(x: 999, y: 150)), CGRect(x: 100, y: 150, width: 200, height: 50)), "Top edge: height only")
            assert(near(V.boxResize(initial, handle: 2, to: CGPoint(x: 350, y: 50)), CGRect(x: 100, y: 50, width: 250, height: 150)))
            assert(near(V.boxResize(initial, handle: 3, to: CGPoint(x: 120, y: 999)), CGRect(x: 100, y: 100, width: 20, height: 100)), "Right edge: width only")
            assert(near(V.boxResize(initial, handle: 4, to: CGPoint(x: 310, y: 210)), CGRect(x: 100, y: 100, width: 210, height: 110)))
            assert(near(V.boxResize(initial, handle: 5, to: CGPoint(x: 0, y: 201)), CGRect(x: 100, y: 100, width: 200, height: 101)))
            assert(near(V.boxResize(initial, handle: 6, to: CGPoint(x: 90, y: 250)), CGRect(x: 90, y: 100, width: 210, height: 150)))
            assert(near(V.boxResize(initial, handle: 7, to: CGPoint(x: 299, y: 0)), CGRect(x: 299, y: 100, width: 4, height: 100)), "Sides keep at least 4 pt")
            assert(near(V.boxResize(initial, handle: 0, to: CGPoint(x: 350, y: 250)), CGRect(x: 300, y: 200, width: 50, height: 50)), "Handles may cross over")
            assert(near(V.boxResize(initial, handle: 8, to: CGPoint(x: 400, y: 300)), CGRect(x: 300, y: 200, width: 100, height: 100)), "Unknown handles act as corners")
            assert(V.boxOppositeCorner(of: initial, handle: -1) == CGPoint(x: 300, y: 200))
            assert(V.boxOppositeCorner(of: initial, handle: 6) == CGPoint(x: 300, y: 100))
            assert(V.resizedSpan(false, pointer: 5, opposite: 9, origin: 1, length: 2) == (origin: 1, length: 2))
            assert(V.resizedSpan(true, pointer: 5, opposite: 9, origin: 1, length: 2) == (origin: 5, length: 4))
        }

        testRunner("Canvas - Ellipse edge handles resize one axis, or make a circle") {
            assert(near(V.ellipseResize(initial, handle: 0, to: CGPoint(x: 0, y: 150), circle: false)!, CGRect(x: 100, y: 150, width: 200, height: 50)))
            assert(near(V.ellipseResize(initial, handle: 0, to: CGPoint(x: 0, y: 150), circle: true)!, CGRect(x: 175, y: 150, width: 50, height: 50)))
            assert(near(V.ellipseResize(initial, handle: 1, to: CGPoint(x: 180, y: 0), circle: false)!, CGRect(x: 100, y: 100, width: 80, height: 100)))
            assert(near(V.ellipseResize(initial, handle: 1, to: CGPoint(x: 180, y: 0), circle: true)!, CGRect(x: 100, y: 110, width: 80, height: 80)))
            assert(near(V.ellipseResize(initial, handle: 2, to: CGPoint(x: 0, y: 260), circle: false)!, CGRect(x: 100, y: 100, width: 200, height: 160)))
            assert(near(V.ellipseResize(initial, handle: 3, to: CGPoint(x: 40, y: 0), circle: false)!, CGRect(x: 40, y: 100, width: 260, height: 100)))
            assert(V.ellipseResize(initial, handle: 4, to: .zero, circle: false) == nil, "Only the four edge handles")

            // Another handle falls back to the layer's own handle update
            let a = EllipseLayer(rect: initial), b = EllipseLayer(rect: initial)
            V.resizeEllipse(a, V.HandleDrag(handle: 5, initial: initial, point: CGPoint(x: 10, y: 10), shift: false))
            b.updateHandle(index: 5, to: CGPoint(x: 10, y: 10))
            assert(a.rect == b.rect)
            let circle = EllipseLayer(rect: initial, isPerfectCircle: true)
            V.resizeEllipse(circle, V.HandleDrag(handle: 2, initial: initial, point: CGPoint(x: 0, y: 160), shift: false))
            assert(near(circle.rect, CGRect(x: 170, y: 100, width: 60, height: 60)), "A perfect circle stays round")
            let shifted = EllipseLayer(rect: initial)
            V.resizeEllipse(shifted, V.HandleDrag(handle: 3, initial: initial, point: CGPoint(x: 200, y: 0), shift: true))
            assert(near(shifted.rect, CGRect(x: 200, y: 100, width: 100, height: 100)), "Shift makes a circle")
        }

        testRunner("Canvas - Filter handles resize the rect they belong to") {
            let filter = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 50, height: 50), CGRect(x: 100, y: 100, width: 80, height: 60)], filterMode: .gaussian)
            V.resizeFilterRect(filter, V.HandleDrag(handle: 12, initial: filter.rects[1], point: CGPoint(x: 200, y: 200), shift: false))
            assert(near(filter.rects[1], CGRect(x: 100, y: 100, width: 100, height: 100)), "Handle 12 is rect 1's bottom-right corner")
            assert(near(filter.rects[0], CGRect(x: 0, y: 0, width: 50, height: 50)))
            V.resizeFilterRect(filter, V.HandleDrag(handle: 16, initial: .zero, point: .zero, shift: false))
            assert(filter.rects.count == 2 && near(filter.rects[1], CGRect(x: 100, y: 100, width: 100, height: 100)), "A handle past the rects does nothing")

            assert(V.draggedRectIndex(active: 2, selected: 1, count: 5) == 2)
            assert(V.draggedRectIndex(active: nil, selected: 1, count: 5) == 1)
            assert(V.draggedRectIndex(active: nil, selected: nil, count: 5) == 4)

            assert(V.selectRect(1, of: filter) == filter.rects[1] && filter.selectedRectIndex == 1)
            assert(V.selectRect(5, of: filter) == nil && filter.selectedRectIndex == 5)
            assert(V.handleDragStartRect(of: filter, handle: 9) == filter.rects[1] && filter.selectedRectIndex == 1)
            let rect = RectangleLayer(rect: initial), ellipse = EllipseLayer(rect: initial.insetBy(dx: 10, dy: 10))
            assert(V.boxRect(of: rect) == initial && V.boxRect(of: ellipse) == ellipse.rect)
            assert(V.boxRect(of: LineLayer(start: .zero, end: CGPoint(x: 5, y: 5))) == nil)
            assert(V.handleDragStartRect(of: rect, handle: 3) == initial)
            assert(V.handleDragStartRect(of: LineLayer(start: .zero, end: CGPoint(x: 5, y: 5)), handle: 1) == nil)
        }

        testRunner("Canvas - Creation geometry: ellipses, circles, snapped lines, freehand spacing") {
            let start = CGPoint(x: 100, y: 100)
            assert(near(V.ellipseCreationRect(from: start, to: CGPoint(x: 60, y: 130), circle: false), CGRect(x: 60, y: 100, width: 40, height: 30)))
            assert(near(V.ellipseCreationRect(from: start, to: CGPoint(x: 60, y: 130), circle: true), CGRect(x: 60, y: 100, width: 40, height: 40)))
            assert(near(V.ellipseCreationRect(from: start, to: CGPoint(x: 130, y: 70), circle: true), CGRect(x: 100, y: 70, width: 30, height: 30)))
            assert(V.squared(CGSize(width: -3, height: 5)) == CGSize(width: -5, height: 5))
            assert(V.signed(5, like: -1) == -5 && V.signed(5, like: 0) == 5)

            assert(near(V.snappedLineEnd(from: start, to: CGPoint(x: 200, y: 110)), CGPoint(x: 100 + hypot(CGFloat(100), CGFloat(10)), y: 100)), "Snaps to horizontal")
            let diagonal = V.snappedLineEnd(from: start, to: CGPoint(x: 200, y: 190))
            assert(abs((diagonal.x - 100) - (diagonal.y - 100)) < 0.001 && abs(hypot(diagonal.x - 100, diagonal.y - 100) - hypot(CGFloat(100), CGFloat(90))) < 0.001, "Snaps to 45°")

            assert(V.shouldAppend(start, after: nil))
            assert(!V.shouldAppend(CGPoint(x: 101, y: 100), after: start), "Closer than 2 pt is skipped")
            assert(V.shouldAppend(CGPoint(x: 102, y: 100), after: start))
        }

        testRunner("Canvas - Crop gesture tables") {
            let sel = CGRect(x: 10, y: 10, width: 100, height: 80)
            if case .resizing(let handle, let r)? = V.cropGesture(for: .handle(3), selection: sel, at: .zero) {
                assert(handle == 3 && r == sel)
            } else {
                assert(false, "A handle resizes")
            }
            if case .moving(let r, let s)? = V.cropGesture(for: .inside, selection: sel, at: CGPoint(x: 50, y: 50)) {
                assert(r == sel && s == CGPoint(x: 50, y: 50))
            } else {
                assert(false, "The inside moves")
            }
            if case .pending(let s)? = V.cropGesture(for: .outside, selection: sel, at: CGPoint(x: 1, y: 2)) {
                assert(s == CGPoint(x: 1, y: 2))
            } else {
                assert(false, "Outside starts a new selection")
            }
            assert(V.cropGesture(for: .annotation, selection: sel, at: .zero) == nil)

            assert(V.draggedCropRect(for: .creating(start: CGPoint(x: 50, y: 50)), to: CGPoint(x: 20, y: 70)) == CGRect(x: 20, y: 50, width: 30, height: 20))
            assert(V.draggedCropRect(for: .resizing(handle: 4, initial: sel), to: CGPoint(x: 200, y: 200)) == CGRect(x: 10, y: 10, width: 190, height: 190))
            assert(V.draggedCropRect(for: .moving(initial: sel, start: .zero), to: .zero) == nil)
            assert(V.draggedCropRect(for: .pending(start: .zero), to: .zero) == nil)
            assert(V.edge(true, dragged: 1, fixed: 2) == 1 && V.edge(false, dragged: 1, fixed: 2) == 2)

            let h = Harness()
            h.canvas.setCropSelection(sel)
            assert(h.canvas.cropSelection(for: .pending(start: .zero), at: CGPoint(x: 300, y: 300)) == sel, "A pending press changes nothing")
            assert(h.canvas.clampedCropSelection(CGRect(x: 350, y: 250, width: 100, height: 100)) == CGRect(x: 350, y: 250, width: 50, height: 50))
            assert(h.canvas.clampedCropSelection(CGRect(x: 500, y: 500, width: 10, height: 10)) == nil, "Nothing left on the canvas")
            h.close()
        }

        testRunner("Canvas - Crop label placement per side") {
            let canvas = CGRect(x: 0, y: 0, width: 400, height: 300)
            assert(V.cropLabelY(selection: CGRect(x: 0, y: 0, width: 10, height: 100), canvas: canvas, gap: 10, height: 40) == 110, "Below")
            assert(V.cropLabelY(selection: CGRect(x: 0, y: 200, width: 10, height: 80), canvas: canvas, gap: 10, height: 40) == 150, "Above")
            assert(V.cropLabelY(selection: CGRect(x: 0, y: 20, width: 10, height: 260), canvas: canvas, gap: 10, height: 40) == 230, "Inside the bottom edge")
            assert(V.cropLabelX(selection: CGRect(x: 0, y: 0, width: 20, height: 10), canvas: canvas, halfWidth: 30, margin: 4) == 34, "Kept on the canvas")
            assert(V.cropLabelX(selection: CGRect(x: 100, y: 0, width: 20, height: 10), canvas: canvas, halfWidth: 300, margin: 4) == 200, "Too wide: centered on the canvas")
        }

        testRunner("Canvas - Layer kind helpers") {
            let spot = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20)], filterMode: .spotlight)
            let blur = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20)], filterMode: .gaussian)
            assert(V.asSpotlight(spot) === spot && V.asSpotlight(blur) == nil && V.asSpotlight(RectangleLayer(rect: initial)) == nil)
            assert(V.visibleSpotlight(spot) === spot)
            spot.isVisible = false
            assert(V.visibleSpotlight(spot) == nil)
            assert(V.blurFilter(blur, reaching: CGRect(x: 5, y: 5, width: 5, height: 5)) === blur)
            assert(V.blurFilter(blur, reaching: CGRect(x: 500, y: 500, width: 5, height: 5)) == nil)
            assert(V.blurFilter(spot, reaching: CGRect(x: 5, y: 5, width: 5, height: 5)) == nil)
            assert(V.pressSwitchesToSelect(.rectangle) && !V.pressSwitchesToSelect(.select) && !V.pressSwitchesToSelect(.blur))

            assert(V.outlineLayer(forHovered: nil) == nil && V.outlineLayer(forHovered: blur) == nil)
            let rect = RectangleLayer(rect: initial)
            assert(V.outlineLayer(forHovered: rect) === rect && V.outlineLayer(forHovered: spot) === spot)

            assert(V.outlinePath(of: [], cornerRadius: 4) == nil)
            assert(V.outlinePath(of: [CGRect(x: 0, y: 0, width: 0, height: 10)], cornerRadius: 4) == nil, "Rects without area have no outline")
            assert(V.outlinePath(of: [CGRect(x: 0, y: 0, width: 10, height: 10)], cornerRadius: 4) != nil)
            assert(V.hasArea(CGRect(x: 0, y: 0, width: 1, height: 1)) && !V.hasArea(CGRect(x: 0, y: 0, width: 1, height: 0)))

            let holes = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20), CGRect(x: 40, y: 0, width: 20, height: 20)], filterMode: .spotlight)
            assert(V.selectedHole(of: holes) == nil, "No hole selected")
            holes.selectedRectIndex = 5
            assert(V.selectedHole(of: holes) == nil, "A stale index")
            holes.selectedRectIndex = 1
            assert(V.selectedHole(of: holes)?.1 == 1)

            let visible = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 100, height: 100), fillStyle: .solid)
            assert(V.anyVisible([visible], contains: CGPoint(x: 50, y: 50)))
            visible.isVisible = false
            assert(!V.anyVisible([visible], contains: CGPoint(x: 50, y: 50)), "Hidden layers do not count")
        }

        testRunner("Canvas - Handle cursors and points per layer kind") {
            assert(V.isBoxLayer(RectangleLayer(rect: initial)) && V.isBoxLayer(FilterLayer(rects: [initial], filterMode: .gaussian)))
            assert(!V.isBoxLayer(EllipseLayer(rect: initial)))
            assert(V.shapeHandleCursor(on: RectangleLayer(rect: initial), handleIndex: 9) === NSCursor.sleekResizeUpDown, "Box handles repeat every 8")
            assert(V.shapeHandleCursor(on: EllipseLayer(rect: initial), handleIndex: 1) === NSCursor.sleekResizeLeftRight)
            assert(V.shapeHandleCursor(on: LineLayer(start: .zero, end: CGPoint(x: 10, y: 0)), handleIndex: 0) == nil)
            assert(V.endpointHandleCursor(on: LineLayer(start: .zero, end: CGPoint(x: 10, y: 0))) === NSCursor.sleekResizeLeftRight)
            assert(V.endpointHandleCursor(on: RectangleLayer(rect: initial)) == nil)
            assert(V.isHorizontalAxis(0) && V.isHorizontalAxis(22.5) && !V.isHorizontalAxis(-22.5))
            assert(V.isVerticalAxis(90) && V.isVerticalAxis(-67.5) && !V.isVerticalAxis(45))
            assert(V.diagonalCursor(forDegrees: 45) === NSCursor.sleekResizeDiagonalNWSE && V.diagonalCursor(forDegrees: -45) === NSCursor.sleekResizeDiagonalNESW)

            let spot = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20), CGRect(x: 40, y: 0, width: 20, height: 20)], filterMode: .spotlight, selectedRectIndex: 1)
            assert(V.filterHandlePoints(spot).count == 8, "The spotlight shows its selected hole's handles")
            assert(V.filterHandlePoints(FilterLayer(rects: spot.rects, filterMode: .gaussian)).count == 16)
            assert(V.noHandlePoints(TextLayer(center: .zero)) == [] && V.noHandlePoints(RectangleLayer(rect: initial)) == nil)
            assert(V.nonCalloutHandlePoints(CounterLayer(tip: CGPoint(x: 50, y: 50), value: 1)).count == 4, "Unknown kinds get the box corners")
        }
    }

    // MARK: - Mouse presses

    /// The handle point of `layer` with index `i`
    private static func handlePoint(_ layer: AnnotationLayer, _ i: Int) -> CGPoint {
        EditorCanvasView.shapeHandlePoints(layer)![i]
    }

    @MainActor
    private static func runPressTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Each drawing tool starts its own layer") {
            let h = Harness()
            let expected: [LayerType: AnnotationLayer.Type] = [
                .arrow: ArrowLayer.self, .arrowText: ArrowLayer.self, .rectangle: RectangleLayer.self, .ellipse: EllipseLayer.self,
                .line: LineLayer.self, .pen: PenLayer.self, .highlighter: HighlighterLayer.self, .counter: CounterLayer.self,
                .dimension: DimensionLayer.self, .spotlight: FilterLayer.self, .blur: FilterLayer.self, .callout: CalloutLayer.self,
                .text: TextLayer.self
            ]
            for (tool, type) in expected {
                let layer = h.canvas.makeLayer(for: tool, at: CGPoint(x: 50, y: 60))
                assert(layer.map { ObjectIdentifier(Swift.type(of: $0)) } == ObjectIdentifier(type), "\(tool) makes \(type)")
            }
            assert(h.canvas.makeLayer(for: .select, at: .zero) == nil)
            assert((h.canvas.makeLayer(for: .spotlight, at: .zero) as? FilterLayer)?.filterMode == .spotlight)
            assert((h.canvas.makeLayer(for: .blur, at: .zero) as? FilterLayer)?.filterMode == .gaussian)
            assert((h.canvas.makeLayer(for: .highlighter, at: .zero) as? HighlighterLayer)?.strokeWidth == 20.0)
            assert((h.canvas.makeLayer(for: .dimension, at: .zero) as? DimensionLayer)?.labelBounds == h.doc.originalImageBounds)
            assert((h.canvas.makeLayer(for: .counter, at: .zero) as? CounterLayer)?.value == h.doc.nextCounterValue())
            assert((h.canvas.makeLayer(for: .ellipse, at: .zero) as? EllipseLayer)?.isPerfectCircle == false)
            h.canvas.updateShiftState(true)
            assert((h.canvas.makeLayer(for: .ellipse, at: .zero) as? EllipseLayer)?.isPerfectCircle == true, "Shift at the press draws a circle")
            h.canvas.updateShiftState(false)
            h.close()
        }

        testRunner("Canvas - Pressing a selected layer's handle keeps the selection, switching to Select") {
            let h = Harness()
            let a = RectangleLayer(rect: CGRect(x: 20, y: 20, width: 60, height: 60), color: "#00FF00")
            var b = RectangleLayer(rect: CGRect(x: 100, y: 100, width: 200, height: 100), color: "#0000FF")
            h.doc.addLayer(a)
            h.doc.addLayer(b)
            h.doc.activeTool = .arrow
            h.doc.selectedLayerIDs = [b.id]
            h.doc.activeColor = "#123456"
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, handlePoint(b, 0)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [b.id] && h.doc.activeColor == "#0000FF", "Switching tools selects it again")
            assert(h.canvas.activeDraggingLayer === b)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 50, y: 60)))
            assert(near(b.rect, CGRect(x: 50, y: 60, width: 250, height: 140)), "The corner follows; the opposite corner stays")
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 50, y: 60)))
            assert(h.canvas.activeDraggingLayer == nil)
            h.doc.undo()
            // Undo restores clones of the layers
            b = (h.doc.layers.first { $0.id == b.id } as? RectangleLayer) ?? b
            assert(near(b.rect, CGRect(x: 100, y: 100, width: 200, height: 100)), "One undo step")

            // With the Select tool, a selected layer's handle press keeps the tool and does not reselect
            h.doc.selectedLayerIDs = [b.id]
            h.doc.activeColor = "#123456"
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, handlePoint(b, 3)))
            assert(h.doc.activeColor == "#123456", "Not selected again")
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 120, y: 0)))
            assert(near(b.rect, CGRect(x: 100, y: 100, width: 20, height: 100)), "The right edge changes the width only")
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 120, y: 0)))
            h.close()
        }

        testRunner("Canvas - Pressing any layer's handle selects it; the Blur tool stays") {
            let h = Harness()
            let ellipse = EllipseLayer(rect: CGRect(x: 100, y: 100, width: 200, height: 100))
            h.doc.addLayer(ellipse)
            h.doc.activeTool = .blur
            h.doc.selectedLayerIDs = []
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, handlePoint(ellipse, 0)))
            assert(h.doc.activeTool == .blur && h.doc.selectedLayerIDs == [ellipse.id])
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 0, y: 150)))
            assert(near(ellipse.rect, CGRect(x: 100, y: 150, width: 200, height: 50)))
            h.canvas.updateShiftState(true)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 0, y: 150)))
            assert(near(ellipse.rect, CGRect(x: 175, y: 150, width: 50, height: 50)), "Shift keeps it a circle")
            h.canvas.updateShiftState(false)
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 0, y: 150)))

            // A drawing tool reverts to Select
            h.doc.activeTool = .pen
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, handlePoint(ellipse, 1)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [ellipse.id])
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, handlePoint(ellipse, 1)))
            h.close()
        }

        testRunner("Canvas - Filter handles and bodies drag the rect they belong to") {
            let h = Harness()
            let blur = FilterLayer(rects: [CGRect(x: 50, y: 50, width: 60, height: 40), CGRect(x: 200, y: 100, width: 80, height: 60)], filterMode: .gaussian)
            h.doc.addLayer(blur)
            h.doc.selectedLayerIDs = []
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 280, y: 160)))
            assert(blur.selectedRectIndex == 1, "The press selects the rect of the handle")
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 300, y: 200)))
            assert(near(blur.rects[1], CGRect(x: 200, y: 100, width: 100, height: 100)))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 300, y: 200)))

            // The body: the rect under the pointer moves
            h.doc.selectedLayerIDs = []
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 65, y: 50)))
            assert(h.doc.selectedLayerIDs == [blur.id] && blur.selectedRectIndex == 0)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 75, y: 55)))
            assert(blur.rects[0].origin == CGPoint(x: 60, y: 55) && blur.rects[1].origin == CGPoint(x: 200, y: 100))
            // Its rects gone mid-drag: nothing to move
            let saved = blur.rects
            blur.rects = []
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 85, y: 60)))
            assert(blur.rects.isEmpty)
            blur.rects = saved
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 85, y: 60)))

            // The selected filter's body with a drawing tool: Select tool, same layer
            h.doc.activeTool = .line
            h.doc.selectedLayerIDs = [blur.id]
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 225, y: 100)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [blur.id] && blur.selectedRectIndex == 1)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 235, y: 100)))
            assert(blur.rects[1].origin == CGPoint(x: 210, y: 100))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 235, y: 100)))
            h.close()
        }

        testRunner("Canvas - Handles of other layers move the handle itself") {
            let h = Harness()
            let line = LineLayer(start: CGPoint(x: 50, y: 250), end: CGPoint(x: 150, y: 250))
            h.doc.addLayer(line)
            let reference = LineLayer(start: line.start, end: line.end)
            guard let handle = line.hitTestHandle(point: CGPoint(x: 150, y: 250)) else {
                throw NSError(domain: "CanvasTests", code: 10, userInfo: [NSLocalizedDescriptionKey: "The line end must be a handle"])
            }
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 150, y: 250)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 180, y: 260)))
            reference.updateHandle(index: handle, to: CGPoint(x: 180, y: 260))
            assert(line.start == reference.start && line.end == reference.end && line.end != CGPoint(x: 150, y: 250))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 180, y: 260)))
            h.close()
        }

        testRunner("Canvas - Body presses select and drag, switching drawing tools to Select") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 100, y: 100, width: 100, height: 80), fillStyle: .solid)
            h.doc.addLayer(rect)
            h.doc.activeTool = .rectangle
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 150, y: 140)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [rect.id], "No new rectangle: the hit layer is selected")
            assert(h.canvas.activeCreatingLayer == nil)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 160, y: 145)))
            assert(rect.rect.origin == CGPoint(x: 110, y: 105))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 160, y: 145)))

            // The selected one with a drawing tool
            h.doc.activeTool = .ellipse
            h.doc.selectedLayerIDs = [rect.id]
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 150, y: 140)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [rect.id])
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 150, y: 140)))
            h.close()
        }

        testRunner("Canvas - Text bodies: double-click edits, a click on the selected one edits on mouse-up") {
            let h = Harness()
            let text = TextLayer(text: "Hello", center: CGPoint(x: 200, y: 150))
            h.doc.addLayer(text)
            h.doc.selectedLayerIDs = []
            let body = CGPoint(x: text.bodyRect.midX, y: text.bodyRect.midY)
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, body, clickCount: 2))
            assert(h.canvas.isEditingCallout, "A double-click edits")
            // While editing, a press inside does nothing, outside finishes editing
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, body))
            assert(h.canvas.isEditingCallout)
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 20, y: 280)))
            assert(!h.canvas.isEditingCallout && h.doc.layers.count == 1)

            // A click on the selected text edits on mouse-up
            h.doc.selectedLayerIDs = [text.id]
            h.click(body)
            assert(h.canvas.isEditingCallout)
            h.canvas.endCalloutEditing()

            // A tiny movement stays a click; a real drag moves it without editing
            h.doc.selectedLayerIDs = [text.id]
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, body))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: body.x + 2, y: body.y)))
            assert(text.center == CGPoint(x: 200, y: 150), "Within 3 pt the text stays")
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: body.x + 10, y: body.y)))
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: body.x + 10, y: body.y)))
            assert(!h.canvas.isEditingCallout && text.center != CGPoint(x: 200, y: 150), "A drag moves the text")
            h.close()
        }

        testRunner("Canvas - The spotlight tool selects a hole it is pressed in") {
            let h = Harness()
            let spot = FilterLayer(rects: [CGRect(x: 20, y: 20, width: 80, height: 80), CGRect(x: 200, y: 100, width: 100, height: 100)], filterMode: .spotlight)
            h.doc.addLayer(spot)
            h.doc.activeTool = .spotlight
            let serial = h.doc.snapshotSerial
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 250, y: 150)))
            assert(h.doc.activeTool == .select && h.doc.selectedLayerIDs == [spot.id] && spot.selectedRectIndex == 1)
            assert(h.doc.snapshotSerial == serial, "Selecting a hole records no undo step")
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 250, y: 150)))
            h.close()
        }

        testRunner("Canvas - The Select tool on empty canvas clears the selection") {
            let h = Harness()
            let rect = RectangleLayer(rect: CGRect(x: 100, y: 100, width: 50, height: 50))
            h.doc.addLayer(rect)
            h.doc.selectedLayerIDs = [rect.id]
            h.click(CGPoint(x: 300, y: 250))
            assert(h.doc.selectedLayerIDs.isEmpty && h.canvas.cropSelection == nil && h.doc.activeTool == .select)
            h.close()
        }
    }

    // MARK: - Drags

    @MainActor
    private static func runDragTests(_ testRunner: (String, () throws -> Void) -> Void) {
        /// Presses with `tool` at `from`, drags to each point and returns the layer being drawn (the press stays down)
        func drawing(_ h: Harness, _ tool: LayerType, from: CGPoint, to points: [CGPoint]) -> AnnotationLayer? {
            h.doc.activeTool = tool
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, from))
            for p in points {
                h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, p))
            }
            return h.canvas.activeCreatingLayer
        }

        testRunner("Canvas - Drawn shapes follow the pointer") {
            let h = Harness()
            let start = CGPoint(x: 100, y: 100)
            let rect = drawing(h, .rectangle, from: start, to: [CGPoint(x: 60, y: 140)]) as? RectangleLayer
            assert(rect?.rect == CGRect(x: 60, y: 100, width: 40, height: 40))
            h.canvas.handleEscapeKey()

            let ellipse = drawing(h, .ellipse, from: start, to: [CGPoint(x: 60, y: 130)]) as? EllipseLayer
            assert(ellipse.map { near($0.rect, CGRect(x: 60, y: 100, width: 40, height: 30)) } == true)
            h.canvas.updateShiftState(true)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 60, y: 130)))
            assert(ellipse.map { near($0.rect, CGRect(x: 60, y: 100, width: 40, height: 40)) } == true, "Shift draws a circle")
            h.canvas.updateShiftState(false)
            h.canvas.handleEscapeKey()

            let blur = drawing(h, .blur, from: start, to: [CGPoint(x: 150, y: 80)]) as? FilterLayer
            assert(blur?.rects == [CGRect(x: 100, y: 80, width: 50, height: 20)])
            h.canvas.handleEscapeKey()

            let dim = drawing(h, .dimension, from: start, to: [CGPoint(x: 180, y: 120)]) as? DimensionLayer
            assert(dim?.end == CGPoint(x: 180, y: 120) && dim?.start == start)
            h.canvas.handleEscapeKey()

            let counter = drawing(h, .counter, from: start, to: []) as? CounterLayer
            let box = counter?.getBoundingBox()
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 200, y: 200)))
            assert(counter != nil && counter?.getBoundingBox() == box, "A counter keeps its place while dragging")
            h.canvas.handleEscapeKey()
            h.close()
        }

        testRunner("Canvas - Drawn lines snap with Shift; arrows keep the tail or the head") {
            let h = Harness()
            let start = CGPoint(x: 100, y: 100)
            let line = drawing(h, .line, from: start, to: [CGPoint(x: 200, y: 110)]) as? LineLayer
            assert(line?.end == CGPoint(x: 200, y: 110))
            h.canvas.updateShiftState(true)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 200, y: 110)))
            assert(line.map { near($0.end, CGPoint(x: 100 + hypot(CGFloat(100), CGFloat(10)), y: 100)) } == true, "Shift snaps to horizontal")
            h.canvas.updateShiftState(false)
            h.canvas.handleEscapeKey()

            let arrow = drawing(h, .arrow, from: start, to: [CGPoint(x: 200, y: 150)]) as? ArrowLayer
            assert(arrow?.start == start && arrow?.end == CGPoint(x: 200, y: 150) && arrow?.control == CGPoint(x: 150, y: 125))
            h.canvas.handleEscapeKey()

            let labelled = drawing(h, .arrowText, from: start, to: [CGPoint(x: 200, y: 150)]) as? ArrowLayer
            assert(labelled?.end == start && labelled?.start == CGPoint(x: 200, y: 150), "Arrow + Text: the head stays at the press")
            assert(labelled?.control == CGPoint(x: 150, y: 125))
            h.canvas.handleEscapeKey()
            h.close()
        }

        testRunner("Canvas - Freehand strokes skip points closer than 2 pt") {
            let h = Harness()
            let start = CGPoint(x: 10, y: 10)
            let pen = drawing(h, .pen, from: start, to: [CGPoint(x: 11, y: 10), CGPoint(x: 13, y: 10)]) as? PenLayer
            assert(pen?.points.count == 2 && pen?.points.last == CGPoint(x: 13, y: 10))
            h.canvas.handleEscapeKey()
            let highlighter = drawing(h, .highlighter, from: start, to: [CGPoint(x: 10, y: 11), CGPoint(x: 10, y: 20)]) as? HighlighterLayer
            assert(highlighter?.points.count == 2 && highlighter?.points.last == CGPoint(x: 10, y: 20))
            h.canvas.handleEscapeKey()
            h.close()
        }

        testRunner("Canvas - Drawn callouts and text boxes follow the pointer") {
            let h = Harness()
            let callout = drawing(h, .callout, from: CGPoint(x: 200, y: 150), to: []) as? CalloutLayer
            let origin = callout?.origin ?? .zero
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 220, y: 170)))
            assert(callout.map { near($0.origin, CGPoint(x: origin.x + 20, y: origin.y + 20)) } == true, "The body keeps its grab offset")
            h.canvas.handleEscapeKey()
            let text = drawing(h, .text, from: CGPoint(x: 200, y: 150), to: [CGPoint(x: 230, y: 160)]) as? TextLayer
            assert(text?.center == CGPoint(x: 230, y: 160))
            h.canvas.handleEscapeKey()
            h.close()
        }

        testRunner("Canvas - Space moves the shape being drawn") {
            let h = Harness()
            let rect = drawing(h, .rectangle, from: CGPoint(x: 50, y: 50), to: [CGPoint(x: 80, y: 80)]) as? RectangleLayer
            h.canvas.keyDown(with: h.key(" ", 49))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 90, y: 95)))
            assert(rect?.rect == CGRect(x: 60, y: 65, width: 30, height: 30), "Moved by the drag step")
            h.canvas.keyUp(with: NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber,
                                                  context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 100, y: 100)))
            assert(rect?.rect == CGRect(x: 60, y: 65, width: 40, height: 35), "Drawing goes on from the moved start")
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 100, y: 100)))
            assert(h.doc.layers.count == 1)
            h.close()
        }

        testRunner("Canvas - Space moves the crop selection being drawn") {
            let h = Harness()
            h.canvas.mouseDown(with: h.mouse(.leftMouseDown, CGPoint(x: 50, y: 50)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 100, y: 100)))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 150, y: 120)))
            assert(h.canvas.cropSelection == CGRect(x: 50, y: 50, width: 100, height: 70))
            h.canvas.keyDown(with: h.key(" ", 49))
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 160, y: 130)))
            assert(h.canvas.cropSelection == CGRect(x: 60, y: 60, width: 100, height: 70))
            h.canvas.keyUp(with: NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: h.window.windowNumber,
                                                  context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!)
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 170, y: 140)))
            assert(h.canvas.cropSelection == CGRect(x: 60, y: 60, width: 110, height: 80), "Drawing goes on from the moved corner")
            h.canvas.mouseUp(with: h.mouse(.leftMouseUp, CGPoint(x: 170, y: 140)))
            assert(h.canvas.cropSelection == CGRect(x: 60, y: 60, width: 110, height: 80))
            h.close()
        }

        testRunner("Canvas - A drag with nothing under it repaints everything") {
            let h = Harness()
            var areas: [CGRect?] = []
            h.canvas.onPartialRepaint = { areas.append($0) }
            h.canvas.mouseDragged(with: h.mouse(.leftMouseDragged, CGPoint(x: 30, y: 30)))
            assert(areas.count == 1 && areas[0] == nil)
            h.close()
        }
    }

    // MARK: - Zoom

    @MainActor
    private static func runZoomTests(_ testRunner: (String, () throws -> Void) -> Void) {
        typealias V = EditorCanvasView
        testRunner("Canvas - Wheel zoom factors") {
            func deltas(_ precise: Bool, _ dy: CGFloat, _ sx: CGFloat, _ sy: CGFloat) -> V.WheelDeltas {
                V.WheelDeltas(isPrecise: precise, deltaY: dy, scrollingDeltaX: sx, scrollingDeltaY: sy)
            }
            assert(V.wheelZoomFactor(deltas(true, 0, 0, 10)) == pow(1.008, 10), "Trackpad: smooth by the delta")
            assert(V.wheelZoomFactor(deltas(true, 0, 5, 0)) == pow(1.008, 5), "Horizontal when there is no vertical scroll")
            assert(V.wheelZoomFactor(deltas(false, 2, 0, 0)) == pow(1.15, 2), "Mouse wheel: 15% per line")
            assert(V.wheelZoomFactor(deltas(false, 0, 0, 3)) == 1.15, "One step in the scroll direction")
            assert(V.wheelZoomFactor(deltas(false, 0, 0, -3)) == pow(1.15, -1))
            assert(V.wheelZoomFactor(deltas(false, 0, 7, 0)) == nil && V.wheelZoomFactor(deltas(true, 3, 0, 0)) == nil, "No scroll, no zoom")
            assert(V.wheelDelta(deltas(true, 9, 1, 2)) == 2 && V.wheelDelta(deltas(false, 9, 1, 2)) == 9)
            assert(V.firstNonZero(0, 4) == 4 && V.firstNonZero(3, 4) == 3)
            assert(V.wheelSteps(deltas(false, -2, 0, 0), delta: -2) == -2 && V.wheelSteps(deltas(false, 0, 0, 0), delta: 5) == 1)

            let clip = NSClipView(frame: NSRect(x: 0, y: 0, width: 100, height: 80))
            assert(V.zoomAnchor(in: clip, at: NSPoint(x: 30, y: 20)) == NSPoint(x: 30, y: 20))
            assert(V.zoomAnchor(in: clip, at: NSPoint(x: 300, y: 200)) == NSPoint(x: 50, y: 40), "Outside: the middle")
        }

        testRunner("Canvas - ⌘-scroll and pinch zoom a canvas in a plain scroll view") {
            let doc = EditorDocument(image: makeImage())
            let canvas = EditorCanvasView(document: doc)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            sv.allowsMagnification = true
            sv.minMagnification = 0.25
            sv.maxMagnification = 4.0
            sv.documentView = canvas
            window.contentView = sv

            canvas.scrollWheel(with: scrollEvent(lines: 1))
            assert(abs(sv.magnification - 1.15) < 0.001 && canvas.zoomScale == sv.magnification, "One wheel line zooms in 15%")
            canvas.scrollWheel(with: scrollEvent(lines: -1))
            assert(abs(sv.magnification - 1.0) < 0.001, "and back out")
            canvas.scrollWheel(with: scrollEvent(lines: 0))
            assert(abs(sv.magnification - 1.0) < 0.001, "No scroll, no zoom")
            canvas.scrollWheel(with: scrollEvent(lines: 1, command: false))
            assert(abs(sv.magnification - 1.0) < 0.001, "Without ⌘ the wheel scrolls")
            canvas.scrollWheel(with: scrollEvent(lines: 20, pixels: true))
            assert(sv.magnification > 1.0, "Precise scrolling zooms smoothly")

            sv.magnification = 1.0
            canvas.magnify(with: MockPinch(delta: 0.5))
            assert(abs(sv.magnification - 1.5) < 0.001 && canvas.zoomScale == sv.magnification)
            canvas.magnify(with: MockPinch(delta: 0))
            assert(abs(sv.magnification - 1.5) < 0.001, "No change")
            sv.magnification = 4.0
            canvas.magnify(with: MockPinch(delta: 0.5))
            assert(sv.magnification == 4.0, "Kept within the maximum")

            // Outside a scroll view the gesture goes up the responder chain
            let loose = EditorCanvasView(document: doc)
            loose.magnify(with: MockPinch(delta: 0.5))
            assert(loose.zoomScale == 1.0)
            window.close()
        }
    }

    // MARK: - Editor plumbing, encoding, cursors

    @MainActor
    private static func runPlumbingTests(_ testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Canvas - Text editor notifications and commands reach only the current editor") {
            let h = Harness()
            let text = TextLayer(text: "Hi", center: CGPoint(x: 200, y: 150))
            h.doc.addLayer(text)
            h.canvas.beginCalloutEditing(text, isNew: false)
            guard let editor = h.canvas.calloutEditor else {
                throw NSError(domain: "CanvasTests", code: 11, userInfo: [NSLocalizedDescriptionKey: "Editing needs an editor"])
            }
            let stranger = CalloutTextView()
            stranger.string = "Other"
            h.canvas.textDidChange(Notification(name: NSText.didChangeNotification, object: stranger))
            h.canvas.textDidChange(Notification(name: NSText.didChangeNotification, object: nil))
            assert(text.text == "Hi", "Another editor's change is ignored")
            editor.string = "Hi there"
            h.canvas.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
            assert(text.text == "Hi there", "The layer follows the editor")

            assert(!h.canvas.textView(stranger, doCommandBy: #selector(NSResponder.insertTab(_:))))
            assert(h.canvas.textView(editor, doCommandBy: #selector(NSResponder.insertTab(_:))), "Tab is swallowed")
            assert(h.canvas.textView(editor, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
            assert(!h.canvas.textView(editor, doCommandBy: #selector(NSResponder.moveLeft(_:))), "Other commands edit normally")
            assert(h.canvas.isEditingCallout)
            assert(h.canvas.textView(editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            assert(!h.canvas.isEditingCallout, "Esc finishes editing")
            h.close()
        }

        testRunner("Canvas - Undo while editing takes the session back") {
            let h = Harness()
            let text = TextLayer(text: "Old", center: CGPoint(x: 200, y: 150))
            h.doc.addLayer(text)
            h.canvas.beginCalloutEditing(text, isNew: false)
            h.canvas.calloutEditor?.string = "Changed"
            h.canvas.performUndo()
            assert(!h.canvas.isEditingCallout && (h.doc.layers.first as? TextLayer)?.text == "Old", "A changed session is undone")

            // A new, untouched text box is simply removed
            let fresh = TextLayer(center: CGPoint(x: 100, y: 100))
            let pre = h.doc.layers.map { $0.clone() }
            h.doc.layers.append(fresh)
            h.canvas.beginCalloutEditing(fresh, isNew: true, preSession: pre)
            h.canvas.revertCalloutSession()
            assert(h.doc.layers.count == 1 && !h.doc.layers.contains(where: { $0.id == fresh.id }))
            // An unchanged existing one leaves the layers alone
            guard let kept = h.doc.layers.first as? TextLayer else {
                throw NSError(domain: "CanvasTests", code: 12, userInfo: [NSLocalizedDescriptionKey: "The text must remain"])
            }
            h.canvas.beginCalloutEditing(kept, isNew: false)
            h.canvas.revertCalloutSession()
            assert(h.doc.layers.count == 1 && kept.text == "Old")
            h.canvas.revertCalloutSession() // no session: nothing happens

            // Arrow + Text left empty: undo takes the arrow back too
            h.doc.layers = []
            h.doc.activeTool = .arrowText
            h.drag([CGPoint(x: 200, y: 150), CGPoint(x: 250, y: 150), CGPoint(x: 300, y: 150)])
            assert(h.canvas.isEditingCallout && h.doc.layers.count == 2)
            h.canvas.performUndo()
            assert(!h.canvas.isEditingCallout && h.doc.layers.isEmpty, "The arrow goes with its empty text")
            h.close()
        }

        testRunner("Canvas - Composition encoding per format") {
            let image = makeImage(width: 8, height: 8)
            let png = EditorCanvasView.encode(image, format: .png)
            assert(png.map { [UInt8]($0.prefix(4)) == [0x89, 0x50, 0x4E, 0x47] } == true, "PNG signature")
            let jpeg = EditorCanvasView.encode(image, format: .jpeg)
            assert(jpeg.map { [UInt8]($0.prefix(2)) == [0xFF, 0xD8] } == true, "JPEG signature")
            assert((EditorCanvasView.encodingProperties(for: .jpeg)[.compressionFactor] as? Double) == 0.95)
            assert(EditorCanvasView.encodingProperties(for: .png).isEmpty)
        }

        testRunner("Canvas - Callout editor key and scroll plumbing") {
            assert(CalloutTextView.isPlainCommand([.command]) && CalloutTextView.isPlainCommand([.command, .shift]))
            assert(!CalloutTextView.isPlainCommand([.command, .option]) && !CalloutTextView.isPlainCommand([.shift]))
            assert(CalloutTextView.undoCommand(isShift: false) == .revertSession && CalloutTextView.undoCommand(isShift: true) == CalloutTextView.EditCommand.none)
            assert(CalloutTextView.plainEditCommand(key: "v", isShift: false) == .paste && CalloutTextView.plainEditCommand(key: "v", isShift: true) == nil)

            // Built on a container from another text stack, or on a bare container
            let storage = NSTextStorage(string: "abc")
            let manager = NSLayoutManager()
            storage.addLayoutManager(manager)
            let container = NSTextContainer(size: NSSize(width: 100, height: 100))
            manager.addTextContainer(container)
            let shared = CalloutTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40), textContainer: container)
            assert(shared.string == "abc", "Shows the shared storage")
            let bare = CalloutTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40), textContainer: NSTextContainer(size: NSSize(width: 100, height: 100)))
            assert(bare.frame.width == 100)

            // ⌘-scroll outside an editor panel does nothing; plain scrolling goes to the text view
            let editor = CalloutTextView()
            editor.scrollWheel(with: scrollEvent(lines: 1))
            editor.scrollWheel(with: scrollEvent(lines: 1, command: false))
            assert(editor.string.isEmpty)
        }

        testRunner("Canvas - Cursor images draw their arrows") {
            func drawn(_ image: NSImage) -> NSBitmapImageRep {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width), pixelsHigh: Int(image.size.height),
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: NSRect(origin: .zero, size: image.size))
                NSGraphicsContext.restoreGraphicsState()
                return rep
            }
            func opaquePixels(_ rep: NSBitmapImageRep) -> Int {
                var count = 0
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                        count += 1
                    }
                }
                return count
            }
            assert(opaquePixels(drawn(NSCursor.ufoPointer.image)) > 20, "The pointer is drawn")
            let move = drawn(NSCursor.sleekMove.image)
            assert(opaquePixels(move) > 20, "The move arrows are drawn")
            assert((move.colorAt(x: 20, y: 14)?.alphaComponent ?? 0) > 0.5, "An arm reaches right of the center")
            assert((move.colorAt(x: 2, y: 2)?.alphaComponent ?? 1) == 0, "Corners stay clear")
        }
    }
}
