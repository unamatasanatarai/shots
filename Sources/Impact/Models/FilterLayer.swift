import Foundation
import CoreGraphics
import AppKit
import Vision
import CoreImage

public final class FilterLayer: AnnotationLayer {
    public let id: UUID
    public var type: LayerType { filterMode == .spotlight ? .spotlight : .blur }
    public var zIndex: Int
    public var isVisible: Bool = true
    public var color: String = "#FFFFFF"
    public var strokeWidth: CGFloat = 4.0 {
        didSet { _cachedBoundingBox = nil }
    }
    public var cornerRadius: CGFloat = 6.0 {
        didSet { _cachedBoundingBox = nil }
    }

    public var rects: [CGRect] {
        didSet { _cachedBoundingBox = nil }
    }
    public var filterMode: FilterMode // .gaussian, .pixelate, .spotlight
    public var intensity: CGFloat
    public var isTextOnlyMode: Bool = false // Vision OCR toggle
    public var detectedTextRects: [CGRect] = []
    public var selectedRectIndex: Int? = nil

    private var _cachedBoundingBox: CGRect?

    public init(
        id: UUID = UUID(),
        rects: [CGRect] = [],
        filterMode: FilterMode = .spotlight,
        intensity: CGFloat = 6.0,
        isTextOnlyMode: Bool = false,
        selectedRectIndex: Int? = nil,
        zIndex: Int = -10, // Destructive / Masking layers drawn under vector annotations
        color: String = "#FFFFFF",
        strokeWidth: CGFloat = 4.0,
        cornerRadius: CGFloat = 6.0
    ) {
        self.id = id
        self.rects = rects
        self.filterMode = filterMode
        self.intensity = intensity
        self.isTextOnlyMode = isTextOnlyMode
        self.selectedRectIndex = selectedRectIndex
        self.zIndex = zIndex
        self.color = color
        self.strokeWidth = strokeWidth
        self.cornerRadius = cornerRadius
    }

    public func getBoundingBox() -> CGRect {
        if let cached = _cachedBoundingBox { return cached }
        guard !rects.isEmpty else { return .zero }
        var union = rects[0]
        for r in rects.dropFirst() {
            union = union.union(r)
        }
        let padding = strokeWidth / 2.0 + 8.0
        let box = union.insetBy(dx: -padding, dy: -padding)
        _cachedBoundingBox = box
        return box
    }

    public func contains(point: CGPoint) -> Bool {
        guard getBoundingBox().contains(point) else { return false }
        return rectIndex(at: point) != nil
    }

    /// Returns the index of the rectangle whose boundary catchment area (10px) contains the point.
    /// The hollow center returns nil to prevent moving by grabbing the center.
    public func rectIndex(at point: CGPoint) -> Int? {
        let catchment: CGFloat = max(10.0, strokeWidth + 6.0)
        for (idx, r) in rects.enumerated().reversed() where ringContains(r, point: point, catchment: catchment) {
            return idx
        }
        return nil
    }

    /// 8 handle points per rectangle (matching RectangleLayer rules)
    public func getHandlePoints() -> [CGPoint] {
        rects.flatMap(Self.handlePoints(of:))
    }

    /// The 8 handle points of `r`, clockwise from the top-left corner
    static func handlePoints(of r: CGRect) -> [CGPoint] {
        let minX = r.minX, midX = r.midX, maxX = r.maxX
        let minY = r.minY, midY = r.midY, maxY = r.maxY
        return [
            CGPoint(x: minX, y: minY), // 0: Top-Left
            CGPoint(x: midX, y: minY), // 1: Top-Center
            CGPoint(x: maxX, y: minY), // 2: Top-Right
            CGPoint(x: maxX, y: midY), // 3: Mid-Right
            CGPoint(x: maxX, y: maxY), // 4: Bottom-Right
            CGPoint(x: midX, y: maxY), // 5: Bottom-Center
            CGPoint(x: minX, y: maxY), // 6: Bottom-Left
            CGPoint(x: minX, y: midY)  // 7: Mid-Left
        ]
    }

    /// The selected rect, when the selection index is valid
    var selectedRect: CGRect? {
        guard let idx = selectedRectIndex, rects.indices.contains(idx) else { return nil }
        return rects[idx]
    }

    public func getHandlePointsForSelected() -> [CGPoint] {
        selectedRect.map(Self.handlePoints(of:)) ?? getHandlePoints()
    }

