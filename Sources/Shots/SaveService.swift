import Cocoa
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ImageFormat: String, CaseIterable, Identifiable {
    case png = "png"
    case jpg = "jpg"

    public var id: String { rawValue }

    public var fileExtension: String {
        return self.rawValue
    }

    public var displayName: String {
        switch self {
        case .png: return "PNG"
        case .jpg: return "JPG"
        }
    }
}

public final class SaveService {
    public static let shared = SaveService()

    private let lock = NSLock()
    private var reservedPaths = Set<String>()
    private var _latestSavedURL: URL?

    public var latestSavedURL: URL? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _latestSavedURL
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _latestSavedURL = newValue
        }
    }

    public init() {}

    // MARK: - Image Output Pipeline: Encoding

    /// Encodes a CGImage into lossless PNG data using fast hardware-accelerated ImageIO.
    public func encodePNG(image: CGImage) -> Data? {
        return Self.encode(image, typeIdentifier: UTType.png.identifier as CFString, options: nil)
    }

    /// Generic image encoder supporting configured formats (PNG, JPG) using direct ImageIO.
    public func encodeImage(_ image: CGImage, format: ImageFormat = .png, quality: Double = 0.8) -> Data? {
        let parameters = Self.encodingParameters(format: format, quality: quality)
        return Self.encode(image, typeIdentifier: parameters.typeIdentifier, options: parameters.options)
    }

    /// ImageIO type and destination options for a format; JPG quality is clamped to 0.01...1.0
    static func encodingParameters(format: ImageFormat, quality: Double) -> (typeIdentifier: CFString, options: CFDictionary?) {
        switch format {
        case .png:
            return (UTType.png.identifier as CFString, nil)
        case .jpg:
            let clampedQuality = max(0.01, min(1.0, quality))
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: clampedQuality]
            return (UTType.jpeg.identifier as CFString, options as CFDictionary)
        }
    }

    private static func encode(_ image: CGImage, typeIdentifier: CFString, options: CFDictionary?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, typeIdentifier, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    // MARK: - Filename Generation & Collision Handling

    private static let formatterLock = NSLock()
    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    public static func formattedTimestamp(date: Date = Date()) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return timestampFormatter.string(from: date)
    }

    /// Generates timestamp filename: shot_YYYYMMDD_HHMMSS.{png|jpg}
    public static func generateFilename(date: Date = Date(), format: ImageFormat = .png) -> String {
        let dateString = formattedTimestamp(date: date)
        return "shot_\(dateString).\(format.fileExtension)"
    }

    /// Resolves unique destination URL in directory, handling same-second collisions with _1, _2 suffix.
    public func resolveUniqueDestinationURL(in directoryURL: URL, date: Date = Date(), format: ImageFormat = .png) -> URL {
        lock.lock()
        defer { lock.unlock() }

        let dateString = Self.formattedTimestamp(date: date)
        let base = "shot_\(dateString)"
        let ext = format.fileExtension

        var destinationURL = directoryURL.appendingPathComponent("\(base).\(ext)")
        var collisionIndex = 1
        while FileManager.default.fileExists(atPath: destinationURL.path) || reservedPaths.contains(destinationURL.path) {
            destinationURL = directoryURL.appendingPathComponent("\(base)_\(collisionIndex).\(ext)")
            collisionIndex += 1
        }
        reservedPaths.insert(destinationURL.path)
        return destinationURL
    }

    // MARK: - Saving Pipeline

    /// Persists encoded image data to the target directory with the given filename.
    @discardableResult
    public func saveImageData(_ data: Data, to directoryURL: URL, filename: String) throws -> URL {
        let destinationURL = directoryURL.appendingPathComponent(filename)
        do {
            // Inside the do: a failure here must still release the name resolveUniqueDestinationURL reserved
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
            try data.write(to: destinationURL, options: .atomic)
            lock.lock()
            reservedPaths.remove(destinationURL.path)
            _latestSavedURL = destinationURL
            lock.unlock()
            return destinationURL
        } catch {
            lock.lock()
            reservedPaths.remove(destinationURL.path)
            lock.unlock()
            throw error
        }
    }

    /// Encodes a CGImage into JPEG data at the specified quality factor (0.01 - 1.0) using ImageIO.
    public func encodeJPG(image: CGImage, quality: Double = 0.8) -> Data? {
        return encodeImage(image, format: .jpg, quality: quality)
    }

    /// Persists a CGImage as JPEG to the target directory.
    @discardableResult
    public func saveJPG(_ image: CGImage, to directoryURL: URL, filename: String, quality: Double = 0.8) throws -> URL {
        guard let data = encodeJPG(image: image, quality: quality) else {
            throw NSError(
                domain: "SaveService",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode image to JPG"]
            )
        }
        return try saveImageData(data, to: directoryURL, filename: filename)
    }

    // MARK: - Pasteboard Operations

    /// Copies a CGImage and optional raw PNG data to the pasteboard (the general system one by default).
    public func copyToPasteboard(image: CGImage, pngData: Data? = nil, fileURL: URL? = nil, pasteboard: NSPasteboard = .general) {
        lock.lock()
        defer { lock.unlock() }

        // PNG (when not already encoded) and TIFF are produced only if something pastes
        LazyImagePasteboard.write(image: image, pngData: pngData, to: pasteboard)
    }

    // MARK: - Reveal & Latest File Resolution

    /// Resolves the latest screenshot file URL, either from in-memory tracking or by inspecting the target directory.
    public func resolveLatestScreenshotURL(directoryURL: URL? = nil) -> URL? {
        return existingLatestSavedURL ?? rescanLatestScreenshot(directoryURL: directoryURL)
    }

    /// The remembered latest save, while its file still exists
    private var existingLatestSavedURL: URL? {
        guard let latest = latestSavedURL, FileManager.default.fileExists(atPath: latest.path) else {
            return nil
        }
        return latest
    }

    /// Scans the directory (the save directory by default) for the newest screenshot and remembers it
    private func rescanLatestScreenshot(directoryURL: URL?) -> URL? {
        guard let newest = Self.newestScreenshot(in: directoryURL ?? AppSettings.shared.resolvedSaveDirectoryURL) else {
            return nil
        }
        latestSavedURL = newest
        return newest
    }

    /// The most recently modified shot_*.png/jpg/jpeg file in `directoryURL`
    static func newestScreenshot(in directoryURL: URL) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return files.filter(isScreenshotFile).sorted { modificationDate(of: $0) > modificationDate(of: $1) }.first
    }

    private static let screenshotExtensions: Set<String> = ["png", "jpg", "jpeg"]

    /// A shot_*.png/jpg/jpeg file name (extension case ignored)
    static func isScreenshotFile(_ url: URL) -> Bool {
        return screenshotExtensions.contains(url.pathExtension.lowercased()) && url.lastPathComponent.hasPrefix("shot_")
    }

    private static func modificationDate(of url: URL) -> Date {
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
    }

    /// Reveals the latest screenshot in macOS Finder, selecting the file.
    @discardableResult
    public func revealLatestScreenshot(
        directoryURL: URL? = nil,
        reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    ) -> Bool {
        guard let url = resolveLatestScreenshotURL(directoryURL: directoryURL) else {
            return false
        }
        reveal([url])
        return true
    }
}
