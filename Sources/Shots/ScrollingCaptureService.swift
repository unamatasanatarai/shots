import Cocoa
import CoreGraphics

/// A frame's pixel bytes, copied out of its data provider once
struct FramePixels {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    private let data: CFData?

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        bytesPerRow = image.bytesPerRow
        data = image.dataProvider?.data
    }

    var bytes: UnsafePointer<UInt8>? { data.flatMap { CFDataGetBytePtr($0) } }
    var length: Int { data.map { CFDataGetLength($0) } ?? 0 }
}

/// Two frames of equal width whose pixel bytes are compared for scroll detection
struct FramePair {
    let ptr1: UnsafePointer<UInt8>
    let bpr1: Int
    let len1: Int
    let ptr2: UnsafePointer<UInt8>
    let bpr2: Int
    let len2: Int
    let width: Int
    let height: Int

    /// nil when either frame has no pixel bytes. Width and height are taken from the first frame.
    init?(_ frame1: FramePixels, _ frame2: FramePixels) {
        guard let ptr1 = frame1.bytes, let ptr2 = frame2.bytes else { return nil }
        self.ptr1 = ptr1
        self.ptr2 = ptr2
        bpr1 = frame1.bytesPerRow
        bpr2 = frame2.bytesPerRow
        len1 = frame1.length
        len2 = frame2.length
        width = frame1.width
        height = frame1.height
    }

    /// Compares every row in full: sparse content (a few words on a plain background) that
    /// moved would slip through a sampling grid and the scrolled frame would be dropped
    func isIdentical() -> Bool {
        let rowBytes = width * 4
        guard width > 0 && height > 0, rowsAddressable(rowBytes: rowBytes) else { return false }
        return !(0..<height).contains { y in memcmp(ptr1 + y * bpr1, ptr2 + y * bpr2, rowBytes) != 0 }
    }

    /// Both buffers hold `height` rows of at least `rowBytes` bytes
    func rowsAddressable(rowBytes: Int) -> Bool {
        bpr1 >= rowBytes && bpr2 >= rowBytes
            && (height - 1) * bpr1 + rowBytes <= len1 && (height - 1) * bpr2 + rowBytes <= len2
    }

    /// Average per-sample RGB difference between frame1 moved up by `shift` and frame2, sampled on a grid
    func sampledDifference(forShift s: Int, window: ScrollingCaptureService.SearchWindow) -> Double {
        let overlapHeight = height - s
        var totalDiff: Int64 = 0
        var sampleCount = 0
        let rowStep = max(1, overlapHeight / 30)
        for y in stride(from: 0, to: overlapHeight, by: rowStep) {
            let row = rowDifference(row1: (y + s) * bpr1, row2: y * bpr2, window: window)
            totalDiff += row.total
            sampleCount += row.samples
        }
        return Self.average(totalDiff, over: sampleCount)
    }

    private func rowDifference(row1: Int, row2: Int, window: ScrollingCaptureService.SearchWindow) -> (total: Int64, samples: Int) {
        var total: Int64 = 0
        var samples = 0
        for x in stride(from: window.colStart, to: window.colEnd, by: window.colStep) {
            if let d = pixelDifference(at: row1 + x * 4, row2 + x * 4) {
                total += Int64(d)
                samples += 1
            }
        }
        return (total, samples)
    }

    /// Sum of the absolute differences of the first three channels, nil when either index is out of bounds
    func pixelDifference(at idx1: Int, _ idx2: Int) -> Int32? {
        guard idx1 + 2 < len1 && idx2 + 2 < len2 else { return nil }
        let d0 = abs(Int32(ptr1[idx1]) - Int32(ptr2[idx2]))
        let d1 = abs(Int32(ptr1[idx1 + 1]) - Int32(ptr2[idx2 + 1]))
        let d2 = abs(Int32(ptr1[idx1 + 2]) - Int32(ptr2[idx2 + 2]))
        return d0 + d1 + d2
    }

    static func average(_ total: Int64, over count: Int) -> Double {
        count > 0 ? (Double(total) / Double(count)) : Double.greatestFiniteMagnitude
    }
}

/// Builds a scrolling capture incrementally: each frame contributes only its newly revealed rows,
/// copied out immediately, so captured frames can be released as soon as they are compared.
/// Rows are appended to one contiguous BGRA buffer that becomes the final image's backing store
/// without another copy, so peak memory stays ~1x the stitched image (not slices + composite).
final class ScrollStitcher {
    private let width: Int
    private let maxHeight: Int
    private let colorSpace: CGColorSpace
    private let bytesPerRow: Int
    private var buffer: NSMutableData?
    private(set) var height = 0
    /// Bytes the stitched image may occupy: the height cap alone lets a full-width 6K region reach ~480 MB,
    /// before the encoded file and clipboard copies pile on
    static let byteBudget = 256 * 1024 * 1024

