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

    private let lock = NSLock()
    /// Produces the image on demand. Not cached here: when it decodes already encoded data, the full
    /// decoded bitmap is not kept alive for as long as the pasteboard holds the promise
    private let makeImage: () -> CGImage?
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
        let item = NSPasteboardItem()
        if let data = pngData {
            item.setData(data, forType: .png)
            item.setDataProvider(provider, forTypes: [.tiff])
        } else {
            item.setDataProvider(provider, forTypes: [.png, .tiff])
        }

        lock.lock()
        defer { lock.unlock() }
        pb.clearContents()
        pb.writeObjects([item])
        provider.changeCount = pb.changeCount
        current = provider
    }

    /// When PNG data is available the provider keeps only that (compressed) data and decodes it for
    /// TIFF requests; the decoded CGImage is retained only when there is nothing encoded to fall back on.
    public static func write(image: CGImage, pngData: Data? = nil, to pb: NSPasteboard = .general) {
        if let png = pngData {
            write(pngData: png, to: pb) { decodeImage(from: png) }
        } else {
            write(pngData: nil, to: pb) { image }
        }
    }

    static func decodeImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Fulfils the outstanding promise before the app quits, while the pasteboard still holds it
    public static func resolveBeforeTermination(pasteboard pb: NSPasteboard = .general) {
        lock.lock()
        let provider = current
        current = nil
        lock.unlock()
        guard let provider = provider, pb.changeCount == provider.changeCount,
              let png = provider.data(for: .png) else { return }
        pb.clearContents()
        pb.setData(png, forType: .png)
    }

    func data(for type: NSPasteboard.PasteboardType) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if type == .png, let png = pngData { return png }
        return render(type)
    }

    /// Renders the image and encodes it as `type`; the PNG is kept for later requests. Caller holds `lock`
    private func render(_ type: NSPasteboard.PasteboardType) -> Data? {
        guard let image = makeImage() else { return nil }
        if type == .png {
            pngData = Self.encode(image, as: .png)
            return pngData
        }
        return Self.encode(image, as: .tiff)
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
