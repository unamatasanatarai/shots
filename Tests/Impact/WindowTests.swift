import Foundation
import AppKit

enum WindowTests {
    // MARK: - Helpers

    private static func makeImage(width: Int, height: Int, color: CGColor? = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)) -> CGImage {
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        if let color = color {
            ctx.setFillColor(color)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return ctx.makeImage()!
    }

    private static func key(_ chars: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: chars,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    private static func enterEvent() -> NSEvent {
        NSEvent.enterExitEvent(
            with: .mouseEntered,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            trackingNumber: 0,
            userData: nil
        )!
    }

    /// A panel that never copies or saves on close
    private static func makePanel(width: Int = 400, height: Int = 300, title: String = "Impact", sourceFileURL: URL? = nil) -> EditorPanel {
        let panel = EditorPanel(document: EditorDocument(image: makeImage(width: width, height: height)), title: title, sourceFileURL: sourceFileURL)
        panel.shouldCopyOnClose = false
        panel.shouldSaveOnClose = false
        return panel
    }

    private static func toastText(_ panel: EditorPanel) -> String? {
        (panel.contentView?.subviews.first { $0.identifier == EditorToastView.sharedIdentifier } as? EditorToastView)?.label.stringValue
    }

    private static func near(_ a: CGFloat, _ b: CGFloat) -> Bool {
        abs(a - b) < 0.001
    }

    // MARK: - Tests

    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("impact-window-tests-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let savedFallbackDirectory = EditorPanel.fallbackSaveDirectory
        let savedFailureDirectory = EditorPanel.saveFailureFallbackDirectory
        let savedCopyOverride = EditorPanel.copyToClipboardOverride
        let untitledDir = tempRoot.appendingPathComponent("untitled")
        try? FileManager.default.createDirectory(at: untitledDir, withIntermediateDirectories: true)
        EditorPanel.fallbackSaveDirectory = untitledDir
        EditorPanel.copyToClipboardOverride = false
        defer {
            EditorPanel.fallbackSaveDirectory = savedFallbackDirectory
            EditorPanel.saveFailureFallbackDirectory = savedFailureDirectory
            EditorPanel.copyToClipboardOverride = savedCopyOverride
            try? FileManager.default.removeItem(at: tempRoot)
        }

        // MARK: EditorPanel keys

        testRunner("Window - Panel Key Helpers Classify Return, Arrows And Cmd Shortcuts") {
            assert(EditorPanel.isReturnKey(36) && EditorPanel.isReturnKey(76), "Return and keypad Enter are Return keys")
            assert(!EditorPanel.isReturnKey(53), "Escape is not a Return key")
            for code: UInt16 in [123, 124, 125, 126] {
                assert(EditorPanel.isArrowKey(code), "\(code) is an arrow key")
            }
            assert(!EditorPanel.isArrowKey(122) && !EditorPanel.isArrowKey(127), "Neighbors of the arrow key codes are not arrows")

            for chars in ["o", "O", "1", "0", "=", "+", "-", "_", "c", "x", "v", "d", "s", "S"] {
                assert(EditorPanel.commandKeyAction(modifiers: [.command], characters: chars) != nil, "Cmd+\(chars) must have an action")
            }
            assert(EditorPanel.commandKeyAction(modifiers: [], characters: "o") == nil, "Without Cmd nothing is a shortcut")
            assert(EditorPanel.commandKeyAction(modifiers: [.command], characters: nil) == nil, "No characters: no shortcut")
            assert(EditorPanel.commandKeyAction(modifiers: [.command], characters: "q") == nil, "Cmd+Q is not the panel's")
            assert(EditorPanel.commandKeyAction(modifiers: [.command], characters: "C") == nil, "Clipboard keys are case-sensitive")
        }

        testRunner("Window - Panel keyDown Opens, Zooms, Saves, Duplicates, Nudges And Forwards") {
            let panel = makePanel()
            var opened = 0
            panel.openImageDialog = { opened += 1 }
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 1) }

            panel.keyDown(with: key("o", keyCode: 31, modifiers: [.command]))
            panel.keyDown(with: key("O", keyCode: 31, modifiers: [.command, .shift]))
            assert(opened == 2, "Cmd+O (either case) must open the image dialog")

            panel.setZoom(scale: 3.0)
            panel.keyDown(with: key("1", keyCode: 18, modifiers: [.command]))
            assert(near(sv.magnification, 1.0), "Cmd+1 fits a small image at 100%")
            panel.setZoom(scale: 2.0)
            panel.keyDown(with: key("0", keyCode: 29, modifiers: [.command]))
            assert(near(sv.magnification, 1.0), "Cmd+0 resets to 100%")
            panel.keyDown(with: key("=", keyCode: 24, modifiers: [.command]))
            assert(near(sv.magnification, 1.25), "Cmd+= zooms in 25%")
            panel.keyDown(with: key("-", keyCode: 27, modifiers: [.command]))
            assert(near(sv.magnification, 1.0), "Cmd+- zooms out")
            panel.keyDown(with: key("+", keyCode: 24, modifiers: [.command, .shift]))
            assert(near(sv.magnification, 1.25), "Cmd++ zooms in")
            panel.keyDown(with: key("_", keyCode: 27, modifiers: [.command, .shift]))
            assert(near(sv.magnification, 1.0), "Cmd+_ zooms out")
            assert(panel.canvasView.zoomScale == sv.magnification, "The canvas follows the zoom")

            let rect = RectangleLayer(rect: CGRect(x: 20, y: 20, width: 60, height: 40))
            panel.document.addLayer(rect)
            panel.keyDown(with: key("d", keyCode: 2, modifiers: [.command]))
            assert(panel.document.layers.count == 2, "Cmd+D reaches the canvas and duplicates the selection")

            let selected = panel.document.getSelectedLayers()
            assert(selected.count == 1, "The duplicate is selected")
            let before = selected[0].getBoundingBox()
            panel.keyDown(with: key("\u{F703}", keyCode: 124))
            assert(near(selected[0].getBoundingBox().minX, before.minX + 1), "Right arrow nudges the selection 1px")
            panel.keyDown(with: key("\u{F703}", keyCode: 124, modifiers: [.shift]))
            assert(near(selected[0].getBoundingBox().minX, before.minX + 11), "Shift+Right nudges 10px more")

            panel.keyDown(with: key("s", keyCode: 1, modifiers: [.command]))
            assert(FileManager.default.fileExists(atPath: untitledDir.appendingPathComponent("Annotation-2.png").path), "Cmd+S saves the untitled image")
            assert(toastText(panel) == "Image Saved", "A save shows the saved toast")
            assert(!panel.hasUnsavedWork, "Saved work is no longer unsaved")

            panel.document.activeTool = .arrow
            panel.keyDown(with: key("\u{1B}", keyCode: 53))
            assert(panel.document.activeTool == .select, "Escape resets the tool")
            assert(panel.document.selectedLayerIDs.isEmpty, "Escape deselects")

            // A key reaching the window while another responder has focus goes to the canvas
            panel.makeFirstResponder(nil)
            panel.keyDown(with: key("r", keyCode: 15))
            assert(panel.document.activeTool == .rectangle, "A tool key reaching the window is forwarded to the canvas")
            panel.keyDown(with: key("\r", keyCode: 36))
            assert(panel.document.activeTool == .rectangle, "Return without a crop changes nothing")
            panel.close()
            try? FileManager.default.removeItem(at: untitledDir.appendingPathComponent("Annotation-2.png"))
        }

        // MARK: EditorPanel save naming

        testRunner("Window - Numbered Save Names From Source Files And Window Titles") {
            assert(EditorPanel.strippingNumberSuffix("arero-2") == "arero", "A number suffix is stripped")
            assert(EditorPanel.strippingNumberSuffix("my-shot-12") == "my-shot", "Only the last number suffix is stripped")
            assert(EditorPanel.strippingNumberSuffix("arero") == "arero", "Names without a suffix stay")
            assert(EditorPanel.strippingNumberSuffix("shot-v2") == "shot-v2", "A suffix with letters stays")

            assert(EditorPanel.savedExtension("JPG") == "JPG", "Writable extensions keep their case")
            assert(EditorPanel.savedExtension("heic") == "png", "Unwritable formats become PNG")
            assert(EditorPanel.savedExtension("") == "png", "No extension becomes PNG")

            assert(EditorPanel.isAppTitle("Impact") && EditorPanel.isAppTitle("Shots Editor") && EditorPanel.isAppTitle("Impact v1.2 (Build 3)"), "App titles")
            assert(!EditorPanel.isAppTitle("shot.png"), "An image name is not an app title")

            let dir = URL(fileURLWithPath: "/tmp/somewhere")
            let source = EditorPanel.saveNameParts(source: URL(fileURLWithPath: "/tmp/src/arero-3.jpg"))
            assert(source.directory.path == "/tmp/src" && source.baseName == "arero" && source.ext == "jpg", "Source parts: \(source)")
            let webp = EditorPanel.saveNameParts(source: URL(fileURLWithPath: "/tmp/src/pic.webp"))
            assert(webp.baseName == "pic" && webp.ext == "png", "A webp source saves as PNG")

            let app = EditorPanel.saveNameParts(title: "Impact v0.11 (Build 7)", directory: dir)
            assert(app.directory == dir && app.baseName == "Annotation" && app.ext == "png", "App title parts: \(app)")
            let named = EditorPanel.saveNameParts(title: "capture-4.TIFF", directory: dir)
            assert(named.baseName == "capture" && named.ext == "tiff", "Titled parts: \(named)")
            let plain = EditorPanel.saveNameParts(title: "notes.heic", directory: dir)
            assert(plain.baseName == "notes" && plain.ext == "png", "Unwritable title extension: \(plain)")

            assert(EditorPanel.untitledSaveDirectory == untitledDir, "The test override is the untitled folder")

            let folder = tempRoot.appendingPathComponent("numbered")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            assert(EditorPanel.firstFreeNumberedURL(in: folder, baseName: "a", ext: "png").lastPathComponent == "a-2.png", "Starts at 2")
            try Data().write(to: folder.appendingPathComponent("a-2.png"))
            try Data().write(to: folder.appendingPathComponent("a-3.png"))
            assert(EditorPanel.firstFreeNumberedURL(in: folder, baseName: "a", ext: "png").lastPathComponent == "a-4.png", "Skips taken numbers")

            let panel = makePanel(title: "a-2.png", sourceFileURL: folder.appendingPathComponent("a.png"))
            assert(panel.nextAvailableFileURL() == folder.appendingPathComponent("a-4.png"), "A source file saves next to itself")
            let untitled = makePanel()
            assert(untitled.nextAvailableFileURL() == untitledDir.appendingPathComponent("Annotation-2.png"), "The version title is not a file name")
            untitled.title = "photo.jpg"
            assert(untitled.nextAvailableFileURL() == untitledDir.appendingPathComponent("photo-2.jpg"), "Untitled images are named after the title")
            panel.close()
            untitled.close()
        }

        testRunner("Window - Bitmap Formats And Fallback File Names") {
            assert(EditorPanel.bitmapFileType(forExtension: "jpg") == .jpeg, "jpg")
            assert(EditorPanel.bitmapFileType(forExtension: "jpeg") == .jpeg, "jpeg")
            assert(EditorPanel.bitmapFileType(forExtension: "tif") == .tiff, "tif")
            assert(EditorPanel.bitmapFileType(forExtension: "gif") == .gif, "gif")
            assert(EditorPanel.bitmapFileType(forExtension: "bmp") == .bmp, "bmp")
            assert(EditorPanel.bitmapFileType(forExtension: "png") == .png, "png")
            assert(EditorPanel.bitmapFileType(forExtension: "heic") == .png, "Anything else is PNG")

            let folder = tempRoot.appendingPathComponent("fallback-names")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = URL(fileURLWithPath: "/nowhere/shot-2.png")
            assert(EditorPanel.firstFreeFallbackURL(in: folder, for: target) == folder.appendingPathComponent("shot-2.png"), "Keeps the name when free")
            try Data().write(to: folder.appendingPathComponent("shot-2.png"))
            try Data().write(to: folder.appendingPathComponent("shot-2-2.png"))
            assert(EditorPanel.firstFreeFallbackURL(in: folder, for: target) == folder.appendingPathComponent("shot-2-3.png"), "Numbers a taken name")
        }

        testRunner("Window - A Failed Save Falls Back To The Fallback Folder, Or Reports The Failure") {
            let missing = tempRoot.appendingPathComponent("missing-folder")
            let fallback = tempRoot.appendingPathComponent("pictures")
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            EditorPanel.saveFailureFallbackDirectory = { fallback }

            let panel = makePanel(sourceFileURL: missing.appendingPathComponent("shot.png"))
            panel.document.addLayer(RectangleLayer(rect: CGRect(x: 10, y: 10, width: 30, height: 30)))
            assert(panel.hasUnsavedWork, "An annotation is unsaved work")
            let saved = panel.saveToNextNumberedFile()
            assert(saved == fallback.appendingPathComponent("shot-2.png"), "The save lands in the fallback folder: \(String(describing: saved))")
            assert(panel.lastSaveUsedFallbackFolder, "The fallback is reported")
            assert(!panel.hasUnsavedWork, "The work is saved")

            panel.saveRequested()
            assert(toastText(panel) == "Saved to Pictures: shot-2-2.png", "Save tells where the file went: \(String(describing: toastText(panel)))")

            // The fallback folder cannot be written either
            EditorPanel.saveFailureFallbackDirectory = { tempRoot.appendingPathComponent("also-missing") }
            assert(panel.saveToNextNumberedFile() == nil, "Both writes failing returns nil")
            assert(!panel.lastSaveUsedFallbackFolder, "No fallback was used")

            // The fallback folder is the folder that failed
            EditorPanel.saveFailureFallbackDirectory = { missing }
            assert(panel.saveToNextNumberedFile() == nil, "No fallback into the same folder")

            EditorPanel.saveFailureFallbackDirectory = { nil }
            panel.saveRequested()
            assert(toastText(panel) == "Could Not Save Image", "A failed save says so")
            panel.close()
            EditorPanel.saveFailureFallbackDirectory = savedFailureDirectory
        }

        testRunner("Window - Build Number Comes From The Bundle, Then BUILD_NUMBER Files") {
            let folder = tempRoot.appendingPathComponent("build")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let blank = folder.appendingPathComponent("blank")
            let filled = folder.appendingPathComponent("filled")
            try "  \n".write(to: blank, atomically: true, encoding: .utf8)
            try " 787\n".write(to: filled, atomically: true, encoding: .utf8)
            let missing = folder.appendingPathComponent("missing")

            assert(EditorPanel.trimmedFileContents(at: filled) == "787", "Contents are trimmed")
            assert(EditorPanel.trimmedFileContents(at: blank) == nil, "Blank files count as missing")
            assert(EditorPanel.trimmedFileContents(at: missing) == nil, "Unreadable files are nil")

            assert(EditorPanel.resolveBuildNumber(bundleVersion: "42", buildNumberFiles: [filled]) == "42", "The bundle wins")
            assert(EditorPanel.resolveBuildNumber(bundleVersion: "", buildNumberFiles: [nil, missing, blank, filled]) == "787", "First non-empty file")
            assert(EditorPanel.resolveBuildNumber(bundleVersion: nil, buildNumberFiles: [blank]) == "1", "Defaults to 1")
            assert(EditorPanel.defaultVersionTitle.hasPrefix("Impact v"), "The title names the app")
        }

        // MARK: EditorPanel geometry and zoom

        testRunner("Window - Window Placement And Fit Magnification Math") {
            let frame = EditorPanel.firstVisibleFrame(of: [nil, nil])
            assert(frame == NSRect(x: 0, y: 0, width: 1440, height: 900), "No screen: the 1440x900 stand-in")
            if let main = NSScreen.main {
                assert(EditorPanel.firstVisibleFrame(of: [nil, main]) == main.visibleFrame, "The first screen given is used")
            }

            let visible = NSRect(x: 0, y: 0, width: 1000, height: 800)
            let centered = EditorPanel.frame(of: CGSize(width: 200, height: 100), centeredAt: NSPoint(x: 500, y: 400), within: visible)
            assert(centered == NSRect(x: 400, y: 350, width: 200, height: 100), "Centered on the point: \(centered)")
            let clampedLow = EditorPanel.frame(of: CGSize(width: 200, height: 100), centeredAt: NSPoint(x: 0, y: 0), within: visible)
            assert(clampedLow.origin == .zero, "Kept inside at the bottom-left: \(clampedLow)")
            let clampedHigh = EditorPanel.frame(of: CGSize(width: 200, height: 100), centeredAt: NSPoint(x: 1000, y: 800), within: visible)
            assert(clampedHigh.maxX == 1000 && clampedHigh.maxY == 800, "Kept inside at the top-right: \(clampedHigh)")

            assert(EditorPanel.hasArea(CGSize(width: 1, height: 1)), "Positive size has area")
            assert(!EditorPanel.hasArea(CGSize(width: 0, height: 5)) && !EditorPanel.hasArea(CGSize(width: 5, height: 0)), "Zero sides have none")

            assert(EditorPanel.fitMagnification(image: CGSize(width: 100, height: 100), viewport: .zero, minMagnification: 0.05) == nil, "Empty viewport")
            assert(EditorPanel.fitMagnification(image: .zero, viewport: CGSize(width: 500, height: 500), minMagnification: 0.05) == nil, "Empty image")
            assert(EditorPanel.fitMagnification(image: CGSize(width: 468, height: 100), viewport: CGSize(width: 500, height: 500), minMagnification: 0.05) == 1.0, "Exactly fitting is 100%")
            let fit = EditorPanel.fitMagnification(image: CGSize(width: 936, height: 100), viewport: CGSize(width: 500, height: 500), minMagnification: 0.05)
            assert(fit != nil && near(fit!, 0.5), "Twice too wide fits at 50%")
            assert(EditorPanel.fitMagnification(image: CGSize(width: 100_000, height: 100), viewport: CGSize(width: 500, height: 500), minMagnification: 0.05) == 0.05, "Never below the minimum")
            assert(EditorPanel.fitMagnification(image: CGSize(width: 100, height: 100), viewport: CGSize(width: 20, height: 20), minMagnification: 0.05) == 0.5, "Tiny viewports keep 50pt of room")
        }

        testRunner("Window - Fit Window To Canvas And Scale To Fit") {
            let empty = EditorPanel()
            empty.shouldCopyOnClose = false
            let emptyFrame = empty.frame
            empty.fitWindowToCanvas()
            empty.scaleToFit()
            assert(empty.frame == emptyFrame, "Without an image the window keeps its size")

            let panel = makePanel(width: 3000, height: 2000)
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 2) }
            panel.setFrame(NSRect(x: 0, y: 0, width: 300, height: 250), display: false)
            panel.fitWindowToCanvas()
            let visible = EditorPanel.firstVisibleFrame(of: [panel.screen, NSScreen.main, NSScreen.screens.first])
            let expected = EditorPanel.fittedWindowSize(canvas: panel.document.activeCanvasBounds.size, visibleFrame: visible)
            assert(abs(panel.frame.width - expected.width) <= 1 && abs(panel.frame.height - expected.height) <= 1, "The window grows to the fitted size: \(panel.frame.size) vs \(expected)")
            assert(sv.magnification < 1.0, "A large image is scaled down to fit")
            assert(panel.canvasView.zoomScale == sv.magnification, "The canvas follows")
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue == "\(Int(round(sv.magnification * 100)))%", "The zoom label follows")
            let sizeAfterFit = panel.frame
            panel.fitWindowToCanvas()
            assert(panel.frame == sizeAfterFit, "Fitting again keeps the frame")
            panel.close()
            empty.close()
        }

        testRunner("Window - Live Magnify End And Canvas Bounds Changes Update The Zoom Label") {
            let panel = makePanel()
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 3) }
            sv.magnification = 2.0
            NotificationCenter.default.post(name: NSScrollView.didEndLiveMagnifyNotification, object: sv)
            assert(near(panel.canvasView.zoomScale, 2.0), "A pinch's end hands its magnification to the canvas")
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue == "200%", "The label shows the pinch zoom")

            sv.magnification = 1.5
            panel.document.onBoundsChanged?(panel.document.activeCanvasBounds)
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue == "150%", "A bounds change refreshes the label")

            panel.loadImage(image: makeImage(width: 200, height: 150), title: "next.png")
            sv.magnification = 3.0
            panel.document.onBoundsChanged?(panel.document.activeCanvasBounds)
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue == "300%", "The loaded document reports bounds changes too")
            panel.close()
        }

        testRunner("Window - Pin And Copy Toolbar Actions Drive The Panel") {
            let panel = makePanel()
            panel.toolbarView.togglePinned()
            assert(panel.level == .floating, "Pinning floats the window")
            panel.toolbarView.togglePinned()
            assert(panel.level == .normal, "Unpinning restores the normal level")

            let empty = EditorPanel()
            empty.shouldCopyOnClose = false
            empty.toolbarView.performCopyAction()
            assert(toastText(empty) == nil, "Nothing to copy without an image")
            empty.close()

            panel.toolbarView.performCopyAction()
            assert(toastText(panel) == "Copied to Clipboard", "Copy shows the copied toast")
            panel.close()
        }

        testRunner("Window - Scroll Wheel Zoom Factors") {
            assert(EditorPanel.preciseWheelZoomFactor(scrollingDeltaX: 0, scrollingDeltaY: 0) == nil, "No scroll, no zoom")
            assert(EditorPanel.preciseWheelZoomFactor(scrollingDeltaX: 0, scrollingDeltaY: 10) == pow(1.008, 10), "Vertical precise scroll")
            assert(EditorPanel.preciseWheelZoomFactor(scrollingDeltaX: -5, scrollingDeltaY: 0) == pow(1.008, -5), "Horizontal precise scroll when vertical is 0")
            assert(EditorPanel.lineWheelZoomFactor(deltaY: 0, scrollingDeltaY: 0) == nil, "No lines, no zoom")
            assert(EditorPanel.lineWheelZoomFactor(deltaY: 2, scrollingDeltaY: 0) == pow(1.15, 2), "Lines become 15% steps")
            assert(EditorPanel.lineWheelZoomFactor(deltaY: 0, scrollingDeltaY: 0.3) == 1.15, "A fractional scroll is one step in")
            assert(EditorPanel.lineWheelZoomFactor(deltaY: 0, scrollingDeltaY: -0.3) == pow(1.15, -1), "A fractional scroll is one step out")

            let panel = makePanel()
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 4) }
            sv.magnification = 1.0
            let none = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0)!)!
            panel.handleZoomWheel(with: none)
            assert(sv.magnification == 1.0, "A zero scroll leaves the zoom")

            let up = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
            up.flags = .maskCommand
            panel.scrollWheel(with: NSEvent(cgEvent: up)!)
            assert(sv.magnification > 1.0, "Cmd + wheel on the window zooms in")
            assert(panel.canvasView.zoomScale == sv.magnification, "The canvas follows")

            sv.magnification = sv.maxMagnification
            panel.handleZoomWheel(with: NSEvent(cgEvent: up)!)
            assert(sv.magnification == sv.maxMagnification, "At the maximum, zooming in changes nothing")
            panel.close()
        }

        // MARK: Drag and drop

        testRunner("Window - Dropped Image URLs Are Read From The Pasteboard") {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            assert(WelcomeDropView.imageURL(on: pasteboard) == nil, "An empty pasteboard has no image")

            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/photo.PNG") as NSURL])
            assert(WelcomeDropView.imageURL(on: pasteboard)?.lastPathComponent == "photo.PNG", "Image files are accepted in any case")

            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/doc.pdf") as NSURL, URL(fileURLWithPath: "/tmp/b.png") as NSURL])
            assert(WelcomeDropView.imageURL(on: pasteboard) == nil, "Only the first file counts, and a PDF is not an image")
        }

        // MARK: WelcomePanel

        testRunner("Window - Welcome Panel Keys Close Or Open") {
            assert(WelcomePanel.keyCommand(keyCode: 53, modifiers: [], characters: "\u{1B}") == .close, "Escape closes")
            assert(WelcomePanel.keyCommand(keyCode: 13, modifiers: [.command], characters: "w") == .close, "Cmd+W closes")
            assert(WelcomePanel.keyCommand(keyCode: 31, modifiers: [.command], characters: "O") == .open, "Cmd+O opens")
            assert(WelcomePanel.keyCommand(keyCode: 31, modifiers: [], characters: "o") == nil, "O alone does nothing")
            assert(WelcomePanel.keyCommand(keyCode: 12, modifiers: [.command], characters: "q") == nil, "Cmd+Q is not the panel's")
            assert(WelcomePanel.keyCommand(keyCode: 0, modifiers: [.command], characters: nil) == nil, "No characters")

            let panel = WelcomePanel()
            var closes = 0
            var opens = 0
            panel.onClose = { closes += 1 }
            panel.openImageDialog = { opens += 1 }
            panel.keyDown(with: key("o", keyCode: 31, modifiers: [.command]))
            assert(opens == 1 && closes == 0, "Cmd+O opens the dialog")
            panel.keyDown(with: key("\u{1B}", keyCode: 53))
            assert(closes == 1, "Escape closes")
            panel.keyDown(with: key("w", keyCode: 13, modifiers: [.command]))
            assert(closes == 2, "Cmd+W closes")
            panel.keyDown(with: key("w", keyCode: 13, modifiers: [.control]))
            assert(closes == 2 && opens == 1, "Other keys go to the responder chain")
        }

        testRunner("Window - Welcome Drop Zone Draws Drag, Hover And Idle States") {
            let view = WelcomeDropView(frame: NSRect(x: 0, y: 0, width: 240, height: 180))
            @MainActor func render() {
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
            }
            render()
            assert(view.iconImageView.contentTintColor == ImpactTheme.welcomeIcon, "Idle icon tint")
            assert(view.dropZoneStyle.lineWidth == 1.5, "Idle dashes are thin")

            view.isHovered = true
            render()
            assert(view.iconImageView.contentTintColor == ImpactTheme.welcomeIconHover, "Hover icon tint")
            assert(view.dropZoneStyle.stroke == ImpactTheme.dropZoneStrokeHover, "Hover stroke")

            view.isDragTarget = true
            render()
            assert(view.dropZoneStyle.lineWidth == 2.0, "A drag target draws thicker dashes")
            assert(view.iconImageView.contentTintColor == view.dropZoneStyle.stroke, "The icon takes the drag blue")
        }

        // MARK: Color picker readout

        testRunner("Window - Pixel Sample Reads Center Hex, Edges And Transparency") {
            let red = makeImage(width: 3, height: 3)
            let inside = PixelSample.sample(red, x: 1, y: 1, columns: 5, rows: 5)
            assert(inside?.hex == "#FF0000", "Center of a red image: \(String(describing: inside?.hex))")
            assert(inside?.patch.width == 5 && inside?.patch.height == 5, "The patch has the requested size")
            assert(PixelSample.sample(red, x: 0, y: 2, columns: 5, rows: 5)?.hex == "#FF0000", "A corner pixel still samples")

            let outside = PixelSample.sample(red, x: -10, y: -10, columns: 5, rows: 5)
            assert(outside != nil && outside?.hex == nil, "Far outside: a transparent patch and no hex")
            assert(PixelSample.sample(red, x: 3, y: 1, columns: 1, rows: 1)?.hex == nil, "Just past the right edge has no hex")
            assert(PixelSample.sample(red, x: 1, y: 1, columns: 0, rows: 5) == nil, "An empty patch is nil")
            assert(PixelSample.makePatchContext(columns: 3, rows: 0) == nil, "No rows, no context")

            let clear = makeImage(width: 3, height: 3, color: nil)
            assert(PixelSample.sample(clear, x: 1, y: 1, columns: 3, rows: 3)?.hex == nil, "Transparent pixels have no hex")
            let halfRed = makeImage(width: 3, height: 3, color: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 0.5))
            assert(PixelSample.sample(halfRed, x: 1, y: 1, columns: 3, rows: 3)?.hex == "#FF0000", "Half-transparent pixels are unpremultiplied")

            assert(PixelSample.contains(red, x: 0, y: 0) && PixelSample.contains(red, x: 2, y: 2), "Corners are inside")
            assert(!PixelSample.contains(red, x: -1, y: 0) && !PixelSample.contains(red, x: 0, y: -1), "Negative is outside")
            assert(!PixelSample.contains(red, x: 3, y: 0) && !PixelSample.contains(red, x: 0, y: 3), "Past the size is outside")
        }

        testRunner("Window - Color Readout Shows The Hex And Highlights Only With A Color") {
            let readout = ColorPickerReadoutView(frame: NSRect(x: 0, y: 0, width: 120, height: 30))
            readout.mouseEntered(with: enterEvent())
            assert(!readout.showsHoverHighlight, "No color yet: no hover highlight")
            assert(readout.hexLabel.stringValue == "—", "No color yet: a dash")
            assert(readout.hintLabel.alphaValue < 1.0, "The hint is dimmed without a color")

            readout.showSample(of: makeImage(width: 4, height: 4), x: 1, y: 1)
            assert(readout.hex == "#FF0000", "The readout keeps the sampled hex")
            assert(readout.hexLabel.stringValue == "#FF0000", "The label shows it")
            assert(readout.showsHoverHighlight, "Hovered with a color: highlighted")
            assert(readout.layer?.backgroundColor != NSColor.clear.cgColor, "The highlight is drawn")

            readout.mouseExited(with: enterEvent())
            assert(!readout.showsHoverHighlight, "Leaving removes the highlight")
            assert(readout.hintLabel.alphaValue == 1.0, "The hint is full strength with a color")
        }

        // MARK: Tooltip

        testRunner("Window - Tooltip Shows Only For The View Still Targeted") {
            let tooltip = EditorTooltipWindow()
            let target = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            let other = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))

            tooltip.showIfStillTargeted(text: "Tip", view: nil)
            assert(!tooltip.isVisible, "A view that went away shows nothing")

            tooltip.schedule(text: "Tip", for: target)
            tooltip.showIfStillTargeted(text: "Tip", view: other)
            assert(!tooltip.isVisible, "The pointer moved on: nothing is shown")
            tooltip.showIfStillTargeted(text: "Tip", view: target)
            assert(!tooltip.isVisible, "A view outside any window cannot anchor the tooltip")

            tooltip.schedule(text: "", for: target)
            tooltip.showIfStillTargeted(text: "Tip", view: target)
            assert(!tooltip.isVisible, "Empty text cancels the target")
            tooltip.hide()
        }

        // MARK: Toolbar buttons

        testRunner("Window - Toolbar Button States Pick Fill, Border And Foreground") {
            assert(ModernToolbarButton.visualState(isActive: true, isPressed: true, isHovered: true) == .active, "Active wins")
            assert(ModernToolbarButton.visualState(isActive: false, isPressed: true, isHovered: true) == .pressed, "Pressed beats hover")
            assert(ModernToolbarButton.visualState(isActive: false, isPressed: false, isHovered: true) == .hovered, "Hovered")
            assert(ModernToolbarButton.visualState(isActive: false, isPressed: false, isHovered: false) == .normal, "Normal")
            assert(ModernToolbarButton.activeFill(isHovered: true) != ModernToolbarButton.activeFill(isHovered: false), "Hovering an active button brightens it")

            let button = ModernToolbarButton(systemName: "circle", tooltip: "Tool")
            assert(button.layer?.borderWidth == 0.0, "Normal: no border")
            assert(button.titleLabel.textColor == ImpactTheme.toolbarForeground, "Normal: soft foreground")
            button.isHovered = true
            assert(button.layer?.borderWidth == 0.5, "Hovered: hairline border")
            assert(button.titleLabel.textColor == ImpactTheme.toolbarForegroundStrong, "Hovered: strong foreground")
            button.isPressed = true
            assert(button.layer?.borderWidth == 0.0, "Pressed: no border")
            button.isActive = true
            assert(button.layer?.borderWidth == 0.5, "Active: hairline border")
            assert(button.titleLabel.textColor == .white, "Active: white foreground")

            let segment = ModernToolbarButton(systemName: "circle", text: nil, tooltip: "Seg", isSegment: true)
            segment.isActive = true
            assert(segment.layer?.borderWidth == 0.0 && segment.layer?.borderColor == NSColor.clear.cgColor, "Segments never draw a border")
            segment.isActive = false
            segment.isHovered = true
            assert(segment.layer?.borderWidth == 0.0, "Hovered segments have no border either")
        }

        testRunner("Window - Color Swatch Rings For Active, Hovered And Idle Swatches") {
            let red = ModernColorButton(hex: "#ff3b30", name: "Red")
            let white = ModernColorButton(hex: "#FFFFFF", name: "White")
            let blue = ModernColorButton(hex: "#007AFF", name: "Blue")
            assert(red.activeRingColor() == NSColor(srgbRed: 1.0, green: 0.60, blue: 0.58, alpha: 0.95).cgColor, "Red gets a lighter red ring")
            assert(white.activeRingColor() != blue.activeRingColor(), "White gets its own ring")
            assert(blue.activeRingColor() == NSColor(hex: "#007AFF").withAlphaComponent(0.85).cgColor, "Other swatches ring in their color")
            for button in [red, white, blue] {
                button.isActive = true
                button.isActive = false
                button.isHovered = true
                button.isHovered = false
            }
            assert(!red.isActive && !red.isHovered, "States reset")
        }

        // MARK: Toolbar

        testRunner("Window - Tool Definitions Parse Titles And Shortcuts From Tooltips") {
            let full = EditorToolbarView.ToolDefinition(type: .arrow, iconName: "arrow.up.right", customImage: nil, tooltip: "Arrow [A]")
            assert(full.title == "Arrow" && full.shortcut == "a" && full.shortcutModifiers.isEmpty, "Title and shortcut from the tooltip")
            let plain = EditorToolbarView.ToolDefinition(type: .line, iconName: nil, customImage: nil, tooltip: "Line")
            assert(plain.title == "Line" && plain.shortcut == "", "No brackets: no shortcut")
            let bare = EditorToolbarView.ToolDefinition(type: .pen, iconName: nil, customImage: nil, tooltip: "")
            assert(bare.title == LayerType.pen.rawValue, "An empty tooltip falls back to the tool name")

            let custom = NSImage(size: NSSize(width: 4, height: 4))
            let withImage = EditorToolbarView.ToolDefinition(type: .pen, iconName: nil, customImage: custom, tooltip: "Pen [P]")
            assert(EditorToolbarView.menuImage(for: withImage) === custom, "A custom image is used without a symbol")
            assert(EditorToolbarView.menuImage(for: bare) == nil, "No symbol and no image: no menu image")
            assert(EditorToolbarView.menuImage(for: full) != nil, "Symbols render at menu size")
        }

        testRunner("Window - Toolbar Width Rungs Decide How Many Tools Show") {
            let total = 13
            assert(EditorToolbarView.visibleToolCount(forWidth: 900, totalCount: total) == total, "Wide: every tool")
            assert(EditorToolbarView.visibleToolCount(forWidth: 699, totalCount: total) == total, "699pt: every tool")
            assert(EditorToolbarView.visibleToolCount(forWidth: 698, totalCount: total) == 12, "Just below 699pt: Ruler collapses")
            assert(EditorToolbarView.visibleToolCount(forWidth: 567, totalCount: total) == 9, "567pt: nine tools")
            assert(EditorToolbarView.visibleToolCount(forWidth: 566.9, totalCount: total) == 8, "Below 567pt: eight tools")
            assert(EditorToolbarView.visibleToolCount(forWidth: 237, totalCount: total) == 1, "237pt: one tool")
            assert(EditorToolbarView.visibleToolCount(forWidth: 236, totalCount: total) == 0, "Below 237pt: none")
            let counts = EditorToolbarView.toolCountRungs.map { $0.count }
            assert(counts == Array((1...12).reversed()), "Each rung adds exactly one tool")

            let canvas = EditorCanvasView(document: EditorDocument(image: makeImage(width: 100, height: 100)))
            let toolbar = EditorToolbarView(canvasView: canvas)
            toolbar.frame = NSRect(x: 0, y: 0, width: 400, height: 44)
            toolbar.layout()
            let visible = toolbar.collapsibleToolDefinitions.filter { toolbar.toolButtons[$0.type]?.isHidden == false }.count
            assert(visible == 5, "400pt shows five collapsible tools, got \(visible)")
            assert(toolbar.overflowButton?.isHidden == false, "The overflow button appears")
            toolbar.frame = NSRect(x: 0, y: 0, width: 900, height: 44)
            toolbar.layout()
            assert(toolbar.overflowButton?.isHidden == true, "Wide: no overflow button")
        }

        testRunner("Window - Overflow Menu Lists Hidden Tools And Selects Them") {
            let doc = EditorDocument(image: makeImage(width: 100, height: 100))
            let canvas = EditorCanvasView(document: doc)
            let toolbar = EditorToolbarView(canvasView: canvas)
            toolbar.frame = NSRect(x: 0, y: 0, width: 300, height: 44)
            toolbar.layout()

            assert(toolbar.isToolVisibleOnToolbar(.select), "Select is always on the toolbar")
            assert(!toolbar.isToolVisibleOnToolbar(.dimension), "The Ruler is collapsed at 300pt")

            doc.activeTool = .dimension
            let menu = toolbar.buildOverflowMenu()
            let ruler = menu.items.first { $0.representedObject as? String == LayerType.dimension.rawValue }
            assert(ruler?.state == .on, "The active collapsed tool is checked")
            assert(menu.items.contains { $0.state == .off }, "Other tools are unchecked")
            assert(!menu.items.contains { $0.representedObject as? String == LayerType.arrow.rawValue }, "Visible tools are not repeated")

            let item = NSMenuItem(title: "Blur", action: nil, keyEquivalent: "")
            item.representedObject = LayerType.blur.rawValue
            toolbar.overflowToolSelected(item)
            assert(doc.activeTool == .blur, "Choosing a menu tool activates it")
            item.representedObject = "Nope"
            toolbar.overflowToolSelected(item)
            assert(doc.activeTool == .blur, "An unknown tool changes nothing")
            item.representedObject = nil
            toolbar.overflowToolSelected(item)
            assert(doc.activeTool == .blur, "No tool changes nothing")

            assert(toolbar.overflowHighlights(.blur), "A collapsed active tool lights the overflow button")
            assert(!toolbar.overflowHighlights(.select), "Select never does")
            assert(!toolbar.overflowHighlights(.arrow), "A visible tool does not")
            toolbar.updateSelectedToolVisuals()
            assert(toolbar.overflowButton?.isActive == true, "The overflow button is lit for Blur")
        }

        testRunner("Window - Color Picker Visibility And Swatch Color Follow Selection And Tool") {
            let doc = EditorDocument(image: makeImage(width: 200, height: 200))
            let canvas = EditorCanvasView(document: doc)
            let toolbar = EditorToolbarView(canvasView: canvas)

            doc.activeTool = .select
            assert(!toolbar.shouldShowColorPicker, "The pointer has no color")
            doc.activeTool = .blur
            assert(!toolbar.shouldShowColorPicker, "Blur has no color")
            doc.activeTool = .arrow
            assert(toolbar.shouldShowColorPicker, "Drawing tools have a color")
            doc.activeColor = "#00B894"
            assert(toolbar.currentSwatchHex() == "#00B894", "Nothing selected: the active color")

            let blur = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 40, height: 40)], filterMode: .gaussian)
            doc.addLayer(blur)
            assert(!toolbar.shouldShowColorPicker, "A blur-only selection has no color")
            assert(toolbar.currentSwatchHex() == "#00B894", "A selected blur shows the active color")

            let rect = RectangleLayer(rect: CGRect(x: 60, y: 60, width: 40, height: 40), color: "#7048E8")
            doc.addLayer(rect)
            assert(toolbar.shouldShowColorPicker, "A shape selection has a color")
            assert(toolbar.currentSwatchHex() == "#7048E8", "The selected shape's color")

            toolbar.canvasView = nil
            assert(!toolbar.shouldShowColorPicker, "No canvas: no color picker")
            assert(toolbar.currentSwatchHex() == "#FF3B30", "No canvas: the default red")
            toolbar.showColorPopout()
            assert(toolbar.colorPopover == nil, "A toolbar outside a window shows no popover")
            _ = canvas
        }

        testRunner("Window - Picking A Swatch Recolors Selection Or Spotlight As One Undo Step") {
            let doc = EditorDocument(image: makeImage(width: 200, height: 200))
            let canvas = EditorCanvasView(document: doc)
            let toolbar = EditorToolbarView(canvasView: canvas)

            // Nothing selected, a drawing tool: only the active color changes
            doc.activeTool = .arrow
            let serial0 = doc.snapshotSerial
            toolbar.applyPickedColor("#FFCC00")
            assert(doc.activeColor == "#FFCC00" && doc.snapshotSerial == serial0, "Only the active color changes")
            assert(toolbar.singleColorButton?.currentColor == "#FFCC00", "The swatch shows it")

            // Spotlight tool with a spotlight overlay: the overlay is recolored
            let spot = FilterLayer(rects: [CGRect(x: 10, y: 10, width: 50, height: 50)], filterMode: .spotlight)
            doc.addLayer(spot)
            doc.selectedLayerIDs.removeAll()
            doc.activeTool = .spotlight
            let serial1 = doc.snapshotSerial
            toolbar.applyPickedColor("#007AFF")
            assert(spot.color == "#007AFF" && doc.snapshotSerial == serial1 + 1, "The spotlight overlay is recolored in one undo step")

            // A selection is recolored; blur keeps its color
            let rect = RectangleLayer(rect: CGRect(x: 80, y: 80, width: 40, height: 40), color: "#FF3B30")
            let blur = FilterLayer(rects: [CGRect(x: 130, y: 130, width: 30, height: 30)], filterMode: .gaussian, color: "#FFFFFF")
            doc.addLayer(rect)
            doc.addLayer(blur)
            doc.selectedLayerIDs = [rect.id, blur.id]
            let serial2 = doc.snapshotSerial
            toolbar.applyPickedColor("#00B894")
            assert(rect.color == "#00B894" && blur.color == "#FFFFFF", "Shapes take the color, blur does not")
            assert(doc.snapshotSerial == serial2 + 1, "One undo step")

            // Picking the color the selection already has adds no undo step
            toolbar.applyPickedColor("#00B894")
            assert(doc.snapshotSerial == serial2 + 1, "No undo step for the same color")

            // Toolbar without a canvas: nothing to recolor
            toolbar.canvasView = nil
            toolbar.applyPickedColor("#1E272E")
            assert(toolbar.singleColorButton?.currentColor == "#1E272E", "The swatch still updates")
            _ = canvas
        }

        testRunner("Window - Color Popout Opens From A Toolbar In A Window") {
            let panel = makePanel()
            let toolbar = panel.toolbarView
            panel.document.activeColor = "#7048E8"
            toolbar.showColorPopout()
            let popout = toolbar.colorPopover?.contentViewController as? ColorPopoutViewController
            assert(popout != nil, "The popover is created")
            assert(popout?.selectedColor == "#7048E8", "It preselects the swatch color")
            popout?.onColorSelected?("#FFCC00")
            assert(panel.document.activeColor == "#FFCC00", "Choosing a swatch applies it")
            toolbar.showColorPopout()
            panel.close()
        }

        // MARK: Threshold-4 splits

        testRunner("Window - Initial Panel Frame Fits The Canvas Or Uses The Empty Size") {
            let visible = NSRect(x: 100, y: 50, width: 2000, height: 1000)
            let empty = EditorPanel.initialContentRect(canvas: nil, visibleFrame: visible)
            assert(empty == NSRect(x: 760, y: 320, width: 680, height: 460), "No image: 680x460 centered: \(empty)")
            let small = EditorPanel.initialContentRect(canvas: CGSize(width: 100, height: 100), visibleFrame: visible)
            assert(small.size == CGSize(width: 600, height: 400) && small.midX == visible.midX && small.midY == visible.midY, "Small images get 600x400 centered: \(small)")
            let large = EditorPanel.initialContentRect(canvas: CGSize(width: 5000, height: 5000), visibleFrame: visible)
            assert(large.size == CGSize(width: 1700, height: 850), "Large images are capped at 85% of the screen: \(large)")
        }

        testRunner("Window - Saved Toast Text And Key Forwarding Decisions") {
            let url = URL(fileURLWithPath: "/tmp/shot-2.png")
            assert(EditorPanel.savedToastText(savedURL: url, usedFallbackFolder: false) == "Image Saved", "Normal save")
            assert(EditorPanel.savedToastText(savedURL: url, usedFallbackFolder: true) == "Saved to Pictures: shot-2.png", "Fallback save names the file")

            let canvas = NSView()
            assert(EditorPanel.shouldForwardKey(firstResponder: nil, canvas: canvas, isForwarding: false), "Nothing focused: forward")
            assert(EditorPanel.shouldForwardKey(firstResponder: NSView(), canvas: canvas, isForwarding: false), "Another view focused: forward")
            assert(!EditorPanel.shouldForwardKey(firstResponder: canvas, canvas: canvas, isForwarding: false), "The canvas already had it")
            assert(!EditorPanel.shouldForwardKey(firstResponder: NSTextView(), canvas: canvas, isForwarding: false), "Text views keep their keys")
            assert(!EditorPanel.shouldForwardKey(firstResponder: nil, canvas: canvas, isForwarding: true), "No re-entrant forwarding")
        }

        testRunner("Window - Copy To Clipboard Setting Resolves Override, Shots, App, Default") {
            let shotsName = "impact-window-tests-shots-\(ProcessInfo.processInfo.processIdentifier)"
            let appName = "impact-window-tests-app-\(ProcessInfo.processInfo.processIdentifier)"
            guard let shots = UserDefaults(suiteName: shotsName), let app = UserDefaults(suiteName: appName) else {
                throw NSError(domain: "WindowTests", code: 5)
            }
            defer {
                shots.removePersistentDomain(forName: shotsName)
                app.removePersistentDomain(forName: appName)
            }
            assert(EditorPanel.resolveCopyToClipboard(override: nil, shotsDefaults: nil, appDefaults: app), "Nothing set: on")
            app.set(false, forKey: "copyToClipboard")
            assert(!EditorPanel.resolveCopyToClipboard(override: nil, shotsDefaults: shots, appDefaults: app), "The app's own setting")
            shots.set(true, forKey: "copyToClipboard")
            assert(EditorPanel.resolveCopyToClipboard(override: nil, shotsDefaults: shots, appDefaults: app), "Shots' setting wins over the app's")
            assert(!EditorPanel.resolveCopyToClipboard(override: false, shotsDefaults: shots, appDefaults: app), "The override wins")
            assert(EditorPanel.storedCopyToClipboard(in: nil) == nil, "No defaults: no setting")
            assert(EditorPanel.isCopyToClipboardEnabled == false, "The test override is in effect")
        }

        testRunner("Window - Untitled Save Directory Falls Back To Pictures, Then Home") {
            let a = URL(fileURLWithPath: "/tmp/a")
            let b = URL(fileURLWithPath: "/tmp/b")
            assert(EditorPanel.untitledSaveDirectory(override: a, pictures: b) == a, "The override wins")
            assert(EditorPanel.untitledSaveDirectory(override: nil, pictures: b) == b, "Then Pictures")
            assert(EditorPanel.untitledSaveDirectory(override: nil, pictures: nil).path == NSHomeDirectory(), "Then home")
        }

        testRunner("Window - Close Copies Only When Both Switches Are On") {
            let panel = makePanel()
            panel.shouldCopyOnClose = true // the setting (overridden to off in these tests) still blocks the copy
            panel.close()
            assert(panel.didFinishClosing, "The panel finished closing")
            panel.close() // AppKit closing again while the app terminates: no second copy or save
            assert(panel.didFinishClosing, "Still closed")
        }

        testRunner("Window - Clip View Bounds Changes Hand A New Magnification To The Canvas") {
            let panel = makePanel()
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 6) }
            sv.magnification = 1.0
            panel.canvasView.zoomScale = 1.0
            panel.clipBoundsDidChange()
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue != "250%", "Unchanged zoom: nothing to do")
            sv.magnification = 2.5
            panel.canvasView.zoomScale = 1.0
            panel.clipBoundsDidChange()
            assert(near(panel.canvasView.zoomScale, 2.5), "The canvas takes the clip view's magnification")
            assert(panel.toolbarView.zoomPercentButton?.titleLabel.stringValue == "250%", "The label follows")
            panel.close()
        }

        testRunner("Window - Pin, Save And Copy Buttons") {
            let panel = makePanel()
            panel.setPinned(true)
            assert(panel.level == .floating, "Pinned floats")
            panel.setPinned(false)
            assert(panel.level == .normal, "Unpinned is normal")

            var activations = 0
            panel.bringToFront = { assert($0 === panel, "The saving panel comes forward"); activations += 1 }
            panel.document.addLayer(RectangleLayer(rect: CGRect(x: 10, y: 10, width: 30, height: 30)))
            panel.toolbarView.onSaveRequested?()
            assert(activations == 1, "The Save button keeps the app active")
            assert(toastText(panel) == "Image Saved", "And saves: \(String(describing: toastText(panel)))")
            assert(!panel.hasUnsavedWork, "The work is saved")

            let empty = EditorPanel()
            empty.shouldCopyOnClose = false
            empty.copyButtonPressed()
            assert(toastText(empty) == nil, "Nothing to copy without an image")
            empty.close()
            panel.close()
            try? FileManager.default.removeItem(at: untitledDir.appendingPathComponent("Annotation-2.png"))
        }

        testRunner("Window - Picked Color Copies Its Hex To The Pasteboard") {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let panel = makePanel()
            panel.pickedColorPasteboard = { pasteboard }
            assert(panel.pickedColorHex() == nil, "No sample yet: nothing to copy")
            panel.copyPickedColor()
            assert(toastText(panel) == nil, "Nothing copied: no toast")

            panel.toolbarView.colorReadoutView?.showSample(of: makeImage(width: 4, height: 4), x: 1, y: 1)
            assert(panel.pickedColorHex() == "#FF0000", "The sampled hex")
            panel.toolbarView.onPickedColorCopyRequested?()
            assert(pasteboard.string(forType: .string) == "#FF0000", "The hex is on the pasteboard")
            assert(toastText(panel) == "Copied #FF0000", "The toast names it")

            let empty = EditorPanel()
            empty.shouldCopyOnClose = false
            empty.toolbarView.colorReadoutView?.showSample(of: makeImage(width: 4, height: 4), x: 1, y: 1)
            assert(empty.pickedColorHex() == nil, "No image: nothing to copy")
            empty.close()
            panel.close()
        }

        testRunner("Window - Zoom Anchor Follows The Pointer Inside The Clip View") {
            let bounds = NSRect(x: 0, y: 0, width: 100, height: 80)
            assert(EditorPanel.zoomAnchor(clipBounds: bounds, clipPoint: NSPoint(x: 10, y: 20)) == NSPoint(x: 10, y: 20), "Inside: the pointer")
            assert(EditorPanel.zoomAnchor(clipBounds: bounds, clipPoint: NSPoint(x: 500, y: 20)) == NSPoint(x: 50, y: 40), "Outside: the center")
            assert(EditorPanel.lineWheelSteps(deltaY: -3, scrollingDeltaY: 9) == -3, "Whole lines win")
            assert(EditorPanel.lineWheelSteps(deltaY: 0, scrollingDeltaY: 0) == nil, "No scroll")

            let panel = makePanel()
            guard let sv = panel.scrollView else { throw NSError(domain: "WindowTests", code: 7) }
            sv.magnification = 1.0
            let down = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -1, wheel2: 0, wheel3: 0)!
            panel.handleZoomWheel(with: NSEvent(cgEvent: down)!)
            assert(sv.magnification < 1.0, "Wheel down zooms out")
            assert(panel.canvasView.zoomScale == sv.magnification, "The canvas follows")
            panel.close()
        }

        testRunner("Window - Drag And Drop Opens Image Files And Shows The Overlay") {
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            let drag = FakeDraggingInfo(pasteboard: pasteboard)
            var opened: [URL] = []
            let savedOpen = EditorPanel.openDroppedImage
            EditorPanel.openDroppedImage = { opened.append($0) }

            let panel = makePanel()
            let empty = EditorPanel()
            empty.shouldCopyOnClose = false
            guard let scroll = panel.scrollView else { throw NSError(domain: "WindowTests", code: 8) }

            // No image on the pasteboard
            assert(EditorPanel.dragOperation(for: drag) == [], "No file: no operation")
            assert(panel.draggingEntered(drag) == [] && panel.dropOverlayView == nil, "No file: no overlay")
            assert(scroll.draggingEntered(drag) == [] && panel.dropOverlayView == nil, "No file over the scroll view: no overlay")
            assert(scroll.draggingUpdated(drag) == [], "No file: no update operation")
            assert(!panel.performDragOperation(drag) && !scroll.performDragOperation(drag), "Nothing to drop")
            assert(opened.isEmpty, "Nothing opened")

            let image = URL(fileURLWithPath: "/tmp/dropped.png")
            pasteboard.clearContents()
            pasteboard.writeObjects([image as NSURL])
            assert(panel.draggingEntered(drag) == .copy, "An image file is copied")
            let overlay = panel.dropOverlayView
            assert(overlay != nil && overlay?.superview === panel.contentView, "The overlay is shown")
            assert(panel.draggingEntered(drag) == .copy && panel.dropOverlayView === overlay, "Entering again keeps the one overlay")
            assert(panel.draggingUpdated(drag) == .copy, "Updates keep the copy operation")
            panel.draggingExited(drag)
            assert(panel.dropOverlayView == nil && overlay?.superview == nil, "Leaving removes the overlay")

            assert(scroll.draggingEntered(drag) == .copy && panel.dropOverlayView != nil, "The scroll view shows the panel's overlay")
            assert(scroll.draggingUpdated(drag) == .copy, "Scroll view updates copy")
            scroll.draggingExited(drag)
            assert(panel.dropOverlayView == nil, "Leaving the scroll view removes it")

            assert(panel.performDragOperation(drag) && opened == [image], "Dropping on the panel opens the file")
            _ = scroll.draggingEntered(drag)
            assert(scroll.performDragOperation(drag) && opened.count == 2, "Dropping on the scroll view opens it too")
            assert(panel.dropOverlayView == nil, "A drop removes the overlay")

            empty.showDropTargetOverlay(true)
            assert(empty.dropOverlayView == nil, "No overlay without an image")

            // The welcome drop zone
            let welcome = WelcomeDropView(frame: NSRect(x: 0, y: 0, width: 200, height: 150))
            assert(welcome.draggingEntered(drag) == .copy && welcome.isDragTarget, "An image lights the drop zone")
            assert(welcome.draggingUpdated(drag) == .copy, "Updates copy")
            assert(welcome.performDragOperation(drag) && !welcome.isDragTarget && opened.count == 3, "Dropping opens the file")
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/doc.pdf") as NSURL])
            assert(welcome.draggingEntered(drag) == [] && !welcome.isDragTarget, "A PDF does not light it")
            assert(welcome.draggingUpdated(drag) == [], "A PDF is no operation")
            welcome.isDragTarget = true
            assert(!welcome.performDragOperation(drag) && !welcome.isDragTarget, "A PDF drop opens nothing and clears the highlight")
            assert(opened.count == 3, "Nothing more opened")
            panel.close()
            empty.close()
            EditorPanel.openDroppedImage = savedOpen
        }

        testRunner("Window - Centering Clip View Centers Small Documents And Forwards Magnify") {
            assert(CenteringClipView.centeredOrigin(5, length: 100, documentLength: 40) == -30, "A smaller document is centered")
            assert(CenteringClipView.centeredOrigin(5, length: 100, documentLength: 400) == 5, "A larger one keeps the origin")
            let rect = CenteringClipView.centered(NSRect(x: 3, y: 4, width: 100, height: 50), onDocumentSize: NSSize(width: 60, height: 500))
            assert(rect == NSRect(x: -20, y: 4, width: 100, height: 50), "Per axis: \(rect)")

            let clip = CenteringClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
            let proposed = NSRect(x: 7, y: 9, width: 300, height: 200)
            let plainClip = NSClipView(frame: clip.frame)
            assert(clip.constrainBoundsRect(proposed) == plainClip.constrainBoundsRect(proposed), "No document: AppKit's rect")
            clip.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            let centered = clip.constrainBoundsRect(NSRect(x: 0, y: 0, width: 300, height: 200))
            assert(centered.origin == NSPoint(x: -100, y: -50), "A small document sits in the middle: \(centered)")

            // Plain document: AppKit's default (no responder to pass it to)
            clip.magnify(with: key("m", keyCode: 46))
            // Canvas document outside a scroll view: the canvas takes it and has nothing to zoom
            let canvas = EditorCanvasView(document: EditorDocument(image: makeImage(width: 50, height: 50)))
            clip.documentView = canvas
            canvas.nextResponder = nil
            clip.magnify(with: key("m", keyCode: 46))
            assert(canvas.zoomScale == 1.0, "Nothing to zoom outside a scroll view")
        }

        testRunner("Window - Welcome Panel Uses A Key Table And The Tooltip Picks Its Delay") {
            assert(WelcomePanel.keyCommand(keyCode: 13, modifiers: [.command, .shift], characters: "W") == .close, "Cmd+Shift+W closes too")
            assert(EditorTooltipWindow.showDelay(isShowing: true) == 0.05, "Moving between buttons is quick")
            assert(EditorTooltipWindow.showDelay(isShowing: false) == 0.45, "The first tooltip waits")
        }

        testRunner("Window - Become Key Resets The Cursor Rects") {
            let panel = makePanel()
            panel.becomeKey()
            assert(panel.initialFirstResponder === panel.canvasView, "The panel is intact after becoming key")
            panel.close()
        }
    }
}

/// A drag carrying whatever is on `pasteboard`
private final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    let pasteboard: NSPasteboard
    init(pasteboard: NSPasteboard) { self.pasteboard = pasteboard }

    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