    var isFull: Bool { height >= maxHeight }

    init(firstFrame: CGImage, maxHeight: Int) {
        self.width = firstFrame.width
        self.bytesPerRow = firstFrame.width * 4
        let rowsInBudget = bytesPerRow > 0 ? Self.byteBudget / bytesPerRow : maxHeight
        self.maxHeight = max(min(firstFrame.height, maxHeight), min(maxHeight, rowsInBudget))
        // Reserve the whole budget once: growing in steps reallocates, briefly holding old and new copies
        // (~2x peak). Untouched pages of the reservation are never committed.
        self.buffer = NSMutableData(capacity: self.maxHeight * bytesPerRow) ?? NSMutableData()
        self.colorSpace = Self.rgbColorSpace(of: firstFrame)
        appendRows(of: firstFrame, from: 0, count: firstFrame.height)
    }

    /// The frame's own RGB colour space, else sRGB (the buffer is always BGRA)
    static func rgbColorSpace(of image: CGImage) -> CGColorSpace {
        if let space = image.colorSpace, space.model == .rgb {
            return space
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    /// Appends the bottom `newRows` rows of the frame (the content scrolled into view)
    func append(_ frame: CGImage, newRows: Int) {
        let count = min(newRows, frame.height)
        appendRows(of: frame, from: frame.height - count, count: count)
    }

    private static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private func appendRows(of frame: CGImage, from sourceY: Int, count: Int) {
        guard let buffer = writableBuffer, let slice = slice(of: frame, from: sourceY, count: count) else { return }
        render(slice.crop, rows: slice.rows, into: buffer)
    }

    /// The buffer while rows can be written (nil after makeImage, or for a zero-width first frame)
    private var writableBuffer: NSMutableData? {
        width > 0 ? buffer : nil
    }

    /// The frame's rows from `sourceY` that still fit under the height cap; nil when none fit
    private func slice(of frame: CGImage, from sourceY: Int, count: Int) -> (crop: CGImage, rows: Int)? {
        let rows = min(count, maxHeight - height)
        let sliceWidth = min(width, frame.width)
        guard rows > 0, let crop = frame.cropping(to: CGRect(x: 0, y: sourceY, width: sliceWidth, height: rows)) else { return nil }
        return (crop, rows)
    }

    /// Grows the shared buffer and renders the crop (`rows` tall, at most `width` wide) straight into its tail,
    /// then counts the rows; a narrower crop is padded with white. Buffer and height stay unchanged when no
    /// context could be made.
    private func render(_ crop: CGImage, rows: Int, into buffer: NSMutableData) {
        let sliceWidth = crop.width
        let offset = buffer.length
        buffer.increaseLength(by: rows * bytesPerRow) // zero-filled
        let tail = buffer.mutableBytes.advanced(by: offset)
        guard let ctx = CGContext(
            data: tail, width: width, height: rows, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: Self.bitmapInfo
        ) else {
            buffer.length = offset
            return
        }
        if sliceWidth < width {
            ctx.setFillColor(CGColor(gray: 1.0, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: rows))
        }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: sliceWidth, height: rows))
        height += rows
    }

