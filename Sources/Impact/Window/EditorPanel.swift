import Foundation
import CoreGraphics
import AppKit
import UniformTypeIdentifiers

public final class EditorPanel: NSPanel {
    public private(set) var document: EditorDocument
    public let canvasView: EditorCanvasView
    public let toolbarView: EditorToolbarView
    public private(set) var scrollView: NSScrollView?
    public private(set) var welcomeDropView: WelcomeDropView?
    public private(set) var hasImage: Bool

    private var metaLabel: NSTextField?
    private var isPinned: Bool = false
    public var onClose: (() -> Void)?
    public private(set) var sourceFileURL: URL?
    /// document.editSerial when the composition was last saved (nil: never saved)
    private var savedEditSerial: Int?
    /// Set when the last save could not write next to the source and went to ~/Pictures instead
    private(set) var lastSaveUsedFallbackFolder = false
    /// Block observers registered by this panel, removed when it closes (block observers outlive their owner)
    private var notificationTokens: [NSObjectProtocol] = []

    /// Whether closing (or replacing the image, or quitting) writes a numbered file. Tests turn it off.
    public var shouldSaveOnClose: Bool = true

    /// Where untitled images (no source file) are saved; nil = ~/Pictures. Tests point it at a temp folder.
    public static var fallbackSaveDirectory: URL?

    /// Annotations or a crop not yet written to a file
    public var hasUnsavedWork: Bool {
        hasImage && document.hasContent && savedEditSerial != document.editSerial
    }

    /// Writes the numbered file if there is unsaved work (close, quit, or another image replacing this one)
    @discardableResult
    func saveUnsavedWorkIfNeeded() -> URL? {
        canvasView.endCalloutEditingIfNeeded()
        guard shouldSaveOnClose, hasUnsavedWork else { return nil }
        return saveToNextNumberedFile()
    }

    /// The Save button and Cmd+S
    public func saveRequested() {
        guard hasImage else { return }
        canvasView.endCalloutEditingIfNeeded()
        guard let savedURL = saveToNextNumberedFile() else {
            NSSound.beep()
            showSaveFailedToast()
            return
        }
        NSLog("Impact: Saved composition to %@", savedURL.path)
        showToast(Self.savedToastText(savedURL: savedURL, usedFallbackFolder: lastSaveUsedFallbackFolder))
    }

    /// "Image Saved", or where the file went when it could not be saved next to its source
    static func savedToastText(savedURL: URL, usedFallbackFolder: Bool) -> String {
        usedFallbackFolder ? "Saved to Pictures: \(savedURL.lastPathComponent)" : "Image Saved"
    }