    public func hitTestHandle(point: CGPoint, radius: CGFloat = 8.0) -> Int? {
        guard getBoundingBox().insetBy(dx: -12, dy: -12).contains(point) else { return nil }
        // No side effects: hover calls this; the press selects the rect (index / 8)
        return firstHandle(getHandlePoints(), near: point, radius: max(radius, 10.0))
    }

    public func move(by delta: CGPoint) {
        if let idx = movingRectIndex {
            moveRect(at: idx, by: delta)
        } else {
            moveAllRects(by: delta)
        }
        _cachedBoundingBox = nil
    }

    /// The rect a move drags: the selected one, else the last; nil when that index is out of range
    var movingRectIndex: Int? {
        let idx = selectedRectIndex ?? (rects.count - 1)
        return rects.indices.contains(idx) ? idx : nil
    }

    /// Moves one rect, and the text found inside it
    private func moveRect(at idx: Int, by delta: CGPoint) {
        let moved = rects[idx]
        rects[idx].origin.x += delta.x
        rects[idx].origin.y += delta.y
        // Text found inside the moved area moves with it
        detectedTextRects = detectedTextRects.map { moved.intersects($0) ? $0.offsetBy(dx: delta.x, dy: delta.y) : $0 }
    }

    /// Moves every rect and all the text found
    private func moveAllRects(by delta: CGPoint) {
        for i in 0..<rects.count {
            rects[i].origin.x += delta.x
            rects[i].origin.y += delta.y
        }
        detectedTextRects = detectedTextRects.map { $0.offsetBy(dx: delta.x, dy: delta.y) }
    }

    public func updateHandle(index: Int, to point: CGPoint) {
        let handlesPerRect = 8
        let rectIndex = index / handlesPerRect
        guard rectIndex < rects.count else { return }
        rects[rectIndex] = Self.resized(rects[rectIndex], handle: index % handlesPerRect, to: point)
    }

    /// The corner opposite handle `subIndex` (0 top-left, clockwise to 7 mid-left), which stays put while resizing
    static func anchorCorner(of rect: CGRect, handle subIndex: Int) -> CGPoint {
        switch subIndex {
        case 2, 3: return CGPoint(x: rect.minX, y: rect.maxY)
        case 4, 5: return CGPoint(x: rect.minX, y: rect.minY)
        case 6, 7: return CGPoint(x: rect.maxX, y: rect.minY)
        default: return CGPoint(x: rect.maxX, y: rect.maxY) // 0, 1
        }
    }

    /// `rect` resized by dragging handle `subIndex` to `point`: edge handles change one axis, corners both,
    /// each changed side at least 4 points long
    static func resized(_ rect: CGRect, handle subIndex: Int, to point: CGPoint) -> CGRect {
        let opp = anchorCorner(of: rect, handle: subIndex)
        let newX = min(point.x, opp.x)
        let newW = max(4.0, abs(point.x - opp.x))
        let newY = min(point.y, opp.y)
        let newH = max(4.0, abs(point.y - opp.y))
        switch subIndex {
        case 1, 5: return CGRect(x: rect.minX, y: newY, width: rect.width, height: newH)
        case 3, 7: return CGRect(x: newX, y: rect.minY, width: newW, height: rect.height)
        default: return CGRect(x: newX, y: newY, width: newW, height: newH)
        }
    }

    public func draw(in context: CGContext, scale: CGFloat) {
        context.saveGState()

        if filterMode == .spotlight {
            // Subtle natural shadow for depth and crispness matching RectangleLayer
            context.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 2.5, color: NSColor.black.withAlphaComponent(0.25).cgColor)
            let strokeCGColor = FastColor.shared.cgColor(hex: color.isEmpty ? "#FFFFFF" : color)
            context.setStrokeColor(strokeCGColor)
            context.setLineWidth(strokeWidth)

            // Each outline stroked on its own, so the shadows of overlapping areas do not merge
            for path in rects.compactMap({ Self.roundedPath($0, cornerRadius: cornerRadius) }) {
                context.addPath(path)
                context.strokePath()
            }
        }
        // Blur and pixelate filters have zero outline. Never outline.

