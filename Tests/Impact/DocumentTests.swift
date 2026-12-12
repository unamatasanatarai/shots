import Foundation
import AppKit
import CoreGraphics

enum DocumentTests {
    // MARK: - Helpers

    private static func solidImage(_ w: Int, _ h: Int, gray: CGFloat = 1.0) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()!
    }

    private static func grayImage(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        return ctx.makeImage()!
    }

    /// RGBA of pixel (x, y), y measured from the top
    private static func rgbaPixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return px
    }

    private static func writePNG(_ image: CGImage, named name: String, in dir: URL) -> URL {
        let url = dir.appendingPathComponent(name)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        _ = CGImageDestinationFinalize(dest)
        return url
    }

    private static func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
    }

    private static func keyEvent(_ chars: String, _ keyCode: UInt16, _ mods: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: keyCode)!
    }

    /// Swaps the coordinator's system hooks so nothing goes on screen; restores them afterwards
    private static func withQuietCoordinator(_ body: (ImpactAppCoordinator) throws -> Void) rethrows {
        let coordinator = ImpactAppCoordinator.shared
        let saved = (coordinator.activate, coordinator.presentPanel, coordinator.isPanelShowing,
                     coordinator.chooseImageFile, coordinator.reportOversizedImage)
        let savedOverride = EditorPanel.copyToClipboardOverride
        coordinator.activate = {}
        coordinator.presentPanel = { _ in }
        coordinator.isPanelShowing = { _ in false }
        coordinator.chooseImageFile = { nil }
        coordinator.reportOversizedImage = { _ in }
        EditorPanel.copyToClipboardOverride = false
        defer {
            closeQuietly(coordinator)
            (coordinator.activate, coordinator.presentPanel, coordinator.isPanelShowing,
             coordinator.chooseImageFile, coordinator.reportOversizedImage) = saved
            EditorPanel.copyToClipboardOverride = savedOverride
        }
        try body(coordinator)
    }

    /// Closes the coordinator's editor without clipboard copy or file save
    private static func closeQuietly(_ coordinator: ImpactAppCoordinator) {
        if let panel = coordinator.activePanel {
            panel.document.layers.removeAll()
            panel.document.isModified = false
            panel.shouldSaveOnClose = false
        }
        let savedOverride = EditorPanel.copyToClipboardOverride
        EditorPanel.copyToClipboardOverride = false
        coordinator.closeEditor()
        EditorPanel.copyToClipboardOverride = savedOverride
    }

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        runDocumentTests(testRunner: testRunner)
        runCropAndCanvasTests(testRunner: testRunner)
        runPasteboardTests(testRunner: testRunner)
        runCoordinatorTests(testRunner: testRunner)
        runAppDelegateTests(testRunner: testRunner)
        runHelperTests(testRunner: testRunner)
    }

    // MARK: - Layers, selection, copy/paste

    @MainActor
    private static func runDocumentTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Document - Delete Removes One Spotlight Rectangle, Whole Layers Otherwise") {
            let doc = EditorDocument(image: solidImage(400, 300))
            let rect = RectangleLayer(rect: CGRect(x: 10, y: 10, width: 40, height: 30))
            let spotlight = FilterLayer(rects: [CGRect(x: 100, y: 100, width: 50, height: 50), CGRect(x: 200, y: 100, width: 50, height: 50),
                                                CGRect(x: 300, y: 100, width: 50, height: 50)],
                                        filterMode: .spotlight, selectedRectIndex: 1)
            doc.layers = [spotlight, rect]

            doc.selectedLayerIDs = []
            doc.removeSelectedLayers()
            assert(doc.layers.count == 2, "Nothing selected: nothing removed")

            doc.selectedLayerIDs = [spotlight.id, rect.id]
            doc.removeSelectedLayers()
            assert(doc.layers.count == 1 && doc.layers[0] === spotlight, "The rectangle goes, the spotlight stays")
            assert(spotlight.rects == [CGRect(x: 100, y: 100, width: 50, height: 50), CGRect(x: 300, y: 100, width: 50, height: 50)],
                   "Only the selected spotlight rectangle is removed, got \(spotlight.rects)")
            assert(spotlight.selectedRectIndex == 1, "Selection moves to the last remaining rectangle")
            assert(doc.selectedLayerIDs.isEmpty && doc.isModified, "Selection cleared, document modified")

            // No selected rectangle: the whole overlay goes
            spotlight.selectedRectIndex = nil
            doc.selectedLayerIDs = [spotlight.id]
            doc.removeSelectedLayers()
            assert(doc.layers.isEmpty, "A spotlight without a selected rectangle is removed whole")

            // A stale index past the end removes the whole overlay as well
            let stale = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20), CGRect(x: 40, y: 0, width: 20, height: 20)],
                                    filterMode: .spotlight, selectedRectIndex: 5)
            doc.layers = [stale]
            doc.selectedLayerIDs = [stale.id]
            doc.removeSelectedLayers()
            assert(doc.layers.isEmpty, "A stale selected index removes the whole overlay")

            // The last rectangle: the overlay disappears
            let single = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20)], filterMode: .spotlight, selectedRectIndex: 0)
            let blur = FilterLayer(rects: [CGRect(x: 50, y: 50, width: 20, height: 20)], filterMode: .gaussian)
            doc.layers = [blur, single]
            doc.selectedLayerIDs = [single.id]
            doc.removeSelectedLayers()
            assert(doc.layers.count == 1 && doc.layers[0] === blur, "A single-rect spotlight is removed, the blur stays")

            doc.undo()
            assert(doc.layers.count == 2, "Undo restores the deleted spotlight")
        }

        testRunner("Document - topHandle Finds The Topmost Layer With A Handle At The Point") {
            let doc = EditorDocument(image: solidImage(400, 300))
            let lower = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 100, height: 80), zIndex: 0)
            let upper = RectangleLayer(rect: CGRect(x: 50, y: 50, width: 60, height: 60), zIndex: 1)
            doc.layers = [lower, upper]
            guard let hit = doc.topHandle(at: CGPoint(x: 50, y: 50)) else {
                assertionFailure("A shared corner must hit a handle")
                return
            }
            assert(hit.layer === upper && hit.index == 0, "The upper layer's top-left handle wins")
            let bottomRight = doc.topHandle(at: CGPoint(x: 150, y: 130))
            assert(bottomRight?.layer === lower && bottomRight?.index == 4, "Only the lower layer has a handle there")
            assert(doc.topHandle(at: CGPoint(x: 300, y: 250)) == nil, "No handle far from every layer")
        }

        testRunner("Document - Duplicate Lifts Vector Copies, Renumbers Counters And Offsets Them") {
            let doc = EditorDocument(image: solidImage(400, 300))
            let rect = RectangleLayer(rect: CGRect(x: 20, y: 20, width: 40, height: 30), zIndex: 5)
            let counter = CounterLayer(center: CGPoint(x: 100, y: 100), value: 3, zIndex: 0)
            let other = CounterLayer(center: CGPoint(x: 200, y: 100), value: 7, zIndex: 1)
            doc.layers = [rect, counter, other]
            doc.activeTool = .rectangle
            doc.selectedLayerIDs = [rect.id, counter.id]
            assert(doc.duplicateSelectedLayers(), "Duplicate with a selection succeeds")
            assert(doc.activeTool == .select, "Duplicating switches to the select tool")
            assert(doc.layers.count == 5, "Two copies are added on top")
            guard let rectCopy = doc.layers[3] as? RectangleLayer, let counterCopy = doc.layers[4] as? CounterLayer else {
                assertionFailure("Copies appended in their original order")
                return
            }
            assert(rectCopy.id != rect.id && counterCopy.id != counter.id, "Copies get fresh ids")
            assert(rectCopy.rect == CGRect(x: 30, y: 30, width: 40, height: 30), "Copy offset by 10, got \(rectCopy.rect)")
            assert(counterCopy.center == CGPoint(x: 110, y: 110), "Counter offset by 10")
            assert(rectCopy.zIndex == 10 && counterCopy.zIndex == 5, "Copies lifted above z 5 keeping their order, got \(rectCopy.zIndex), \(counterCopy.zIndex)")
            assert(counterCopy.value == 8, "Counter continues after the highest (7), got \(counterCopy.value)")
            assert(doc.selectedLayerIDs == [rectCopy.id, counterCopy.id], "The copies are selected")

            // Copies already on top are not lifted
            let single = EditorDocument(image: solidImage(400, 300))
            let top = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 20, height: 20), zIndex: 0)
            single.layers = [top]
            single.selectedLayerIDs = [top.id]
            assert(single.duplicateSelectedLayers())
            assert(single.layers[1].zIndex == 0, "A copy at the top z-order keeps it")

            single.selectedLayerIDs = []
            assert(!single.duplicateSelectedLayers(), "Nothing selected: nothing duplicated")
        }

        testRunner("Document - Pasted Blur Goes Under The Spotlight, Spotlight Rects Join The Overlay") {
            let doc = EditorDocument(image: solidImage(400, 300))
            let blur = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 30, height: 30)], filterMode: .gaussian)
            blur.detectedTextRects = [CGRect(x: 12, y: 12, width: 5, height: 5)]
            let spotlight = FilterLayer(rects: [CGRect(x: 100, y: 100, width: 50, height: 50), CGRect(x: 200, y: 100, width: 40, height: 40)],
                                        filterMode: .spotlight, selectedRectIndex: 0)
            doc.layers = [blur, spotlight]
            let clipboard = AnnotationClipboard()
            assert(!doc.pasteLayers(from: clipboard), "An empty clipboard pastes nothing")
            doc.selectedLayerIDs = [blur.id, spotlight.id]
            assert(doc.copySelectedLayers(to: clipboard))
            assert(doc.pasteLayers(from: clipboard))
            assert(doc.layers.count == 3, "The blur copy is added; the spotlight copy merges, got \(doc.layers.count)")
            assert(doc.layers[0] === blur && doc.layers[2] === spotlight, "Original order kept")
            guard let blurCopy = doc.layers[1] as? FilterLayer else {
                assertionFailure("The blur copy sits just under the spotlight")
                return
            }
            assert(blurCopy.filterMode == .gaussian && blurCopy.rects == [CGRect(x: 20, y: 20, width: 30, height: 30)],
                   "Blur copy moved as a whole by one paste step, got \(blurCopy.rects)")
            assert(blurCopy.detectedTextRects == [CGRect(x: 22, y: 22, width: 5, height: 5)], "Detected text moves with it")
            assert(spotlight.rects.count == 4 && spotlight.selectedRectIndex == 3, "Pasted rectangles join the overlay, last selected")
            assert(spotlight.rects[2] == CGRect(x: 110, y: 110, width: 50, height: 50), "Pasted spotlight rect offset by 10")
            assert(doc.selectedLayerIDs == [blurCopy.id, spotlight.id], "The blur copy and the overlay are selected")

            // Second paste lands one step further
            assert(doc.pasteLayers(from: clipboard))
            assert(spotlight.rects[4] == CGRect(x: 120, y: 120, width: 50, height: 50), "Second paste offset by 20")

            // Without a spotlight, a pasted blur is appended
            let plain = EditorDocument(image: solidImage(400, 300))
            let lone = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 30, height: 30)], filterMode: .pixelate)
            plain.layers = [RectangleLayer(rect: CGRect(x: 50, y: 50, width: 20, height: 20)), lone]
            plain.selectedLayerIDs = [lone.id]
            assert(plain.duplicateSelectedLayers())
            assert(plain.layers.count == 3 && (plain.layers[2] as? FilterLayer)?.filterMode == .pixelate, "Blur appended when no spotlight exists")

            // Cut removes whole layers as one undo step
            plain.selectedLayerIDs = [lone.id]
            assert(plain.cutSelectedLayers(to: clipboard))
            assert(!plain.layers.contains { $0 === lone }, "Cut removes the layer")
            plain.undo()
            assert(plain.layers.contains { $0.id == lone.id }, "Undo brings it back")
        }
    }

    // MARK: - Crop, elastic canvas, rendering

    @MainActor
    private static func runCropAndCanvasTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Document - Crop Trims Filter Areas And Clamps Their Selected Rectangle") {
            let frame = CGRect(x: 100, y: 100, width: 200, height: 100)
            let shift = CGPoint(x: -100, y: -100)
            let blur = FilterLayer(rects: [CGRect(x: 50, y: 120, width: 100, height: 20), CGRect(x: 400, y: 400, width: 10, height: 10)],
                                   filterMode: .gaussian, selectedRectIndex: 1)
            blur.detectedTextRects = [CGRect(x: 90, y: 110, width: 20, height: 10), CGRect(x: 0, y: 0, width: 5, height: 5)]
            assert(!EditorDocument.trimFilter(blur, to: frame, shift: shift), "A blur with an area inside is kept")
            assert(blur.rects == [CGRect(x: 0, y: 20, width: 50, height: 20)], "Trimmed to the frame and shifted, got \(blur.rects)")
            assert(blur.detectedTextRects == [CGRect(x: 0, y: 10, width: 10, height: 10)], "Text rects trimmed too, got \(blur.detectedTextRects)")
            assert(blur.selectedRectIndex == 0, "The selected index falls back to the last rectangle")

            // A spotlight is trimmed inside the frame by half its border
            let spotlight = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 400, height: 400)], filterMode: .spotlight, strokeWidth: 4)
            assert(!EditorDocument.trimFilter(spotlight, to: frame, shift: shift))
            assert(spotlight.rects == [CGRect(x: 2, y: 2, width: 196, height: 96)], "Spotlight border stays whole, got \(spotlight.rects)")

            // Sliver areas (< 1 pt) and areas outside go: the layer is removed
            let sliver = FilterLayer(rects: [CGRect(x: 100, y: 150, width: 0.5, height: 20)], filterMode: .pixelate, selectedRectIndex: 0)
            assert(EditorDocument.trimFilter(sliver, to: frame, shift: shift), "No area left: remove the layer")
            assert(sliver.selectedRectIndex == nil, "No rectangle left to select")

            assert(EditorDocument.clampedSelection(nil, count: 3) == nil)
            assert(EditorDocument.clampedSelection(1, count: 3) == 1)
            assert(EditorDocument.clampedSelection(3, count: 3) == 2)
            assert(EditorDocument.clampedSelection(0, count: 0) == nil)
        }

        testRunner("Document - Crop Keeps Visible Layers (Shifted) And Drops The Rest") {
            let doc = EditorDocument(image: solidImage(400, 300))
            let inside = RectangleLayer(rect: CGRect(x: 120, y: 120, width: 40, height: 30))
            let outside = RectangleLayer(rect: CGRect(x: 350, y: 250, width: 30, height: 30))
            let blur = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 20, height: 20)], filterMode: .gaussian)
            let spotlight = FilterLayer(rects: [CGRect(x: 110, y: 110, width: 50, height: 50)], filterMode: .spotlight)
            doc.layers = [blur, spotlight, inside, outside]
            doc.selectedLayerIDs = [outside.id, inside.id]
            assert(doc.crop(to: CGRect(x: 100, y: 100, width: 200, height: 100)), "Crop applies")
            assert(doc.layers.count == 2 && doc.layers[0] === spotlight && doc.layers[1] === inside, "Blur and the outside rectangle go")
            assert(inside.rect == CGRect(x: 20, y: 20, width: 40, height: 30), "The kept rectangle shifts with the image")
            assert(spotlight.rects == [CGRect(x: 10, y: 10, width: 50, height: 50)], "The spotlight shifts")
            assert(doc.selectedLayerIDs == [inside.id], "Removed layers leave the selection")
            assert(doc.originalImageBounds.size == CGSize(width: 200, height: 100), "The image is cropped")
            assert(!doc.crop(to: doc.activeCanvasBounds), "Cropping to the whole canvas does nothing")
        }

        testRunner("Document - visiblyIntersects Looks At Painted Pixels, Not Bounding Boxes") {
            let frame = CGRect(x: 0, y: 0, width: 100, height: 100)
            let inside = RectangleLayer(rect: CGRect(x: 20, y: 20, width: 40, height: 40))
            assert(EditorDocument.layer(inside, visiblyIntersects: frame), "A stroke inside the frame is visible")
            let far = RectangleLayer(rect: CGRect(x: 300, y: 300, width: 40, height: 40))
            assert(!EditorDocument.layer(far, visiblyIntersects: frame), "No overlap at all")
            // Only the padded hit box (stroke/2 + 8) reaches into the frame
            let margin = RectangleLayer(rect: CGRect(x: 106, y: 20, width: 40, height: 40))
            assert(margin.getBoundingBox().intersects(frame), "Precondition: the bounding box overlaps")
            assert(!EditorDocument.layer(margin, visiblyIntersects: frame), "Hit margin alone is not visible")
            assert(EditorDocument.paintsVisiblePixel(inside, in: CGRect(x: 18, y: 18, width: 4, height: 4)) == true, "Corner stroke painted")
            assert(EditorDocument.paintsVisiblePixel(inside, in: CGRect(x: 35, y: 35, width: 10, height: 10)) == false, "Hollow center is empty")
        }

        testRunner("Document - Elastic Canvas Grows Past Annotations On Whole Pixels Within The Cap") {
            let doc = EditorDocument(image: solidImage(200, 100))
            var reported: [CGRect] = []
            doc.onBoundsChanged = { reported.append($0) }
            // Bounding box (150, -20, 100, 40) padded by 2 + 8 = (140, -30, 120, 60)
            let rect = RectangleLayer(rect: CGRect(x: 150, y: -20, width: 100, height: 40))
            let hidden = RectangleLayer(rect: CGRect(x: -500, y: 0, width: 10, height: 10))
            hidden.isVisible = false
            let emptyBlur = FilterLayer(rects: [], filterMode: .gaussian)
            let ruler = DimensionLayer(start: CGPoint(x: 60, y: 50), end: CGPoint(x: 120, y: 50))
            doc.layers = [rect, hidden, emptyBlur, ruler]
            doc.computeElasticBounds()
            assert(doc.activeCanvasBounds == CGRect(x: 0, y: -40, width: 270, height: 140), "Got \(doc.activeCanvasBounds)")
            assert(reported == [doc.activeCanvasBounds], "Bounds change reported once")
            assert(ruler.labelBounds == doc.originalImageBounds, "Rulers keep labels on the image")
            doc.computeElasticBounds()
            assert(reported.count == 1, "No report when nothing changes")

            // Spotlight counts its rects plus half its border; blur counts its rects only
            let spotlight = FilterLayer(rects: [CGRect(x: -20, y: 10, width: 30, height: 30), CGRect(x: 0, y: 50, width: 10, height: 10)],
                                        filterMode: .spotlight, strokeWidth: 4)
            assert(EditorDocument.elasticBounds(of: spotlight) == CGRect(x: -22, y: 8, width: 34, height: 54))
            let blur = FilterLayer(rects: [CGRect(x: 0, y: 0, width: 200, height: 100)], filterMode: .gaussian)
            assert(EditorDocument.elasticBounds(of: blur) == CGRect(x: 0, y: 0, width: 200, height: 100), "Blur at the edge does not grow")
            assert(EditorDocument.elasticBounds(of: emptyBlur) == nil)
            assert(EditorDocument.elasticBounds(of: rect) == rect.getBoundingBox())

            // Edges: padded by 10 on whole pixels, capped at the margin, never inside the image
            assert(EditorDocument.lowerCanvasEdge(-0.5, imageEdge: 0, margin: 4096) == -11)
            assert(EditorDocument.lowerCanvasEdge(-10_000, imageEdge: 0, margin: 4096) == -4096)
            assert(EditorDocument.lowerCanvasEdge(0, imageEdge: 0, margin: 4096) == 0)
            assert(EditorDocument.upperCanvasEdge(200.5, imageEdge: 200, margin: 4096) == 211)
            assert(EditorDocument.upperCanvasEdge(99_999, imageEdge: 200, margin: 4096) == 4296)
            assert(EditorDocument.upperCanvasEdge(200, imageEdge: 200, margin: 0) == 200)
            var extent = EditorDocument.CanvasExtent(CGRect(x: 0, y: 0, width: 200, height: 100))
            extent.include(CGRect(x: -5, y: 20, width: 10, height: 200))
            assert(extent == EditorDocument.CanvasExtent(CGRect(x: -5, y: 0, width: 205, height: 220)))
            let huge = CGRect(x: 0, y: 0, width: 32_768, height: 8192)
            assert(EditorDocument.elasticCanvas(enclosing: EditorDocument.CanvasExtent(CGRect(x: -100, y: -100, width: 40_000, height: 9000)), image: huge) == huge,
                   "An image at the pixel budget gets no growth")
        }

        testRunner("Document - Composition Renders Image, Filters And Vectors In Their Order") {
            let doc = EditorDocument(image: solidImage(200, 100))
            let fill = RectangleLayer(rect: CGRect(x: 20, y: 20, width: 40, height: 30), fillStyle: .solid)
            let hiddenFill = RectangleLayer(rect: CGRect(x: 100, y: 60, width: 20, height: 20), color: "#0000FF", fillStyle: .solid)
            hiddenFill.isVisible = false
            let spotlight = FilterLayer(rects: [CGRect(x: 100, y: 10, width: 60, height: 40)], filterMode: .spotlight)
            let blur = FilterLayer(rects: [CGRect(x: 0, y: 70, width: 50, height: 20)], filterMode: .gaussian)
            doc.layers = [blur, spotlight, fill, hiddenFill]
            guard let image = doc.renderComposition() else {
                assertionFailure("Composition must render")
                return
            }
            assert(image.width == 200 && image.height == 100, "Canvas size, got \(image.width)x\(image.height)")
            let red = rgbaPixel(image, 40, 35)
            assert(Int(red[0]) > Int(red[1]) + 40 && Int(red[0]) > Int(red[2]) + 40, "Solid rectangle drawn on top, got \(red)")
            let hole = rgbaPixel(image, 130, 30)
            assert(hole[0] > 240 && hole[1] > 240, "Spotlight hole shows the image, got \(hole)")
            let dimmed = rgbaPixel(image, 110, 70)
            assert(dimmed[2] < 200 && dimmed[0] < 200, "Outside the spotlight is dimmed and the hidden layer is not drawn, got \(dimmed)")

            assert(EditorDocument.makeBitmapContext(width: 0, height: 10, colorSpace: CGColorSpaceCreateDeviceRGB()) == nil, "Empty size: no bitmap")
            assert(EditorDocument.renderColorSpace(for: grayImage(4, 4)).model == .rgb, "Gray images render in sRGB")
            let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
            let p3Context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: p3,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            assert(EditorDocument.renderColorSpace(for: p3Context.makeImage()!).name == CGColorSpace.displayP3, "RGB profiles stay intact")
        }
    }

    // MARK: - Lazy pasteboard provider

    @MainActor
    private static func runPasteboardTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Pasteboard - Provider Renders Once, Keeps PNG, Encodes TIFF On Request") {
            var renders = 0
            let provider = LazyImagePasteboard(makeImage: { renders += 1; return solidImage(30, 20) }, pngData: nil)
            guard let png = provider.data(for: .png), let rep = NSBitmapImageRep(data: png) else {
                assertionFailure("PNG must encode")
                return
            }
            assert(rep.pixelsWide == 30 && rep.pixelsHigh == 20, "PNG holds the image")
            assert(provider.data(for: .png) == png, "PNG is kept for later pastes")
            guard let tiff = provider.data(for: .tiff) else {
                assertionFailure("TIFF must encode")
                return
            }
            assert(NSBitmapImageRep(data: tiff)?.pixelsWide == 30, "TIFF holds the image")
            assert(renders == 1, "The image renders at most once, got \(renders)")

            let item = NSPasteboardItem()
            provider.pasteboard(nil, item: item, provideDataForType: .tiff)
            assert(item.data(forType: .tiff) != nil, "The provider fills a requested type")
        }

        testRunner("Pasteboard - Provider Hands Out Given PNG As Is And Survives A Failed Render") {
            let given = Data([1, 2, 3])
            var renders = 0
            let provider = LazyImagePasteboard(makeImage: { renders += 1; return solidImage(4, 4) }, pngData: given)
            assert(provider.data(for: .png) == given && renders == 0, "Encoded PNG is used without rendering")
            assert(provider.data(for: .tiff) != nil && renders == 1, "TIFF still renders the image")

            var attempts = 0
            let failing = LazyImagePasteboard(makeImage: { attempts += 1; return nil }, pngData: nil)
            assert(failing.data(for: .png) == nil && failing.data(for: .tiff) == nil, "No image: no data")
            let item = NSPasteboardItem()
            failing.pasteboard(nil, item: item, provideDataForType: .png)
            assert(item.data(forType: .png) == nil, "Nothing is set when there is no data")
            assert(attempts == 3, "A failed render is retried on the next request")
        }
    }

    // MARK: - Coordinator

    @MainActor
    private static func runCoordinatorTests(testRunner: (String, () throws -> Void) -> Void) {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("impact-doc-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        testRunner("Coordinator - Decode Size Limits") {
            assert(ImpactAppCoordinator.isDecodeSizeAcceptable(width: 1, height: 1))
            assert(ImpactAppCoordinator.isDecodeSizeAcceptable(width: 32_768, height: 8192), "Exactly the pixel budget")
            assert(!ImpactAppCoordinator.isDecodeSizeAcceptable(width: 32_768, height: 8193), "Over the pixel budget")
            assert(!ImpactAppCoordinator.isDecodeSizeAcceptable(width: 0, height: 10), "Zero width")
            assert(!ImpactAppCoordinator.isDecodeSizeAcceptable(width: 10, height: -1), "Negative height")
            assert(!ImpactAppCoordinator.isDecodeSizeAcceptable(width: 32_769, height: 1), "Side over the limit")
            assert(!ImpactAppCoordinator.isDecodeSizeAcceptable(width: 1, height: Int.max), "Huge side, no overflow")
            let message = ImpactAppCoordinator.oversizedImageMessage(for: URL(fileURLWithPath: "/tmp/big.png"))
            assert(message.contains("big.png") && message.contains("32768 px") && message.contains("256 megapixels"), "Got \(message)")
            let types = ImpactAppCoordinator.openableContentTypes
            assert(types.contains(.png) && types.contains(.jpeg) && types.contains(.heic), "Common image types offered")
        }

        testRunner("Coordinator - decodeImage Tells Images, Oversized Headers And Failures Apart") {
            let ok = writePNG(solidImage(20, 10), named: "ok.png", in: tempDir)
            let big = writePNG(grayImage(1, ImpactAppCoordinator.maxDecodeDimension + 1), named: "big.png", in: tempDir)
            let text = tempDir.appendingPathComponent("notes.png")
            try "not an image".write(to: text, atomically: true, encoding: .utf8)
            if case .image(let image) = ImpactAppCoordinator.decodeImage(at: ok) {
                assert(image.width == 20 && image.height == 10, "Decoded at full size")
            } else { assertionFailure("A small PNG decodes") }
            if case .tooLarge = ImpactAppCoordinator.decodeImage(at: big) {} else { assertionFailure("An oversized header is refused") }
            if case .failed = ImpactAppCoordinator.decodeImage(at: text) {} else { assertionFailure("Text is not an image") }
            if case .failed = ImpactAppCoordinator.decodeImage(at: tempDir.appendingPathComponent("missing.png")) {} else {
                assertionFailure("A missing file fails")
            }
            let source = CGImageSourceCreateWithURL(ok as CFURL, nil)!
            assert(ImpactAppCoordinator.declaredPixelSize(source).map { [$0.width, $0.height] } == [20, 10], "Header size read")
        }

        testRunner("Coordinator - Shows, Reuses And Forgets The Single Editor Window") {
            withQuietCoordinator { coordinator in
                var presented: [EditorPanel] = []
                var activations = 0
                coordinator.presentPanel = { presented.append($0) }
                coordinator.activate = { activations += 1 }

                coordinator.showEmptyEditor()
                guard let empty = coordinator.activePanel else {
                    assertionFailure("An empty editor opens")
                    return
                }
                assert(presented.count == 1 && presented[0] === empty && activations == 1, "Shown and activated")

                // Not on screen: a new window replaces it
                coordinator.showEditor(with: solidImage(64, 48), title: "first.png", sourceFileURL: nil)
                guard let first = coordinator.activePanel else {
                    assertionFailure("An editor opens for the image")
                    return
                }
                assert(first !== empty, "A hidden window is not reused")
                assert(first.document.originalImageBounds.size == CGSize(width: 64, height: 48), "The image is loaded")
                // The replaced window's close must not forget the new one
                empty.shouldSaveOnClose = false
                empty.close()
                assert(coordinator.activePanel === first, "Closing an old window keeps the active one")

                // On screen: the image loads into the same window
                coordinator.isPanelShowing = { _ in true }
                coordinator.showEditor(with: solidImage(30, 20), title: "second.png", sourceFileURL: nil)
                assert(coordinator.activePanel === first, "The open window is reused")
                assert(first.document.originalImageBounds.size == CGSize(width: 30, height: 20), "The new image replaces the old one")
                coordinator.showEmptyEditor()
                assert(coordinator.activePanel === first && presented.last === first, "Opening empty brings the open window forward")
                assert(activations == 4, "Every show activates Impact, got \(activations)")

                // Closing the active window forgets it
                first.document.layers.removeAll()
                first.document.isModified = false
                first.shouldSaveOnClose = false
                first.close()
                assert(coordinator.activePanel == nil && coordinator.isIdle, "Closing the editor leaves Impact idle")
            }
        }

        testRunner("Coordinator - Opening Copies To The Clipboard When Enabled") {
            withQuietCoordinator { coordinator in
                EditorPanel.copyToClipboardOverride = true
                coordinator.showEditor(with: solidImage(40, 30), title: "copy.png", sourceFileURL: nil)
                let toast = coordinator.activePanel?.contentView?.subviews.first { $0.identifier == EditorToastView.sharedIdentifier }
                assert(toast != nil, "The copied toast shows")
                EditorPanel.copyToClipboardOverride = false
            }
        }

        testRunner("Coordinator - openImageFile Opens, Refuses Oversized And Survives Failures") {
            withQuietCoordinator { coordinator in
                let ok = writePNG(solidImage(24, 12), named: "open.png", in: tempDir)
                let big = writePNG(grayImage(ImpactAppCoordinator.maxDecodeDimension + 1, 1), named: "wide.png", in: tempDir)
                var refused: [URL] = []
                coordinator.reportOversizedImage = { refused.append($0) }

                coordinator.openImageFile(url: big)
                assert(!coordinator.isIdle, "Pending while decoding")
                waitUntil { coordinator.isIdle && !refused.isEmpty }
                assert(refused == [big] && coordinator.activePanel == nil && coordinator.pendingOpenCount == 0, "Oversized image reported, nothing opened")

                coordinator.openImageFile(url: tempDir.appendingPathComponent("gone.png"))
                waitUntil { coordinator.isIdle }
                assert(coordinator.pendingOpenCount == 0 && refused.count == 1, "A failed open is not reported as oversized")

                coordinator.openImageFile(url: ok)
                waitUntil { coordinator.activePanel != nil && coordinator.pendingOpenCount == 0 }
                assert(coordinator.activePanel?.document.originalImageBounds.size == CGSize(width: 24, height: 12), "The decoded image opens")
            }
        }

        testRunner("Coordinator - Open Dialog Opens The Chosen File, Cancel Opens Nothing") {
            withQuietCoordinator { coordinator in
                let ok = writePNG(solidImage(16, 16), named: "chosen.png", in: tempDir)
                var asked = 0
                coordinator.chooseImageFile = { asked += 1; return nil }
                coordinator.chooseAndOpenImageFile()
                assert(asked == 1 && coordinator.isIdle, "Cancel opens nothing")

                coordinator.chooseImageFile = { asked += 1; return ok }
                coordinator.openImageFileDialog()
                waitUntil { coordinator.activePanel != nil && coordinator.pendingOpenCount == 0 }
                assert(asked == 2 && coordinator.activePanel != nil, "The chosen file opens")
                closeQuietly(coordinator)

                coordinator.openEmptyEditor()
                waitUntil { coordinator.activePanel != nil }
                assert(coordinator.activePanel != nil, "openEmptyEditor opens a window on the main queue")
            }
        }
    }

    // MARK: - App delegate

    @MainActor
    private static func runAppDelegateTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("AppDelegate - Launch Arguments Pick The File Or The Empty Editor") {
            typealias Action = ImpactAppDelegate.LaunchAction
            assert(ImpactAppDelegate.launchAction(for: ["Impact"]) == Action.openEmptyEditor)
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "--file", "/a.png"]) == Action.openFile("/a.png"))
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "-NSDocumentRevisionsDebugMode", "YES", "--file", "/b.png"]) == Action.openFile("/b.png"))
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "--file"]) == Action.openEmptyEditor, "--file without a path")
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "/c.png"]) == Action.openFile("/c.png"), "Bare path")
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "-psn_0_123"]) == Action.openEmptyEditor, "Flags are not paths")
        }

        testRunner("AppDelegate - Launch Opens Files After A Delay, Empty Editor Unless Finder Sends One") {
            let delegate = ImpactAppDelegate()
            var delays: [TimeInterval] = []
            var opened: [String] = []
            var empties = 0
            delegate.runAfter = { delay, block in delays.append(delay); block() }
            delegate.openImageFile = { opened.append($0.path) }
            delegate.openEmptyEditor = { empties += 1 }

            delegate.performLaunchAction(.openFile("/tmp/x.png"))
            assert(delays == [0.1] && opened == ["/tmp/x.png"] && empties == 0, "A named file opens after 0.1 s")

            delegate.performLaunchAction(.openEmptyEditor)
            assert(delays == [0.1, 0.25] && empties == 1, "The empty editor opens after 0.25 s")

            assert(delegate.application(NSApplication.shared, openFile: "/tmp/finder.png"), "Finder files are accepted")
            assert(opened == ["/tmp/x.png", "/tmp/finder.png"], "Finder file opens")
            delegate.openEmptyEditorUnlessFileArrived()
            assert(empties == 1, "No empty editor once Finder delivered a file")

            assert(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true))
            assert(empties == 1, "Reopen with a window shown opens nothing")
            assert(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
            assert(empties == 2, "Reopen without windows opens the empty editor")
            assert(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared), "The coordinator decides when to quit")
        }

        testRunner("AppDelegate - Double Cmd+Q Quits, A Single Press Only Prompts") {
            let delegate = ImpactAppDelegate()
            var quits = 0
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            delegate.terminate = { quits += 1 }
            delegate.promptWindow = { window }
            @MainActor func pills() -> Int {
                window.contentView?.subviews.filter { $0.identifier == ImpactAppDelegate.doubleCmdQPromptID }.count ?? -1
            }

            let cmdQ = keyEvent("q", 12, .command)
            assert(ImpactAppDelegate.isQuitShortcut(cmdQ))
            assert(ImpactAppDelegate.isQuitShortcut(keyEvent("Q", 99, [.command, .shift])), "Matched by character on other layouts")
            assert(ImpactAppDelegate.isQuitShortcut(keyEvent("", 12, .command)), "Matched by key code")
            assert(!ImpactAppDelegate.isQuitShortcut(keyEvent("q", 12, [])), "Plain Q is typing")
            assert(!ImpactAppDelegate.isQuitShortcut(keyEvent("w", 13, .command)), "Cmd+W is not quit")

            let typing = keyEvent("a", 0, [])
            assert(delegate.handleKeyDown(typing, at: 100) === typing, "Other keys pass through")
            assert(delegate.handleKeyDown(cmdQ, at: 100) == nil && quits == 0 && pills() == 1, "First press prompts")
            assert(delegate.handleKeyDown(cmdQ, at: 100.5) == nil && quits == 1, "Second press within a second quits")
            assert(delegate.handleKeyDown(cmdQ, at: 102) == nil && quits == 1, "A late press prompts again")
            assert(pills() == 1, "The prompt is replaced, never stacked")

            delegate.promptWindow = { nil }
            delegate.showDoubleCmdQPrompt()
            assert(pills() == 1, "No window: no prompt anywhere")
        }
    }

    // MARK: - Extracted helpers

    @MainActor
    private static func runHelperTests(testRunner: (String, () throws -> Void) -> Void) {
        testRunner("Document - zLift Raises Copies Only When Below The Top") {
            let low = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10), zIndex: 2)
            let high = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10), zIndex: 3)
            assert(EditorDocument.zLift(for: [], toReach: 5) == 0, "No copies: no lift")
            assert(EditorDocument.zLift(for: [high, low], toReach: 5) == 3, "The lowest copy reaches the top")
            assert(EditorDocument.zLift(for: [high], toReach: 3) == 0, "Already at the top")
            assert(EditorDocument.zLift(for: [high], toReach: 1) == 0, "Above the top: never lowered")
        }

        testRunner("Document - Crop Rect Is Clipped, Snapped To Whole Pixels And Rejected When Too Small") {
            let doc = EditorDocument(image: solidImage(400, 300))
            assert(doc.normalizedCropRect(CGRect(x: 500, y: 500, width: 10, height: 10)) == nil, "Outside the canvas")
            assert(doc.normalizedCropRect(CGRect(x: 110.7, y: 45, width: -100.3, height: -50)) == CGRect(x: 10, y: 0, width: 101, height: 45),
                   "Standardized, clipped and snapped, got \(String(describing: doc.normalizedCropRect(CGRect(x: 110.7, y: 45, width: -100.3, height: -50))))")
            assert(doc.normalizedCropRect(CGRect(x: 0, y: 0, width: 3, height: 100)) == nil, "Too narrow")
            assert(doc.normalizedCropRect(CGRect(x: 0, y: 0, width: 100, height: 3)) == nil, "Too short")

            // A canvas ending mid-pixel: edges snap inwards, never past it
            let canvas = CGRect(x: 10.4, y: 0, width: 90, height: 50.5)
            assert(EditorDocument.snappedCropRect(canvas, in: canvas) == CGRect(x: 11, y: 0, width: 89, height: 50),
                   "Got \(String(describing: EditorDocument.snappedCropRect(canvas, in: canvas)))")
            let huge = CGRect(x: 0, y: 0, width: 40_000, height: 10)
            assert(EditorDocument.snappedCropRect(huge, in: huge)?.width == EditorDocument.maxImageDimension, "Oversized crops are clamped")
        }

        testRunner("Document - coversWholePixel Needs A Non-Empty Region") {
            assert(!EditorDocument.coversWholePixel(.null), "Null region")
            assert(!EditorDocument.coversWholePixel(CGRect(x: 0, y: 0, width: 0, height: 5)), "No width")
            assert(!EditorDocument.coversWholePixel(CGRect(x: 0, y: 0, width: 5, height: 0)), "No height")
            assert(EditorDocument.coversWholePixel(CGRect(x: 3, y: 4, width: 1, height: 1)), "One pixel")
        }

        testRunner("Coordinator - Extracted Helpers: Dock Restore, Rejection, Dialog Result, Alert Guard") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.titled, .miniaturizable],
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            ImpactAppCoordinator.restoreFromDock(window)
            assert(!window.isMiniaturized && !window.isVisible, "A window not in the Dock is left alone")

            let text = CGImageSourceCreateWithData(Data("not an image".utf8) as CFData, nil)!
            if case .failed = ImpactAppCoordinator.rejection(of: text) {} else { assertionFailure("No image in the data: failed") }
            if case .failed = ImpactAppCoordinator.decodeImage(from: text) {} else { assertionFailure("Unreadable data does not decode") }
            let pngData = NSMutableData()
            let dest = CGImageDestinationCreateWithData(pngData as CFMutableData, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, grayImage(1, ImpactAppCoordinator.maxDecodeDimension + 1), nil)
            _ = CGImageDestinationFinalize(dest)
            let big = CGImageSourceCreateWithData(pngData as CFData, nil)!
            if case .tooLarge = ImpactAppCoordinator.rejection(of: big) {} else { assertionFailure("An image too large to open") }
            if case .tooLarge = ImpactAppCoordinator.decodeImage(from: big) {} else { assertionFailure("Oversized header refused") }

            let url = URL(fileURLWithPath: "/tmp/chosen.png")
            assert(ImpactAppCoordinator.chosenURL(.OK, url: url) == url, "Confirmed: the chosen file")
            assert(ImpactAppCoordinator.chosenURL(.cancel, url: url) == nil, "Cancelled: nothing")

            // Under the test runner no app runs: the alert returns before activating or going modal
            if !NSApp.isRunning {
                withQuietCoordinator { coordinator in
                    var activations = 0
                    coordinator.activate = { activations += 1 }
                    coordinator.runOversizedAlert(for: url)
                    assert(activations == 0, "No alert without a running app")
                }
            }
        }

        testRunner("AppDelegate - Extracted Helpers: Launch Paths, Open Editors, Key Monitor") {
            assert(ImpactAppDelegate.fileFlagPath(in: ["Impact", "--file", "/a.png"]) == "/a.png")
            assert(ImpactAppDelegate.fileFlagPath(in: ["Impact", "--file"]) == nil, "No path after the flag")
            assert(ImpactAppDelegate.fileFlagPath(in: ["Impact", "/a.png"]) == nil, "No flag")
            assert(ImpactAppDelegate.barePath(in: ["Impact", "/b.png"]) == "/b.png")
            assert(ImpactAppDelegate.barePath(in: ["Impact", "-flag"]) == nil, "Flags are not paths")
            assert(ImpactAppDelegate.barePath(in: ["Impact"]) == nil, "No arguments")
            assert(ImpactAppDelegate.launchAction(for: ["Impact", "/c.png", "--file", "/d.png"]) == .openFile("/d.png"), "--file wins over a bare path")

            let plain = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50), styleMask: [.titled], backing: .buffered, defer: true)
            plain.isReleasedWhenClosed = false
            assert(!ImpactAppDelegate.isOnScreenOrInDock(plain), "A hidden window is neither on screen nor in the Dock")
            withQuietCoordinator { coordinator in
                coordinator.showEmptyEditor()
                guard let panel = coordinator.activePanel else {
                    assertionFailure("An editor exists")
                    return
                }
                assert(ImpactAppDelegate.openEditorPanels(in: [plain, panel]).isEmpty, "Hidden editors and plain windows are not closed")
            }

            let delegate = ImpactAppDelegate()
            var quits = 0
            delegate.terminate = { quits += 1 }
            delegate.promptWindow = { nil }
            let cmdQ = keyEvent("q", 12, .command)
            assert(ImpactAppDelegate.monitoredKeyDown(cmdQ, delegate: nil, at: 10) === cmdQ, "No delegate: the event passes on")
            assert(ImpactAppDelegate.monitoredKeyDown(cmdQ, delegate: delegate, at: 10) == nil, "The delegate consumes Cmd+Q")
            assert(ImpactAppDelegate.monitoredKeyDown(cmdQ, delegate: delegate, at: 10.5) == nil && quits == 1, "A second press quits")
            let typing = keyEvent("a", 0, [])
            assert(ImpactAppDelegate.monitoredKeyDown(typing, delegate: delegate, at: 20) === typing, "Typing passes through")
        }

        testRunner("Pasteboard - write Promises PNG And TIFF, Or Encodes Right Away While Quitting") {
            let pb = NSPasteboard(name: NSPasteboard.Name("ImpactDocumentTests.\(UUID().uuidString)"))
            defer {
                pb.clearContents()
                pb.releaseGlobally()
            }
            var renders = 0
            LazyImagePasteboard.write(to: pb) { renders += 1; return solidImage(6, 4) }
            assert(renders == 0, "Nothing renders before a paste")
            let types = pb.pasteboardItems?.first?.types ?? []
            assert(types.contains(.png) && types.contains(.tiff), "PNG and TIFF promised, got \(types)")
            assert(pb.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }?.pixelsWide == 6, "The promise renders the image")
            assert(renders == 1, "Rendered on the paste")

            let given = Data([9, 8, 7])
            LazyImagePasteboard.write(pngData: given, to: pb) { solidImage(2, 2) }
            assert(pb.data(forType: .png) == given, "Encoded PNG goes on the pasteboard as is")
            assert(pb.pasteboardItems?.first?.types.contains(.tiff) == true, "TIFF is still promised")

            let item = LazyImagePasteboard.promisedItem(LazyImagePasteboard(makeImage: { nil }, pngData: nil), pngData: nil)
            assert(item.types.contains(.png) && item.types.contains(.tiff), "Both types promised without PNG data")

            LazyImagePasteboard.isTerminating = true
            defer { LazyImagePasteboard.isTerminating = false }
            LazyImagePasteboard.write(to: pb) { solidImage(5, 3) }
            assert(pb.pasteboardItems?.first?.types == [.png], "While quitting only real PNG data is written")
            assert(pb.data(forType: .png).flatMap { NSBitmapImageRep(data: $0) }?.pixelsHigh == 3, "PNG holds the image")
            LazyImagePasteboard.write(to: pb) { nil }
            assert(pb.data(forType: .png) == nil, "No image while quitting: the pasteboard is just cleared")
        }
    }
}
