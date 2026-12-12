import Foundation
import CoreGraphics
import AppKit

public final class EditorCanvasView: NSView, NSDraggingSource {
    public private(set) var document: EditorDocument

    // Interactive drawing & manipulation state
    var activeCreatingLayer: AnnotationLayer?
    var activeDraggingLayer: AnnotationLayer?
    private var activeHandleIndex: Int?
    private var activeDraggingRectIndex: Int?
    private var initialRectForDrag: CGRect?
    private var dragStartPoint: CGPoint = .zero
    private var calloutGrabOffset: CGPoint = .zero
    private var lastDragPoint: CGPoint = .zero
    // A press that never drags leaves the layers unchanged: its snapshot is dropped on mouse-up
    private var snapshotSerialAtMouseDown = 0
    private var didDragSinceMouseDown = false
    private var isSpacePressed: Bool = false
    private(set) var isShiftPressed: Bool = false
    var hoveredLayer: AnnotationLayer?
    var hoverOutlineLayer: AnnotationLayer?
    var hoverAlpha: CGFloat = 0.0
    private var canvasTrackingArea: NSTrackingArea?
    private(set) var currentMouseCanvasPoint: CGPoint?
    /// Canvas origin `currentMouseCanvasPoint` was computed against: when the elastic canvas grows left/down,
    /// the same pointer position maps to a different canvas point
    private var pointerCanvasOrigin: CGPoint = .zero

    /// The color picker follows the image pixel under the pointer (top-left origin); fires only when it changes
    public var onPointerPixelChanged: ((Int, Int) -> Void)?
    private var lastPointerPixel: (x: Int, y: Int)?

    // Crop selection (Select tool): dragging on empty canvas draws it; Enter crops, Esc or a click outside removes it
    public private(set) var cropSelection: CGRect?
    private enum CropGesture {
        case pending(start: CGPoint)          // press outside any selection; a drag turns it into .creating
        case creating(start: CGPoint)
        case resizing(handle: Int, initial: CGRect)
        case moving(initial: CGRect, start: CGPoint)
    }
    private var cropGesture: CropGesture?

    // Zoom & Pan
    public var zoomScale: CGFloat = 1.0
    public var onCloseRequested: (() -> Void)?
    private(set) var isRightPanning: Bool = false
    private var rightPanStartWindowPoint: NSPoint = .zero

    // In-place callout/text editing
    private struct CalloutEditSession {
        let layer: TextEditableLayer
        let isNew: Bool
        let preSession: [AnnotationLayer] // clones taken before the layer was appended (new) or before editing
        let originalText: String
        let originalColor: String
    }
    private var calloutSession: CalloutEditSession?
    private(set) var calloutEditor: CalloutTextView?
    public var isEditingCallout: Bool { calloutSession != nil }
    private var isEndingCalloutEditing = false
    // A click on the already-selected callout/text body: edits on mouse-up unless it turns into a drag
    private var pendingEditCallout: TextEditableLayer?

    // Layered rendering: the checkerboard is the canvas layer's pattern background, the original image
    // is GPU-composited layer contents, and only filters, annotations and editing UI are drawn on the CPU
    private let imageView = CanvasImageView()
    private var annotationView: CanvasAnnotationView!

    public init(document: EditorDocument) {
        self.document = document
        super.init(frame: NSRect(origin: .zero, size: document.activeCanvasBounds.size))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        annotationView = CanvasAnnotationView(canvas: self)
        addSubview(imageView)
        addSubview(annotationView)
        imageView.image = document.originalImage
        layoutCanvasSubviews()

        setupDocumentCallbacks()
    }

    override public var wantsUpdateLayer: Bool { true }

    override public func updateLayer() {
        layer?.backgroundColor = Self.checkerboardPatternColor
    }

    /// Redraw requests go to the annotation surface; the canvas layer itself only shows the checkerboard
    override public var needsDisplay: Bool {
        get { annotationView?.needsDisplay ?? super.needsDisplay }
        set {
            guard let annotationView = annotationView else {
                super.needsDisplay = newValue
                return
            }
            annotationView.needsDisplay = newValue
        }
    }

    override public func setNeedsDisplay(_ invalidRect: NSRect) {
        guard let annotationView = annotationView else {
            super.setNeedsDisplay(invalidRect)
            return
        }
        annotationView.setNeedsDisplay(invalidRect)
    }