        context.restoreGState()
    }

    public func applyFilter(to originalImage: CGImage, canvasBounds: CGRect, in context: CGContext) {
        switch filterMode {
        case .spotlight:
            drawSpotlightMask(canvasBounds: canvasBounds, in: context)

        case .gaussian, .pixelate:
            drawBlurOrPixelate(originalImage: originalImage, canvasBounds: canvasBounds, in: context)
        }
    }

    // MARK: - Performance Caching

    /// A filtered image of `rect` (in image coordinates). Rects are filtered with a margin, so nudging or
    /// slightly resizing an area reuses the cached result instead of re-running the filter.
    private struct FilterCacheEntry {
        let rect: CGRect
        let mode: FilterMode
        let intensity: CGFloat
        let source: CGImage // the image filtered (a crop replaces the document image)
        let image: CGImage
    }
    private var filterCache: [FilterCacheEntry] = []

    /// Drops cached results filtered from other images, so a replaced (cropped) image is not kept alive
    public func dropCachedFilters(notFrom image: CGImage) {
        filterCache.removeAll { $0.source !== image }
    }

    /// Number of cached results that were filtered from `image` (tests)
    func cachedFilterCount(from image: CGImage) -> Int {
        filterCache.filter { $0.source === image }.count
    }
    private static let filterCacheLimit = 8
    private static let filterCacheByteBudget = 64 * 1024 * 1024

    /// Bytes held by cached filter results (tests)
    var cachedFilterBytes: Int { filterCache.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height } }

    private static let colorSpaceSRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let spotlightDarkMaskColor = CGColor(gray: 0.0, alpha: 0.50)

    // MARK: - Multi-Spotlight Masking Logic (Section 6)

    /// Darkens the canvas outside the spotlight holes. Drawn as a path: no canvas-sized mask bitmap.
    private func drawSpotlightMask(canvasBounds: CGRect, in context: CGContext) {
        guard canvasBounds.width > 0 && canvasBounds.height > 0 else { return }
        let holes = Self.holesPath(rects, cornerRadius: cornerRadius)

        context.saveGState()
        context.setFillColor(Self.spotlightDarkMaskColor)
        if Self.hasOverlap(rects) {
            // Even-odd would re-darken where holes overlap: punch the holes out of a transparency layer instead
            context.beginTransparencyLayer(in: canvasBounds, auxiliaryInfo: nil)
            context.fill(canvasBounds)
            context.setBlendMode(.clear)
            context.addPath(holes)
            context.fillPath()
            context.endTransparencyLayer()
        } else {
            let path = CGMutablePath()
            path.addRect(canvasBounds)
            path.addPath(holes)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
        }
        context.restoreGState()
    }

    /// The rounded outline of `r` (radius clamped to half its shorter side); nil for an empty rect
    static func roundedPath(_ r: CGRect, cornerRadius: CGFloat) -> CGPath? {
        guard r.width > 0 && r.height > 0 else { return nil }
        let effectiveRadius = max(0.0, min(cornerRadius, min(r.width / 2.0, r.height / 2.0)))
        return CGPath(roundedRect: r, cornerWidth: effectiveRadius, cornerHeight: effectiveRadius, transform: nil)
    }

    /// The spotlight holes, one rounded subpath per non-empty rect
    static func holesPath(_ rects: [CGRect], cornerRadius: CGFloat) -> CGPath {
        let holes = CGMutablePath()
        for r in rects {
            if let hole = roundedPath(r, cornerRadius: cornerRadius) {
                holes.addPath(hole)
            }
        }
        return holes
    }

    static func hasOverlap(_ rects: [CGRect]) -> Bool {
        guard rects.count > 1 else { return false }
        for i in 0..<(rects.count - 1) {
            for j in (i + 1)..<rects.count where rects[i].intersects(rects[j]) {
                return true
            }
        }
        return false
    }

    // MARK: - Blur & Pixelate Filter

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])

    /// Releases Core Image's GPU caches (when the editor closes)
    public static func clearSharedCaches() {
        sharedCIContext.clearCaches()
    }

    private func drawBlurOrPixelate(originalImage: CGImage, canvasBounds: CGRect, in context: CGContext) {
        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(originalImage.width), height: CGFloat(originalImage.height))

        for rect in filterTargetRects {
            guard let intersect = Self.filterableArea(of: rect, in: imageBounds),
                  let entry = filteredImage(covering: intersect, of: originalImage, imageBounds: imageBounds) else { continue }
            drawFiltered(entry, clippedTo: intersect, in: context)
        }
    }

    /// The areas to filter: the text found inside the rects in text-only mode (once found), else the rects
    var filterTargetRects: [CGRect] {
        isTextOnlyMode && !detectedTextRects.isEmpty ? detectedTextRects : rects
    }

    /// The part of `rect` inside the image; nil when it is too thin (2 points or less) to filter
    static func filterableArea(of rect: CGRect, in imageBounds: CGRect) -> CGRect? {
        let intersect = rect.intersection(imageBounds)
        guard intersect.width > 2 && intersect.height > 2 else { return nil }
        return intersect
    }

    /// Draws a cached filter result clipped to the rounded `area`
    private func drawFiltered(_ entry: FilterCacheEntry, clippedTo area: CGRect, in context: CGContext) {
        context.saveGState()

        let effectiveRadius = max(0.0, min(6.0, min(area.width / 2.0, area.height / 2.0)))
        let clipPath = CGPath(roundedRect: area, cornerWidth: effectiveRadius, cornerHeight: effectiveRadius, transform: nil)
        context.addPath(clipPath)
        context.clip()

        // In CoreGraphics CGImage, row 0 is at the top (y=0), as in canvas coordinates:
        // the cached rect maps 1:1 onto the canvas. Draw it right-side up in the flipped context.
        context.translateBy(x: entry.rect.origin.x, y: entry.rect.origin.y + entry.rect.height)
        context.scaleBy(x: 1.0, y: -1.0)
        context.interpolationQuality = (filterMode == .pixelate) ? .none : .high
        context.draw(entry.image, in: CGRect(x: 0, y: 0, width: entry.rect.width, height: entry.rect.height))

        // Blur tool has zero outline. Never outline.

        context.restoreGState()
    }

    /// Returns a cached filtered image whose rect contains `area`, filtering a padded rect on a miss
    private func filteredImage(covering area: CGRect, of originalImage: CGImage, imageBounds: CGRect) -> FilterCacheEntry? {
        takeCachedEntry(covering: area, of: originalImage) ?? newFilteredEntry(covering: area, of: originalImage, imageBounds: imageBounds)
    }

    /// Filters a padded rect around `area` and caches the result; nil when it cannot be cropped or filtered
    private func newFilteredEntry(covering area: CGRect, of originalImage: CGImage, imageBounds: CGRect) -> FilterCacheEntry? {
        let padded = Self.paddedFilterRect(around: area, in: imageBounds)
        guard let crop = Self.crop(originalImage, to: padded),
              let image = filtered(crop, size: padded.size, colorSpace: Self.workingColorSpace(of: originalImage)) else { return nil }

        let entry = FilterCacheEntry(rect: padded, mode: filterMode, intensity: intensity, source: originalImage, image: image)
        storeInCache(entry)
        return entry
    }

    /// The most recent cached result for this image, mode and intensity whose rect contains `area`, moved to the
    /// back of the cache (most recently used)
    private func takeCachedEntry(covering area: CGRect, of originalImage: CGImage) -> FilterCacheEntry? {
        guard let hit = filterCache.lastIndex(where: { $0.source === originalImage && $0.mode == filterMode && $0.intensity == intensity && $0.rect.contains(area) }) else {
            return nil
        }
        let entry = filterCache.remove(at: hit)
        filterCache.append(entry)
        return entry
    }

    /// Adds a result: a newer result covering an older one makes it useless; then keeps the total within a
    /// byte budget (8 entries of a large blur on a Retina capture could otherwise hold hundreds of MB)
    private func storeInCache(_ entry: FilterCacheEntry) {
        filterCache.removeAll { $0.source === entry.source && $0.mode == entry.mode && $0.intensity == entry.intensity && entry.rect.contains($0.rect) }
        filterCache.append(entry)
        while filterCache.count > Self.filterCacheLimit || (filterCache.count > 1 && cachedFilterBytes > Self.filterCacheByteBudget) {
            filterCache.removeFirst()
        }
    }

    /// `area` grown by a margin (so small moves and resizes reuse the result), in whole pixels inside the image
    static func paddedFilterRect(around area: CGRect, in imageBounds: CGRect) -> CGRect {
        let margin = max(32.0, min(area.width, area.height) * 0.15)
        return area.insetBy(dx: -margin, dy: -margin).intersection(imageBounds).integral.intersection(imageBounds)
    }

    /// The pixels of `image` in `rect`; nil when the rect is less than a pixel either way
    static func crop(_ image: CGImage, to rect: CGRect) -> CGImage? {
        guard rect.width >= 1, rect.height >= 1 else { return nil }
        return image.cropping(to: rect)
    }

    /// The image's own RGB color space, else sRGB
    static func workingColorSpace(of image: CGImage) -> CGColorSpace {
        image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? colorSpaceSRGB
    }

    /// The filtered crop at `size`: pixelated or blurred
    private func filtered(_ crop: CGImage, size: CGSize, colorSpace: CGColorSpace) -> CGImage? {
        filterMode == .pixelate
            ? Self.pixelated(crop, size: size, blockSize: max(4.0, intensity), colorSpace: colorSpace)
            : Self.blurred(crop, size: size, radius: max(2.0, intensity), colorSpace: colorSpace)
    }

    /// Mosaic pixelation: the crop downscaled by `blockSize` (drawn back up with nearest neighbor)
    static func pixelated(_ crop: CGImage, size: CGSize, blockSize: CGFloat, colorSpace: CGColorSpace) -> CGImage? {
        downscale(crop, width: max(1, Int(size.width / blockSize)), height: max(1, Int(size.height / blockSize)), colorSpace: colorSpace, quality: .none)
    }

    /// Gaussian blur using CoreImage, with a downscale/upscale fallback
    static func blurred(_ crop: CGImage, size: CGSize, radius: CGFloat, colorSpace: CGColorSpace, filterName: String = "CIGaussianBlur") -> CGImage? {
        coreImageBlurred(crop, size: size, radius: radius, filterName: filterName)
            ?? downscale(crop, width: max(1, Int(size.width / 8.0)), height: max(1, Int(size.height / 8.0)), colorSpace: colorSpace, quality: .low)
    }

    /// The crop blurred by the Core Image filter `filterName`; nil when there is no such filter or it fails
    static func coreImageBlurred(_ crop: CGImage, size: CGSize, radius: CGFloat, filterName: String) -> CGImage? {
        guard let blurFilter = CIFilter(name: filterName) else { return nil }
        blurFilter.setValue(CIImage(cgImage: crop).clampedToExtent(), forKey: kCIInputImageKey)
        blurFilter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let output = blurFilter.outputImage else { return nil }
        return sharedCIContext.createCGImage(output, from: CGRect(x: 0, y: 0, width: size.width, height: size.height))
    }

    private static func downscale(_ image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace, quality: CGInterpolationQuality) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = quality
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    // MARK: - Vision OCR Text-Only Identification (Section 3)

    public func performVisionTextDetection(in image: CGImage, completion: @escaping () -> Void) {
        guard isTextOnlyMode else {
            completion()
            return
        }

        // Read on the calling (main) thread: the rects may change while recognition runs
        let areaRects = rects
        let imageSize = CGSize(width: image.width, height: image.height)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.recognizeText(in: image, imageSize: imageSize, within: areaRects, completion: completion)
        }
    }

    /// Runs text recognition on `image` (off the main thread), then applies the result and calls `completion` on main
    private func recognizeText(in image: CGImage, imageSize: CGSize, within areaRects: [CGRect], completion: @escaping () -> Void) {
        let request = VNRecognizeTextRequest { request, error in
            let detected = FilterLayer.detectedTextRects(from: request, error: error, imageSize: imageSize, within: areaRects)
            DispatchQueue.main.async {
                self.applyDetectedText(detected)
                completion()
            }
        }

        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([request])
    }

    /// Stores the recognized text rects; nil (recognition failed) keeps the text found before
    func applyDetectedText(_ detected: [CGRect]?) {
        if let detected = detected { detectedTextRects = detected }
    }

    /// The recognized text rects (image pixels) that touch `areas`; nil when recognition failed
    static func detectedTextRects(from request: VNRequest, error: Error?, imageSize: CGSize, within areas: [CGRect]) -> [CGRect]? {
        guard let observations = request.results as? [VNRecognizedTextObservation], error == nil else { return nil }
        return textRects(normalizedBoxes: observations.map { $0.boundingBox }, imageSize: imageSize, within: areas)
    }

    /// Vision's normalized bottom-left boxes converted to image pixels (top-left origin), keeping those that
    /// touch any of `areas`
    static func textRects(normalizedBoxes boxes: [CGRect], imageSize: CGSize, within areas: [CGRect]) -> [CGRect] {
        var detected: [CGRect] = []
        for box in boxes {
            let textRect = CGRect(
                x: box.minX * imageSize.width,
                y: (1.0 - box.maxY) * imageSize.height,
                width: box.width * imageSize.width,
                height: box.height * imageSize.height
            )
            if areas.contains(where: { $0.intersects(textRect) }) {
                detected.append(textRect)
            }
        }
        return detected
    }

    public func clone(withID newID: UUID) -> AnnotationLayer {
        let copy = FilterLayer(
            id: newID,
            rects: rects,
            filterMode: filterMode,
            intensity: intensity,
            isTextOnlyMode: isTextOnlyMode,
            selectedRectIndex: selectedRectIndex,
            zIndex: zIndex,
            color: color,
            strokeWidth: strokeWidth,
            cornerRadius: cornerRadius
        )
        copy.detectedTextRects = detectedTextRects
        // Entries are immutable CGImages keyed by source image: sharing them saves undo/redo and clipboard
        // snapshots from re-running the blur on the next draw
        copy.filterCache = filterCache
        return copy
    }
}
