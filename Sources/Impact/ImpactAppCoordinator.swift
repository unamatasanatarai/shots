import Foundation
import CoreGraphics
import AppKit
import UniformTypeIdentifiers

public final class ImpactAppCoordinator {
    public static let shared = ImpactAppCoordinator()

    public private(set) var activePanel: EditorPanel?
    public var welcomePanel: WelcomePanel? { return nil }

    private init() {}

    /// Images still decoding: their editor isn't open yet, so Impact must not quit meanwhile (main thread only)
    private(set) var pendingOpenCount = 0

    /// No editor open and none on the way
    var isIdle: Bool { activePanel == nil && pendingOpenCount == 0 }

    /// Quits Impact once no editor window is open. The delay avoids reacting during window swaps
    /// (old panel closed before the new one is shown) and lets a pending open-file event arrive.
    private func terminateIfNoEditorSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // isRunning is false when hosted by the test runner (no app.run()), so tests aren't killed
            guard self.isIdle, NSApp.isRunning else { return }
            NSApp.terminate(nil)
        }
    }

    /// Brings Impact back to a regular app (Dock icon, menu bar) before showing a window
    private static func activateRegularApp() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // System hooks, swapped by tests so nothing is put on screen and no modal loop runs
    /// Activates Impact before a window shows
    var activate: () -> Void = ImpactAppCoordinator.activateRegularApp
    /// Puts an editor window on screen
    var presentPanel: (EditorPanel) -> Void = { $0.makeKeyAndOrderFront(nil) }
    /// Whether an editor window is on screen (or in the Dock), so it can be reused
    var isPanelShowing: (EditorPanel) -> Bool = { $0.isVisible || $0.isMiniaturized }
    /// Asks for an image file to open; nil when cancelled
    lazy var chooseImageFile: () -> URL? = { [unowned self] in self.runOpenPanel() }
    /// Tells the user why an image did not open
    lazy var reportOversizedImage: (URL) -> Void = { [unowned self] url in self.runOversizedAlert(for: url) }

    /// Opens the single main window in empty/welcome state with "Drag or click to open"
    public func openEmptyEditor() {
        DispatchQueue.main.async { [weak self] in
            self?.showEmptyEditor()
        }
    }

    /// Main thread: brings the open window forward, or opens an empty one
    func showEmptyEditor() {
        let panel = reusablePanel() ?? adopt(EditorPanel())
        presentPanel(panel)
        activate()
    }

    /// The window that is still open (restored from the Dock if minimized), or nil when a new one is needed
    private func reusablePanel() -> EditorPanel? {
        guard let existing = activePanel, isPanelShowing(existing) else { return nil }
        Self.restoreFromDock(existing)
        return existing
    }

    /// Deminiaturizes `panel` when it sits in the Dock
    static func restoreFromDock(_ panel: NSWindow) {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
    }

    /// Makes `panel` the active editor; closing it clears that and quits Impact when nothing else is open
    @discardableResult
    private func adopt(_ panel: EditorPanel) -> EditorPanel {
        activePanel = panel
        panel.onClose = { [weak self] in
            if self?.activePanel === panel {
                self?.activePanel = nil
            }
            self?.terminateIfNoEditorSoon()
        }
        return panel
    }

    /// Backwards-compatible alias for openEmptyEditor
    public func openWelcome() {
        openEmptyEditor()
    }

    public func openEditor(with image: CGImage, title: String = "Impact", sourceFileURL: URL? = nil) {
        DispatchQueue.main.async { [weak self] in
            self?.showEditor(with: image, title: title, sourceFileURL: sourceFileURL)
        }
    }

    /// Main thread: shows `image` in the single main window, opening it if needed
    func showEditor(with image: CGImage, title: String, sourceFileURL: URL?) {
        // If the single main window already exists, load the image directly into it
        if let existing = reusablePanel() {
            existing.loadImage(image: image, title: title, sourceFileURL: sourceFileURL)
            presentPanel(existing)
            activate()
            return
        }

        let document = EditorDocument(image: image)
        let panel = adopt(EditorPanel(document: document, title: title, sourceFileURL: sourceFileURL))
        presentPanel(panel)
        activate()
        panel.scaleToFit()

        if EditorPanel.isCopyToClipboardEnabled {
            panel.canvasView.copyCompositionToClipboard()
            panel.showCopiedToClipboardToast()
        }
    }

    public func openImageFile(url: URL) {
        let begin = { self.pendingOpenCount += 1 }
        if Thread.isMainThread { begin() } else { DispatchQueue.main.sync(execute: begin) }
        // Decode off the main thread, up front: a lazily decoded image would decode during the first paint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            switch Self.decodeImage(at: url) {
            case .image(let cgImage):
                self?.openEditor(with: cgImage, title: url.lastPathComponent, sourceFileURL: url)
                // openEditor shows the panel in a main-queue block queued just above: count down after it
                DispatchQueue.main.async { self?.pendingOpenCount -= 1 }
            case .tooLarge:
                NSLog("ImpactAppCoordinator: Refusing oversized image %@", url.path)
                DispatchQueue.main.async {
                    // Say why nothing opened instead of silently quitting
                    self?.reportOversizedImage(url)
                    self?.finishFailedOpen()
                }
            case .failed:
                NSLog("ImpactAppCoordinator: Failed to load image from %@", url.path)
                DispatchQueue.main.async { self?.finishFailedOpen() }
            }
        }
    }

    /// Main thread: an open that produced no editor is no longer pending
    private func finishFailedOpen() {
        pendingOpenCount -= 1
        terminateIfNoEditorSoon()
    }

    enum DecodedImage {
        case image(CGImage)
        /// The header declares more pixels than Impact will decode
        case tooLarge
        /// Missing, unreadable or not an image
        case failed
    }

    /// Decodes the first image of the file, up front (a lazily decoded image would decode during the first paint)
    static func decodeImage(at url: URL) -> DecodedImage {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else { return .failed }
        return decodeImage(from: imageSource)
    }

    /// Decodes the first image of `imageSource` when its header declares an acceptable size
    static func decodeImage(from imageSource: CGImageSource) -> DecodedImage {
        guard isDecodeSizeAcceptable(imageSource) else { return rejection(of: imageSource) }
        let decodeOptions = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, decodeOptions) else { return .failed }
        return .image(cgImage)
    }

    /// An image whose size is unacceptable or unknown: too large when the file holds an image at all
    static func rejection(of imageSource: CGImageSource) -> DecodedImage {
        CGImageSourceGetCount(imageSource) > 0 ? .tooLarge : .failed
    }

    /// Why an oversized image did not open
    static func oversizedImageMessage(for url: URL) -> String {
        "“\(url.lastPathComponent)” is larger than Impact can open "
            + "(\(maxDecodeDimension) px per side, \(maxDecodePixels / (1024 * 1024)) megapixels in total)."
    }

    /// Modal warning (not under the test runner, where no app runs)
    func runOversizedAlert(for url: URL) {
        guard NSApp.isRunning else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Image Too Large"
        alert.informativeText = Self.oversizedImageMessage(for: url)
        activate()
        alert.runModal()
    }

    /// Longest side Impact will decode (scrolling captures reach 20,000 px tall)
    static let maxDecodeDimension = 32_768
    /// Total pixel budget: 256 Mpx is ~1 GiB of RGBA before the canvas, undo and export copies
    static let maxDecodePixels = 256 * 1024 * 1024

    /// Rejects images whose header declares dimensions that would force a multi-gigabyte eager decode
    /// (a tiny crafted PNG can claim 100k x 100k). Headers without dimensions are rejected too.
    static func isDecodeSizeAcceptable(_ source: CGImageSource) -> Bool {
        guard let size = declaredPixelSize(source) else { return false }
        return isDecodeSizeAcceptable(width: size.width, height: size.height)
    }

    /// The pixel size the first image's header declares
    static func declaredPixelSize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        return (width, height)
    }

    static func isDecodeSizeAcceptable(width: Int, height: Int) -> Bool {
        let sides = 1...maxDecodeDimension
        guard sides.contains(width), sides.contains(height) else { return false }
        // Both sides are at most 32,768, so the product cannot overflow
        return width * height <= maxDecodePixels
    }

    /// Image types the open dialog offers
    static var openableContentTypes: [UTType] {
        var types: [UTType] = [.png, .jpeg, .tiff, .heic, .gif, .bmp]
        if let webp = UTType(filenameExtension: "webp") {
            types.append(webp)
        }
        return types
    }

    public func openImageFileDialog() {
        DispatchQueue.main.async { [weak self] in
            self?.chooseAndOpenImageFile()
        }
    }

    /// Main thread: opens the chosen file; when the dialog is cancelled, Impact quits unless an editor is open
    func chooseAndOpenImageFile() {
        if let selectedURL = chooseImageFile() {
            openImageFile(url: selectedURL)
        } else {
            terminateIfNoEditorSoon()
        }
    }

    /// Modal open dialog
    private func runOpenPanel() -> URL? {
        let openPanel = Self.makeOpenPanel()
        activate()
        return Self.chosenURL(openPanel.runModal(), url: openPanel.url)
    }

    /// The open dialog: one image file of an openable type
    static func makeOpenPanel() -> NSOpenPanel {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.allowedContentTypes = openableContentTypes
        openPanel.prompt = "Open in Impact"
        return openPanel
    }

    /// The dialog's file when it was confirmed, nil when cancelled
    static func chosenURL(_ response: NSApplication.ModalResponse, url: URL?) -> URL? {
        response == .OK ? url : nil
    }

    /// Closes the editor now when called on the main thread (callers see it closed on return), else on the main queue
    public func closeEditor() {
        let close = { [weak self] in
            self?.activePanel?.close()
            self?.activePanel = nil
        }
        if Thread.isMainThread { close() } else { DispatchQueue.main.async(execute: close) }
    }
}
