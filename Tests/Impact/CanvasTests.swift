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
}
