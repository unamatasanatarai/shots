import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Puts an image on the pasteboard as promised PNG and TIFF data: nothing is rendered or encoded
/// until an app actually pastes, and the uncompressed TIFF never lands in the pasteboard unless asked for.
public final class LazyImagePasteboard: NSObject, NSPasteboardItemDataProvider {
    /// The provider backing the current pasteboard contents (kept alive until the pasteboard lets go of it)
    private static var current: LazyImagePasteboard?
    // Recursive: clearing the pasteboard can call back into pasteboardFinishedWithDataProvider
    private static let lock = NSRecursiveLock()
    /// Set by resolveBeforeTermination: later writes are encoded immediately (tests reset it)
    static var isTerminating = false

    private let lock = NSLock()
    private let makeImage: () -> CGImage?
    private var image: CGImage?
    private var pngData: Data?
    private var changeCount = 0

    init(makeImage: @escaping () -> CGImage?, pngData: Data?) {
        self.makeImage = makeImage
        self.pngData = pngData
    }

    /// Writes the promise to the general pasteboard. `makeImage` runs at most once, on the first paste;
    /// already encoded PNG data is put on the pasteboard as is.
    public static func write(
        pngData: Data? = nil,
        to pb: NSPasteboard = .general,
        makeImage: @escaping () -> CGImage?
    ) {
        let provider = LazyImagePasteboard(makeImage: makeImage, pngData: pngData)
        // Once the app is quitting nobody is left to fulfil a promise: put real PNG data on the pasteboard
        if isTerminating {
            writeEncoded(provider, to: pb)
            return
        }
        let item = promisedItem(provider, pngData: pngData)
        lock.lock()
        defer { lock.unlock() }
        pb.clearContents()
        pb.writeObjects([item])
        provider.changeCount = pb.changeCount
        current = provider
    }

    /// Puts the provider's PNG on `pb` right away (nothing when it has no image)
    static func writeEncoded(_ provider: LazyImagePasteboard, to pb: NSPasteboard) {
        lock.lock()
        defer { lock.unlock() }
        current = nil
        pb.clearContents()
        if let png = provider.data(for: .png) { pb.setData(png, forType: .png) }
    }

    /// A pasteboard item promising PNG and TIFF; already encoded PNG data goes in as is
    static func promisedItem(_ provider: LazyImagePasteboard, pngData: Data?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let data = pngData {
            item.setData(data, forType: .png)
            item.setDataProvider(provider, forTypes: [.tiff])
        } else {
            item.setDataProvider(provider, forTypes: [.png, .tiff])
        }
        return item
    }

    public static func write(image: CGImage, pngData: Data? = nil) {
        write(pngData: pngData) { image }
    }

    /// Fulfils the outstanding promise before the app quits, while the pasteboard still holds it
    public static func resolveBeforeTermination() {
        lock.lock()
        isTerminating = true
        let provider = current
        current = nil
        lock.unlock()
        guard let provider = provider, NSPasteboard.general.changeCount == provider.changeCount,
              let png = provider.data(for: .png) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(png, forType: .png)
    }

    func data(for type: NSPasteboard.PasteboardType) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if type == .png, let png = pngData { return png }
        guard let image = resolvedImage() else { return nil }
        return encodeKeepingPNG(image, as: type)
    }

    /// The image, rendered on first use (caller holds `lock`)
    private func resolvedImage() -> CGImage? {
        if image == nil { image = makeImage() }
        return image
    }

    /// TIFF is encoded on each request; PNG is kept for later pastes (caller holds `lock`)
    private func encodeKeepingPNG(_ image: CGImage, as type: NSPasteboard.PasteboardType) -> Data? {
        guard type == .png else { return Self.encode(image, as: .tiff) }
        pngData = Self.encode(image, as: .png)
        return pngData
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: - NSPasteboardItemDataProvider

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if let data = data(for: type) {
            item.setData(data, forType: type)
        }
    }

    public func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        Self.lock.lock()
        if Self.current === self { Self.current = nil }
        Self.lock.unlock()
    }
}
