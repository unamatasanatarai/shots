import Foundation
import AppKit

enum ToolbarTests {
    // MARK: - Helpers

    private static func makeImage(width: Int, height: Int, color: CGColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(color)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// A mouse-up at `point` in window coordinates of a view without a window
    private static func mouseUp(at point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: point,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!
    }

    private static func makeToolbar(width: Int = 100, height: Int = 100) -> (EditorDocument, EditorCanvasView, EditorToolbarView) {
        let doc = EditorDocument(image: makeImage(width: width, height: height))
        let canvas = EditorCanvasView(document: doc)
        return (doc, canvas, EditorToolbarView(canvasView: canvas))
    }

    /// Renders `view` offscreen so its draw(_:) runs
    private static func render(_ view: NSView) -> NSBitmapImageRep? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// Captures the menus a toolbar would pop up instead of running the tracking loop
    private final class MenuRecorder {
        var menus: [(menu: NSMenu, location: NSPoint, view: NSView)] = []
    }

    private static func recordMenus(of toolbar: EditorToolbarView) -> MenuRecorder {
        let recorder = MenuRecorder()
        toolbar.popUpMenu = { menu, location, view in recorder.menus.append((menu, location, view)) }
        return recorder
    }

    // MARK: - Tests

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        // MARK: Pixel sampling and loupe

        testRunner("Toolbar - Pixel Samples Compare By Hex And Patch Identity") {
            let red = makeImage(width: 3, height: 3)
            let a = PixelSample.sample(red, x: 1, y: 1, columns: 3, rows: 3)!
            let same = PixelSample(patch: a.patch, hex: a.hex)
            assert(a == same, "Same patch and hex: equal")
            assert(a != PixelSample(patch: a.patch, hex: "#000000"), "Another hex: not equal")
            let b = PixelSample.sample(red, x: 1, y: 1, columns: 3, rows: 3)!
            assert(a != b, "Another patch object: not equal, even with the same pixels")
        }

        testRunner("Toolbar - A Drawn Patch Has A Hex Only Inside The Image") {
            let blue = makeImage(width: 4, height: 4, color: CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
            let ctx = PixelSample.makePatchContext(columns: 3, rows: 3)!
            PixelSample.drawNeighborhood(of: blue, x: 1, y: 1, into: ctx, columns: 3, rows: 3)
            let inside = PixelSample.makeSample(from: ctx, of: blue, x: 1, y: 1, columns: 3, rows: 3)
            assert(inside?.hex == "#0000FF", "Inside: the center hex, got \(String(describing: inside?.hex))")
            assert(inside?.patch.width == 3, "The patch keeps the context size")
            let outside = PixelSample.makeSample(from: ctx, of: blue, x: 9, y: 9, columns: 3, rows: 3)
            assert(outside != nil && outside?.hex == nil, "Outside the image: a patch without a hex")
        }

        testRunner("Toolbar - Loupe Draws The Patch, Grid And Picked Pixel") {
            let loupe = PixelLoupeView(columns: 5, rows: 5, cellSize: 6)
            // Hosted in a window that is never ordered in, so needsDisplay is tracked
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 60), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView?.addSubview(loupe)
            window.displayIfNeeded()
            loupe.needsDisplay = false
            let patch = PixelSample.sample(makeImage(width: 5, height: 5), x: 2, y: 2, columns: 5, rows: 5)!.patch
            loupe.patch = patch
            assert(loupe.needsDisplay, "A new patch redraws")
            loupe.patch = patch
            assert(loupe.patch === patch, "Setting the same patch keeps it")
            assert(loupe.hitTest(NSPoint(x: 3, y: 3)) == nil, "The loupe never takes clicks")

            let withPatch = render(loupe)
            let corner = withPatch?.colorAt(x: 9, y: 9)?.usingColorSpace(.sRGB)
            assert((corner?.redComponent ?? 0) > 0.8 && (corner?.greenComponent ?? 1) < 0.3, "The red patch is drawn, got \(String(describing: corner))")

            loupe.patch = nil
            let empty = render(loupe)?.colorAt(x: 9, y: 9)?.usingColorSpace(.sRGB)
            assert(empty != nil && !((empty?.redComponent ?? 0) > 0.8 && (empty?.greenComponent ?? 1) < 0.3), "Without a patch only the surround is drawn")
            loupe.viewDidChangeEffectiveAppearance()
            assert(loupe.needsDisplay, "An appearance change redraws")

            // The grid alone: lines between cells only
            let ctx = CGContext(data: nil, width: 30, height: 30, bitsPerComponent: 8, bytesPerRow: 120,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            loupe.strokePixelGrid(in: ctx, size: CGSize(width: 30, height: 30))
            let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
            let alphaAt = { (x: Int, y: Int) -> UInt8 in pixels[(y * 30 + x) * 4 + 3] }
            assert(alphaAt(6, 15) > 0, "A grid line sits on a cell boundary")
            assert(alphaAt(3, 3) == 0, "Cell interiors stay clear")
            loupe.removeFromSuperview()
            window.close()
        }

        // MARK: Color picker readout

        testRunner("Toolbar - Readout Swatch And Highlight Colors") {
            assert(ColorPickerReadoutView.swatchFill(for: nil) == NSColor.clear.cgColor, "No color: a clear swatch")
            assert(ColorPickerReadoutView.swatchFill(for: "#00FF00") == NSColor(hex: "#00FF00").cgColor, "The picked color")

            let readout = ColorPickerReadoutView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
            assert(readout.backgroundFill == NSColor.clear.cgColor, "Idle: no highlight")
            readout.showSample(of: makeImage(width: 3, height: 3), x: 1, y: 1)
            readout.mouseEntered(with: mouseUp(at: .zero))
            assert(readout.backgroundFill != NSColor.clear.cgColor, "Hovered with a color: highlighted")
            assert(readout.layer?.backgroundColor == readout.backgroundFill, "The layer shows the highlight")
            readout.viewDidChangeEffectiveAppearance()
            assert(readout.hexLabel.stringValue == "#FF0000", "An appearance change keeps the hex")
            assert(!readout.mouseDownCanMoveWindow, "Clicks on the readout do not drag the window")
        }

        testRunner("Toolbar - Clicking The Readout Copies Only When Released Inside") {
            let readout = ColorPickerReadoutView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
            var copies = 0
            readout.onCopyRequested = { copies += 1 }
            readout.mouseDown(with: mouseUp(at: NSPoint(x: 10, y: 10)))
            readout.mouseUp(with: mouseUp(at: NSPoint(x: 10, y: 10)))
            assert(copies == 1, "Released inside: copy")
            readout.mouseUp(with: mouseUp(at: NSPoint(x: 500, y: 10)))
            assert(copies == 1, "Released outside: no copy")

            readout.updateTrackingAreas()
            let areaCount = readout.trackingAreas.count
            readout.updateTrackingAreas()
            assert(readout.trackingAreas.count == areaCount, "Updating replaces the tracking area instead of adding one")
            assert(readout.trackingAreas.contains { $0.owner === readout && $0.options.contains(.mouseEnteredAndExited) }, "The hover area is installed")
        }

        // MARK: Toolbar buttons

        testRunner("Toolbar - Button Styles For Each State") {
            let button = ModernToolbarButton(systemName: "circle", tooltip: "Tool")
            let active = button.style(for: .active)
            assert(active.foreground == .white && active.border != nil, "Active: white with a border")
            assert(active.fill == ModernToolbarButton.activeFill(isHovered: false), "Active: the accent fill")
            let pressed = button.inactiveStyle(for: .pressed)
            assert(pressed.border == nil && pressed.foreground == ImpactTheme.toolbarForegroundStrong, "Pressed: strong, no border")
            let hovered = button.inactiveStyle(for: .hovered)
            assert(hovered.border != nil && hovered.foreground == ImpactTheme.toolbarForegroundStrong, "Hovered: strong with a border")
            let normal = button.inactiveStyle(for: .normal)
            assert(normal.fill == NSColor.clear.cgColor && normal.border == nil, "Normal: clear, no border")
            assert(normal.foreground == ImpactTheme.toolbarForeground, "Normal: soft foreground")
            assert(button.style(for: .hovered).border != nil, "Instance styles agree for inactive states")
        }

        testRunner("Toolbar - Toolbar Button Acts Only When Released Inside") {
            let button = ModernToolbarButton(systemName: "circle", tooltip: "Tool")
            button.frame = NSRect(x: 0, y: 0, width: 30, height: 30)
            var actions = 0
            button.onAction = { actions += 1 }
            button.isPressed = true
            button.mouseUp(with: mouseUp(at: NSPoint(x: 15, y: 15)))
            assert(actions == 1 && !button.isPressed, "Released inside: acts and unpresses")
            button.isPressed = true
            button.mouseUp(with: mouseUp(at: NSPoint(x: 90, y: 15)))
            assert(actions == 1 && !button.isPressed, "Released outside: no action, still unpressed")

            button.updateTrackingAreas()
            let areaCount = button.trackingAreas.count
            button.updateTrackingAreas()
            assert(button.trackingAreas.count == areaCount, "Updating replaces the tracking area instead of adding one")
            assert(button.trackingAreas.contains { $0.owner === button && $0.options.contains(.mouseEnteredAndExited) }, "The hover area is installed")

            let text = ModernToolbarButton(text: "100%", tooltip: "Zoom", size: NSSize(width: 48, height: 30))
            assert(!text.titleLabel.isHidden && text.titleLabel.stringValue == "100%", "Text buttons show their title")
            text.setTitle("50%")
            assert(text.titleLabel.stringValue == "50%", "setTitle changes it")
            let icon = ModernToolbarButton(systemName: "no.such.symbol.anywhere", tooltip: "X")
            assert(icon.titleLabel.isHidden, "Icon buttons hide the title")
            let empty = ModernToolbarButton(systemName: nil, text: nil, tooltip: "None")
            assert(empty.titleLabel.isHidden, "No icon and no text: still an icon button")
            assert(ModernToolbarButton.ufoPointerIcon.isTemplate, "The pointer icon is a template")
            let drawn = NSBitmapImageRep(data: ModernToolbarButton.ufoPointerIcon.tiffRepresentation ?? Data())
            assert(drawn != nil, "The pointer icon renders")
        }

        testRunner("Toolbar - Color Swatch Rings And Clicks") {
            let blue = ModernColorButton(hex: "#007AFF", name: "Blue")
            blue.frame = NSRect(x: 0, y: 0, width: 36, height: 36)
            assert(blue.ringColor() == NSColor.clear.cgColor && blue.ringBorderColor == NSColor.clear.cgColor, "Idle: no ring")
            blue.isHovered = true
            assert(blue.ringColor() == blue.resolvedCGColor(ImpactTheme.swatchHoverRing), "Hovered: the hover ring")
            assert(blue.ringBorderColor == blue.ringColor(), "The ring view shows it")
            blue.isActive = true
            assert(blue.ringColor() == blue.activeRingColor(), "Active wins over hover")
            assert(blue.ringBorderColor == blue.activeRingColor(), "The ring view shows the active ring")

            var selected = 0
            blue.onSelect = { selected += 1 }
            blue.mouseUp(with: mouseUp(at: NSPoint(x: 18, y: 18)))
            blue.mouseUp(with: mouseUp(at: NSPoint(x: 80, y: 18)))
            assert(selected == 1, "Only a release inside selects")

            blue.updateTrackingAreas()
            let areaCount = blue.trackingAreas.count
            blue.updateTrackingAreas()
            assert(blue.trackingAreas.count == areaCount, "Updating replaces the tracking area instead of adding one")
            assert(blue.trackingAreas.contains { $0.owner === blue && $0.options.contains(.mouseEnteredAndExited) }, "The hover area is installed")
        }

        testRunner("Toolbar - Single Color Button Hover, Color And Clicks") {
            let button = ModernSingleColorButton(initialColor: "#FFCC00")
            button.frame = NSRect(x: 0, y: 0, width: 30, height: 30)
            assert(button.currentColor == "#FFCC00", "The initial color")
            assert(button.layer?.backgroundColor == NSColor.clear.cgColor, "Idle: no hover fill")
            button.isHovered = true
            assert(button.layer?.backgroundColor == button.resolvedCGColor(ImpactTheme.hoverFill), "Hovered: the hover fill")
            button.updateColor(hex: "#007AFF")
            assert(button.currentColor == "#007AFF", "updateColor changes the color")

            var actions = 0
            button.onAction = { actions += 1 }
            button.mouseUp(with: mouseUp(at: NSPoint(x: 15, y: 15)))
            button.mouseUp(with: mouseUp(at: NSPoint(x: 15, y: 70)))
            assert(actions == 1, "Only a release inside acts")

            button.updateTrackingAreas()
            let areaCount = button.trackingAreas.count
            button.updateTrackingAreas()
            assert(button.trackingAreas.count == areaCount, "Updating replaces the tracking area instead of adding one")
            assert(button.trackingAreas.contains { $0.owner === button && $0.options.contains(.mouseEnteredAndExited) }, "The hover area is installed")
        }

        testRunner("Toolbar - Color Popout Marks The Selected Swatch") {
            let popout = ColorPopoutViewController()
            popout.loadView()
            assert(popout.swatchButtons.count == EditorToolbarView.predefinedSwatches.count, "One button per swatch")
            popout.selectedColor = "#7048e8"
            let active = popout.swatchButtons.filter { $0.isActive }.map { $0.hex }
            assert(active == ["#7048E8"], "Only the selected swatch is active, case-insensitively: \(active)")
            var picked: String?
            popout.onColorSelected = { picked = $0 }
            popout.swatchButtons[2].onSelect?()
            assert(picked == "#FFCC00", "A swatch reports its hex")
        }

        // MARK: Toolbar

        testRunner("Toolbar - Tool Buttons Activate Their Tool") {
            let (doc, canvas, toolbar) = makeToolbar()
            toolbar.toolButtons[.arrow]?.onAction?()
            assert(doc.activeTool == .arrow, "The arrow button picks Arrow")
            assert(toolbar.toolButtons[.arrow]?.isActive == true, "And lights up")
            toolbar.toolButtons[.select]?.onAction?()
            assert(doc.activeTool == .select, "The pointer button picks Select")
            assert(toolbar.toolButtons[.arrow]?.isActive == false && toolbar.toolButtons[.select]?.isActive == true, "Only Select is lit")

            toolbar.canvasView = nil
            toolbar.toolButtons[.pen]?.onAction?()
            toolbar.toolButtons[.select]?.onAction?()
            assert(doc.activeTool == .select, "Without a canvas the buttons change nothing")
            _ = canvas
        }

        testRunner("Toolbar - The Pointer Pixel Feeds The Color Readout") {
            let (_, canvas, toolbar) = makeToolbar(width: 8, height: 8)
            assert(toolbar.colorReadoutView?.hex == nil, "Nothing sampled yet")
            canvas.onPointerPixelChanged?(3, 3)
            assert(toolbar.colorReadoutView?.hex == "#FF0000", "The pixel under the pointer is sampled")
            canvas.onPointerPixelChanged?(-20, -20)
            assert(toolbar.colorReadoutView?.hex == nil, "Off the image: no hex")
            toolbar.canvasView = nil
            canvas.onPointerPixelChanged?(3, 3)
            assert(toolbar.colorReadoutView?.hex == nil, "Without a canvas nothing is sampled")
        }

        testRunner("Toolbar - Toolbar Buttons Pop Up Their Menus") {
            let (_, canvas, toolbar) = makeToolbar()
            toolbar.frame = NSRect(x: 0, y: 0, width: 300, height: 44)
            toolbar.layout()
            let recorder = recordMenus(of: toolbar)

            toolbar.actionsMenuButton?.onAction?()
            toolbar.overflowButton?.onAction?()
            toolbar.zoomPercentButton?.onAction?()
            let titles = recorder.menus.map { $0.menu.title }
            assert(titles == ["Actions", "Tools", "Zoom Presets"], "Each button pops its menu: \(titles)")
            assert(recorder.menus[0].view === toolbar.actionsMenuButton, "The actions menu hangs from its button")
            assert(recorder.menus[1].view === toolbar.overflowButton && recorder.menus[1].location == NSPoint(x: 0, y: -4), "The tools menu drops below the overflow button")
            assert(recorder.menus[2].view === toolbar.zoomPercentButton, "The zoom menu hangs from the zoom label")

            toolbar.actionsMenuButton = nil
            toolbar.overflowButton = nil
            toolbar.zoomPercentButton = nil
            toolbar.showActionsMenu()
            toolbar.showOverflowMenu()
            toolbar.showZoomPresetsMenu()
            assert(recorder.menus.count == 3, "Without their buttons no menu pops up")
            _ = canvas
        }

        testRunner("Toolbar - Zoom Presets Check The Current Zoom And Report Choices") {
            let (_, canvas, toolbar) = makeToolbar()
            let item100 = toolbar.zoomPresetItem(percent: 100, currentPercent: 100)
            assert(item100.keyEquivalent == "0" && item100.keyEquivalentModifierMask == [.command], "100% is ⌘0")
            assert(item100.state == .on && item100.title == "100%", "The current zoom is checked")
            let item50 = toolbar.zoomPresetItem(percent: 50, currentPercent: 100)
            assert(item50.keyEquivalent == "" && item50.state == .off, "Other presets have no key and no check")
            assert(item50.representedObject as? CGFloat == 0.5, "Presets carry their scale")

            let menu = toolbar.buildZoomPresetsMenu()
            let percents = menu.items.filter { $0.title.hasSuffix("%") }.map { $0.title }
            assert(percents == EditorToolbarView.zoomPresetPercents.map { "\($0)%" }, "Every preset is listed: \(percents)")
            let checked = menu.items.filter { $0.state == .on }.map { $0.title }
            assert(checked == ["\(Int(round(canvas.zoomScale * 100)))%"] || checked.isEmpty, "At most the current zoom is checked: \(checked)")

            var events: [String] = []
            toolbar.onZoomInRequested = { events.append("in") }
            toolbar.onZoomOutRequested = { events.append("out") }
            toolbar.onZoomFitRequested = { events.append("fit") }
            toolbar.onZoomResetRequested = { events.append("reset") }
            toolbar.onZoomSetRequested = { events.append("set \($0)") }
            for item in menu.items where item.action != nil {
                _ = toolbar.perform(item.action!, with: item)
            }
            let sender = NSMenuItem()
            toolbar.zoomPresetResetSelected(sender)
            sender.representedObject = "not a scale"
            toolbar.zoomPresetPercentSelected(sender)
            let sets = events.filter { $0.hasPrefix("set") }.count
            assert(events.prefix(3) == ["in", "out", "fit"], "Zoom In, Zoom Out, Best Fit: \(events)")
            assert(sets == EditorToolbarView.zoomPresetPercents.count, "Each preset sets its scale")
            assert(events.contains("set 2.0"), "200% sets 2.0")
            assert(events.last == "reset", "A preset without a scale sets nothing")
        }

        testRunner("Toolbar - Actions Menu Runs Open, Copy, Save And Pin") {
            let (_, canvas, toolbar) = makeToolbar()
            var events: [String] = []
            toolbar.onOpenRequested = { events.append("open") }
            toolbar.onCopyRequested = { events.append("copy") }
            toolbar.onSaveRequested = { events.append("save") }
            toolbar.onPinToggle = { events.append("pin \($0)") }

            let menu = toolbar.buildActionsMenu()
            assert(menu.items.map { $0.title } == ["Undo", "", "Open Image…", "Copy", "Save", "", "Always on Top"], "The action items")
            let pinItem = menu.items.last!
            assert(pinItem.state == .off && pinItem.keyEquivalentModifierMask.isEmpty, "Unpinned, no shortcut")
            for title in ["Open Image…", "Copy", "Save", "Always on Top"] {
                let item = menu.items.first { $0.title == title }!
                _ = toolbar.perform(item.action!, with: item)
            }
            assert(events == ["open", "copy", "save", "pin true"], "Each item runs its action: \(events)")
            assert(toolbar.isPinned && toolbar.actionsMenuButton?.isActive == true, "Pinned: the ⋯ button is lit")
            assert(toolbar.buildActionsMenu().items.last?.state == .on, "The pin item is checked while pinned")
            toolbar.togglePinned()
            assert(!toolbar.isPinned && events.last == "pin false", "Toggling again unpins")
            _ = canvas
        }

        testRunner("Toolbar - Responsive Layout Ignores A Zero Width") {
            let (_, canvas, toolbar) = makeToolbar()
            toolbar.frame = NSRect(x: 0, y: 0, width: 300, height: 44)
            toolbar.updateResponsiveOverflow()
            assert(toolbar.overflowButton?.isHidden == false, "300pt: overflow shown")
            assert(toolbar.toolButtons[.dimension]?.isHidden == true, "300pt: the Ruler is collapsed")
            toolbar.frame = NSRect(x: 0, y: 0, width: 0, height: 44)
            toolbar.updateResponsiveOverflow()
            assert(toolbar.overflowButton?.isHidden == false && toolbar.toolButtons[.dimension]?.isHidden == true, "Zero width keeps the last layout")
            toolbar.frame = NSRect(x: 0, y: 0, width: 800, height: 44)
            toolbar.updateResponsiveOverflow()
            let hidden = toolbar.collapsibleToolDefinitions.filter { toolbar.toolButtons[$0.type]?.isHidden != false }
            assert(hidden.isEmpty && toolbar.overflowButton?.isHidden == true, "Wide: every tool, no overflow")
            _ = canvas
        }

        testRunner("Toolbar - Swatch Color Comes From The Selection Unless It Is A Blur") {
            let (doc, canvas, toolbar) = makeToolbar(width: 200, height: 200)
            doc.activeColor = "#00B894"
            assert(toolbar.selectedSwatchHex() == nil, "Nothing selected: no selection color")
            let blur = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40)], filterMode: .gaussian)
            doc.addLayer(blur)
            doc.selectedLayerIDs = [blur.id]
            assert(toolbar.selectedSwatchHex() == nil, "A blur has no swatch color")
            assert(toolbar.currentSwatchHex() == "#00B894", "So the active color shows")
            let rect = RectangleLayer(rect: CGRect(x: 60, y: 60, width: 40, height: 40), color: "#7048E8")
            doc.addLayer(rect)
            doc.selectedLayerIDs = [rect.id]
            assert(toolbar.selectedSwatchHex() == "#7048E8", "A shape gives its color")
            toolbar.canvasView = nil
            assert(toolbar.selectedSwatchHex() == nil && toolbar.currentSwatchHex() == "#FF3B30", "No canvas: the default red")
            _ = canvas
        }

        testRunner("Toolbar - Recolor Helpers Skip Same Colors And Callout Sessions") {
            let a = RectangleLayer(rect: CGRect(x: 0, y: 0, width: 10, height: 10), color: "#FF3B30")
            let b = RectangleLayer(rect: CGRect(x: 20, y: 0, width: 10, height: 10), color: "#FF3B30")
            assert(EditorToolbarView.alreadyColored([a, b], "#FF3B30"), "All red: nothing to do")
            assert(!EditorToolbarView.alreadyColored([a, b], "#007AFF"), "Another color: recolor")
            b.color = "#007AFF"
            assert(!EditorToolbarView.alreadyColored([a, b], "#FF3B30"), "Mixed colors: recolor")
            assert(!EditorToolbarView.alreadyColored([], "#FF3B30"), "Nothing recolorable: still not 'already colored'")

            let (doc, canvas, toolbar) = makeToolbar()
            let serial = doc.snapshotSerial
            toolbar.saveSnapshotUnlessEditingCallout(doc)
            assert(doc.snapshotSerial == serial + 1, "Outside a callout session: an undo step")
            _ = canvas
        }

        testRunner("Toolbar - Color Popout Needs A Window And Toggles Closed") {
            let (_, canvas, toolbar) = makeToolbar()
            assert(toolbar.popoutAnchor == nil, "Outside a window there is no anchor")
            assert(!toolbar.closeShownColorPopover(), "No popover: nothing to close")
            toolbar.showColorPopout()
            assert(toolbar.colorPopover == nil, "No anchor: no popover")

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
            window.contentView = toolbar
            toolbar.frame = NSRect(x: 0, y: 0, width: 900, height: 44)
            toolbar.layout()
            assert(toolbar.popoutAnchor === toolbar.singleColorButton, "In a window the swatch anchors the popover")
            toolbar.singleColorButton?.onAction?()
            let popover = toolbar.colorPopover
            assert(popover?.contentViewController is ColorPopoutViewController, "The swatch opens the popout")
            if popover?.isShown == true {
                toolbar.showColorPopout()
                assert(toolbar.colorPopover === popover, "A second click closes it instead of opening another")
            }
            popover?.close()
            assert(!toolbar.closeShownColorPopover(), "A closed popover is not closed again")
            window.contentView = nil
            window.close()
            _ = canvas
        }
    }
}
