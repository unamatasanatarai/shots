import Cocoa
import Vision

public enum RecognitionPayloadType: String, Equatable {
    case qrCode = "QR Code"
    case barcode = "Barcode"
    case text = "Text"
}

public struct RecognitionItem: Equatable {
    public let type: RecognitionPayloadType
    public let payload: String
    public let confidence: Float
    public let symbology: String?

    public init(type: RecognitionPayloadType, payload: String, confidence: Float = 1.0, symbology: String? = nil) {
        self.type = type
        self.payload = payload
        self.confidence = confidence
        self.symbology = symbology
    }
}

public final class RecognitionService {
    public static let shared = RecognitionService()

    public init() {}

    // MARK: - Native Recognition Framework Infrastructure

    /// Checks if Apple's Vision framework requests are natively supported on this macOS platform.
    public var isVisionSupported: Bool {
        if #available(macOS 12.0, *) {
            return true
        } else {
            return false
        }
    }

    /// Creates and executes a generic Vision image request handler on a CGImage.
    public func performRequests(_ requests: [VNRequest], on image: CGImage, orientation: CGImagePropertyOrientation = .up) throws {
        guard Self.hasPixels(image) else { return }
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        try handler.perform(requests)
    }

    /// Asynchronously executes Vision requests on a background thread.
    public func performRequestsAsync(
        _ requests: [VNRequest],
        on image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        completion: @escaping (Result<[VNRequest], Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                try self.performRequests(requests, on: image, orientation: orientation)
                DispatchQueue.main.async {
                    completion(.success(requests))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - QR Code Recognition

    /// Detects and decodes QR codes in the provided CGImage using Apple Vision.
    public func recognizeQRCodes(in image: CGImage) throws -> [RecognitionItem] {
        guard Self.hasPixels(image) else { return [] }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]

        try performRequests([request], on: image)
        return Self.qrItems(from: Self.barcodeHits(request.results))
    }

    /// The parts of a barcode observation recognition uses (observations cannot be built in tests)
    struct BarcodeHit: Equatable {
        let symbology: VNBarcodeSymbology
        let payload: String?
        let confidence: Float

        /// The decoded payload, nil when missing or empty
        var nonEmptyPayload: String? {
            payload.flatMap { $0.isEmpty ? nil : $0 }
        }

        /// Not a QR or micro QR code
        var isOneDimensional: Bool {
            symbology != .qr && symbology != .microQR
        }
    }

    static func barcodeHits(_ observations: [VNBarcodeObservation]?) -> [BarcodeHit] {
        (observations ?? []).map {
            BarcodeHit(symbology: $0.symbology, payload: $0.payloadStringValue, confidence: $0.confidence)
        }
    }

    /// QR codes with a payload, first occurrence of each payload, in observation order
    static func qrItems(from hits: [BarcodeHit]) -> [RecognitionItem] {
        var seen = Set<String>()
        return hits.compactMap { hit in
            guard hit.symbology == .qr, let payload = hit.nonEmptyPayload, seen.insert(payload).inserted else {
                return nil
            }
            return RecognitionItem(type: .qrCode, payload: payload, confidence: hit.confidence, symbology: "QR")
        }
    }

    /// 1D barcodes with a payload, first occurrence of each symbology and payload, in observation order
    static func barcodeItems(from hits: [BarcodeHit]) -> [RecognitionItem] {
        var seen = Set<String>()
        return hits.compactMap { hit in
            guard hit.isOneDimensional, let payload = hit.nonEmptyPayload,
                  seen.insert("\(hit.symbology.rawValue):\(payload)").inserted else {
                return nil
            }
            return RecognitionItem(
                type: .barcode, payload: payload, confidence: hit.confidence,
                symbology: friendlySymbologyName(for: hit.symbology)
            )
        }
    }

    // MARK: - 1D Barcode Recognition

    public static let oneDimensionalBarcodeSymbologies: [VNBarcodeSymbology] = [
        .code128,
        .code39,
        .code39Checksum,
        .code39FullASCII,
        .code39FullASCIIChecksum,
        .code93,
        .code93i,
        .ean13,
        .ean8,
        .upce,
        .codabar,
        .i2of5,
        .i2of5Checksum,
        .itf14
    ]

    /// Detects and decodes 1D barcodes in the provided CGImage using Apple Vision.
    public func recognizeBarcodes(in image: CGImage) throws -> [RecognitionItem] {
        guard Self.hasPixels(image) else { return [] }
        let request = VNDetectBarcodesRequest()
        request.symbologies = RecognitionService.oneDimensionalBarcodeSymbologies

        try performRequests([request], on: image)
        return Self.barcodeItems(from: Self.barcodeHits(request.results))
    }

    /// Display names of the supported symbologies
    private static let friendlySymbologyNames: [VNBarcodeSymbology: String] = [
        .code128: "Code 128",
        .code39: "Code 39", .code39Checksum: "Code 39", .code39FullASCII: "Code 39", .code39FullASCIIChecksum: "Code 39",
        .code93: "Code 93", .code93i: "Code 93",
        .ean13: "EAN-13",
        .ean8: "EAN-8",
        .upce: "UPC-E",
        .codabar: "Codabar",
        .i2of5: "Interleaved 2 of 5", .i2of5Checksum: "Interleaved 2 of 5",
        .itf14: "ITF-14",
        .qr: "QR"
    ]

    /// Maps a Vision barcode symbology to a user-friendly display string.
    public func friendlySymbologyName(for symbology: VNBarcodeSymbology) -> String {
        Self.friendlySymbologyName(for: symbology)
    }

    static func friendlySymbologyName(for symbology: VNBarcodeSymbology) -> String {
        friendlySymbologyNames[symbology] ?? symbology.rawValue
    }

    // MARK: - OCR Text Recognition

    public static let defaultOCRLanguages: [String] = ["en-US", "pl-PL"]

    /// Extracts recognized text from a CGImage, prioritizing English and Polish.
    public func recognizeText(
        in image: CGImage,
        languages: [String] = RecognitionService.defaultOCRLanguages
    ) throws -> [RecognitionItem] {
        guard Self.hasPixels(image) else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true

        try performRequests([request], on: image)
        return Self.textItems(from: request.results, width: image.width, height: image.height)
    }

    /// Text items of the observations in natural reading order: rows top-to-bottom, then left-to-right.
    /// Boxes are converted to pixels so row grouping does not depend on the image aspect ratio.
    static func textItems(from observations: [VNRecognizedTextObservation]?, width: Int, height: Int) -> [RecognitionItem] {
        let results = observations ?? []
        let pixelBoxes = results.map {
            VNImageRectForNormalizedRect($0.boundingBox, width, height)
        }
        return readingOrder(of: pixelBoxes).compactMap { index in
            results[index].topCandidates(1).first.flatMap {
                textItem(string: $0.string, confidence: $0.confidence)
            }
        }
    }

    /// The image has a positive size
    static func hasPixels(_ image: CGImage) -> Bool {
        image.width > 0 && image.height > 0
    }

    /// A text item for a recognized string, nil when it is only whitespace
    static func textItem(string: String, confidence: Float) -> RecognitionItem? {
        guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return RecognitionItem(type: .text, payload: string, confidence: confidence, symbology: nil)
    }


    /// Returns the indices of `boxes` (y-up coordinates, e.g. Vision pixel rects) in reading order.
    /// Boxes are grouped into rows by vertical overlap with the row's first (topmost) box, rows are
    /// ordered top-to-bottom and boxes within a row left-to-right. Unlike a fixed normalized-height
    /// threshold this is transitive and independent of how tall the image is.
    public static func readingOrder(of boxes: [CGRect]) -> [Int] {
        let byTop = boxes.indices.sorted { a, b in
            let ra = boxes[a], rb = boxes[b]
            if ra.midY != rb.midY { return ra.midY > rb.midY }
            return ra.minX < rb.minX
        }

        var rows: [(anchor: CGRect, members: [Int])] = []
        for index in byTop {
            let box = boxes[index]
            if let last = rows.last, isSameLine(box, last.anchor) {
                rows[rows.count - 1].members.append(index)
                continue
            }
            rows.append((anchor: box, members: [index]))
        }

        return rows.flatMap { row in
            row.members.sorted { boxes[$0].minX < boxes[$1].minX }
        }
    }

    /// Same line when either box's vertical centre falls inside the other's extent
    static func isSameLine(_ box: CGRect, _ anchor: CGRect) -> Bool {
        (box.midY >= anchor.minY && box.midY <= anchor.maxY)
            || (anchor.midY >= box.minY && anchor.midY <= box.maxY)
    }

    private static let allBarcodeSymbologies: [VNBarcodeSymbology] = [.qr] + oneDimensionalBarcodeSymbologies

    // MARK: - Unified Recognition Action

    /// Inspects the image and automatically picks the appropriate recognition mode:
    /// Prioritizes QR Codes, then 1D Barcodes, and falls back to OCR Text extraction.
    public func recognizeUnified(in image: CGImage) throws -> RecognitionItem? {
        guard Self.hasPixels(image) else { return nil }

        // 1. Single-pass detection for QR Codes and 1D Barcodes
        let barcodeRequest = VNDetectBarcodesRequest()
        barcodeRequest.symbologies = Self.allBarcodeSymbologies

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([barcodeRequest])

        if let barcode = Self.preferredBarcodeItem(in: Self.barcodeHits(barcodeRequest.results)) {
            return barcode
        }

        // 2. Fallback to OCR Text Extraction
        return Self.combinedTextItem(try recognizeText(in: image))
    }

    /// The first QR code, else the first 1D barcode
    static func preferredBarcodeItem(in hits: [BarcodeHit]) -> RecognitionItem? {
        qrItems(from: hits).first ?? barcodeItems(from: hits).first
    }

    /// All text lines joined by newlines with their average confidence, nil when there is no text
    static func combinedTextItem(_ textItems: [RecognitionItem]) -> RecognitionItem? {
        guard !textItems.isEmpty else { return nil }
        let combinedText = textItems.map { $0.payload }.joined(separator: "\n")
        let avgConfidence = textItems.reduce(0.0) { $0 + $1.confidence } / Float(textItems.count)
        return RecognitionItem(
            type: .text,
            payload: combinedText,
            confidence: avgConfidence,
            symbology: nil
        )
    }

    /// Asynchronously runs unified recognition on a background queue.
    public func recognizeUnifiedAsync(
        in image: CGImage,
        completion: @escaping (Result<RecognitionItem?, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let item = try self.recognizeUnified(in: image)
                DispatchQueue.main.async {
                    completion(.success(item))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Copies a recognized item payload to the system pasteboard.
    @discardableResult
    public func copyPayloadToPasteboard(_ item: RecognitionItem) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.setString(item.payload, forType: .string)
    }
}