    public init(document: EditorDocument? = nil, title: String = "Impact", sourceFileURL: URL? = nil) {
        let doc = document ?? EditorDocument.makePlaceholder()
        self.document = doc
        self.hasImage = (document != nil)
        self.sourceFileURL = sourceFileURL
        self.canvasView = EditorCanvasView(document: doc)
        self.toolbarView = EditorToolbarView(canvasView: canvasView)

        // Calculate window size based on image dimensions or default empty size
        let visibleFrame = Self.firstVisibleFrame(of: [NSScreen.main, NSScreen.screens.first])
        let contentRect = Self.initialContentRect(canvas: document?.activeCanvasBounds.size, visibleFrame: visibleFrame)

        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        // Minimum window size is compact and responsive (window width controls toolbar tools collapse)
        minSize = NSSize(width: 280.0, height: 200.0)

        // Normal window level so standard Cmd-Tab app switching and window ordering works as expected
        level = .normal
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        backgroundColor = ImpactTheme.windowBackground
        hasShadow = true
        collectionBehavior = [.managed, .participatesInCycle, .fullScreenPrimary]

        registerForDraggedTypes([.fileURL])

        setupContentView()
        setupToolbarActions()
        initialFirstResponder = canvasView
        makeFirstResponder(canvasView)

        toolbarView.layoutSubtreeIfNeeded()
        toolbarView.updateResponsiveOverflow()

        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            self?.updateToolbarForWidthChange()
        })
    }

    override public func setFrame(_ frameRect: NSRect, display displayFlag: Bool) {
        super.setFrame(frameRect, display: displayFlag)
        updateToolbarForWidthChange()
    }

    override public func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate animateFlag: Bool) {
        super.setFrame(frameRect, display: displayFlag, animate: animateFlag)
        updateToolbarForWidthChange()
    }

    /// Width the toolbar overflow was last computed for: a resize reaches the window through several
    /// hooks (each animation step, the resize notification), and only a new width needs the work
    private var toolbarLayoutWidth: CGFloat = -1

    private func updateToolbarForWidthChange() {
        guard frame.width != toolbarLayoutWidth else { return }
        toolbarLayoutWidth = frame.width
        toolbarView.layoutSubtreeIfNeeded()
        toolbarView.updateResponsiveOverflow()
    }

    override public var canBecomeKey: Bool { true }
    override public var canBecomeMain: Bool { true }

    /// The first window frame: fitted to the canvas (680×460 without an image), centered in `visibleFrame`
    static func initialContentRect(canvas: CGSize?, visibleFrame: NSRect) -> NSRect {
        let size = canvas.map { fittedWindowSize(canvas: $0, visibleFrame: visibleFrame) } ?? CGSize(width: 680.0, height: 460.0)
        return NSRect(x: visibleFrame.midX - size.width / 2.0, y: visibleFrame.midY - size.height / 2.0,
                      width: size.width, height: size.height)
    }

    override public func becomeKey() {
        super.becomeKey()
        refreshCursor()
    }

    /// The arrow cursor, and cursor rects rebuilt for the content and the canvas
    private func refreshCursor() {
        NSCursor.arrow.set()
        _ = contentView.map { invalidateCursorRects(for: $0) }
        invalidateCursorRects(for: canvasView)
    }

    override public func cancelOperation(_ sender: Any?) {
        canvasView.handleEscapeKey()
    }

    override public func keyDown(with event: NSEvent) {
        if !handlePanelKey(event) {
            super.keyDown(with: event)
        }
    }

    /// The panel's own key handlers, tried in order until one takes the key
    private static let panelKeyHandlers: [(EditorPanel) -> (NSEvent) -> Bool] = [
        EditorPanel.handleEditingKey, EditorPanel.handleCommandShortcut,
        EditorPanel.nudgeIfArrowKey, EditorPanel.forwardKeyToCanvasIfNeeded
    ]

    /// False when none of the panel's key handlers took the key
    private func handlePanelKey(_ event: NSEvent) -> Bool {
        Self.panelKeyHandlers.contains { $0(self)(event) }
    }

    /// Opens the image file dialog (Cmd+O). Tests replace it: the real dialog runs modally.
    var openImageDialog: () -> Void = { ImpactAppCoordinator.shared.openImageFileDialog() }

    static func isReturnKey(_ keyCode: UInt16) -> Bool {
        keyCode == 36 || keyCode == 76 // Return / keypad Enter
    }

    static func isArrowKey(_ keyCode: UInt16) -> Bool {
        (123...126).contains(keyCode)
    }

    /// Escape, and Return / Enter while a crop selection is waiting to be committed
    private func handleEditingKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { // Escape
            canvasView.handleEscapeKey()
            return true
        }
        return Self.isReturnKey(event.keyCode) && canvasView.commitCropSelection()
    }

    /// Cmd shortcuts by the characters typed (ignoring modifiers)
    private static let commandKeyActions: [String: (EditorPanel, NSEvent) -> Void] = {
        let open: (EditorPanel, NSEvent) -> Void = { panel, _ in panel.openImageDialog() }
        let save: (EditorPanel, NSEvent) -> Void = { panel, _ in panel.saveRequested() }
        let zoomIn: (EditorPanel, NSEvent) -> Void = { panel, _ in panel.zoomIn() }
        let zoomOut: (EditorPanel, NSEvent) -> Void = { panel, _ in panel.zoomOut() }
        // Copy / cut / paste / duplicate reach the canvas even when it is not first responder
        let toCanvas: (EditorPanel, NSEvent) -> Void = { panel, event in panel.canvasView.keyDown(with: event) }
        return [
            "o": open, "O": open,
            "1": { panel, _ in panel.scaleToFit() },
            "0": { panel, _ in panel.resetZoom() },
            "=": zoomIn, "+": zoomIn,
            "-": zoomOut, "_": zoomOut,
            "c": toCanvas, "x": toCanvas, "v": toCanvas, "d": toCanvas,
            "s": save, "S": save
        ]
    }()

    static func commandKeyAction(modifiers: NSEvent.ModifierFlags, characters: String?) -> ((EditorPanel, NSEvent) -> Void)? {
        guard modifiers.contains(.command), let key = characters else { return nil }
        return commandKeyActions[key]
    }

    private func handleCommandShortcut(_ event: NSEvent) -> Bool {
        guard let action = Self.commandKeyAction(modifiers: event.modifierFlags, characters: event.charactersIgnoringModifiers) else {
            return false
        }
        action(self, event)
        return true
    }

    private func nudgeIfArrowKey(_ event: NSEvent) -> Bool {
        Self.isArrowKey(event.keyCode)
            && canvasView.nudgeSelectedLayers(keyCode: event.keyCode, isShift: event.modifierFlags.contains(.shift), isRepeat: event.isARepeat)
    }

    /// Keys that reach the window without passing the canvas (it isn't first responder, e.g. after
    /// clicking the toolbar) go to the canvas: tools, undo, delete. Ones the canvas passed up stop here.
    private func forwardKeyToCanvasIfNeeded(_ event: NSEvent) -> Bool {
        guard Self.shouldForwardKey(firstResponder: firstResponder, canvas: canvasView, isForwarding: isForwardingKeyToCanvas) else { return false }
        isForwardingKeyToCanvas = true
        canvasView.keyDown(with: event)
        isForwardingKeyToCanvas = false
        return true
    }

    private var isForwardingKeyToCanvas = false

    /// A key reaching the window goes to the canvas unless the canvas (or a text field) already had it
    static func shouldForwardKey(firstResponder: NSResponder?, canvas: NSView, isForwarding: Bool) -> Bool {
        !isForwarding && firstResponder !== canvas && !(firstResponder is NSText)
    }

    public static var copyToClipboardOverride: Bool? = nil

    /// Shots' preferences (it owns the copy-to-clipboard setting)
    private static let shotsDefaults = UserDefaults(suiteName: "com.unamatasanatarai.Shots")
    private static let numberedSuffixRegex = try? NSRegularExpression(pattern: #"^(.*?)-(\d+)$"#)

    public static var isCopyToClipboardEnabled: Bool {
        get {
            resolveCopyToClipboard(override: copyToClipboardOverride, shotsDefaults: shotsDefaults, appDefaults: .standard)
        }
        set {
            copyToClipboardOverride = newValue
        }
    }

    /// The override, else Shots' setting, else this app's own, else on
    static func resolveCopyToClipboard(override: Bool?, shotsDefaults: UserDefaults?, appDefaults: UserDefaults) -> Bool {
        override ?? storedCopyToClipboard(in: shotsDefaults) ?? storedCopyToClipboard(in: appDefaults) ?? true
    }

    static func storedCopyToClipboard(in defaults: UserDefaults?) -> Bool? {
        defaults?.object(forKey: "copyToClipboard") as? Bool
    }

    public var shouldCopyOnClose: Bool = true

    /// Set once close() has copied and saved: AppKit closes every window again while the app terminates
    /// (after applicationWillTerminate), and a second copy would replace the resolved clipboard image
    private(set) var didFinishClosing = false

    override public func close() {
        guard !didFinishClosing else {
            super.close()
            return
        }
        didFinishClosing = true
        notificationTokens.forEach { NotificationCenter.default.removeObserver($0) }
        notificationTokens.removeAll()
        // Commit any callout being typed so the copy and the saved file include it
        canvasView.endCalloutEditingIfNeeded()

        // If no image was ever loaded in this window, do not copy or save empty compositions
        if hasImage {
            copyAndSaveOnClose()
        }
        super.close()
        onClose?()
    }

    private func copyAndSaveOnClose() {
        // If preference "copy to clipboard" is set, copy the image with annotations to clipboard
        if shouldCopyOnClose && EditorPanel.isCopyToClipboardEnabled {
            canvasView.copyCompositionToClipboard()
        }

        // Upon closing Impact, save to a numbered file (never overwriting the original) when there are
        // annotations or a crop that no saved file has yet, including edits made after a Save
        saveUnsavedWorkIfNeeded()
    }

    /// Extensions saveToNextNumberedFile encodes in their own format (everything else is written as PNG)
    static let writableExtensions: Set<String> = ["png", "jpg", "jpeg", "tiff", "tif", "gif", "bmp"]

    /// Computes the next available numbered filename without overwriting existing files
    /// e.g. "arero.jpg" -> "arero-2.jpg", "arero-2.jpg" -> "arero-3.jpg"
    public func nextAvailableFileURL() -> URL {
        let parts = sourceFileURL.map(Self.saveNameParts(source:))
            ?? Self.saveNameParts(title: title, directory: Self.untitledSaveDirectory)
        return Self.firstFreeNumberedURL(in: parts.directory, baseName: parts.baseName, ext: parts.ext)
    }

    /// Folder, base name and extension of the numbered copy of `source`, saved next to it
    static func saveNameParts(source: URL) -> (directory: URL, baseName: String, ext: String) {
        // Only formats the encoder writes keep their extension: a .heic/.webp source gets PNG bytes,
        // so it must get a .png name too
        (source.deletingLastPathComponent(),
         strippingNumberSuffix(source.deletingPathExtension().lastPathComponent),
         savedExtension(source.pathExtension))
    }

    /// Folder, base name and extension of an untitled image (no source file), named after the window title
    static func saveNameParts(title: String, directory: URL) -> (directory: URL, baseName: String, ext: String) {
        // The window title is the app's version string unless an image name was given: never a file name
        let isApp = isAppTitle(title)
        let titleURL = URL(fileURLWithPath: isApp ? "" : title)
        let fullFilename = isApp ? "" : titleURL.deletingPathExtension().lastPathComponent
        let baseName = fullFilename.isEmpty ? "Annotation" : strippingNumberSuffix(fullFilename)
        return (directory, baseName, savedExtension(titleURL.pathExtension.lowercased()))
    }

    static func isAppTitle(_ title: String) -> Bool {
        title == "Impact" || title == "Shots Editor" || title.hasPrefix("Impact v")
    }

    /// `ext` when the encoder writes that format, else "png"
    static func savedExtension(_ ext: String) -> String {
        writableExtensions.contains(ext.lowercased()) ? ext : "png"
    }

    /// "arero-2" -> "arero"; names without a "-<digits>" suffix are returned unchanged
    static func strippingNumberSuffix(_ name: String) -> String {
        guard let regex = numberedSuffixRegex,
              let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
              let nameRange = Range(match.range(at: 1), in: name) else {
            return name
        }
        return String(name[nameRange])
    }

    /// Where untitled images go: the test override, else ~/Pictures, else the home folder
    static var untitledSaveDirectory: URL {
        untitledSaveDirectory(override: fallbackSaveDirectory,
                              pictures: FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first)
    }

    static func untitledSaveDirectory(override: URL?, pictures: URL?) -> URL {
        override ?? pictures ?? URL(fileURLWithPath: NSHomeDirectory())
    }

    /// "<baseName>-2.<ext>", or the first higher number no file has yet
    static func firstFreeNumberedURL(in directory: URL, baseName: String, ext: String) -> URL {
        var counter = 2
        var candidateURL = directory.appendingPathComponent("\(baseName)-\(counter).\(ext)")
        while FileManager.default.fileExists(atPath: candidateURL.path) {
            counter += 1
            candidateURL = directory.appendingPathComponent("\(baseName)-\(counter).\(ext)")
        }
        return candidateURL
    }

    private static let bitmapFileTypes: [String: NSBitmapImageRep.FileType] = [
        "jpg": .jpeg, "jpeg": .jpeg, "png": .png, "tiff": .tiff, "tif": .tiff, "gif": .gif, "bmp": .bmp
    ]

    /// The encoder format for a (lowercased) file extension; PNG for anything else
    static func bitmapFileType(forExtension ext: String) -> NSBitmapImageRep.FileType {
        bitmapFileTypes[ext] ?? .png
    }

    /// Folder a save goes to when the target folder cannot be written. Tests point it at a temp folder.
    static var saveFailureFallbackDirectory: () -> URL? = {
        FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
    }

    /// Saves the current composition directly without showing a Save As dialog
    @discardableResult
    public func saveToNextNumberedFile() -> URL? {
        lastSaveUsedFallbackFolder = false
        let targetURL = nextAvailableFileURL()
        let format = Self.bitmapFileType(forExtension: targetURL.pathExtension.lowercased())
        // Render and encode once: a write failure retries only the write, never the full-canvas render
        guard let data = canvasView.encodedComposition(format: format),
              let url = write(data, to: targetURL) else { return nil }
        savedEditSerial = document.editSerial
        return url
    }

    /// Writes `data` to `targetURL`, or to the fallback folder when that fails; returns where it went
    private func write(_ data: Data, to targetURL: URL) -> URL? {
        do {
            try data.write(to: targetURL, options: .atomic)
            return targetURL
        } catch {
            NSLog("Impact: Failed to save composition to %@: %@", targetURL.path, error.localizedDescription)
            return writeToFallbackFolder(data, failedURL: targetURL)
        }
    }

    /// The source folder may be read-only or gone (unmounted volume): keep the work in Pictures instead
    /// of losing it on close
    private func writeToFallbackFolder(_ data: Data, failedURL targetURL: URL) -> URL? {
        guard let pictures = Self.saveFailureFallbackDirectory(),
              pictures.standardizedFileURL != targetURL.deletingLastPathComponent().standardizedFileURL else { return nil }
        let fallback = Self.firstFreeFallbackURL(in: pictures, for: targetURL)
        do {
            try data.write(to: fallback, options: .atomic)
            lastSaveUsedFallbackFolder = true
            NSLog("Impact: Saved composition to fallback %@", fallback.path)
            return fallback
        } catch {
            NSLog("Impact: Fallback save to %@ failed too: %@", fallback.path, error.localizedDescription)
            return nil
        }
    }

    /// `targetURL`'s file name in `folder`, or "<stem>-2.<ext>", "<stem>-3.<ext>"... when it is taken
    static func firstFreeFallbackURL(in folder: URL, for targetURL: URL) -> URL {
        let stem = targetURL.deletingPathExtension().lastPathComponent
        let ext = targetURL.pathExtension
        var fallback = folder.appendingPathComponent(targetURL.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: fallback.path) {
            fallback = folder.appendingPathComponent("\(stem)-\(n).\(ext)")
            n += 1
        }
        return fallback
    }

    private func setupContentView() {
        guard let container = contentView else { return }
        container.wantsLayer = true

        // 1. Top Menubar glued to top of app
        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(toolbarView)

        // 2. Scroll View holding the elastic canvas (takes whatever is left of the space)
        let scrollView = EditorScrollView()
        let clipView = CenteringClipView()
        scrollView.contentView = clipView
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.05
        scrollView.maxMagnification = 10.0
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = ImpactTheme.canvasSurround
        scrollView.documentView = canvasView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(scrollView)
        self.scrollView = scrollView

        // 3. Welcome / Empty state view with "Drag or click to open" (only attached when in empty state)
        if !hasImage {
            setupWelcomeDropView()
        }

        scrollView.isHidden = !hasImage

        updateVersionTitle()
        self.metaLabel = toolbarView.metaLabel

        NSLayoutConstraint.activate([
            toolbarView.topAnchor.constraint(equalTo: container.topAnchor),
            toolbarView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toolbarView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toolbarView.heightAnchor.constraint(equalToConstant: 44),

            scrollView.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        updateMetaLabel()

        document.onBoundsChanged = { [weak self] _ in
            self?.documentBoundsDidChange()
        }

        clipView.postsBoundsChangedNotifications = true
        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: clipView,
            queue: .main
        ) { [weak self] _ in
            self?.clipBoundsDidChange()
        })

        notificationTokens.append(NotificationCenter.default.addObserver(
            forName: NSScrollView.didEndLiveMagnifyNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            self?.liveMagnifyDidEnd()
        })
    }

    /// The clip view scrolled or magnified: the canvas follows a magnification it has not seen yet
    func clipBoundsDidChange() {
        guard let sv = scrollView, abs(canvasView.zoomScale - sv.magnification) > 0.001 else { return }
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    /// The document's canvas grew or shrank (elastic margins, crop)
    func documentBoundsDidChange() {
        guard let sv = scrollView else { return }
        canvasView.canvasBoundsDidChange()
        sv.documentView?.needsDisplay = true
        updateMetaLabel()
    }

    /// A pinch zoom ended: the canvas takes the scroll view's final magnification
    func liveMagnifyDidEnd() {
        guard let sv = scrollView else { return }
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
        canvasView.needsDisplay = true
    }

    public func setupWelcomeDropView() {
        guard welcomeDropView == nil, let container = contentView else { return }
        let dropView = WelcomeDropView(frame: NSRect(origin: .zero, size: container.bounds.size))
        dropView.translatesAutoresizingMaskIntoConstraints = false
        dropView.openButton.onAction = {
            ImpactAppCoordinator.shared.openImageFileDialog()
        }
        container.addSubview(dropView)
        self.welcomeDropView = dropView

        NSLayoutConstraint.activate([
            dropView.topAnchor.constraint(equalTo: toolbarView.bottomAnchor),
            dropView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dropView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            dropView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }

    public static let defaultVersionTitle: String = {
        let versionStr = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let buildStr = resolveBuildNumber(
            bundleVersion: Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
            buildNumberFiles: [
                Bundle.main.url(forResource: "BUILD_NUMBER", withExtension: nil),
                URL(string: "file:///Users/citizen/dev/shots/BUILD_NUMBER")
            ]
        )
        return "Impact v\(versionStr) (Build \(buildStr))"
    }()

    /// The bundle's build number, else the first non-empty BUILD_NUMBER file, else "1"
    static func resolveBuildNumber(bundleVersion: String?, buildNumberFiles: [URL?]) -> String {
        if let b = bundleVersion, !b.isEmpty {
            return b
        }
        return buildNumberFiles.lazy.compactMap { $0.flatMap(trimmedFileContents(at:)) }.first ?? "1"
    }

    /// The file's text without surrounding whitespace; nil when unreadable or blank
    static func trimmedFileContents(at url: URL) -> String? {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func updateVersionTitle() {
        self.title = EditorPanel.defaultVersionTitle
    }

    /// Loads an image directly into the main window, transitioning from empty state
    public func loadImage(image: CGImage, title: String = "Impact", sourceFileURL: URL? = nil) {
        // The image being replaced keeps its work: saved like a close would (numbered file next to its source)
        saveUnsavedWorkIfNeeded()
        self.sourceFileURL = sourceFileURL
        let newDoc = EditorDocument(image: image)
        self.document = newDoc
        self.canvasView.setDocument(newDoc)
        self.hasImage = true
        self.savedEditSerial = nil
        newDoc.onSelectionChanged = { [weak self] in
            self?.toolbarView.updateSelectedToolVisuals()
        }
        makeFirstResponder(canvasView)

        welcomeDropView?.removeFromSuperview()
        welcomeDropView = nil
        scrollView?.isHidden = false

        newDoc.onBoundsChanged = { [weak self] _ in
            self?.documentBoundsDidChange()
        }

        // Adjust window size to fit image if smaller than viewport
        let visibleFrame = Self.firstVisibleFrame(of: [screen, NSScreen.main, NSScreen.screens.first])
        let maxW = visibleFrame.width * 0.85
        let maxH = visibleFrame.height * 0.85
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let windowW = min(maxW, max(frame.width, max(600.0, imgW + 40.0)))
        let windowH = min(maxH, max(frame.height, max(400.0, imgH + 80.0)))
        let size = CGSize(width: windowW, height: windowH)
        setFrame(Self.frame(of: size, centeredAt: NSPoint(x: frame.midX, y: frame.midY), within: visibleFrame), display: true, animate: true)

        updateVersionTitle()
        updateMetaLabel()
        scaleToFit()

        toolbarView.layoutSubtreeIfNeeded()
        toolbarView.updateResponsiveOverflow()

        refreshCursor()

        if EditorPanel.isCopyToClipboardEnabled {
            canvasView.copyCompositionToClipboard()
            showCopiedToClipboardToast()
        }
    }

    /// The window size the canvas gets on open: canvas plus margins, at least 600×400 (toolbar room), at most 85% of the screen
    static func fittedWindowSize(canvas: CGSize, visibleFrame: CGRect) -> CGSize {
        CGSize(width: min(visibleFrame.width * 0.85, max(600.0, canvas.width + 40.0)),
               height: min(visibleFrame.height * 0.85, max(400.0, canvas.height + 80.0)))
    }

    /// The visible frame of the first screen given, or a 1440×900 stand-in when there is none
    static func firstVisibleFrame(of screens: [NSScreen?]) -> NSRect {
        screens.lazy.compactMap { $0 }.first?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    /// A frame of `size` centered on `center`, moved as needed to stay inside `visibleFrame`
    static func frame(of size: CGSize, centeredAt center: NSPoint, within visibleFrame: NSRect) -> NSRect {
        let x = max(visibleFrame.minX, min(center.x - size.width / 2.0, visibleFrame.maxX - size.width))
        let y = max(visibleFrame.minY, min(center.y - size.height / 2.0, visibleFrame.maxY - size.height))
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Resizes the window (larger or smaller) to fit the canvas as when an image opens, keeping its center
    /// on screen, then fits the canvas in it. Used when a crop, or undoing one, replaces the image.
    public func fitWindowToCanvas() {
        guard hasImage else { return }
        let visibleFrame = Self.firstVisibleFrame(of: [screen, NSScreen.main, NSScreen.screens.first])
        let size = Self.fittedWindowSize(canvas: document.activeCanvasBounds.size, visibleFrame: visibleFrame)
        let target = Self.frame(of: size, centeredAt: NSPoint(x: frame.midX, y: frame.midY), within: visibleFrame).integral
        if target != frame {
            setFrame(target, display: true, animate: isVisible)
        }
        scaleToFit()
    }

    /// Magnification that fits the image: 100% when it fits the viewport (less padding), else the best fit
    /// (never below `minMagnification`). nil when the viewport or the image is empty.
    static func fitMagnification(image: CGSize, viewport: CGSize, minMagnification: CGFloat) -> CGFloat? {
        guard hasArea(viewport), hasArea(image) else { return nil }
        let padding: CGFloat = 32.0
        let availableW = max(50.0, viewport.width - padding)
        let availableH = max(50.0, viewport.height - padding)
        // Both ratios >= 1 exactly when the image fits the available area
        let fitScale = min(availableW / image.width, availableH / image.height)
        return fitScale >= 1.0 ? 1.0 : max(minMagnification, fitScale)
    }

    static func hasArea(_ size: CGSize) -> Bool {
        size.width > 0 && size.height > 0
    }

    /// Scales the image: if smaller than viewport, center at 100% (1.0). If larger, scale to best fit centered.
    public func scaleToFit() {
        guard let sv = scrollView, hasImage else { return }
        sv.layoutSubtreeIfNeeded()

        let viewport = sv.contentView.frame.size
        _ = Self.fitMagnification(
            image: document.activeCanvasBounds.size,
            viewport: viewport,
            minMagnification: sv.minMagnification
        ).map { applyFitMagnification($0, viewport: viewport, in: sv) }
    }

    /// Sets the fit magnification, centers the canvas and has the canvas and the zoom label follow
    private func applyFitMagnification(_ magnification: CGFloat, viewport: CGSize, in sv: NSScrollView) {
        sv.magnification = magnification

        let docW = canvasView.frame.width
        let docH = canvasView.frame.height
        let visibleW = viewport.width / sv.magnification
        let visibleH = viewport.height / sv.magnification
        let centerX = (docW - visibleW) / 2.0
        let centerY = (docH - visibleH) / 2.0
        sv.contentView.scroll(to: NSPoint(x: centerX, y: centerY))
        sv.reflectScrolledClipView(sv.contentView)

        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
        canvasView.needsDisplay = true
    }

    public func zoomIn() {
        guard let sv = scrollView, hasImage else { return }
        let newMag = min(sv.maxMagnification, sv.magnification * 1.25)
        sv.setMagnification(newMag, centeredAt: NSPoint(x: sv.contentView.bounds.midX, y: sv.contentView.bounds.midY))
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    public func zoomOut() {
        guard let sv = scrollView, hasImage else { return }
        let newMag = max(sv.minMagnification, sv.magnification / 1.25)
        sv.setMagnification(newMag, centeredAt: NSPoint(x: sv.contentView.bounds.midX, y: sv.contentView.bounds.midY))
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    public func resetZoom() {
        guard let sv = scrollView, hasImage else { return }
        sv.setMagnification(1.0, centeredAt: NSPoint(x: sv.contentView.bounds.midX, y: sv.contentView.bounds.midY))
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    public func setZoom(scale: CGFloat) {
        guard let sv = scrollView, hasImage else { return }
        let clamped = max(sv.minMagnification, min(sv.maxMagnification, scale))
        sv.setMagnification(clamped, centeredAt: NSPoint(x: sv.contentView.bounds.midX, y: sv.contentView.bounds.midY))
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    public func updateMetaLabel() {
        guard hasImage else {
            toolbarView.metaLabel.stringValue = ""
            return
        }
        let zoomPercent = Int(round((scrollView?.magnification ?? 1.0) * 100))
        toolbarView.updateMeta(bounds: document.activeCanvasBounds, zoomPercent: zoomPercent)
    }

    private func setupToolbarActions() {
        toolbarView.onPinToggle = { [weak self] pinned in
            self?.setPinned(pinned)
        }

        toolbarView.onZoomInRequested = { [weak self] in
            self?.zoomIn()
        }

        toolbarView.onZoomOutRequested = { [weak self] in
            self?.zoomOut()
        }

        toolbarView.onZoomResetRequested = { [weak self] in
            self?.resetZoom()
        }

        toolbarView.onZoomFitRequested = { [weak self] in
            self?.scaleToFit()
        }

        toolbarView.onZoomSetRequested = { [weak self] scale in
            self?.setZoom(scale: scale)
        }

        toolbarView.onSaveRequested = { [weak self] in
            self?.saveButtonPressed()
        }

        toolbarView.onOpenRequested = {
            ImpactAppCoordinator.shared.openImageFileDialog()
        }

        toolbarView.onCopyRequested = { [weak self] in // the Copy button (copies once, then the toast)
            self?.copyButtonPressed()
        }

        toolbarView.onPickedColorCopyRequested = { [weak self] in // a click on the color readout
            self?.copyPickedColor()
        }
    }

    func setPinned(_ pinned: Bool) {
        isPinned = pinned
        level = pinned ? .floating : .normal
    }

    /// The Save button: saves, then explicitly keeps the editor panel open and active
    func saveButtonPressed() {
        saveRequested()
        bringToFront(self)
    }

    /// Makes the panel key and the app active after a toolbar save. Tests replace it.
    var bringToFront: (EditorPanel) -> Void = { panel in
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The Copy button: copies once, then the toast
    func copyButtonPressed() {
        guard hasImage else { return }
        canvasView.copyCompositionToClipboard()
        showCopiedToClipboardToast()
    }

    /// Where a picked color's hex is copied. Tests use a private pasteboard.
    var pickedColorPasteboard: () -> NSPasteboard = { .general }

    /// The hex to copy for the color readout; nil without an image or a sampled color
    func pickedColorHex() -> String? {
        hasImage ? toolbarView.colorReadoutView?.hex : nil
    }

    /// Tab or a click on the color readout: copies the hex of the color under the pointer
    public func copyPickedColor() {
        guard let hex = pickedColorHex() else {
            NSSound.beep()
            return
        }
        let pasteboard = pickedColorPasteboard()
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)
        showToast("Copied \(hex)")
    }

    /// Shows `text` in a toast below the toolbar
    func showToast(_ text: String) {
        guard let container = contentView else { return }
        EditorToastView.show(in: container, below: toolbarView, text: text)
    }

    public func showCopiedToClipboardToast() {
        showToast("Copied to Clipboard")
    }

    public func showImageSavedToast() {
        showToast("Image Saved")
    }

    public func showSaveFailedToast() {
        showToast("Could Not Save Image")
    }

    override public func magnify(with event: NSEvent) {
        canvasView.magnify(with: event)
    }

    override public func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            handleZoomWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }

    public func handleZoomWheel(with event: NSEvent) {
        guard let sv = scrollView, let factor = Self.wheelZoomFactor(for: event) else { return }
        zoomWheel(sv, by: factor, at: event.locationInWindow)
    }

    /// Multiplies the magnification by `factor` (within limits), anchored at the pointer
    private func zoomWheel(_ sv: NSScrollView, by factor: CGFloat, at locationInWindow: NSPoint) {
        let oldMag = sv.magnification
        let newMag = max(sv.minMagnification, min(sv.maxMagnification, oldMag * factor))
        guard newMag != oldMag else { return }

        let clipPoint = sv.contentView.convert(locationInWindow, from: nil)
        sv.setMagnification(newMag, centeredAt: Self.zoomAnchor(clipBounds: sv.contentView.bounds, clipPoint: clipPoint))
        canvasView.zoomScale = sv.magnification
        updateMetaLabel()
    }

    /// The pointer when it is over the clip view, else the clip view's center
    static func zoomAnchor(clipBounds: NSRect, clipPoint: NSPoint) -> NSPoint {
        clipBounds.contains(clipPoint) ? clipPoint : NSPoint(x: clipBounds.midX, y: clipBounds.midY)
    }

    /// The magnification factor of a Cmd + scroll event; nil when it scrolls by nothing
    static func wheelZoomFactor(for event: NSEvent) -> CGFloat? {
        event.hasPreciseScrollingDeltas
            ? preciseWheelZoomFactor(scrollingDeltaX: event.scrollingDeltaX, scrollingDeltaY: event.scrollingDeltaY)
            : lineWheelZoomFactor(deltaY: event.deltaY, scrollingDeltaY: event.scrollingDeltaY)
    }

    /// Trackpad / smooth wheel: zooms in proportion to the distance scrolled
    static func preciseWheelZoomFactor(scrollingDeltaX: CGFloat, scrollingDeltaY: CGFloat) -> CGFloat? {
        let delta = scrollingDeltaY != 0 ? scrollingDeltaY : scrollingDeltaX
        return delta != 0 ? pow(1.008, delta) : nil
    }

    /// Notched wheel: 15% per line
    static func lineWheelZoomFactor(deltaY: CGFloat, scrollingDeltaY: CGFloat) -> CGFloat? {
        lineWheelSteps(deltaY: deltaY, scrollingDeltaY: scrollingDeltaY).map { pow(1.15, $0) }
    }

    /// Whole lines scrolled, else one step in the direction of a fractional scroll; nil for no scroll
    static func lineWheelSteps(deltaY: CGFloat, scrollingDeltaY: CGFloat) -> CGFloat? {
        guard deltaY == 0 else { return deltaY }
        return scrollingDeltaY == 0 ? nil : (scrollingDeltaY > 0 ? 1.0 : -1.0)
    }
    // MARK: - Drag and Drop Support

    private var dropOverlay: DropOverlayView?

    /// The drop overlay currently shown, if any
    var dropOverlayView: DropOverlayView? { dropOverlay }

    public func showDropTargetOverlay(_ show: Bool) {
        guard hasImage else { return }
        if show {
            addDropOverlayIfNeeded()
        } else {
            removeDropOverlay()
        }
    }

    private func addDropOverlayIfNeeded() {
        guard dropOverlay == nil, let container = contentView else { return }
        let overlay = DropOverlayView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(overlay, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            overlay.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        self.dropOverlay = overlay
    }

    private func removeDropOverlay() {
        dropOverlay?.removeFromSuperview()
        dropOverlay = nil
    }

    /// Opens a dropped image file. Tests replace it.
    static var openDroppedImage: (URL) -> Void = { ImpactAppCoordinator.shared.openImageFile(url: $0) }

    /// .copy when the drag carries an image file Impact opens, else no operation
    static func dragOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        WelcomeDropView.imageURL(on: sender.draggingPasteboard) != nil ? .copy : []
    }

    /// Opens the dragged image file; false when the drag carries none
    static func openDraggedImage(_ sender: NSDraggingInfo) -> Bool {
        guard let url = WelcomeDropView.imageURL(on: sender.draggingPasteboard) else { return false }
        openDroppedImage(url)
        return true
    }

    public func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = Self.dragOperation(for: sender)
        if operation == .copy {
            showDropTargetOverlay(true)
        }
        return operation
    }

    public func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.dragOperation(for: sender)
    }

    public func draggingExited(_ sender: NSDraggingInfo?) {
        showDropTargetOverlay(false)
    }

    public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        showDropTargetOverlay(false)
        return Self.openDraggedImage(sender)
    }
}

/// An NSScrollView subclass that forwards Cmd + mousewheel events to zoom handling and supports drag & drop
final class EditorScrollView: NSScrollView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    override func magnify(with event: NSEvent) {
        if let doc = documentView as? EditorCanvasView {
            doc.magnify(with: event)
        } else {
            super.magnify(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            (window as? EditorPanel)?.handleZoomWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = EditorPanel.dragOperation(for: sender)
        if operation == .copy {
            (window as? EditorPanel)?.showDropTargetOverlay(true)
        }
        return operation
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        EditorPanel.dragOperation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        (window as? EditorPanel)?.showDropTargetOverlay(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        (window as? EditorPanel)?.showDropTargetOverlay(false)
        return EditorPanel.openDraggedImage(sender)
    }
}

/// HUD Overlay shown when dragging an image file over EditorPanel
final class DropOverlayView: NSVisualEffectView {
    init() {
        super.init(frame: .zero)
        material = .hudWindow
        state = .active
        blendingMode = .withinWindow
        wantsLayer = true
        layer?.cornerRadius = 14.0
        layer?.masksToBounds = true
        layer?.borderWidth = 1.5
        layer?.borderColor = NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 0.95).cgColor

        let iconView = NSImageView()
        if #available(macOS 11.0, *) {
            let config = NSImage.SymbolConfiguration(pointSize: 26, weight: .medium)
            iconView.image = NSImage(systemSymbolName: "arrow.down.doc.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
        iconView.contentTintColor = NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        let label = NSTextField(labelWithString: "Drop image to open in Impact")
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            iconView.widthAnchor.constraint(equalToConstant: 30),
            iconView.heightAnchor.constraint(equalToConstant: 30),

            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -20)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// A clip view that centers the document view when it is smaller than the clip view viewport
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        let rect = super.constrainBoundsRect(proposedBounds)
        return documentView.map { Self.centered(rect, onDocumentSize: $0.frame.size) } ?? rect
    }

    /// `rect` moved so a document smaller than it sits in its middle (per axis)
    static func centered(_ rect: NSRect, onDocumentSize doc: NSSize) -> NSRect {
        var result = rect
        result.origin.x = centeredOrigin(rect.origin.x, length: rect.width, documentLength: doc.width)
        result.origin.y = centeredOrigin(rect.origin.y, length: rect.height, documentLength: doc.height)
        return result
    }

    static func centeredOrigin(_ origin: CGFloat, length: CGFloat, documentLength: CGFloat) -> CGFloat {
        documentLength < length ? (documentLength - length) / 2.0 : origin
    }

    override func magnify(with event: NSEvent) {
        if let doc = documentView as? EditorCanvasView {
            doc.magnify(with: event)
        } else {
            super.magnify(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            (window as? EditorPanel)?.handleZoomWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