    /// Hands the buffer to the image; the stitcher cannot be appended to afterwards.
    func makeImage() -> CGImage? {
        guard height > 0, let buffer = buffer,
              let provider = CGDataProvider(data: buffer as CFData) else { return nil }
        self.buffer = nil
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: Self.bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

public final class ScrollingCaptureService {
    public static let shared = ScrollingCaptureService()

    /// The maximum allowed output height for scrolling captures (enforced at 20,000 px).
    public static let maxAllowedHeight: Int = 20_000

    public init() {}

    // MARK: - Overlap Detection

    /// Detects vertical scroll offset (pixels scrolled) between consecutive frames.
    /// Returns the number of new vertical pixels introduced in frame2, or nil if no valid shift found.
    public func detectVerticalOffset(between frame1: CGImage, and frame2: CGImage) -> Int {
        return detectVerticalOffset(between: FramePixels(frame1), and: FramePixels(frame2))
    }

    /// Same as above on pixel buffers fetched once, so a frame compared twice is copied only once
    /// `expectedShift` (pixels the synthetic scroll should have moved) breaks ties on periodic content
    /// (grids, list separators), where several shifts line up equally well; nil keeps the smallest best shift.
    func detectVerticalOffset(between frame1: FramePixels, and frame2: FramePixels, expectedShift: Int? = nil) -> Int {
        guard Self.areComparable(frame1, frame2) else { return frame2.height }
        guard let pair = FramePair(frame1, frame2) else { return frame1.height }
        return verticalOffset(in: pair, expectedShift: expectedShift)
    }

    /// Both frames have pixels and the same width
    static func areComparable(_ frame1: FramePixels, _ frame2: FramePixels) -> Bool {
        frame1.width > 0 && frame1.height > 0 && frame2.height > 0 && frame1.width == frame2.width
    }

    private func verticalOffset(in pair: FramePair, expectedShift: Int?) -> Int {
        // If frames are identical, shift is 0
        if pair.isIdentical() { return 0 }
        if pair.height <= 5 { return pair.height }
        return searchedShift(in: pair, expectedShift: expectedShift)
    }

    private func searchedShift(in pair: FramePair, expectedShift: Int?) -> Int {
        let window = SearchWindow(width: pair.width, height: pair.height)
        // 1. Exact full-row matching: finds the shift for sparse content that a sampling grid misses
        // 2. Tolerant sampled matching (content re-rendered slightly differently between frames)
        // Fallback: full frame height when no overlap is found
        return exactRowShift(in: pair, window: window, expectedShift: expectedShift)
            ?? sampledShift(in: pair, window: window)
            ?? pair.height
    }

    /// Where shifts are searched and which columns are compared
    struct SearchWindow: Equatable {
        let maxShift: Int
        let colStart: Int
        let colEnd: Int
        let colStep: Int

        init(width: Int, height: Int) {
            // Bounded search range: require meaningful overlap to prevent false matches at the boundary
            let minOverlap = max(1, min(40, height / 3))
            maxShift = max(1, min(height - minOverlap, max(500, height / 2)))
            // Horizontal sample bounds:
            // Inset by 10px on the left (gutter/line numbers) and 25px on the right (scrollbar thumb)
            colStart = (width >= 20) ? 10 : 0
            colEnd = (width >= 40) ? (width - 25) : width
            colStep = max(1, (colEnd - colStart) / 30)
        }
    }

    /// Best and worst average difference over the shifts tried so far
    struct ShiftScores {
        private(set) var best: Int?
        private(set) var minDifference = Double.greatestFiniteMagnitude
        private(set) var maxDifference = 0.0

        mutating func record(shift: Int, difference: Double) {
            if difference < minDifference {
                minDifference = difference
                best = shift
            }
            maxDifference = max(maxDifference, difference)
        }

        mutating func search<S: Sequence>(_ shifts: S, difference: (Int) -> Double) where S.Element == Int {
            for shift in shifts {
                record(shift: shift, difference: difference(shift))
            }
        }

        /// Coarse-to-fine search when maxShift is large for 3x faster alignment
        mutating func searchCoarseToFine(through maxShift: Int, difference: (Int) -> Double) {
            let step = 3
            search(stride(from: 1, through: maxShift, by: step), difference: difference)
            // Refine in a tight window around coarse best
            let coarseBest = best ?? 1
            let refine = max(1, coarseBest - step)...min(maxShift, coarseBest + step)
            search(refine.filter { $0 != coarseBest }, difference: difference)
        }

        /// Match validation: low average difference and distinct contrast against non-matching shifts
        var match: Int? {
            minDifference < 35.0 && (maxDifference - minDifference >= 2.0) ? best : nil
        }
    }

    private func sampledShift(in pair: FramePair, window: SearchWindow) -> Int? {
        var scores = ShiftScores()
        let difference = { (shift: Int) in pair.sampledDifference(forShift: shift, window: window) }
        if window.maxShift > 30 {
            scores.searchCoarseToFine(through: window.maxShift, difference: difference)
        } else {
            // Exact single-pixel precision search for small ranges
            scores.search(1...window.maxShift, difference: difference)
        }
        return scores.match
    }

    /// Hashes each row's pixels in [colStart, colEnd) and flags rows that carry content
    /// (not a single flat colour), so blank background rows cannot vote for a shift
    private func rowSignatures(
        ptr: UnsafePointer<UInt8>, bpr: Int, len: Int, height: Int, colStart: Int, colEnd: Int
    ) -> Signature? {
        let byteStart = colStart * 4
        let byteCount = (colEnd - colStart) * 4
        guard Self.rowsFit(height: height, bpr: bpr, byteStart: byteStart, byteCount: byteCount, len: len) else { return nil }
        var hashes = [Int](repeating: 0, count: height)
        var informative = [Bool](repeating: false, count: height)
        let raw = UnsafeRawPointer(ptr)
        for y in 0..<height {
            (hashes[y], informative[y]) = Self.rowSignature(at: raw + y * bpr + byteStart, byteCount: byteCount)
        }
        return (hashes, informative)
    }

    /// Every row's [byteStart, byteStart + byteCount) lies inside the buffer, and the span is not empty
    static func rowsFit(height: Int, bpr: Int, byteStart: Int, byteCount: Int, len: Int) -> Bool {
        byteCount > 0 && (height - 1) * bpr + byteStart + byteCount <= len
    }

    /// A row span's hash, and whether it carries content
    private static func rowSignature(at row: UnsafeRawPointer, byteCount: Int) -> (hash: Int, informative: Bool) {
        var hasher = Hasher()
        hasher.combine(bytes: UnsafeRawBufferPointer(start: row, count: byteCount))
        // A row is a single flat colour iff it equals itself shifted by one pixel
        return (hasher.finalize(), byteCount > 4 && memcmp(row, row + 4, byteCount - 4) != 0)
    }

    typealias Signature = (hashes: [Int], informative: [Bool])
    typealias ShiftCandidate = (shift: Int, matches: Int)

    /// Smallest-ambiguity exact shift: the shift where (nearly) every content row of the overlap
    /// matches byte-for-byte. Returns nil when no shift matches well enough (caller falls back
    /// to the tolerant sampled search).
    private func exactRowShift(in pair: FramePair, window: SearchWindow, expectedShift: Int?) -> Int? {
        // Flat frames (no content rows at all) carry no alignment information
        guard let sigs = signatures(of: pair, window: window), Self.hasContent(sigs.0, sigs.1) else { return nil }
        let candidates = Self.shiftCandidates(sigs.0, sigs.1, height: pair.height, maxShift: window.maxShift)
        return Self.pickShift(from: candidates, expectedShift: expectedShift)
    }

    /// Row signatures of both frames over the window's columns; nil when either cannot be read
    private func signatures(of pair: FramePair, window: SearchWindow) -> (Signature, Signature)? {
        let height = pair.height
        guard let sig1 = rowSignatures(ptr: pair.ptr1, bpr: pair.bpr1, len: pair.len1, height: height, colStart: window.colStart, colEnd: window.colEnd),
              let sig2 = rowSignatures(ptr: pair.ptr2, bpr: pair.bpr2, len: pair.len2, height: height, colStart: window.colStart, colEnd: window.colEnd) else {
            return nil
        }
        return (sig1, sig2)
    }

    /// Either frame has at least one content row
    static func hasContent(_ sig1: Signature, _ sig2: Signature) -> Bool {
        sig1.informative.contains(true) || sig2.informative.contains(true)
    }

    /// Every shift where (nearly) all content rows of the overlap line up, with its match count
    static func shiftCandidates(
        _ sig1: (hashes: [Int], informative: [Bool]), _ sig2: (hashes: [Int], informative: [Bool]),
        height: Int, maxShift: Int
    ) -> [ShiftCandidate] {
        sig1.hashes.withUnsafeBufferPointer { h1 in
        sig2.hashes.withUnsafeBufferPointer { h2 in
        sig1.informative.withUnsafeBufferPointer { i1 in
        sig2.informative.withUnsafeBufferPointer { i2 in
            let rows = RowSignatures(h1: h1, h2: h2, i1: i1, i2: i2)
            // Shift 0 too: the byte-identity check fails on any animated pixel (blinking caret, spinner,
            // flashing overlay scrollbar), yet the page did not move
            return (0...maxShift).compactMap { shift in rows.candidate(forShift: shift, height: height) }
        }
        }
        }
        }
    }

    /// Row hashes and content flags of both frames
    struct RowSignatures {
        let h1: UnsafeBufferPointer<Int>
        let h2: UnsafeBufferPointer<Int>
        let i1: UnsafeBufferPointer<Bool>
        let i2: UnsafeBufferPointer<Bool>

        /// Content rows of the overlap at `shift`, and how many of them match exactly
        func rowMatches(forShift shift: Int, height: Int) -> (considered: Int, matches: Int) {
            var considered = 0
            var matches = 0
            var y = 0
            let overlap = height - shift
            while y < overlap {
                let row = rowMatch(y + shift, y)
                considered += row.considered
                matches += row.matches
                y += 1
            }
            return (considered, matches)
        }

        /// Row `a` of frame 1 against row `b` of frame 2: counted when either carries content
        func rowMatch(_ a: Int, _ b: Int) -> (considered: Int, matches: Int) {
            guard i1[a] || i2[b] else { return (0, 0) }
            return (1, RowSignatures.count(h1[a] == h2[b]))
        }

        static func count(_ matched: Bool) -> Int {
            matched ? 1 : 0
        }

        func candidate(forShift shift: Int, height: Int) -> ShiftCandidate? {
            let counts = rowMatches(forShift: shift, height: height)
            return ScrollingCaptureService.isAligned(considered: counts.considered, matches: counts.matches)
                ? (shift, counts.matches) : nil
        }
    }

    /// Require at least two content rows and >= 95% of the content rows to line up
    static func isAligned(considered: Int, matches: Int) -> Bool {
        considered >= 2 && matches * 100 >= considered * 95
    }

    /// Chooses among the aligned shifts
    static func pickShift(from candidates: [ShiftCandidate], expectedShift: Int?) -> Int? {
        // No movement wins when it explains at least as much content as any real shift: at the bottom of a
        // periodic page (grid, ruled rows) every period multiple lines up too, but the page did not move
        if stillWins(candidates) {
            return 0
        }
        return shiftNearest(expectedShift, in: candidates) ?? mostMatchingShift(in: candidates)
    }

    /// Shift 0 is aligned and matches at least as many content rows as every positive shift
    static func stillWins(_ candidates: [ShiftCandidate]) -> Bool {
        let bestPositiveMatches = candidates.filter { $0.shift > 0 }.map(\.matches).max() ?? 0
        guard let still = candidates.first(where: { $0.shift == 0 }) else { return false }
        return still.matches >= bestPositiveMatches
    }

    /// The scroll that was actually posted decides between equally good periodic alignments, but only
    /// close to it: a shorter final scroll must not be pulled to a period multiple near `expected`
    /// (Match counts are not compared across shifts: a smaller shift has more overlap, so more matches.)
    static func shiftNearest(_ expectedShift: Int?, in candidates: [ShiftCandidate]) -> Int? {
        guard let expected = expectedShift, expected > 0 else { return nil }
        let near = candidates.filter { $0.shift > 0 && abs($0.shift - expected) <= expected / 2 }
        return near.min(by: { a, b in
            let da = abs(a.shift - expected), db = abs(b.shift - expected)
            return da != db ? da < db : a.matches > b.matches
        })?.shift
    }

    /// Prefer the alignment that explains the most content (smallest shift on ties)
    static func mostMatchingShift(in candidates: [ShiftCandidate]) -> Int? {
        var best: ShiftCandidate?
        for c in candidates where c.shift > 0 && c.matches > (best?.matches ?? 0) { best = c }
        return best?.shift
    }

    // MARK: - Frame Stitching & Height Clamping

    /// Stitches an array of captured frames into a single continuous vertical image.
    /// Strictly enforces maximum output height clamping at 20,000 px.
    public func stitchFrames(_ frames: [CGImage], maxHeight: Int = maxAllowedHeight) -> CGImage? {
        guard let firstFrame = frames.first else { return nil }
        if frames.count == 1 {
            return clampImageHeight(firstFrame, maxHeight: maxHeight)
        }

        let stitcher = ScrollStitcher(firstFrame: firstFrame, maxHeight: maxHeight)
        appendScrolledRows(of: frames[1...], after: firstFrame, to: stitcher)
        return stitcher.makeImage() ?? clampImageHeight(firstFrame, maxHeight: maxHeight)
    }

    /// Appends each frame's newly revealed rows (relative to the frame before it) until the stitcher is full
    private func appendScrolledRows(of frames: ArraySlice<CGImage>, after firstFrame: CGImage, to stitcher: ScrollStitcher) {
        var previous = FramePixels(firstFrame)
        for frame in frames {
            if stitcher.isFull { break }
            autoreleasepool {
                let current = FramePixels(frame)
                let shift = detectVerticalOffset(between: previous, and: current)
                previous = current
                // Identical frame: skip duplicate
                guard shift > 0 else { return }
                stitcher.append(frame, newRows: shift)
            }
        }
    }

    /// Enforces height clamping on any single image at maxAllowedHeight (20,000 px).
    public func clampImageHeight(_ image: CGImage, maxHeight: Int = maxAllowedHeight) -> CGImage {
        guard image.height > maxHeight else { return image }
        let cropRect = CGRect(x: 0, y: 0, width: image.width, height: maxHeight)
        return image.cropping(to: cropRect) ?? image
    }
}