    override public func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutCanvasSubviews()
    }

    private func layoutCanvasSubviews() {
        annotationView?.frame = bounds
        let canvasOrigin = document.activeCanvasBounds.origin
        imageView.frame = document.originalImageBounds.offsetBy(dx: -canvasOrigin.x, dy: -canvasOrigin.y)
    }

    /// Follows the document's elastic bounds: resizes the canvas and keeps the image and editor in place
    public func canvasBoundsDidChange() {
        frame = NSRect(origin: .zero, size: document.activeCanvasBounds.size)
        layoutCanvasSubviews()
        remapPointerAfterOriginChange()
        // A crop selection never reaches past the canvas (e.g. after undo shrinks it)
        if let selection = cropSelection, cropGesture == nil {
            let clamped = selection.intersection(document.activeCanvasBounds)
            cropSelection = clamped.isNull || document.normalizedCropRect(clamped) == nil ? nil : clamped
        }
        // The elastic origin shifts when the canvas grows left/up; keep the editor on its bubble
        positionCalloutEditor()
        // Content moved under a still pointer (e.g. undoing a crop, or a layer growing the canvas left)
        refreshHoverState()
        needsDisplay = true
    }

    /// Re-derives the pointer's canvas point after the canvas origin moved. With a window, the live pointer is
    /// authoritative (the scroll view may also have moved); without one, or mid-gesture, shift by the origin delta
    private func remapPointerAfterOriginChange() {
        let newOrigin = document.activeCanvasBounds.origin
        defer { pointerCanvasOrigin = newOrigin }
        guard let point = currentMouseCanvasPoint, needsPointerRemap(to: newOrigin) else { return }
        // Mid-gesture the pointer may be dragged past the view; mouseDragged owns the point then, so only shift it
        if let window, !isGestureInProgress {
            currentMouseCanvasPoint = livePointerCanvasPoint(in: window)
        } else {
            currentMouseCanvasPoint = Self.shift(point, from: pointerCanvasOrigin, to: newOrigin)
        }
    }

    private func needsPointerRemap(to newOrigin: CGPoint) -> Bool {
        newOrigin != pointerCanvasOrigin || window != nil
    }

    /// The live pointer as a canvas point; nil when it is outside the visible part of the canvas
    private func livePointerCanvasPoint(in window: NSWindow) -> CGPoint? {
        let viewPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(viewPoint) ? canvasPoint(fromViewPoint: viewPoint) : nil
    }

    /// The same view position expressed against a moved canvas origin
    static func shift(_ point: CGPoint, from oldOrigin: CGPoint, to newOrigin: CGPoint) -> CGPoint {
        CGPoint(x: point.x + newOrigin.x - oldOrigin.x, y: point.y + newOrigin.y - oldOrigin.y)
    }

    /// Repaints the area of a canvas-space rect (e.g. a moving brush preview)
    private func setNeedsDisplay(canvasRect rect: CGRect) {
        let origin = document.activeCanvasBounds.origin
        setNeedsDisplay(rect.offsetBy(dx: -origin.x, dy: -origin.y))
    }

    private func setupDocumentCallbacks() {
        document.onNeedsDisplay = { [weak self] in
            self?.needsDisplay = true
        }

        document.onLayersChanged = { [weak self] in
            self?.refreshHoverState()
        }
        pointerCanvasOrigin = document.activeCanvasBounds.origin

        document.onBoundsChanged = { [weak self] _ in
            self?.canvasBoundsDidChange()
        }

        document.onImageChanged = { [weak self] image in
            guard let self = self else { return }
            // A new base image (crop, or undoing one) moves the coordinates: the selection no longer points anywhere
            self.clearCropSelection()
            self.imageView.image = image
            self.layoutCanvasSubviews()
            self.needsDisplay = true
            // After the crop or undo finishes updating the canvas bounds, size the window to the new image
            DispatchQueue.main.async { [weak self] in
                (self?.window as? EditorPanel)?.fitWindowToCanvas()
            }
        }

        // Switching to any other tool finishes the session; the new tool stays active
        document.onActiveToolChanged = { [weak self] tool in
            self?.activeToolDidChange(tool)
        }
    }

    /// Switching to any other tool finishes the session; the new tool stays active
    func activeToolDidChange(_ tool: LayerType) {
        if tool != .select {
            clearCropSelection()
        }
        guard !isEndingCalloutEditing, !Self.isTextTool(tool), isEditingCallout else { return }
        finishCalloutEditing(switchToSelect: false)
    }

    /// Tools that create a text editing session: switching to one keeps the current session open
    static func isTextTool(_ tool: LayerType) -> Bool {
        [.callout, .text, .arrowText].contains(tool)
    }

    /// Dynamically loads a new document into this canvas view
    public func setDocument(_ newDoc: EditorDocument) {
        endCalloutEditing()
        self.document = newDoc
        self.activeCreatingLayer = nil
        self.activeDraggingLayer = nil
        self.pendingEditCallout = nil
        self.activeHandleIndex = nil
        self.activeDraggingRectIndex = nil
        self.initialRectForDrag = nil
        self.cropSelection = nil
        self.cropGesture = nil
        self.hoveredLayer = nil
        self.hoverOutlineLayer = nil
        self.zoomScale = 1.0
        self.frame = NSRect(origin: .zero, size: newDoc.activeCanvasBounds.size)
        imageView.image = newDoc.originalImage
        layoutCanvasSubviews()
        setupDocumentCallbacks()
        self.needsDisplay = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var isFlipped: Bool { true } // Flipped so (0,0) is top-left, matching macOS image conventions
    override public var acceptsFirstResponder: Bool { true }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = canvasTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        canvasTrackingArea = area
    }

    // MARK: - Drawing Pipeline (Section 6)

    /// Draws everything above the image (which is layer contents underneath): filters, annotations, editing UI
    func drawAnnotations(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        context.saveGState()

        // Translate origin according to activeCanvasBounds to anchor image
        let origin = document.activeCanvasBounds.origin
        context.translateBy(x: -origin.x, y: -origin.y)
        // Layers entirely outside the repainted area are skipped (with room for shadows)
        let visibleCanvasRect = dirtyRect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -12, dy: -12)

        // 2a. Blur / Pixelate layers (always UNDER the spotlight overlay)
        drawBlurFilters(in: context, visibleRect: visibleCanvasRect)
        // 2b. Spotlight overlay (always ON TOP of blur layers)
        drawSpotlightOverlay(in: context)
        // 3. Vector layers (shapes, arrows, dimension, counter) sorted by zIndex
        drawVectorLayers(vectorLayersToDraw(visibleRect: visibleCanvasRect), in: context)
        // 4. Blur highlight / translucent rectangle during live drag creation or move
        drawLiveBlurHighlights(in: context)
        // 5. Active selection handles & UI
        drawSelectionHandles(in: context)
        // 5b. Crop selection: dims everything outside it, annotations included, as the crop removes them
        drawCropSelection(in: context)
        // 6. Brush outline preview (highlighter or pen)
        drawBrushPreviewIfNeeded(in: context)

        context.restoreGState()
    }

    private func applyFilter(_ filter: FilterLayer, in context: CGContext) {
        filter.applyFilter(to: document.originalImage, canvasBounds: document.activeCanvasBounds, in: context)
    }

    /// Blur / pixelate layers; one being dragged is not drawn blurred mid-drag
    private func drawBlurFilters(in context: CGContext, visibleRect: CGRect) {
        let filters = document.layers.compactMap { Self.visibleBlurFilter($0, in: visibleRect) }
        for filter in filters where activeDraggingLayer?.id != filter.id {
            applyFilter(filter, in: context)
        }
    }

    /// The layer as a visible blur / pixelate filter that reaches into `rect`, else nil
    static func visibleBlurFilter(_ layer: AnnotationLayer, in rect: CGRect) -> FilterLayer? {
        guard layer.isVisible, let filter = layer as? FilterLayer, filter.filterMode != .spotlight,
              filter.getBoundingBox().intersects(rect) else { return nil }
        return filter
    }

    /// A blur / pixelate filter (not the spotlight)
    static func isBlurFilter(_ layer: AnnotationLayer) -> Bool {
        (layer as? FilterLayer).map { $0.filterMode != .spotlight } ?? false
    }

    /// The spotlight being drawn right now, if any
    var liveSpotlight: FilterLayer? {
        guard let live = activeCreatingLayer as? FilterLayer, live.filterMode == .spotlight else { return nil }
        return live
    }

    /// Combines a live creating spotlight with the existing spotlight overlay, so there is only one unified overlay
    private func drawSpotlightOverlay(in context: CGContext) {
        let liveRect = liveSpotlight?.rects.first
        var drawnSpotlight = false
        for layer in document.layers where layer.isVisible {
            guard let filter = layer as? FilterLayer, filter.filterMode == .spotlight else { continue }
            drawnSpotlight = true
            applyFilter(Self.spotlight(filter, adding: liveRect), in: context)
        }
        if !drawnSpotlight {
            drawStandaloneSpotlight(in: context)
        }
    }

    /// The spotlight with one more hole (a copy); the spotlight itself when there is none to add
    static func spotlight(_ filter: FilterLayer, adding hole: CGRect?) -> FilterLayer {
        guard let hole else { return filter }
        return FilterLayer(
            rects: filter.rects + [hole],
            filterMode: .spotlight,
            intensity: filter.intensity,
            color: filter.color,
            strokeWidth: filter.strokeWidth,
            cornerRadius: filter.cornerRadius
        )
    }

    /// No spotlight layer yet: the one being drawn, or the empty dim overlay while the spotlight tool is active
    private func drawStandaloneSpotlight(in context: CGContext) {
        if let live = liveSpotlight {
            applyFilter(live, in: context)
        } else if document.activeTool == .spotlight {
            applyFilter(FilterLayer(rects: [], filterMode: .spotlight), in: context)
        }
    }

    /// Visible vector layers in the repainted area plus the live one, by zIndex (blur filters draw elsewhere)
    func vectorLayersToDraw(visibleRect: CGRect) -> [AnnotationLayer] {
        var allLayers = document.layers.filter { isDrawnAsVector($0, visibleIn: visibleRect) }
        if let live = activeCreatingLayer, !Self.isBlurFilter(live) {
            allLayers.append(live)
        }
        allLayers.sort { $0.zIndex < $1.zIndex }
        return allLayers
    }

    private func isDrawnAsVector(_ layer: AnnotationLayer, visibleIn rect: CGRect) -> Bool {
        guard layer.isVisible, layer.getBoundingBox().intersects(rect) else { return false }
        // A blur filter being dragged shows only its highlight
        return !(layer.id == activeDraggingLayer?.id && Self.isBlurFilter(layer))
    }

    private func drawVectorLayers(_ layers: [AnnotationLayer], in context: CGContext) {
        let nsCtx = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        for layer in layers {
            layer.draw(in: context, scale: zoomScale)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Translucent highlight over a blur filter being created or moved
    private func drawLiveBlurHighlights(in context: CGContext) {
        let blurs = [activeCreatingLayer, activeDraggingLayer].compactMap { $0 as? FilterLayer }.filter { $0.filterMode != .spotlight }
        for r in blurs.flatMap({ $0.rects }) {
            drawBlurHighlight(rect: r, in: context)
        }
    }

    private var isBrushTool: Bool {
        document.activeTool == .highlighter || document.activeTool == .pen
    }

    private func drawBrushPreviewIfNeeded(in context: CGContext) {
        guard isBrushTool, activeCreatingLayer == nil, let pt = currentMouseCanvasPoint else { return }
        drawBrushOutline(at: pt, in: context, strokeWidth: brushPreviewWidth)
    }

    private static let checkerboardPatternColor: CGColor = {
        let tile = NSImage(cgImage: checkerboardTile, size: NSSize(width: 32, height: 32))
        return NSColor(patternImage: tile).cgColor
    }()

    private static let checkerboardTile: CGImage = {
        let size = 32
        let half = 16
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.setFillColor(CGColor(red: 0.16, green: 0.16, blue: 0.16, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: half, height: half))
        ctx.fill(CGRect(x: half, y: half, width: half, height: half))
        return ctx.makeImage()!
    }()
    private static let selectionAccentCGColor = CGColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
    private static let handleFillCGColor = CGColor(gray: 1.0, alpha: 1.0)
    private static let counterHandleBorderCGColor = CGColor(gray: 0.25, alpha: 0.9)
    private static let blurHighlightFillCGColor = CGColor(srgbRed: 0.15, green: 0.55, blue: 0.95, alpha: 0.28)
    private static let brushDarkOutlineCGColor = CGColor(gray: 0.0, alpha: 0.60)
    private static let brushLightOutlineCGColor = CGColor(gray: 1.0, alpha: 0.95)

    private func drawSelectionHandles(in context: CGContext) {
        let selectedLayers = document.getSelectedLayers()

        context.saveGState()

        // 1. Crisp hover indicator for all annotation elements (instant, no fade, razor-sharp)
        drawHoverOutline(in: context, selectedLayers: selectedLayers)

        if !selectedLayers.isEmpty {
            context.setStrokeColor(Self.selectionAccentCGColor)
            context.setLineWidth(1.5)
            for layer in selectedLayers {
                drawHandles(for: layer, in: context)
            }
        }

        context.restoreGState()
    }

    /// The hovered layer that gets an outline: visible, still in the document and not selected
    func hoverOutlineTarget(selectedLayers: [AnnotationLayer]) -> AnnotationLayer? {
        guard let target = hoverOutlineLayer, target.isVisible,
              document.layers.contains(where: { $0 === target }),
              !selectedLayers.contains(where: { $0.id == target.id }) else { return nil }
        return target
    }

    private func drawHoverOutline(in context: CGContext, selectedLayers: [AnnotationLayer]) {
        guard let target = hoverOutlineTarget(selectedLayers: selectedLayers), let path = hoverPath(for: target) else { return }
        context.saveGState()
        // Crisp vibrant macOS accent blue stroke
        context.setStrokeColor(Self.selectionAccentCGColor)
        context.setLineWidth(1.5)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func drawHandles(for layer: AnnotationLayer, in context: CGContext) {
        if let counter = layer as? CounterLayer {
            drawCounterHandle(counter, in: context)
            return
        }
        let handleRadius: CGFloat = 4.5
        for handlePoint in handlePoints(for: layer) {
            let p = Self.keepOnCanvas(handlePoint, inset: handleRadius + 0.75, canvas: document.activeCanvasBounds)
            let handleRect = CGRect(x: p.x - handleRadius, y: p.y - handleRadius, width: handleRadius * 2, height: handleRadius * 2)
            context.setFillColor(Self.handleFillCGColor)
            context.fillEllipse(in: handleRect)
            context.setStrokeColor(Self.selectionAccentCGColor)
            context.setLineWidth(1.5)
            context.strokeEllipse(in: handleRect)
        }
    }

    /// Square rounded handle located on the tip of the peak
    private func drawCounterHandle(_ counter: CounterLayer, in context: CGContext) {
        let p = counter.getPeakPoint()
        let side: CGFloat = 8.5
        let handleRect = CGRect(x: p.x - side / 2.0, y: p.y - side / 2.0, width: side, height: side)
        let handlePath = CGPath(roundedRect: handleRect, cornerWidth: 2.0, cornerHeight: 2.0, transform: nil)

        context.setFillColor(Self.handleFillCGColor)
        context.addPath(handlePath)
        context.fillPath()

        context.setStrokeColor(Self.counterHandleBorderCGColor)
        context.setLineWidth(1.2)
        context.addPath(handlePath)
        context.strokePath()
    }

    /// Where the round selection handles of `layer` are drawn
    func handlePoints(for layer: AnnotationLayer) -> [CGPoint] {
        if let callout = layer as? CalloutLayer {
            // Handles are hidden while the callout's text is being edited
            return callout.id == calloutSession?.layer.id ? [] : [callout.tailTip]
        }
        return Self.shapeHandlePoints(layer) ?? Self.endpointHandlePoints(layer) ?? Self.boxHandlePoints(layer.getBoundingBox())
    }

    static func shapeHandlePoints(_ layer: AnnotationLayer) -> [CGPoint]? {
        if let rectLayer = layer as? RectangleLayer {
            return rectLayer.getHandlePoints()
        }
        if let ellipseLayer = layer as? EllipseLayer {
            return ellipseLayer.getHandlePoints()
        }
        if let filter = layer as? FilterLayer {
            return filter.filterMode == .spotlight ? filter.getHandlePointsForSelected() : filter.getHandlePoints()
        }
        return nil
    }

    static func endpointHandlePoints(_ layer: AnnotationLayer) -> [CGPoint]? {
        if let arrow = layer as? ArrowLayer {
            return [arrow.start, arrow.bendHandle, arrow.end]
        }
        if let line = layer as? LineLayer {
            return [line.start, line.end]
        }
        if let dim = layer as? DimensionLayer {
            return [dim.start, dim.end]
        }
        return hasNoHandles(layer) ? [] : nil
    }

    /// Text boxes have no handles; freehand strokes cannot be scaled, only moved
    static func hasNoHandles(_ layer: AnnotationLayer) -> Bool {
        layer is TextLayer || isFreehand(layer)
    }

    static func boxHandlePoints(_ box: CGRect) -> [CGPoint] {
        [
            CGPoint(x: box.minX, y: box.minY),
            CGPoint(x: box.maxX, y: box.minY),
            CGPoint(x: box.maxX, y: box.maxY),
            CGPoint(x: box.minX, y: box.maxY)
        ]
    }

    // MARK: - Canvas Coordinate Mapping

    private func canvasPoint(from event: NSEvent) -> CGPoint {
        canvasPoint(fromViewPoint: convert(event.locationInWindow, from: nil))
    }

    private func canvasPoint(fromViewPoint viewPoint: CGPoint) -> CGPoint {
        let offsetX = -document.activeCanvasBounds.origin.x
        let offsetY = -document.activeCanvasBounds.origin.y
        return CGPoint(x: viewPoint.x - offsetX, y: viewPoint.y - offsetY)
    }

    // MARK: - Mouse Interaction & Tool Matrix

    override public func mouseDown(with event: NSEvent) {
        let point = canvasPoint(from: event)

        // While editing, a click outside the callout finishes editing and does nothing else.
        // Body clicks land in the editor; clicks on the editing callout's beak are ignored.
        if let session = calloutSession {
            if !session.layer.contains(point: point) {
                endCalloutEditing()
            }
            return
        }

        currentMouseCanvasPoint = point
        dragStartPoint = point
        lastDragPoint = point
        pendingEditCallout = nil
        snapshotSerialAtMouseDown = document.snapshotSerial
        didDragSinceMouseDown = false

        clearHoverStateImmediately()

        // An active crop selection owns the mouse: handles resize it, the inside moves it,
        // a press outside removes it (and a drag from there starts a new one)
        if document.activeTool == .select, let selection = cropSelection {
            switch cropHit(at: point, in: selection) {
            case .handle(let handle):
                cropGesture = .resizing(handle: handle, initial: selection)
                needsDisplay = true
                return
            case .annotation:
                break // annotations inside the selection stay editable: fall through to normal handling
            case .inside:
                cropGesture = .moving(initial: selection, start: point)
                needsDisplay = true
                return
            case .outside:
                clearCropSelection()
                cropGesture = .pending(start: point)
                needsDisplay = true
                return
            }
        }

        // Check handle click on currently selected layer or any visible layer
        if let selected = document.getSelectedLayers().first,
           let handleIndex = selected.hitTestHandle(point: point) {
            document.saveSnapshot()
            if document.activeTool != .select && document.activeTool != .blur {
                document.activeTool = .select
                (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
                document.selectLayer(selected)
            }
            activeDraggingLayer = selected
            activeHandleIndex = handleIndex
            if let rectLayer = selected as? RectangleLayer {
                initialRectForDrag = rectLayer.rect
            } else if let ellipseLayer = selected as? EllipseLayer {
                initialRectForDrag = ellipseLayer.rect
            } else if let filter = selected as? FilterLayer {
                let rectIdx = handleIndex / 8
                filter.selectedRectIndex = rectIdx
                if rectIdx < filter.rects.count {
                    initialRectForDrag = filter.rects[rectIdx]
                }
            }
            return
        }
        for layer in document.layersTopToBottom() {
            if let handleIndex = layer.hitTestHandle(point: point) {
                document.saveSnapshot()
                if document.activeTool != .select && document.activeTool != .blur {
                    document.activeTool = .select
                    (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
                }
                document.selectLayer(layer)
                activeDraggingLayer = layer
                activeHandleIndex = handleIndex
                if let rectLayer = layer as? RectangleLayer {
                    initialRectForDrag = rectLayer.rect
                } else if let ellipseLayer = layer as? EllipseLayer {
                    initialRectForDrag = ellipseLayer.rect
                } else if let filter = layer as? FilterLayer {
                    let rectIdx = handleIndex / 8
                    filter.selectedRectIndex = rectIdx
                    if rectIdx < filter.rects.count {
                        initialRectForDrag = filter.rects[rectIdx]
                    }
                }
                return
            }
        }

        // Callout or Text body (tip handle already handled above): a double-click edits any callout/text,
        // a click on the selected one edits on mouse-up unless it becomes a drag
        if let hitEditable = document.layersTopToBottom().first(where: { ($0 as? TextEditableLayer)?.bodyRect.contains(point) == true }) as? TextEditableLayer {
            if event.clickCount >= 2 {
                beginCalloutEditing(hitEditable, isNew: false, caretAt: point)
                return
            }
            if document.selectedLayerIDs == [hitEditable.id] {
                pendingEditCallout = hitEditable
            }
        }

        // If clicking on or inside an already selected layer (e.g. Rectangle), drag-move it
        if let selected = document.getSelectedLayers().first {
            if selected.contains(point: point) {
                document.saveSnapshot()
                if document.activeTool != .select && document.activeTool != .blur {
                    document.activeTool = .select
                    (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
                    document.selectLayer(selected)
                }
                activeDraggingLayer = selected
                activeHandleIndex = nil
                if let filter = selected as? FilterLayer {
                    let rectIdx = filter.rectIndex(at: point) ?? 0
                    filter.selectedRectIndex = rectIdx
                    activeDraggingRectIndex = rectIdx
                    if rectIdx < filter.rects.count {
                        initialRectForDrag = filter.rects[rectIdx]
                    }
                }
                return
            }
        }

        // If clicking any existing visible annotation element while an annotation tool is active,
        // do not add a new element; immediately select it and revert activeTool to pointer (.select)
        if let hit = document.topLayer(at: point) {
            document.saveSnapshot()
            if document.activeTool != .select && document.activeTool != .blur {
                document.activeTool = .select
                (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
            }
            document.selectLayer(hit)
            activeDraggingLayer = hit
            activeHandleIndex = nil
            if let filter = hit as? FilterLayer {
                let rectIdx = filter.rectIndex(at: point) ?? 0
                filter.selectedRectIndex = rectIdx
                activeDraggingRectIndex = rectIdx
                if rectIdx < filter.rects.count {
                    initialRectForDrag = filter.rects[rectIdx]
                }
            }
            return
        }

        // If clicking inside a spotlight rectangle (hollow center) while spotlight tool is active, cancel tool to "Select (V)"
        if document.activeTool == .spotlight {
            if let spotlight = document.layers.reversed().first(where: { ($0 as? FilterLayer)?.filterMode == .spotlight }) as? FilterLayer {
                if let rectIdx = spotlight.rects.indices.reversed().first(where: { spotlight.rects[$0].standardized.contains(point) }) {
                    // Only selects (no snapshot: nothing changes, so no empty undo step)
                    document.activeTool = .select
                    (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
                    document.selectLayer(spotlight)
                    spotlight.selectedRectIndex = rectIdx
                    needsDisplay = true
                    return
                }
            }
        }

        switch document.activeTool {
        case .select:
            if let layer = document.selectLayer(at: point) {
                document.saveSnapshot()
                activeDraggingLayer = layer
                activeHandleIndex = nil
                (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
            } else {
                document.selectedLayerIDs.removeAll()
                if document.activeTool != .select {
                    document.activeTool = .select
                }
                (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
                // Dragging on empty canvas draws a crop selection
                cropGesture = .pending(start: point)
            }

        case .arrow, .arrowText:
            if let hit = document.topLayer(at: point) {
                document.saveSnapshot()
                document.selectLayer(hit)
                activeDraggingLayer = hit
                activeHandleIndex = nil
                return
            }
            let arrow = ArrowLayer(
                start: point,
                control: point,
                end: point,
                color: document.activeColor,
                strokeWidth: document.activeStrokeWidth
            )
            activeCreatingLayer = arrow

        case .rectangle:
            let rect = RectangleLayer(
                rect: CGRect(origin: point, size: .zero),
                color: document.activeColor,
                strokeWidth: document.activeStrokeWidth
            )
            activeCreatingLayer = rect

        case .ellipse:
            let ellipse = EllipseLayer(
                rect: CGRect(origin: point, size: .zero),
                isPerfectCircle: isShiftPressed,
                color: document.activeColor,
                strokeWidth: document.activeStrokeWidth
            )
            activeCreatingLayer = ellipse

        case .line:
            let line = LineLayer(
                start: point,
                end: point,
                color: document.activeColor,
                strokeWidth: document.activeStrokeWidth
            )
            activeCreatingLayer = line

        case .pen:
            let pen = PenLayer(
                points: [point],
                color: document.activeColor,
                strokeWidth: document.activeStrokeWidth
            )
            activeCreatingLayer = pen

        case .highlighter:
            let hl = HighlighterLayer(
                points: [point],
                color: document.activeColor,
                strokeWidth: 20.0
            )
            activeCreatingLayer = hl

        case .counter:
            if let hit = document.topLayer(at: point), let counter = hit as? CounterLayer {
                document.selectLayer(counter)
                activeDraggingLayer = counter
                activeHandleIndex = nil
                return
            }
            let counter = CounterLayer(
                tip: point,
                value: document.nextCounterValue(),
                color: document.activeColor
            )
            activeCreatingLayer = counter

        case .dimension:
            let dim = DimensionLayer(
                start: point,
                end: point,
                color: document.activeColor,
                strokeWidth: 2.0
            )
            dim.labelBounds = document.originalImageBounds
            activeCreatingLayer = dim

        case .spotlight:
            let spot = FilterLayer(
                rects: [CGRect(origin: point, size: .zero)],
                filterMode: .spotlight,
                color: document.activeColor
            )
            activeCreatingLayer = spot

        case .blur:
            let blur = FilterLayer(
                rects: [CGRect(origin: point, size: .zero)],
                filterMode: .gaussian,
                intensity: 6.0,
                color: document.activeColor
            )
            activeCreatingLayer = blur

        case .callout:
            // The press pins the beak tip; dragging places the body while the tip stays put
            let callout = CalloutLayer(tip: point, color: document.activeColor)
            calloutGrabOffset = CGPoint(x: point.x - callout.origin.x, y: point.y - callout.origin.y)
            activeCreatingLayer = callout

        case .text:
            let textLayer = TextLayer(center: point, color: document.activeColor)
            activeCreatingLayer = textLayer
        }

        needsDisplay = true
    }

    override public func mouseDragged(with event: NSEvent) {
        let point = canvasPoint(from: event)
        trackPointerPixel(at: point)
        // A pending edit click stays a click until it moves more than 3 pt; the callout only
        // starts moving then, so a click that edits leaves the layer untouched
        if pendingEditCallout != nil {
            if hypot(point.x - dragStartPoint.x, point.y - dragStartPoint.y) <= 3.0 { return }
            pendingEditCallout = nil
        }
        didDragSinceMouseDown = true

        if let gesture = cropGesture {
            // Space held while drawing moves the selection being drawn, like the other drawing tools
            if isSpacePressed, case .creating(let start) = gesture {
                let delta = CGPoint(x: point.x - lastDragPoint.x, y: point.y - lastDragPoint.y)
                cropGesture = .creating(start: CGPoint(x: start.x + delta.x, y: start.y + delta.y))
                if var selection = cropSelection {
                    let canvas = document.activeCanvasBounds
                    selection = selection.offsetBy(dx: delta.x, dy: delta.y)
                    selection.origin.x = min(max(selection.minX, canvas.minX), canvas.maxX - selection.width)
                    selection.origin.y = min(max(selection.minY, canvas.minY), canvas.maxY - selection.height)
                    cropSelection = selection
                }
                lastDragPoint = point
                needsDisplay = true
                return
            }
            updateCropGesture(to: point)
            lastDragPoint = point
            return
        }

        let delta = CGPoint(x: point.x - lastDragPoint.x, y: point.y - lastDragPoint.y)
        let changingLayer = activeDraggingLayer ?? activeCreatingLayer
        let areaBefore = repaintArea(for: changingLayer)

        // Micro-Interaction: Spacebar mid-draw translation (Section 3.1)
        if isSpacePressed {
            if let creating = activeCreatingLayer {
                creating.move(by: delta)
                dragStartPoint.x += delta.x
                dragStartPoint.y += delta.y
                document.computeElasticBounds()
                lastDragPoint = point
                repaint(changeOf: creating, from: areaBefore)
                return
            }
        }

        // 1. Moving an existing selected layer or handle
        if let dragging = activeDraggingLayer {
            if let handleIdx = activeHandleIndex {
                if let rectLayer = dragging as? RectangleLayer, let initRect = initialRectForDrag {
                    let oppX: CGFloat
                    let oppY: CGFloat
                    switch handleIdx {
                    case 0: oppX = initRect.maxX; oppY = initRect.maxY
                    case 1: oppX = initRect.maxX; oppY = initRect.maxY
                    case 2: oppX = initRect.minX; oppY = initRect.maxY
                    case 3: oppX = initRect.minX; oppY = initRect.maxY
                    case 4: oppX = initRect.minX; oppY = initRect.minY
                    case 5: oppX = initRect.minX; oppY = initRect.minY
                    case 6: oppX = initRect.maxX; oppY = initRect.minY
                    case 7: oppX = initRect.maxX; oppY = initRect.minY
                    default: oppX = initRect.maxX; oppY = initRect.maxY
                    }

                    switch handleIdx {
                    case 1, 5:
                        let newY = min(point.y, oppY)
                        let newH = max(4.0, abs(point.y - oppY))
                        rectLayer.rect = CGRect(x: initRect.minX, y: newY, width: initRect.width, height: newH)
                    case 7, 3:
                        let newX = min(point.x, oppX)
                        let newW = max(4.0, abs(point.x - oppX))
                        rectLayer.rect = CGRect(x: newX, y: initRect.minY, width: newW, height: initRect.height)
                    default:
                        // Corner handles (0, 2, 4, 6)
                        let newX = min(point.x, oppX)
                        let newW = max(4.0, abs(point.x - oppX))
                        let newY = min(point.y, oppY)
                        let newH = max(4.0, abs(point.y - oppY))
                        rectLayer.rect = CGRect(x: newX, y: newY, width: newW, height: newH)
                    }
                } else if let ellipseLayer = dragging as? EllipseLayer, let initRect = initialRectForDrag {
                    // Ellipse handles:
                    // 0: Top-Center (vertical resize)
                    // 1: Right-Center (horizontal resize)
                    // 2: Bottom-Center (vertical resize)
                    // 3: Left-Center (horizontal resize)
                    switch handleIdx {
                    case 0: // Top edge: vertical resize
                        let oppY = initRect.maxY
                        let newY = min(point.y, oppY)
                        let newH = max(4.0, abs(point.y - oppY))
                        var newRect = CGRect(x: initRect.minX, y: newY, width: initRect.width, height: newH)
                        if ellipseLayer.isPerfectCircle || isShiftPressed {
                            let side = newH
                            let cx = initRect.midX
                            newRect = CGRect(x: cx - side / 2.0, y: newY, width: side, height: side)
                        }
                        ellipseLayer.rect = newRect

                    case 1: // Right edge: horizontal resize
                        let oppX = initRect.minX
                        let newX = min(point.x, oppX)
                        let newW = max(4.0, abs(point.x - oppX))
                        var newRect = CGRect(x: newX, y: initRect.minY, width: newW, height: initRect.height)
                        if ellipseLayer.isPerfectCircle || isShiftPressed {
                            let side = newW
                            let cy = initRect.midY
                            newRect = CGRect(x: newX, y: cy - side / 2.0, width: side, height: side)
                        }
                        ellipseLayer.rect = newRect

                    case 2: // Bottom edge: vertical resize
                        let oppY = initRect.minY
                        let newY = min(point.y, oppY)
                        let newH = max(4.0, abs(point.y - oppY))
                        var newRect = CGRect(x: initRect.minX, y: newY, width: initRect.width, height: newH)
                        if ellipseLayer.isPerfectCircle || isShiftPressed {
                            let side = newH
                            let cx = initRect.midX
                            newRect = CGRect(x: cx - side / 2.0, y: newY, width: side, height: side)
                        }
                        ellipseLayer.rect = newRect

                    case 3: // Left edge: horizontal resize
                        let oppX = initRect.maxX
                        let newX = min(point.x, oppX)
                        let newW = max(4.0, abs(point.x - oppX))
                        var newRect = CGRect(x: newX, y: initRect.minY, width: newW, height: initRect.height)
                        if ellipseLayer.isPerfectCircle || isShiftPressed {
                            let side = newW
                            let cy = initRect.midY
                            newRect = CGRect(x: newX, y: cy - side / 2.0, width: side, height: side)
                        }
                        ellipseLayer.rect = newRect

                    default:
                        ellipseLayer.updateHandle(index: handleIdx, to: point)
                    }
                } else if let filter = dragging as? FilterLayer, let initRect = initialRectForDrag {
                    let rectIdx = handleIdx / 8
                    let subIdx = handleIdx % 8
                    let oppX: CGFloat
                    let oppY: CGFloat
                    switch subIdx {
                    case 0, 1: oppX = initRect.maxX; oppY = initRect.maxY
                    case 2, 3: oppX = initRect.minX; oppY = initRect.maxY
                    case 4, 5: oppX = initRect.minX; oppY = initRect.minY
                    case 6, 7: oppX = initRect.maxX; oppY = initRect.minY
                    default: oppX = initRect.maxX; oppY = initRect.maxY
                    }

                    if rectIdx < filter.rects.count {
                        switch subIdx {
                        case 1, 5:
                            let newY = min(point.y, oppY)
                            let newH = max(4.0, abs(point.y - oppY))
                            filter.rects[rectIdx] = CGRect(x: initRect.minX, y: newY, width: initRect.width, height: newH)
                        case 7, 3:
                            let newX = min(point.x, oppX)
                            let newW = max(4.0, abs(point.x - oppX))
                            filter.rects[rectIdx] = CGRect(x: newX, y: initRect.minY, width: newW, height: initRect.height)
                        default:
                            let newX = min(point.x, oppX)
                            let newW = max(4.0, abs(point.x - oppX))
                            let newY = min(point.y, oppY)
                            let newH = max(4.0, abs(point.y - oppY))
                            filter.rects[rectIdx] = CGRect(x: newX, y: newY, width: newW, height: newH)
                        }
                    }
                } else {
                    dragging.updateHandle(index: handleIdx, to: point)
                }
            } else {
                if let filter = dragging as? FilterLayer {
                    let idx = activeDraggingRectIndex ?? filter.selectedRectIndex ?? (filter.rects.count - 1)
                    if idx >= 0 && idx < filter.rects.count {
                        filter.rects[idx].origin.x += delta.x
                        filter.rects[idx].origin.y += delta.y
                    }
                } else {
                    dragging.move(by: delta)
                }
                NSCursor.fourDirectionalMove.set()
            }
            document.computeElasticBounds()
            lastDragPoint = point
            repaint(changeOf: dragging, from: areaBefore)
            return
        }

        // 2. Interactive creation sizing
        if let creating = activeCreatingLayer {
            if let arrow = creating as? ArrowLayer {
                if document.activeTool == .arrowText {
                    // Head stays locked at initial click point; base/tail tracks cursor
                    arrow.end = dragStartPoint
                    arrow.start = point
                    arrow.control = CGPoint(x: (arrow.start.x + arrow.end.x) / 2.0, y: (arrow.start.y + arrow.end.y) / 2.0)
                    arrow.updateRelativeControl()
                } else {
                    arrow.end = point
                    // Always start with straight: control point is collinear midpoint
                    arrow.control = CGPoint(x: (arrow.start.x + point.x) / 2.0, y: (arrow.start.y + point.y) / 2.0)
                    arrow.updateRelativeControl()
                }
            } else if let rect = creating as? RectangleLayer {
                rect.rect = CGRect(
                    x: min(dragStartPoint.x, point.x),
                    y: min(dragStartPoint.y, point.y),
                    width: abs(point.x - dragStartPoint.x),
                    height: abs(point.y - dragStartPoint.y)
                )
            } else if let ellipse = creating as? EllipseLayer {
                var w = point.x - dragStartPoint.x
                var h = point.y - dragStartPoint.y
                if isShiftPressed || ellipse.isPerfectCircle {
                    let side = max(abs(w), abs(h))
                    w = w >= 0 ? side : -side
                    h = h >= 0 ? side : -side
                }
                ellipse.rect = CGRect(
                    x: min(dragStartPoint.x, dragStartPoint.x + w),
                    y: min(dragStartPoint.y, dragStartPoint.y + h),
                    width: abs(w),
                    height: abs(h)
                )
            } else if let line = creating as? LineLayer {
                if isShiftPressed {
                    let dx = point.x - dragStartPoint.x
                    let dy = point.y - dragStartPoint.y
                    let angle = atan2(dy, dx)
                    let snapped = (round(angle / (.pi / 4.0))) * (.pi / 4.0)
                    let len = hypot(dx, dy)
                    line.end = CGPoint(x: dragStartPoint.x + len * cos(snapped), y: dragStartPoint.y + len * sin(snapped))
                } else {
                    line.end = point
                }
            } else if let pen = creating as? PenLayer {
                if let last = pen.points.last {
                    let dpx = point.x - last.x
                    let dpy = point.y - last.y
                    if dpx * dpx + dpy * dpy >= 4.0 {
                        pen.appendPoint(point)
                    }
                } else {
                    pen.appendPoint(point)
                }
            } else if let hl = creating as? HighlighterLayer {
                if let last = hl.points.last {
                    let dpx = point.x - last.x
                    let dpy = point.y - last.y
                    if dpx * dpx + dpy * dpy >= 4.0 {
                        hl.appendPoint(point)
                    }
                } else {
                    hl.appendPoint(point)
                }
            } else if let dim = creating as? DimensionLayer {
                dim.end = point
            } else if let callout = creating as? CalloutLayer {
                callout.origin = CGPoint(x: point.x - calloutGrabOffset.x, y: point.y - calloutGrabOffset.y)
            } else if let textLayer = creating as? TextLayer {
                textLayer.center = point
            } else if creating is CounterLayer {
                // Peak direction is fixed at default (7:30pm) upon placement.
                // Changing peak direction can only happen when grabbing the point located on the tip of the peak.
            } else if let filter = creating as? FilterLayer {
                let r = CGRect(
                    x: min(dragStartPoint.x, point.x),
                    y: min(dragStartPoint.y, point.y),
                    width: abs(point.x - dragStartPoint.x),
                    height: abs(point.y - dragStartPoint.y)
                )
                filter.rects = [r]
            }

            document.computeElasticBounds()
        }

        lastDragPoint = point
        repaint(changeOf: activeCreatingLayer, from: areaBefore)
    }

    // MARK: - Partial repaint

    /// The canvas area a layer's drawing covers, with its selection handles, hover outline and shadow;
    /// nil when its change can affect the whole canvas (the spotlight dims everything outside its holes)
    private func repaintArea(for layer: AnnotationLayer?) -> CGRect? {
        guard let layer = layer else { return nil }
        if let filter = layer as? FilterLayer, filter.filterMode == .spotlight { return nil }
        let area = layer.getBoundingBox() // includes an arrow's bend handle, which sits on the curve
        return area.insetBy(dx: -20, dy: -20)
    }

    /// Repaints only what a layer's change touched (old and new area), or everything when that can't be bounded.
    /// A drag step used to repaint the whole visible canvas: every blur, spotlight and annotation.
    private func repaint(changeOf layer: AnnotationLayer?, from areaBefore: CGRect?) {
        guard let before = areaBefore, let after = repaintArea(for: layer) else {
            onPartialRepaint?(nil)
            needsDisplay = true
            return
        }
        onPartialRepaint?(before.union(after))
        setNeedsDisplay(canvasRect: before.union(after))
    }

    /// Observes each drag-step repaint (canvas rect; nil = whole canvas). Tests check no area is missed.
    var onPartialRepaint: ((CGRect?) -> Void)?

    override public func mouseUp(with event: NSEvent) {
        if finishCropGesture(event) {
            return
        }
        beginPendingCalloutEdit(event)
        if let creating = activeCreatingLayer {
            if finishCreating(creating, event: event) {
                return
            }
            activeCreatingLayer = nil
            (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        }
        if activeDraggingLayer != nil {
            discardNoOpPressSnapshot()
        }
        finishMouseGesture(at: canvasPoint(from: event))
    }

    /// Ends a crop gesture (a selection too small to crop to is dropped); false when there is none
    private func finishCropGesture(_ event: NSEvent) -> Bool {
        guard cropGesture != nil else { return false }
        if case .creating = cropGesture, let selection = cropSelection,
           document.normalizedCropRect(selection) == nil {
            cropSelection = nil // too small to crop to
        }
        cropGesture = nil
        updateCursorForPoint(canvasPoint(from: event))
        needsDisplay = true
        return true
    }

    /// A click on the selected callout/text body that never turned into a drag: starts editing its text
    private func beginPendingCalloutEdit(_ event: NSEvent) {
        guard let callout = pendingEditCallout else { return }
        pendingEditCallout = nil
        // The mouseDown drag snapshot is a no-op; the editing session records its own step
        document.discardLastSnapshot()
        activeDraggingLayer = nil
        beginCalloutEditing(callout, isNew: false, caretAt: canvasPoint(from: event))
    }

    /// A press that never dragged changed nothing: drops the snapshot it took
    private func discardNoOpPressSnapshot() {
        if !didDragSinceMouseDown, document.snapshotSerial == snapshotSerialAtMouseDown + 1 {
            document.discardLastSnapshot()
        }
    }

    private func clearDragState() {
        activeDraggingLayer = nil
        activeHandleIndex = nil
        activeDraggingRectIndex = nil
        initialRectForDrag = nil
    }

    private func finishMouseGesture(at point: CGPoint) {
        clearDragState()
        currentMouseCanvasPoint = point
        updateCursorForPoint(point)
        needsDisplay = true
    }

    /// Commits the layer drawn by this gesture. True when the gesture is already fully finished (arrow + text)
    private func finishCreating(_ creating: AnnotationLayer, event: NSEvent) -> Bool {
        if let counter = creating as? CounterLayer {
            document.counterStep = counter.value + 1
            document.addLayer(counter)
            document.selectLayer(counter)
            return false
        }
        if let editable = creating as? TextEditableLayer {
            beginEditingNewTextLayer(editable, preSession: document.layers.map { $0.clone() })
            return false
        }
        if let arrow = creating as? ArrowLayer, Self.isValidCreationSize(arrow), document.activeTool == .arrowText {
            beginArrowText(for: arrow)
            finishMouseGesture(at: canvasPoint(from: event))
            return true
        }
        commitCreatedLayer(creating)
        return false
    }

    /// Appended without addLayer's snapshot: the editing session records one undo step when it ends
    private func beginEditingNewTextLayer(_ layer: TextEditableLayer, preSession: [AnnotationLayer]) {
        document.layers.append(layer)
        activeCreatingLayer = nil
        document.computeElasticBounds()
        beginCalloutEditing(layer, isNew: true, preSession: preSession)
    }

    /// Arrow + Text: keeps the arrow and opens a text box behind its start
    private func beginArrowText(for arrow: ArrowLayer) {
        let preSession = document.layers.map { $0.clone() }
        document.layers.append(arrow)
        let center = Self.arrowTextCenter(start: arrow.start, end: arrow.end, bodySize: TextLayer.bodySize(for: ""))
        beginEditingNewTextLayer(TextLayer(center: center, color: document.activeColor), preSession: preSession)
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
    }

    /// Center of an empty text box placed 12 pt beyond the arrow's start, on the side away from its end
    static func arrowTextCenter(start: CGPoint, end: CGPoint, bodySize: CGSize) -> CGPoint {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = sqrt(dx * dx + dy * dy)
        let oppX = -dx / len
        let oppY = -dy / len
        let hw = bodySize.width / 2.0
        let hh = bodySize.height / 2.0
        let gap: CGFloat = 12.0
        let rayDist = min(hw / max(abs(oppX), 0.0001), hh / max(abs(oppY), 0.0001))
        let totalDist = rayDist + gap
        return CGPoint(x: start.x + oppX * totalDist, y: start.y + oppY * totalDist)
    }

    private func commitCreatedLayer(_ creating: AnnotationLayer) {
        if Self.isValidCreationSize(creating) {
            commitValidLayer(creating)
        } else if let filter = creating as? FilterLayer, filter.filterMode == .spotlight {
            // Clicking on the overlay without creating a valid rectangle cancels tool to "Select (V)"
            document.cleanupEmptySpotlight()
            if document.activeTool != .select {
                document.activeTool = .select
            }
        }
    }

    private func commitValidLayer(_ creating: AnnotationLayer) {
        guard let filter = creating as? FilterLayer, filter.filterMode == .spotlight, let newHole = filter.rects.first else {
            document.addLayer(creating)
            document.selectLayer(creating)
            return
        }
        addSpotlightHole(newHole, from: filter)
    }

    /// A new spotlight hole joins the existing spotlight; the first one becomes the spotlight layer
    private func addSpotlightHole(_ newHole: CGRect, from filter: FilterLayer) {
        if let existingSpotlight = document.layers.first(where: { ($0 as? FilterLayer)?.filterMode == .spotlight }) as? FilterLayer {
            document.saveSnapshot()
            existingSpotlight.rects.append(newHole)
            existingSpotlight.selectedRectIndex = existingSpotlight.rects.count - 1
            document.selectLayer(existingSpotlight)
            document.computeElasticBounds()
        } else {
            filter.selectedRectIndex = 0
            document.addLayer(filter)
            document.selectLayer(filter)
        }
    }

    /// Whether a just-drawn layer is big enough to keep (a stray click draws nothing)
    static func isValidCreationSize(_ layer: AnnotationLayer) -> Bool {
        for check in creationSizeChecks {
            if let valid = check(layer) {
                return valid
            }
        }
        return true
    }

    /// One check per layer type: nil when the layer is not of that type
    private static let creationSizeChecks: [(AnnotationLayer) -> Bool?] = [
        { ($0 as? ArrowLayer).map { distanceSquared($0.start, $0.end) >= 100.0 } },
        { ($0 as? RectangleLayer).map { isValidBox($0.rect) } },
        { ($0 as? EllipseLayer).map { isValidBox($0.rect) } },
        { ($0 as? LineLayer).map { distanceSquared($0.start, $0.end) >= 36.0 } },
        // Any measurable distance is valid (1 px included); only a zero-length click is not
        { ($0 as? DimensionLayer).map { distanceSquared($0.start, $0.end) >= 1.0 } },
        { ($0 as? FilterLayer).map { $0.rects.first.map(isValidBox) ?? false } },
        { ($0 as? PenLayer).map { !$0.points.isEmpty } },
        { ($0 as? HighlighterLayer).map { !$0.points.isEmpty } }
    ]

    static func isValidBox(_ rect: CGRect) -> Bool {
        rect.width >= 6.0 && rect.height >= 6.0
    }

    static func distanceSquared(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        return dx * dx + dy * dy
    }

    // MARK: - Right-Click Pan Support

    override public func rightMouseDown(with event: NSEvent) {
        isRightPanning = true
        rightPanStartWindowPoint = event.locationInWindow
        NSCursor.closedHand.set()
    }

    override public func rightMouseDragged(with event: NSEvent) {
        guard isRightPanning, let clipView = enclosingScrollView?.contentView else { return }
        let currentWindowPoint = event.locationInWindow

        // Convert window points into clipView document coordinates, which automatically
        // divides by magnification and handles the flipped coordinate system, ensuring
        // the canvas moves 1:1 with screen pixels regardless of zoom level.
        let p1 = clipView.convert(rightPanStartWindowPoint, from: nil)
        let p2 = clipView.convert(currentWindowPoint, from: nil)
        let deltaX = p2.x - p1.x
        let deltaY = p2.y - p1.y
        rightPanStartWindowPoint = currentWindowPoint

        var newOrigin = clipView.bounds.origin
        newOrigin.x -= deltaX
        newOrigin.y -= deltaY

        clipView.scroll(to: clipView.constrainBoundsRect(NSRect(origin: newOrigin, size: clipView.bounds.size)).origin)
        enclosingScrollView?.reflectScrolledClipView(clipView)
        NSCursor.closedHand.set()
    }

    override public func rightMouseUp(with event: NSEvent) {
        isRightPanning = false
        updateCursorForPoint(canvasPoint(from: event))
    }

    override public func mouseEntered(with event: NSEvent) {
        let point = canvasPoint(from: event)
        moveBrushPreview(to: point)
        trackPointerPixel(at: point)
    }

    /// Reports the image pixel under `point` to the color picker
    func trackPointerPixel(at point: CGPoint) {
        let origin = document.originalImageBounds.origin
        let x = Int(floor(point.x - origin.x))
        let y = Int(floor(point.y - origin.y))
        if let last = lastPointerPixel, last.x == x, last.y == y { return }
        lastPointerPixel = (x, y)
        onPointerPixelChanged?(x, y)
    }

    /// Re-samples after scrolling or zooming moved the image under a still pointer
    func trackPointerPixelAtCurrentMouseLocation() {
        guard let window = window else { return }
        let viewPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(viewPoint) else { return }
        let origin = document.activeCanvasBounds.origin
        trackPointerPixel(at: CGPoint(x: viewPoint.x + origin.x, y: viewPoint.y + origin.y))
    }

    /// Tab: copies the hex of the color under the pointer
    public func copyPickedColor() {
        (window as? EditorPanel)?.copyPickedColor()
    }

    override public func mouseExited(with event: NSEvent) {
        moveBrushPreview(to: nil)
        updateHoverState(to: nil)
    }

    override public func mouseMoved(with event: NSEvent) {
        let point = canvasPoint(from: event)
        moveBrushPreview(to: point)
        trackPointerPixel(at: point)
        updateHoverState(to: hoveredLayer(at: point))
        updateCursorForPoint(point)
    }

    private func hoveredLayer(at point: CGPoint) -> AnnotationLayer? {
        document.layersTopToBottom().first { layer in
            layer.contains(point: point) || layer.hitTestHandle(point: point) != nil
        }
    }

    /// Re-hit-tests hover and cursor at the resting pointer after layers or the canvas origin changed under it
    private func refreshHoverState() {
        guard !isGestureInProgress else { return }
        if let point = currentMouseCanvasPoint {
            updateHoverState(to: hoveredLayer(at: point))
            updateCursorForPoint(point)
        } else if hoveredLayer != nil || hoverOutlineLayer != nil {
            clearHoverStateImmediately()
        }
    }

    /// Tracks the mouse; with the pen or highlighter, repaints only the old and new brush outline areas
    private func moveBrushPreview(to point: CGPoint?) {
        let previous = currentMouseCanvasPoint
        currentMouseCanvasPoint = point
        guard isBrushTool else { return }
        let radius = brushPreviewWidth / 2.0 + 4.0
        for p in [previous, point].compactMap({ $0 }) {
            setNeedsDisplay(canvasRect: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        }
    }

    private var brushPreviewWidth: CGFloat {
        document.activeTool == .highlighter ? 20.0 : document.activeStrokeWidth
    }

    func updateHoverState(to newLayer: AnnotationLayer?) {
        if newLayer !== hoveredLayer {
            let oldOutline = hoverOutlineLayer
            hoveredLayer = newLayer
            if let filter = newLayer as? FilterLayer, filter.filterMode != .spotlight {
                hoverOutlineLayer = nil
            } else {
                hoverOutlineLayer = newLayer
            }
            hoverAlpha = (newLayer != nil) ? 1.0 : 0.0
            repaintOutlines(oldOutline, hoverOutlineLayer)
        }
    }

    func hoverPath(for layer: AnnotationLayer) -> CGPath? {
        if let filter = layer as? FilterLayer {
            return spotlightHoverPath(filter)
        }
        if Self.isFreehand(layer) {
            return Self.freehandHoverPath(layer)
        }
        return Self.vectorHoverPath(layer)
    }

    /// Outline of a layer that is neither a filter nor freehand; unknown kinds get their rounded bounding box
    static func vectorHoverPath(_ layer: AnnotationLayer) -> CGPath {
        strokeHoverPath(layer) ?? shapeHoverPath(layer) ?? textHoverPath(layer)
            ?? CGPath(roundedRect: layer.getBoundingBox(), cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
    }

    static func isFreehand(_ layer: AnnotationLayer) -> Bool {
        layer is HighlighterLayer || layer is PenLayer
    }

    static func strokeHoverPath(_ layer: AnnotationLayer) -> CGPath? {
        if let counter = layer as? CounterLayer {
            return counter.pathForTeardrop()
        }
        if let arrow = layer as? ArrowLayer {
            return arrow.pathForArrow()
        }
        if let line = layer as? LineLayer {
            let path = CGMutablePath()
            path.move(to: line.start)
            path.addLine(to: line.end)
            return path
        }
        return nil
    }

    /// Freehand strokes outline their stroke (nil when it has no outline)
    static func freehandHoverPath(_ layer: AnnotationLayer) -> CGPath? {
        if let hl = layer as? HighlighterLayer {
            return hl.hoverOutlinePath()
        }
        return (layer as? PenLayer)?.hoverOutlinePath()
    }

    static func shapeHoverPath(_ layer: AnnotationLayer) -> CGPath? {
        if let rectLayer = layer as? RectangleLayer {
            return roundedRectPath(rectLayer.rect, cornerRadius: rectLayer.cornerRadius)
        }
        if let ellipseLayer = layer as? EllipseLayer {
            return CGPath(ellipseIn: ellipseLayer.rect, transform: nil)
        }
        if let dim = layer as? DimensionLayer {
            return dimensionHoverPath(dim)
        }
        return nil
    }

    static func textHoverPath(_ layer: AnnotationLayer) -> CGPath? {
        if let callout = layer as? CalloutLayer {
            return callout.pathForCallout()
        }
        if let textLayer = layer as? TextLayer {
            return CGPath(roundedRect: textLayer.bodyRect, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil)
        }
        return nil
    }

    /// A rounded rect whose corner radius never exceeds half its shorter side
    static func roundedRectPath(_ r: CGRect, cornerRadius: CGFloat) -> CGPath {
        let effectiveRadius = max(0.0, min(cornerRadius, min(r.width / 2.0, r.height / 2.0)))
        return CGPath(roundedRect: r, cornerWidth: effectiveRadius, cornerHeight: effectiveRadius, transform: nil)
    }

    /// The measuring line with its perpendicular end ticks
    static func dimensionHoverPath(_ dim: DimensionLayer) -> CGPath {
        let path = CGMutablePath()
        path.move(to: dim.start)
        path.addLine(to: dim.end)
        let angle = atan2(dim.end.y - dim.start.y, dim.end.x - dim.start.x)
        let perp = angle + .pi / 2.0
        let tickHalf: CGFloat = 7.0
        let s1 = CGPoint(x: dim.start.x - tickHalf * cos(perp), y: dim.start.y - tickHalf * sin(perp))
        let s2 = CGPoint(x: dim.start.x + tickHalf * cos(perp), y: dim.start.y + tickHalf * sin(perp))
        path.move(to: s1); path.addLine(to: s2)
        let e1 = CGPoint(x: dim.end.x - tickHalf * cos(perp), y: dim.end.y - tickHalf * sin(perp))
        let e2 = CGPoint(x: dim.end.x + tickHalf * cos(perp), y: dim.end.y + tickHalf * sin(perp))
        path.move(to: e1); path.addLine(to: e2)
        return path
    }

    /// Blur tool must have NO OUTLINE. Zero outline. Never outline. The spotlight outlines its holes
    /// (only the one under the pointer when it has several)
    func spotlightHoverPath(_ filter: FilterLayer) -> CGPath? {
        guard filter.filterMode == .spotlight else { return nil }
        let path = CGMutablePath()
        for r in spotlightRectsToOutline(filter) where r.width > 0 && r.height > 0 {
            path.addPath(Self.roundedRectPath(r, cornerRadius: filter.cornerRadius))
        }
        return path.isEmpty ? nil : path
    }

    private func spotlightRectsToOutline(_ filter: FilterLayer) -> [CGRect] {
        guard filter.rects.count > 1, let pt = currentMouseCanvasPoint,
              let idx = filter.rectIndex(at: pt) ?? filter.hitTestHandle(point: pt).map({ $0 / 8 }) else { return filter.rects }
        return [filter.rects[idx]]
    }

    func clearHoverStateImmediately() {
        let oldOutline = hoverOutlineLayer
        hoveredLayer = nil
        hoverOutlineLayer = nil
        hoverAlpha = 0.0
        repaintOutlines(oldOutline, nil)
    }

    /// Repaints where hover outlines were and are (not the whole canvas)
    private func repaintOutlines(_ a: AnnotationLayer?, _ b: AnnotationLayer?) {
        for layer in [a, b].compactMap({ $0 }) {
            if let area = repaintArea(for: layer) {
                setNeedsDisplay(canvasRect: area)
            } else {
                needsDisplay = true
            }
        }
    }

    private func drawBrushOutline(at point: CGPoint, in context: CGContext, strokeWidth: CGFloat) {
        context.saveGState()

        let radius = strokeWidth / 2.0
        let rect = CGRect(x: point.x - radius, y: point.y - radius, width: strokeWidth, height: strokeWidth)

        // Subtle color tint inside the brush outline
        context.setFillColor(FastColor.shared.cgColor(hex: document.activeColor, alpha: 0.25))
        context.fillEllipse(in: rect)

        // Outer contrasting stroke (dark shadow/stroke)
        context.setStrokeColor(Self.brushDarkOutlineCGColor)
        context.setLineWidth(max(1.0, strokeWidth <= 6.0 ? 1.0 : 2.0))
        context.strokeEllipse(in: rect)

        // Inner bright stroke
        context.setStrokeColor(Self.brushLightOutlineCGColor)
        context.setLineWidth(max(0.5, strokeWidth <= 6.0 ? 0.75 : 1.0))
        context.strokeEllipse(in: rect)

        // Center crosshair / precision dot
        context.setFillColor(Self.handleFillCGColor)
        context.fillEllipse(in: CGRect(x: point.x - 0.75, y: point.y - 0.75, width: 1.5, height: 1.5))

        context.restoreGState()
    }

    private func drawBlurHighlight(rect: CGRect, in context: CGContext) {
        guard rect.width > 0 && rect.height > 0 else { return }
        context.saveGState()

        let effectiveRadius = max(0.0, min(6.0, min(rect.width / 2.0, rect.height / 2.0)))
        let path = CGPath(roundedRect: rect, cornerWidth: effectiveRadius, cornerHeight: effectiveRadius, transform: nil)

        // Frosted translucent highlight fill with zero outline
        context.setFillColor(Self.blurHighlightFillCGColor)
        context.addPath(path)
        context.fillPath()

        context.restoreGState()
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        // While editing, CalloutTextView adds its own I-beam rect over the text box
        addCursorRect(bounds, cursor: isEditingCallout ? .arrow : Self.cursorRectCursor(for: document.activeTool))
    }

    /// The canvas-wide cursor rect for a tool
    static func cursorRectCursor(for tool: LayerType) -> NSCursor {
        switch tool {
        case .select: return .arrow
        case .callout: return .iBeam
        default: return .crosshair
        }
    }

    override public func cursorUpdate(with event: NSEvent) {
        let point = canvasPoint(from: event)
        updateCursorForPoint(point)
    }

    func cursorForHandle(on layer: AnnotationLayer, handleIndex: Int) -> NSCursor {
        if layer is RectangleLayer || layer is FilterLayer {
            return Self.boxHandleCursor(handleIndex % 8)
        }
        if layer is EllipseLayer {
            return Self.ellipseHandleCursor(handleIndex)
        }
        if let ends = Self.endpoints(of: layer) {
            return Self.directionalResizeCursor(from: ends.start, to: ends.end)
        }
        return NSCursor.sleekMove
    }

    /// Resize cursors of the 8 box handles: 0 TL, 1 T, 2 TR, 3 R, 4 BR, 5 B, 6 BL, 7 L
    private static let boxHandleCursors: [NSCursor] = [
        .sleekResizeDiagonalNWSE, .sleekResizeUpDown, .sleekResizeDiagonalNESW, .sleekResizeLeftRight,
        .sleekResizeDiagonalNWSE, .sleekResizeUpDown, .sleekResizeDiagonalNESW, .sleekResizeLeftRight
    ]

    static func boxHandleCursor(_ index: Int) -> NSCursor {
        boxHandleCursors.indices.contains(index) ? boxHandleCursors[index] : .sleekResizeDiagonalNWSE
    }

    /// Ellipse handles: 0 top and 2 bottom resize vertically, 1 right and 3 left horizontally
    static func ellipseHandleCursor(_ index: Int) -> NSCursor {
        index == 1 || index == 3 ? .sleekResizeLeftRight : .sleekResizeUpDown
    }

    static func endpoints(of layer: AnnotationLayer) -> (start: CGPoint, end: CGPoint)? {
        if let line = layer as? LineLayer {
            return (line.start, line.end)
        }
        if let arrow = layer as? ArrowLayer {
            return (arrow.start, arrow.end)
        }
        if let dim = layer as? DimensionLayer {
            return (dim.start, dim.end)
        }
        return nil
    }

    static func directionalResizeCursor(from: CGPoint, to: CGPoint) -> NSCursor {
        let angle = atan2(to.y - from.y, to.x - from.x)
        return axisCursor(forDegrees: normalizedAxisDegrees(angle * 180.0 / .pi))
    }

    /// An angle folded into (-90, 90]: a line and its reverse share an axis
    static func normalizedAxisDegrees(_ degrees: CGFloat) -> CGFloat {
        var deg = degrees
        while deg < -90 { deg += 180 }
        while deg > 90 { deg -= 180 }
        return deg
    }

    static func axisCursor(forDegrees deg: CGFloat) -> NSCursor {
        if deg > -22.5 && deg <= 22.5 {
            return NSCursor.sleekResizeLeftRight
        }
        if deg > 67.5 || deg <= -67.5 {
            return NSCursor.sleekResizeUpDown
        }
        return deg > 22.5 ? NSCursor.sleekResizeDiagonalNWSE : NSCursor.sleekResizeDiagonalNESW
    }

    private func updateCursorForPoint(_ point: CGPoint) {
        cursor(at: point).set()
    }

    /// The cursor for the pointer at `point`, from the most specific state to the tool's default
    func cursor(at point: CGPoint) -> NSCursor {
        panCursor ?? editingCursor(at: point) ?? cropCursor(at: point) ?? layerCursor(at: point)
            ?? Self.defaultCursor(for: document.activeTool)
    }

    private var panCursor: NSCursor? {
        isRightPanning ? NSCursor.closedHand : nil
    }

    /// While typing, the text box shows the text cursor; a click anywhere else only finishes editing
    private func editingCursor(at point: CGPoint) -> NSCursor? {
        guard let session = calloutSession else { return nil }
        return session.layer.bodyRect.contains(point) ? NSCursor.iBeam : NSCursor.arrow
    }

    /// Over a crop selection (Select tool): its handles, inside and outside; nil over an annotation inside it
    private func cropCursor(at point: CGPoint) -> NSCursor? {
        guard document.activeTool == .select, let selection = cropSelection, activeDraggingLayer == nil else { return nil }
        if case .moving = cropGesture {
            return NSCursor.sleekMove
        }
        return Self.cursor(for: cropHit(at: point, in: selection))
    }

    static func cursor(for hit: CropHit) -> NSCursor? {
        switch hit {
        case .handle(let handle): return cursorForCropHandle(handle)
        case .inside: return NSCursor.sleekMove
        case .outside: return NSCursor.arrow
        case .annotation: return nil // the annotation's own cursor
        }
    }

    /// Dragging a body, a handle under the pointer, or a movable layer under it
    private func layerCursor(at point: CGPoint) -> NSCursor? {
        // While actively dragging a layer's body, maintain the sleek 4-directional move cursor
        if activeDraggingLayer != nil && activeHandleIndex == nil {
            return NSCursor.sleekMove
        }
        if let handleCursor = handleCursor(at: point) {
            return handleCursor
        }
        return hitsMovableLayer(at: point) ? NSCursor.sleekMove : nil
    }

    /// The handle cursor of the selected layer, else of the hovered one, when the pointer is on a handle
    private func handleCursor(at point: CGPoint) -> NSCursor? {
        for layer in [document.getSelectedLayers().first, hoveredLayer].compactMap({ $0 }) {
            if let handleIndex = layer.hitTestHandle(point: point) {
                return cursorForHandle(on: layer, handleIndex: handleIndex)
            }
        }
        return nil
    }

    /// Over a hovered or visible layer, or a selected one (even if switching tools): dragging it moves it
    private func hitsMovableLayer(at point: CGPoint) -> Bool {
        hoveredLayer != nil
            || document.layersTopToBottom().contains { $0.isVisible && $0.contains(point: point) }
            || document.getSelectedLayers().contains { $0.isVisible && $0.contains(point: point) }
    }

    static func defaultCursor(for tool: LayerType) -> NSCursor {
        switch tool {
        case .select: return NSCursor.arrow
        case .callout, .text: return NSCursor.iBeam
        default: return NSCursor.crosshair
        }
    }

    // MARK: - Undo / Redo entry points (keyboard and toolbar)

    /// Whether a mouse gesture is half done: undo then would restore layers the gesture keeps editing
    private var isGestureInProgress: Bool {
        activeDraggingLayer != nil || activeCreatingLayer != nil || cropGesture != nil
    }

    /// Undo from the keyboard or toolbar: reverts a text being typed as one step, and waits for a gesture to end
    public func performUndo() {
        if isEditingCallout {
            revertCalloutSession()
            return
        }
        guard !isGestureInProgress else { return }
        document.undo()
    }

    public func performRedo() {
        guard !isEditingCallout, !isGestureInProgress else { return }
        document.redo()
    }

    // MARK: - Crop Selection

    private static let cropDimCGColor = CGColor(gray: 0.0, alpha: 0.5)
    private static let cropLineLightCGColor = CGColor(gray: 1.0, alpha: 0.9)
    private static let cropLineDarkCGColor = CGColor(gray: 0.0, alpha: 0.6)
    private static let cropLabelBackgroundCGColor = CGColor(gray: 0.0, alpha: 0.55)

    /// Removes the crop selection without cropping; false when there was none (nor one being started)
    @discardableResult
    public func clearCropSelection() -> Bool {
        guard cropSelection != nil || cropGesture != nil else { return false }
        cropSelection = nil
        cropGesture = nil
        needsDisplay = true
        return true
    }

    /// Sets the crop selection (clamped to the canvas), as a drag would; nil removes it
    public func setCropSelection(_ rect: CGRect?) {
        cropSelection = rect.map { $0.standardized.intersection(document.activeCanvasBounds) }.flatMap { $0.isNull ? nil : $0 }
        needsDisplay = true
    }

    /// Crops to the selection (Enter). False when there is no selection to crop to.
    @discardableResult
    public func commitCropSelection() -> Bool {
        guard let selection = cropSelection, !isEditingCallout else { return false }
        guard document.crop(to: selection) else {
            // Nothing to crop (the selection is the whole canvas): keep it and say so
            NSSound.beep()
            return true
        }
        // The crop replaced the image, which already cleared the selection and resizes the window to fit
        clearHoverStateImmediately()
        needsDisplay = true
        return true
    }

    private func updateCropGesture(to rawPoint: CGPoint) {
        guard let gesture = cropGesture else { return }
        if case .pending(let start) = gesture {
            promotePendingCropGesture(start: start, to: rawPoint)
            return
        }
        cropSelection = cropSelection(for: gesture, at: rawPoint)
        if case .moving = gesture {
            NSCursor.sleekMove.set()
        }
        needsDisplay = true
    }

    /// The selection a crop gesture makes with the pointer at `rawPoint` (a pending press changes nothing)
    private func cropSelection(for gesture: CropGesture, at rawPoint: CGPoint) -> CGRect? {
        let canvas = document.activeCanvasBounds
        switch gesture {
        case .pending:
            return cropSelection
        case .creating(let start):
            return Self.rect(from: start, to: Self.clamp(rawPoint, to: canvas))
        case .resizing(let handle, let initial):
            return Self.resize(initial, handle: handle, to: Self.clamp(rawPoint, to: canvas))
        case .moving(let initial, let start):
            // Moves as a whole, stopping at the canvas edges
            return Self.move(initial, by: CGPoint(x: rawPoint.x - start.x, y: rawPoint.y - start.y), within: canvas)
        }
    }

    /// A click stays a click until the pointer moves more than 3 pt; then it starts drawing a selection
    private func promotePendingCropGesture(start: CGPoint, to rawPoint: CGPoint) {
        guard hypot(rawPoint.x - start.x, rawPoint.y - start.y) > 3.0 else { return }
        cropGesture = .creating(start: start)
        updateCropGesture(to: rawPoint)
    }

    static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(point.x, rect.minX), rect.maxX), y: min(max(point.y, rect.minY), rect.maxY))
    }

    /// The rect spanned by two corners
    static func rect(from a: CGPoint, to b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// Moves `rect` as a whole, stopping at the canvas edges
    static func move(_ rect: CGRect, by delta: CGPoint, within canvas: CGRect) -> CGRect {
        var moved = rect.offsetBy(dx: delta.x, dy: delta.y)
        moved.origin.x = min(max(moved.minX, canvas.minX), canvas.maxX - moved.width)
        moved.origin.y = min(max(moved.minY, canvas.minY), canvas.maxY - moved.height)
        return moved
    }

    /// Handle order matches FilterLayer: 0 TL, 1 T, 2 TR, 3 R, 4 BR, 5 B, 6 BL, 7 L
    private static func cropHandlePoints(of r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
         CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY),
         CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
    }

    enum CropHit: Equatable {
        case handle(Int)
        case annotation // an annotation inside the selection: it gets the click
        case inside     // empty inside: moves the selection
        case outside
    }

    /// What a press at `point` acts on while a crop selection exists
    func cropHit(at point: CGPoint, in rect: CGRect) -> CropHit {
        if let handle = cropHandle(at: point, in: rect) {
            return .handle(handle)
        }
        guard rect.contains(point) else { return .outside }
        return hitsAnnotation(at: point) ? .annotation : .inside
    }

    /// The crop handle under `point`, if any
    func cropHandle(at point: CGPoint, in rect: CGRect) -> Int? {
        // Hit area stays about 10 screen points at any zoom
        let radius = 10.0 / max(zoomScale, 0.01)
        // On a selection small on screen the handles would cover it all: its middle half always moves it
        let core = rect.insetBy(dx: min(radius, rect.width * 0.25), dy: min(radius, rect.height * 0.25))
        guard !core.contains(point) else { return nil }
        let handles = Self.cropHandlePoints(of: rect)
        return handles.indices.first { hypot(handles[$0].x - point.x, handles[$0].y - point.y) <= radius }
    }

    /// Whether a press at `point` lands on the selected layer (body or handle) or on any annotation
    private func hitsAnnotation(at point: CGPoint) -> Bool {
        let selected = document.getSelectedLayers().first
        return selected?.hitTestHandle(point: point) != nil || selected?.contains(point: point) == true
            || document.topLayer(at: point) != nil
    }

    static func cursorForCropHandle(_ handle: Int) -> NSCursor {
        // Indices past 7 resize sideways, like the left handle
        boxHandleCursors.indices.contains(handle) ? boxHandleCursors[handle] : NSCursor.sleekResizeLeftRight
    }

    /// Which edges each handle drags (handle order as in cropHandlePoints)
    private static let resizeEdges: [(minX: Bool, maxX: Bool, minY: Bool, maxY: Bool)] = [
        (true, false, true, false), (false, false, true, false), (false, true, true, false), (false, true, false, false),
        (false, true, false, true), (false, false, false, true), (true, false, false, true), (true, false, false, false)
    ]

    /// Drags one handle of `initial` to `point`, keeping the opposite side fixed (handles may cross over)
    static func resize(_ initial: CGRect, handle: Int, to point: CGPoint) -> CGRect {
        // Any other index drags the left edge
        let edges = resizeEdges.indices.contains(handle) ? resizeEdges[handle] : resizeEdges[7]
        let minX = edges.minX ? point.x : initial.minX
        let maxX = edges.maxX ? point.x : initial.maxX
        let minY = edges.minY ? point.y : initial.minY
        let maxY = edges.maxY ? point.y : initial.maxY
        return rect(from: CGPoint(x: minX, y: minY), to: CGPoint(x: maxX, y: maxY))
    }

    /// Dimmed outside, a sharp dashed frame, square handles and the size label with the Enter hint below
    private func drawCropSelection(in context: CGContext) {
        guard let raw = cropSelection else { return }
        let canvas = document.activeCanvasBounds
        // The frame shows the exact pixels the crop will keep
        let r = document.normalizedCropRect(raw) ?? raw.standardized
        let px = 1.0 / max(zoomScale, 0.01) // one screen point in canvas units

        context.saveGState()
        drawCropFrame(r, canvas: canvas, px: px, in: context)
        drawCropHandles(r, canvas: canvas, px: px, in: context)
        drawCropLabels(r, canvas: canvas, px: px, in: context)
        context.restoreGState()
    }

    private func drawCropFrame(_ r: CGRect, canvas: CGRect, px: CGFloat, in context: CGContext) {
        let dim = CGMutablePath()
        dim.addRect(canvas)
        dim.addRect(r)
        context.addPath(dim)
        context.setFillColor(Self.cropDimCGColor)
        context.fillPath(using: .evenOdd)

        // Sharp corners, square caps: a dark line under light dashes reads on any background
        context.setLineWidth(px)
        context.setLineJoin(.miter)
        context.setLineCap(.butt)
        let frame = r.insetBy(dx: px / 2.0, dy: px / 2.0)
        context.setStrokeColor(Self.cropLineDarkCGColor)
        context.stroke(frame)
        context.setStrokeColor(Self.cropLineLightCGColor)
        context.setLineDash(phase: 0, lengths: [4.0 * px, 4.0 * px])
        context.stroke(frame)
        context.setLineDash(phase: 0, lengths: [])
    }

    /// Square handles, sharp like the frame (hidden while the selection is being drawn)
    private func drawCropHandles(_ r: CGRect, canvas: CGRect, px: CGFloat, in context: CGContext) {
        if case .creating = cropGesture {
            return
        }
        let side = 7.0 * px
        for p in Self.cropHandlePoints(of: r) {
            let c = Self.keepOnCanvas(p, inset: side / 2.0, canvas: canvas)
            let handle = CGRect(x: c.x - side / 2.0, y: c.y - side / 2.0, width: side, height: side)
            context.setFillColor(Self.handleFillCGColor)
            context.fill(handle)
            context.setStrokeColor(Self.cropLineDarkCGColor)
            context.setLineWidth(px)
            context.stroke(handle)
        }
    }

    /// Labels at a constant screen size: drawn in a context scaled back to screen points
    private func drawCropLabels(_ r: CGRect, canvas: CGRect, px: CGFloat, in context: CGContext) {
        let lines = Self.cropLabelLines(for: r)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
        let lineHeight: CGFloat = 19.0
        let widest = lines.map { NSAttributedString(string: $0, attributes: attrs).size().width + 12.0 }.max() ?? 0
        let origin = Self.cropLabelOrigin(selection: r, canvas: canvas, blockSize: CGSize(width: widest, height: lineHeight * CGFloat(lines.count)), px: px)

        let nsCtx = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        context.translateBy(x: origin.x, y: origin.y)
        context.scaleBy(x: px, y: px)
        for (i, line) in lines.enumerated() {
            let text = NSAttributedString(string: line, attributes: attrs)
            let size = text.size()
            let pill = CGRect(x: -size.width / 2.0 - 6.0, y: CGFloat(i) * lineHeight, width: size.width + 12.0, height: lineHeight - 2.0)
            context.setFillColor(Self.cropLabelBackgroundCGColor)
            context.addPath(CGPath(roundedRect: pill, cornerWidth: 4.0, cornerHeight: 4.0, transform: nil))
            context.fillPath()
            text.draw(at: CGPoint(x: -size.width / 2.0, y: pill.midY - size.height / 2.0))
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The size in pixels, then the Enter hint
    static func cropLabelLines(for r: CGRect) -> [String] {
        ["\(Int(r.width.rounded()))×\(Int(r.height.rounded()))px", "↩ to crop"]
    }

    /// A handle drawn at `point`, nudged inward so a handle on the canvas edge is fully visible instead of cut
    /// in half (the canvas clips its drawing). Only the drawing moves; hit testing uses the real point.
    static func keepOnCanvas(_ point: CGPoint, inset: CGFloat, canvas: CGRect) -> CGPoint {
        let area = canvas.insetBy(dx: min(inset, canvas.width / 2.0), dy: min(inset, canvas.height / 2.0))
        return CGPoint(x: min(max(point.x, area.minX), area.maxX), y: min(max(point.y, area.minY), area.maxY))
    }

    /// Top-center of the label block (canvas units): below the selection, else above it, else inside its
    /// bottom edge; shifted sideways to stay on the canvas. `blockSize` is in screen points, `px` = canvas units per point.
    static func cropLabelOrigin(selection r: CGRect, canvas: CGRect, blockSize: CGSize, px: CGFloat) -> CGPoint {
        let gap = 10.0 * px, height = blockSize.height * px, halfWidth = blockSize.width / 2.0 * px
        let y: CGFloat
        if r.maxY + gap + height <= canvas.maxY {
            y = r.maxY + gap
        } else if r.minY - gap - height >= canvas.minY {
            y = r.minY - gap - height
        } else {
            y = max(canvas.minY, r.maxY - gap - height)
        }
        let margin = 4.0 * px
        let lo = canvas.minX + halfWidth + margin, hi = canvas.maxX - halfWidth - margin
        let x = lo <= hi ? min(max(r.midX, lo), hi) : canvas.midX
        return CGPoint(x: x, y: y)
    }

    // MARK: - Keyboard Modifiers & Shortcuts (Section 3)

    override public func flagsChanged(with event: NSEvent) {
        updateShiftState(event.modifierFlags.contains(.shift))
    }

    func updateShiftState(_ shift: Bool) {
        guard shift != isShiftPressed else { return }
        isShiftPressed = shift
        // Shift only changes what is drawn while a gesture is in progress
        if activeCreatingLayer != nil || activeDraggingLayer != nil {
            needsDisplay = true
        }
    }

    public func handleEscapeKey() {
        // Safety net: Esc normally reaches the editor first (cancelOperation:)
        if isEditingCallout {
            endCalloutEditing()
            return
        }
        // Esc removes a crop selection (or one being started) first, leaving everything else as it is
        if clearCropSelection() {
            return
        }
        if escapeResetsTool() {
            resetToSelectTool()
        } else {
            closeEditor()
        }
    }

    /// Cancels a gesture in progress; true when Esc has something to reset (gesture, selection or tool)
    private func escapeResetsTool() -> Bool {
        let hadGesture = cancelGestureForEscape()
        return hadGesture || !document.selectedLayerIDs.isEmpty || document.activeTool != .select
    }

    /// Drops the layer being drawn and the drag in progress; true when there was either
    private func cancelGestureForEscape() -> Bool {
        let wasCreating = activeCreatingLayer != nil
        activeCreatingLayer = nil
        let wasDragging = activeDraggingLayer != nil
        if wasDragging {
            // A press that hasn't moved yet changed nothing: drop its snapshot (mouseUp no longer can)
            discardNoOpPressSnapshot()
            clearDragState()
        }
        return wasCreating || wasDragging
    }

    private func resetToSelectTool() {
        document.selectedLayerIDs.removeAll()
        if document.activeTool != .select {
            document.activeTool = .select
        }
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        clearHoverStateImmediately()
        needsDisplay = true
    }

    /// Esc with nothing left to reset closes the editor (EditorPanel's own close override included)
    private func closeEditor() {
        window?.close()
        onCloseRequested?()
    }

    @discardableResult
    public func nudgeSelectedLayers(keyCode: UInt16, isShift: Bool, isRepeat: Bool = false) -> Bool {
        let selectedLayers = document.getSelectedLayers()
        guard !selectedLayers.isEmpty, let delta = Self.nudgeDelta(keyCode: keyCode, isShift: isShift) else { return false }

        if !isRepeat {
            document.saveSnapshot()
        }

        for layer in selectedLayers {
            layer.move(by: delta)
        }

        document.computeElasticBounds()
        needsDisplay = true
        return true
    }

    /// Unit directions of the arrow keys: 123 left, 124 right, 125 down, 126 up
    private static let nudgeDirections: [UInt16: CGPoint] = [
        123: CGPoint(x: -1, y: 0), 124: CGPoint(x: 1, y: 0), 125: CGPoint(x: 0, y: 1), 126: CGPoint(x: 0, y: -1)
    ]

    /// How far an arrow key moves the selection (Shift: 10 pt); nil for any other key
    static func nudgeDelta(keyCode: UInt16, isShift: Bool) -> CGPoint? {
        guard let direction = nudgeDirections[keyCode] else { return nil }
        let step: CGFloat = isShift ? 10.0 : 1.0
        return CGPoint(x: direction.x * step, y: direction.y * step)
    }

    override public func cancelOperation(_ sender: Any?) {
        handleEscapeKey()
    }

    override public func keyDown(with event: NSEvent) {
        if handleNavigationKey(event) {
            return
        }
        switch event.keyCode {
        case 49: // Spacebar
            isSpacePressed = true
        case 51: // Delete / Backspace
            deleteSelectionForKey()
        default:
            if !handleShortcut(event) {
                super.keyDown(with: event)
            }
        }
    }

    /// Escape, Tab, Return / Enter and the arrow keys; false when the key still needs handling
    private func handleNavigationKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: // Escape
            handleEscapeKey()
            return true
        case 48: // Tab
            return handleTabKey(event)
        case 36, 76: // Return / keypad Enter
            return commitCropSelection()
        case 123, 124, 125, 126: // Arrow keys
            return nudgeSelectedLayers(keyCode: event.keyCode, isShift: event.modifierFlags.contains(.shift), isRepeat: event.isARepeat)
        default:
            return false
        }
    }

    /// Plain Tab copies the picked color
    private func handleTabKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        copyPickedColor()
        return true
    }

    /// Delete removes the selected spotlight hole (when there are several), else the selected layers
    private func deleteSelectionForKey() {
        if removeSelectedSpotlightHole() {
            return
        }
        document.removeSelectedLayers()
        clearHoverStateImmediately()
    }

    private func removeSelectedSpotlightHole() -> Bool {
        guard let hole = selectedSpotlightHole() else { return false }
        let (spotlight, idx) = hole
        document.saveSnapshot()
        spotlight.rects.remove(at: idx)
        spotlight.selectedRectIndex = max(0, spotlight.rects.count - 1)
        document.computeElasticBounds()
        clearHoverStateImmediately()
        needsDisplay = true
        return true
    }

    /// The selected spotlight and its selected hole, when it has more than one hole
    private func selectedSpotlightHole() -> (FilterLayer, Int)? {
        guard let selected = document.getSelectedLayers().first as? FilterLayer, selected.filterMode == .spotlight,
              selected.rects.count > 1, let idx = selected.selectedRectIndex else { return nil }
        return idx < selected.rects.count ? (selected, idx) : nil
    }

    /// ⌘ shortcuts and single-key tool shortcuts; false when the key is not one
    private func handleShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags
        let chars = event.charactersIgnoringModifiers ?? ""
        if flags.contains(.command) {
            return performCommandShortcut(chars: chars, isShift: flags.contains(.shift))
        }
        return !flags.contains(.control) && selectToolShortcut(key: chars.lowercased(), isShift: flags.contains(.shift))
    }

    private func performCommandShortcut(chars: String, isShift: Bool) -> Bool {
        guard let command = Self.commandShortcut(chars: chars, isShift: isShift) else { return false }
        Self.commandActions[command]?(self)
        return true
    }

    private func selectToolShortcut(key: String, isShift: Bool) -> Bool {
        guard let tool = Self.toolShortcut(key: key, isShift: isShift) else { return false }
        document.activeTool = tool
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        needsDisplay = true
        return true
    }

    enum CanvasCommand {
        case undo, redo, save, copy, cut, paste, duplicate, zoomIn, zoomOut, scaleToFit, resetZoom
    }

    private static let commandKeys: [String: CanvasCommand] = [
        "c": .copy, "x": .cut, "v": .paste, "d": .duplicate,
        "=": .zoomIn, "+": .zoomIn, "-": .zoomOut, "_": .zoomOut, "1": .scaleToFit, "0": .resetZoom
    ]

    private static let commandActions: [CanvasCommand: (EditorCanvasView) -> Void] = [
        .undo: { $0.performUndo() },
        .redo: { $0.performRedo() },
        .save: { ($0.window as? EditorPanel)?.saveRequested() },
        .copy: { $0.copySelectionOrComposition() },
        .cut: { $0.cutSelectedLayers() },
        .paste: { $0.pasteLayers() },
        .duplicate: { $0.duplicateSelectedLayers() },
        .zoomIn: { ($0.window as? EditorPanel)?.zoomIn() },
        .zoomOut: { ($0.window as? EditorPanel)?.zoomOut() },
        .scaleToFit: { ($0.window as? EditorPanel)?.scaleToFit() },
        .resetZoom: { ($0.window as? EditorPanel)?.resetZoom() }
    ]

    /// The ⌘ shortcut for the typed characters (⌘Z / ⇧⌘Z and ⌘S ignore case)
    static func commandShortcut(chars: String, isShift: Bool) -> CanvasCommand? {
        switch chars.lowercased() {
        case "z": return isShift ? .redo : .undo
        case "s": return .save
        default: return commandKeys[chars]
        }
    }

    private static let toolKeys: [String: LayerType] = [
        "v": .select, "a": .arrow, "l": .line, "r": .rectangle, "c": .counter, "p": .pen, "h": .highlighter,
        "s": .spotlight, "b": .blur, "o": .ellipse, "m": .dimension, "t": .callout, "x": .text
    ]

    /// The tool a single key selects (⇧A: arrow + text); `key` is lowercased
    static func toolShortcut(key: String, isShift: Bool) -> LayerType? {
        if isShift && key == "a" {
            return .arrowText
        }
        return toolKeys[key]
    }

    override public func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { // Spacebar
            isSpacePressed = false
        }
    }

    // MARK: - macOS Pinch-to-Zoom Gesture

    override public func magnify(with event: NSEvent) {
        if let sv = enclosingScrollView {
            let oldMag = sv.magnification
            let factor = 1.0 + event.magnification
            let newMag = max(sv.minMagnification, min(sv.maxMagnification, oldMag * factor))
            guard newMag != oldMag else { return }

            let clipBounds = sv.contentView.bounds
            let location = event.locationInWindow
            let clipPoint = sv.contentView.convert(location, from: nil)
            let anchor = clipBounds.contains(clipPoint) ? clipPoint : NSPoint(x: clipBounds.midX, y: clipBounds.midY)

            sv.setMagnification(newMag, centeredAt: anchor)
            zoomScale = sv.magnification
            (window as? EditorPanel)?.updateMetaLabel()
            trackPointerPixelAtCurrentMouseLocation()
        } else {
            super.magnify(with: event)
        }
    }

    // MARK: - macOS Scroll Wheel (Cmd + Scroll to Zoom)

    override public func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            handleZoomWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
        trackPointerPixelAtCurrentMouseLocation()
    }

    public func handleZoomWheel(with event: NSEvent) {
        if let panel = window as? EditorPanel {
            panel.handleZoomWheel(with: event)
        } else if let sv = enclosingScrollView {
            handleZoomWheelDirect(with: event, scrollView: sv)
        }
    }

    private func handleZoomWheelDirect(with event: NSEvent, scrollView sv: NSScrollView) {
        let delta: CGFloat
        if event.hasPreciseScrollingDeltas {
            delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
        } else {
            delta = event.deltaY != 0 ? event.deltaY : event.scrollingDeltaY
        }
        guard delta != 0 else { return }

        let factor: CGFloat
        if event.hasPreciseScrollingDeltas {
            factor = pow(1.008, delta)
        } else {
            let steps = event.deltaY != 0 ? event.deltaY : (delta > 0 ? 1.0 : -1.0)
            factor = pow(1.15, steps)
        }

        let oldMag = sv.magnification
        let newMag = max(sv.minMagnification, min(sv.maxMagnification, oldMag * factor))
        guard newMag != oldMag else { return }

        let clipBounds = sv.contentView.bounds
        let location = event.locationInWindow
        let clipPoint = sv.contentView.convert(location, from: nil)
        let anchor = clipBounds.contains(clipPoint) ? clipPoint : NSPoint(x: clipBounds.midX, y: clipBounds.midY)

        sv.setMagnification(newMag, centeredAt: anchor)
        zoomScale = sv.magnification
        (window as? EditorPanel)?.updateMetaLabel()
    }

    // MARK: - Annotation Clipboard (⌘C / ⌘X / ⌘V / ⌘D)
    // While a callout's text is edited, CalloutTextView takes ⌘C / ⌘X / ⌘V for the text first

    /// ⌘C: copies the selected annotations silently; with nothing selected, the flattened composition
    public func copySelectionOrComposition() {
        if !isEditingCallout && document.copySelectedLayers() {
            return
        }
        copyCompositionToClipboard()
        (window as? EditorPanel)?.showCopiedToClipboardToast()
    }

    public func cutSelectedLayers() {
        guard !isEditingCallout, document.cutSelectedLayers() else { return }
        clearHoverStateImmediately()
        needsDisplay = true
    }

    /// Pastes and selects the copies; the document switches to the Select tool so they can be dragged
    public func pasteLayers() {
        guard !isEditingCallout, document.pasteLayers() else { return }
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        needsDisplay = true
    }

    public func duplicateSelectedLayers() {
        guard !isEditingCallout, document.duplicateSelectedLayers() else { return }
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        needsDisplay = true
    }

    // MARK: - Clipboard & Drag Export (Section 1 & 4)

    public func copyCompositionToClipboard() {
        endCalloutEditingIfNeeded()
        // Copies the current annotations; rendering and PNG/TIFF encoding happen only when something pastes
        let snapshot = document.compositionSnapshot()
        LazyImagePasteboard.write { snapshot.renderComposition() }
    }

    /// The composition encoded for `format`; nil when it cannot be rendered or encoded
    public func encodedComposition(format: NSBitmapImageRep.FileType = .png) -> Data? {
        endCalloutEditingIfNeeded()
        guard let rendered = document.renderComposition() else {
            NSLog("EditorCanvasView: Failed to render composition")
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: rendered)
        let properties: [NSBitmapImageRep.PropertyKey: Any] = (format == .jpeg) ? [.compressionFactor: 0.95] : [:]
        guard let data = rep.representation(using: format, properties: properties) else {
            NSLog("EditorCanvasView: Failed to encode composition")
            return nil
        }
        return data
    }

    /// True only when the file was actually written: callers must not mark work saved otherwise
    @discardableResult
    public func saveCompositionToFile(url: URL, format: NSBitmapImageRep.FileType = .png) -> Bool {
        guard let data = encodedComposition(format: format) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("EditorCanvasView: Failed to save composition to %@: %@", url.path, error.localizedDescription)
            return false
        }
    }

    // MARK: - Callout Text Editing

    /// Opens a transparent editor over the callout/text body; the layer draws only the bubble/shadow meanwhile
    func beginCalloutEditing(_ layer: TextEditableLayer, isNew: Bool, preSession: [AnnotationLayer]? = nil, caretAt point: CGPoint? = nil) {
        endCalloutEditing()

        calloutSession = CalloutEditSession(
            layer: layer,
            isNew: isNew,
            preSession: preSession ?? document.layers.map { $0.clone() },
            originalText: layer.text,
            originalColor: layer.color
        )
        layer.isTextHidden = true
        document.selectedLayerIDs = [layer.id]

        let editor = makeCalloutEditor(for: layer)
        calloutEditor = editor
        addSubview(editor)
        positionCalloutEditor()
        editor.setSelectedRange(NSRange(location: caretIndex(in: editor, at: point), length: 0))

        if isNew {
            resetZoomAndCenterIfNeeded(around: layer)
        }

        focusCalloutEditor(editor)
        refreshCursorAtPointer()
        needsDisplay = true
    }

    private func makeCalloutEditor(for layer: TextEditableLayer) -> CalloutTextView {
        let editor = CalloutTextView()
        editor.string = layer.text
        editor.apply(textColor: layer.textColor, withShadow: layer is TextLayer)
        editor.session = self
        editor.delegate = self
        return editor
    }

    /// Caret at the clicked character (canvas point → view point → editor coordinates); else at the end
    private func caretIndex(in editor: CalloutTextView, at point: CGPoint?) -> Int {
        guard let point = point else { return (editor.string as NSString).length }
        let canvasOrigin = document.activeCanvasBounds.origin
        let viewPoint = CGPoint(x: point.x - canvasOrigin.x, y: point.y - canvasOrigin.y)
        return editor.characterIndexForInsertion(at: editor.convert(viewPoint, from: self))
    }

    /// The caret must blink right away: make sure the panel is key so keystrokes reach the editor
    private func focusCalloutEditor(_ editor: CalloutTextView) {
        guard let window = window else { return }
        if Self.needsActivation(isVisible: window.isVisible, isKey: window.isKeyWindow, appIsActive: NSApp.isActive) {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        window.makeFirstResponder(editor)
        window.invalidateCursorRects(for: self)
    }

    /// A visible window that is not key, or an inactive app, must be brought forward before typing
    static func needsActivation(isVisible: Bool, isKey: @autoclosure () -> Bool, appIsActive: @autoclosure () -> Bool) -> Bool {
        isVisible && (!isKey() || !appIsActive())
    }

    /// When adding a callout or text and zoom is < 100%, resets zoom to 100%
    /// and centers around the annotation as close as the current canvas setup allows.
    public func resetZoomAndCenterIfNeeded(around layer: AnnotationLayer) {
        let currentZoom = enclosingScrollView?.magnification ?? zoomScale
        guard currentZoom < 0.9999 else { return }

        let box = layer.getBoundingBox()
        let annotationCenter = CGPoint(x: box.midX, y: box.midY)

        if let sv = enclosingScrollView {
            let clipView = sv.contentView
            sv.magnification = 1.0
            zoomScale = sv.magnification

            let canvasOrigin = document.activeCanvasBounds.origin
            let targetViewX = annotationCenter.x - canvasOrigin.x
            let targetViewY = annotationCenter.y - canvasOrigin.y
            let viewportSize = clipView.bounds.size

            let proposedOrigin = NSPoint(
                x: round(targetViewX - viewportSize.width / 2.0),
                y: round(targetViewY - viewportSize.height / 2.0)
            )
            let constrainedOrigin = clipView.constrainBoundsRect(NSRect(origin: proposedOrigin, size: viewportSize)).origin

            clipView.scroll(to: constrainedOrigin)
            sv.reflectScrolledClipView(clipView)

            (window as? EditorPanel)?.updateMetaLabel()
        } else {
            zoomScale = 1.0
        }
        needsDisplay = true
    }

    /// Commits the session: empty text removes the callout, a change becomes one undo step,
    /// and the finished callout stays selected with the Select tool active
    public func endCalloutEditing() {
        finishCalloutEditing(switchToSelect: true)
    }

    /// Finishes a session before anything that must not see it open (export, window close)
    public func endCalloutEditingIfNeeded() {
        if isEditingCallout {
            endCalloutEditing()
        }
    }

    /// New callouts change the document once they hold text; existing ones when text or color differ
    private func calloutSessionChanged(_ session: CalloutEditSession, text: String) -> Bool {
        session.isNew ? !text.isEmpty : (text != session.originalText || session.layer.color != session.originalColor)
    }

    /// `switchToSelect` is false when a tool change ends the session: the chosen tool stays and nothing is selected
    private func finishCalloutEditing(switchToSelect: Bool) {
        guard let session = calloutSession, !isEndingCalloutEditing else { return }
        isEndingCalloutEditing = true
        defer { isEndingCalloutEditing = false }
        let callout = session.layer
        let editor = calloutEditor
        if let editor = editor {
            callout.text = editor.string
        }
        calloutSession = nil
        calloutEditor = nil

        let removed = commitCalloutText(of: session)
        callout.isTextHidden = false
        detachCalloutEditor(editor)
        selectAfterCalloutSession(callout, removed: removed, switchToSelect: switchToSelect)
        document.computeElasticBounds()
        (window as? EditorPanel)?.toolbarView.updateSelectedToolVisuals()
        window?.invalidateCursorRects(for: self)
        refreshCursorAtPointer()
        needsDisplay = true
    }

    /// Empty text removes the layer; a change becomes one undo step. True when the layer was removed
    private func commitCalloutText(of session: CalloutEditSession) -> Bool {
        let callout = session.layer
        let removed = callout.text.isEmpty
        if removed {
            document.layers.removeAll { $0.id == callout.id }
        }
        if calloutSessionChanged(session, text: callout.text) || (removed && document.layers.count > session.preSession.count) {
            document.pushSnapshot(session.preSession)
            document.isModified = true
        }
        return removed
    }

    private func detachCalloutEditor(_ editor: CalloutTextView?) {
        guard let editor = editor else { return }
        let hadFocus = window?.firstResponder === editor
        editor.session = nil
        editor.delegate = nil
        editor.removeFromSuperview()
        if hadFocus {
            window?.makeFirstResponder(self)
        }
    }

    /// The finished layer stays selected with the Select tool; a tool change or removal leaves nothing selected
    private func selectAfterCalloutSession(_ callout: TextEditableLayer, removed: Bool, switchToSelect: Bool) {
        // Set the tool first: its didSet clears the selection
        if switchToSelect && document.activeTool != .select {
            document.activeTool = .select
        }
        document.selectedLayerIDs = removed || document.activeTool != .select ? [] : [callout.id]
    }

    private func refreshCursorAtPointer() {
        if let mousePoint = currentMouseCanvasPoint {
            updateCursorForPoint(mousePoint)
        }
    }

    /// ⌘Z while editing: finishes the session and takes it back as a whole. An unchanged session
    /// pushed no undo step, so ending it is the whole revert and no earlier step is touched
    func revertCalloutSession() {
        guard let session = calloutSession else { return }
        let changed = calloutSessionChanged(session, text: calloutEditor?.string ?? session.layer.text)
        let preCount = session.preSession.count
        endCalloutEditing()
        if changed {
            document.undo()
        } else if document.layers.count > preCount {
            document.layers = session.preSession.map { $0.clone() }
            document.computeElasticBounds()
            needsDisplay = true
        }
    }

    /// Re-applies the editing text color after a recolor (white text flips to dark on white)
    public func syncCalloutEditorAppearance() {
        guard let editor = calloutEditor, let session = calloutSession else { return }
        editor.apply(textColor: session.layer.textColor, withShadow: session.layer is TextLayer)
        editor.needsDisplay = true
    }

    /// Keeps the editor exactly over the body: view coordinates = canvas coordinates − elastic origin
    private func positionCalloutEditor() {
        guard let editor = calloutEditor, let session = calloutSession else { return }
        let canvasOrigin = document.activeCanvasBounds.origin
        let frame = session.layer.bodyRect.offsetBy(dx: -canvasOrigin.x, dy: -canvasOrigin.y)
        if editor.frame != frame {
            editor.frame = frame
        }
    }

    // NSDraggingSource
    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

}

extension EditorCanvasView: CalloutEditingSession, NSTextViewDelegate {
    public func textDidChange(_ notification: Notification) {
        guard let editor = notification.object as? CalloutTextView, editor === calloutEditor,
              let callout = calloutSession?.layer else { return }
        // The body re-measures from the text, so the bubble grows and shrinks with every keystroke
        callout.text = editor.string
        document.computeElasticBounds()
        positionCalloutEditor()
        needsDisplay = true
    }

    public func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard textView === calloutEditor else { return false }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            endCalloutEditing()
            return true
        }
        if commandSelector == #selector(NSResponder.insertTab(_:)) || commandSelector == #selector(NSResponder.insertBacktab(_:)) {
            return true
        }
        return false
    }
}

// MARK: - Canvas Layers

/// Shows the original image as layer contents: composited by the GPU, never redrawn on the CPU
private final class CanvasImageView: NSView {
    var image: CGImage? {
        didSet { needsDisplay = true }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer = layer else { return }
        layer.contents = image
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
    }

    // Mouse events belong to the canvas
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Transparent surface the canvas draws filters, annotations and editing UI into
private final class CanvasAnnotationView: NSView {
    private weak var canvas: EditorCanvasView?

    init(canvas: EditorCanvasView) {
        self.canvas = canvas
        super.init(frame: canvas.bounds)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        canvas?.drawAnnotations(dirtyRect)
    }

    // Mouse events belong to the canvas
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
