import Foundation
import AppKit
import CoreImage
import Vision

enum CaptureTests {
    @MainActor
    static func run(testRunner: (String, () throws -> Void) -> Void) {

        // MARK: - ScrollingCaptureService

        testRunner("Capture: ScrollStitcher - Colour Space, Narrow Frames, Full Buffer and Hand-off") {
            let rgb = rowImage(width: 8, height: 4) { _ in 10 }
            assert(ScrollStitcher.rgbColorSpace(of: rgb).model == .rgb, "An RGB frame keeps an RGB colour space")
            assert(ScrollStitcher.rgbColorSpace(of: rgb) === rgb.colorSpace, "An RGB frame keeps its own colour space")
            let gray = grayImage(width: 8, height: 4)
            assert(gray.colorSpace?.model == .monochrome, "Fixture must be grayscale")
            assert(isSRGB(ScrollStitcher.rgbColorSpace(of: gray)), "A non-RGB frame falls back to sRGB")

            // Gray first frame, then a narrower frame that must be padded with white
            let stitcher = ScrollStitcher(firstFrame: gray, maxHeight: 10)
            assert(stitcher.height == 4 && !stitcher.isFull, "First frame rows are appended")
            let narrow = rowImage(width: 4, height: 4) { _ in 0 }
            stitcher.append(narrow, newRows: 3)
            assert(stitcher.height == 7, "Only the new rows are appended, got \(stitcher.height)")
            stitcher.append(narrow, newRows: 10)
            assert(stitcher.height == 10 && stitcher.isFull, "Rows are capped at maxHeight, got \(stitcher.height)")
            stitcher.append(narrow, newRows: 2)
            assert(stitcher.height == 10, "A full stitcher ignores further rows")

            guard let image = stitcher.makeImage() else {
                assertionFailure("makeImage returned nil")
                return
            }
            assert(image.width == 8 && image.height == 10, "Stitched image keeps the first frame width")
            let bytes = pixelBytes(image)
            // Row 4 (first appended narrow row): left half black, right half padded white
            let row4 = 4 * 8 * 4
            assert(bytes[row4] == 0 && bytes[row4 + 1] == 0 && bytes[row4 + 2] == 0, "Narrow frame pixels are drawn")
            assert(bytes[row4 + 6 * 4] == 255, "Columns beyond a narrow frame are padded with white")
            assert(stitcher.makeImage() == nil, "The buffer is handed off once")
            stitcher.append(narrow, newRows: 1)
            assert(stitcher.height == 10, "Appending after hand-off is a no-op")
        }

        testRunner("Capture: Scroll Detection - Comparability, Short Frames and Search Window") {
            let service = ScrollingCaptureService.shared
            let a = FramePixels(rowImage(width: 60, height: 30) { UInt8($0) })
            let narrow = FramePixels(rowImage(width: 40, height: 20) { UInt8($0) })
            assert(ScrollingCaptureService.areComparable(a, a), "Equal-width frames are comparable")
            assert(!ScrollingCaptureService.areComparable(a, narrow), "Different widths are not comparable")
            assert(service.detectVerticalOffset(between: a, and: narrow) == 20, "Incomparable frames give frame2's height")

            let short1 = FramePixels(rowImage(width: 60, height: 5) { UInt8($0) })
            let short2 = FramePixels(rowImage(width: 60, height: 5) { UInt8($0 + 1) })
            assert(service.detectVerticalOffset(between: short1, and: short1) == 0, "Identical short frames give 0")
            assert(service.detectVerticalOffset(between: short1, and: short2) == 5, "Short differing frames give the full height")

            // Flat frames of different colours: no content rows and no contrast between shifts
            let flat1 = FramePixels(rowImage(width: 60, height: 30) { _ in 40 })
            let flat2 = FramePixels(rowImage(width: 60, height: 30) { _ in 200 })
            assert(service.detectVerticalOffset(between: flat1, and: flat2) == 30, "Flat frames have no overlap")

            let tiny = ScrollingCaptureService.SearchWindow(width: 10, height: 30)
            assert(tiny.colStart == 0 && tiny.colEnd == 10 && tiny.colStep == 1, "Narrow frames sample every column")
            assert(tiny.maxShift == 20, "Overlap of a third is kept, got \(tiny.maxShift)")
            let mid = ScrollingCaptureService.SearchWindow(width: 30, height: 900)
            assert(mid.colStart == 10 && mid.colEnd == 30, "Left gutter skipped, no scrollbar inset below 40 px")
            assert(mid.maxShift == 500, "Shift range is at least 500 px when the frame allows, got \(mid.maxShift)")
            let wide = ScrollingCaptureService.SearchWindow(width: 400, height: 1200)
            assert(wide.colStart == 10 && wide.colEnd == 375 && wide.colStep == 12, "Scrollbar inset and 30 samples per row")
            assert(wide.maxShift == 600, "Half the frame height for tall frames, got \(wide.maxShift)")
        }

        testRunner("Capture: Scroll Detection - Tolerant Sampled Search (Exact and Coarse-to-Fine)") {
            let service = ScrollingCaptureService.shared
            // Every row is a single flat colour, so exact row matching has no content rows and the
            // sampled search decides. Memory row r of frame2 shows document row r + shift.
            let small1 = FramePixels(rowImage(width: 60, height: 30) { UInt8($0 * 3) })
            let small2 = FramePixels(rowImage(width: 60, height: 30) { UInt8(($0 + 7) * 3) })
            assert(service.detectVerticalOffset(between: small1, and: small2) == 7, "Small range search finds 7")

            let tall1 = FramePixels(rowImage(width: 60, height: 120) { UInt8($0) })
            let tall2 = FramePixels(rowImage(width: 60, height: 120) { UInt8($0 + 26) })
            assert(service.detectVerticalOffset(between: tall1, and: tall2) == 26, "Coarse search refined to 26")

            // A frame whose buffer is too short for its height: identity and exact matching bail out,
            // out-of-range samples are skipped
            let full = FramePixels(rowImage(width: 60, height: 30) { UInt8($0 * 3) })
            let truncated = FramePixels(rowImage(width: 60, height: 12) { UInt8(($0 + 7) * 3) })
            guard let pair = FramePair(full, truncated) else {
                assertionFailure("Frames with bytes must pair")
                return
            }
            assert(!pair.isIdentical(), "Rows past the end of a buffer cannot be identical")
            assert(!pair.rowsAddressable(rowBytes: 240), "Truncated buffer is not addressable for all rows")
            assert(pair.pixelDifference(at: 0, truncated.length) == nil, "Out-of-range sample is skipped")
            assert(pair.pixelDifference(at: 0, 0) == 21 * 3, "Channel differences are summed, got \(String(describing: pair.pixelDifference(at: 0, 0)))")
            assert(FramePair.average(0, over: 0) == Double.greatestFiniteMagnitude, "No samples is the worst score")
            assert(FramePair.average(30, over: 3) == 10, "Average of samples")
            let shift = service.detectVerticalOffset(between: full, and: truncated)
            assert(shift == 7, "Overlapping rows still align, got \(shift)")
        }

        testRunner("Capture: Scroll Detection - Shift Scores") {
            var scores = ScrollingCaptureService.ShiftScores()
            assert(scores.best == nil && scores.match == nil, "No scores yet")
            scores.record(shift: 4, difference: 10)
            scores.record(shift: 5, difference: 3)
            scores.record(shift: 6, difference: 40)
            assert(scores.best == 5 && scores.minDifference == 3 && scores.maxDifference == 40, "Best and worst are kept")
            assert(scores.match == 5, "Low difference with contrast is a match")

            var flat = ScrollingCaptureService.ShiftScores()
            flat.search([1, 2, 3]) { _ in 10 }
            assert(flat.best == 1 && flat.match == nil, "No contrast between shifts is no match")

            var high = ScrollingCaptureService.ShiftScores()
            high.search([1, 2]) { Double($0) * 40 }
            assert(high.match == nil, "Average difference of 35 or more is no match")

            var tried: [Int] = []
            var coarse = ScrollingCaptureService.ShiftScores()
            coarse.searchCoarseToFine(through: 40) { shift in
                tried.append(shift)
                return Double(abs(shift - 12))
            }
            assert(coarse.match == 12, "Coarse-to-fine finds 12, got \(String(describing: coarse.match))")
            assert(tried.prefix(14) == [1, 4, 7, 10, 13, 16, 19, 22, 25, 28, 31, 34, 37, 40], "Coarse pass steps by 3")
            assert(Array(tried.dropFirst(14)) == [10, 11, 12, 14, 15, 16], "Refine pass skips the coarse best (13)")

            var none = ScrollingCaptureService.ShiftScores()
            var refined: [Int] = []
            none.searchCoarseToFine(through: 40) { shift in
                refined.append(shift)
                return Double.greatestFiniteMagnitude
            }
            assert(none.best == nil && none.match == nil, "Unscorable shifts give no match")
            assert(Array(refined.dropFirst(14)) == [2, 3, 4], "Without a coarse best the refine window starts at 1")
        }

        testRunner("Capture: Scroll Detection - Exact Row Candidates and Shift Choice") {
            let sig1 = (hashes: [1, 2, 3, 4, 5, 6], informative: [true, true, true, true, true, true])
            let sig2 = (hashes: [3, 4, 5, 6, 7, 8], informative: [true, true, true, true, true, true])
            let candidates = ScrollingCaptureService.shiftCandidates(sig1, sig2, height: 6, maxShift: 4)
            assert(candidates.map(\.shift) == [2] && candidates.map(\.matches) == [4], "Only shift 2 aligns")

            // Content flagged only in frame2 still counts; blank rows in both are ignored
            let blank1 = (hashes: [9, 9, 1, 2, 9, 9], informative: [false, false, false, false, false, false])
            let blank2 = (hashes: [1, 2, 9, 9, 9, 9], informative: [true, true, false, false, false, false])
            let only2 = ScrollingCaptureService.shiftCandidates(blank1, blank2, height: 6, maxShift: 3)
            assert(only2.map(\.shift) == [2] && only2.map(\.matches) == [2], "Frame2 content rows vote")

            assert(ScrollingCaptureService.isAligned(considered: 20, matches: 19), "95% aligns")
            assert(!ScrollingCaptureService.isAligned(considered: 20, matches: 18), "90% does not align")
            assert(!ScrollingCaptureService.isAligned(considered: 1, matches: 1), "One content row is not enough")

            typealias C = ScrollingCaptureService.ShiftCandidate
            let still: [C] = [(0, 10), (20, 8), (40, 6)]
            assert(ScrollingCaptureService.pickShift(from: still, expectedShift: 40) == 0, "No movement wins when it explains most")
            let moved: [C] = [(0, 5), (20, 8), (40, 6), (60, 4)]
            assert(ScrollingCaptureService.pickShift(from: moved, expectedShift: 40) == 40, "Posted scroll breaks periodic ties")
            assert(ScrollingCaptureService.pickShift(from: moved, expectedShift: nil) == 20, "Most content wins without a posted scroll")
            assert(ScrollingCaptureService.pickShift(from: moved, expectedShift: 0) == 20, "A zero posted scroll is ignored")
            assert(ScrollingCaptureService.pickShift(from: [], expectedShift: 10) == nil, "No candidates, no shift")

            assert(ScrollingCaptureService.shiftNearest(100, in: moved) == 60, "Nearest within half the posted scroll")
            assert(ScrollingCaptureService.shiftNearest(200, in: moved) == nil, "Far candidates are ignored")
            let tie: [C] = [(30, 3), (50, 7)]
            assert(ScrollingCaptureService.shiftNearest(40, in: tie) == 50, "Equal distance prefers more matches")
            assert(ScrollingCaptureService.shiftNearest(40, in: [(50, 7), (30, 9)]) == 30, "Equal distance prefers more matches (reversed)")
            assert(ScrollingCaptureService.mostMatchingShift(in: [(0, 99), (10, 5), (20, 5), (30, 4)]) == 10, "Smallest shift on ties, shift 0 excluded")
            assert(ScrollingCaptureService.mostMatchingShift(in: [(0, 3)]) == nil, "Only shift 0 gives no positive shift")
        }

        testRunner("Capture: stitchFrames - Empty, Single, Duplicates and Height Cap") {
            let service = ScrollingCaptureService.shared
            assert(service.stitchFrames([]) == nil, "No frames, no image")
            let single = rowImage(width: 20, height: 50) { UInt8($0) }
            assert(service.stitchFrames([single], maxHeight: 30)?.height == 30, "A single frame is clamped")
            assert(service.clampImageHeight(single, maxHeight: 60) === single, "Short images are returned as is")

            let document = [105, 210, 330, 420, 470].flatMap { top in [(15, top, 30, 12), (75, top, 30, 12)] }
            let f0 = renderBlocks(document, width: 600, height: 400, offset: 0)
            let f1 = renderBlocks(document, width: 600, height: 400, offset: 50)
            let stitched = service.stitchFrames([f0, f0, f1, f1])
            assert(stitched?.height == 450, "Duplicates are skipped, the scroll adds 50 rows, got \(String(describing: stitched?.height))")
            let capped = service.stitchFrames([f0, f1, f1, f1], maxHeight: 420)
            assert(capped?.height == 420, "Stitching stops at the cap, got \(String(describing: capped?.height))")
        }

        // MARK: - CaptureService

        testRunner("Capture: CaptureService - Region Geometry Helpers") {
            let size = NSSize(width: 200, height: 100)
            assert(CaptureService.hasArea(NSRect(x: 0, y: 0, width: 10, height: 10), in: size), "Positive selection")
            assert(!CaptureService.hasArea(NSRect(x: 0, y: 0, width: 0, height: 10), in: size), "Zero-width selection")
            assert(!CaptureService.hasArea(NSRect(x: 0, y: 0, width: 10, height: 10), in: .zero), "Zero view")
            assert(CaptureService.nonEmpty(.null) == nil, "Null rect")
            assert(CaptureService.nonEmpty(CGRect(x: 0, y: 0, width: 5, height: 0)) == nil, "Flat rect")
            assert(CaptureService.nonEmpty(CGRect(x: 1, y: 2, width: 3, height: 4)) == CGRect(x: 1, y: 2, width: 3, height: 4), "Non-empty rect")

            // AppKit selection (origin bottom-left) to display space (origin top-left), clipped
            assert(CaptureService.displayRect(for: NSRect(x: 10, y: 20, width: 30, height: 40), in: size)
                   == CGRect(x: 10, y: 40, width: 30, height: 40), "Flipped into display space")
            assert(CaptureService.displayRect(for: NSRect(x: 180, y: 80, width: 50, height: 50), in: size)
                   == CGRect(x: 180, y: 0, width: 20, height: 20), "Clipped to the display")
            assert(CaptureService.displayRect(for: NSRect(x: 300, y: 0, width: 10, height: 10), in: size) == nil, "Off-display selection")
            assert(CaptureService.displayRect(for: .zero, in: size) == nil, "Empty selection")

            let captured = rowImage(width: 40, height: 40) { UInt8($0) }
            let whole = CGRect(x: 0, y: 0, width: 20, height: 20)
            assert(CaptureService.crop(captured, capturedAt: whole, to: whole) === captured, "Whole-point capture is kept")
            let cropped = CaptureService.crop(captured, capturedAt: whole, to: CGRect(x: 0.5, y: 0.5, width: 10, height: 10))
            assert(cropped.width == 20 && cropped.height == 20, "Fractional selection cropped at 2x scale, got \(cropped.width)x\(cropped.height)")

            assert(CaptureService.shared.cropImage(captured, to: .zero, in: size) == nil, "cropImage rejects empty selections")
        }

        testRunner("Capture: CaptureService - Region Capture With Injected Grabbers") {
            let service = CaptureService.shared
            let size = NSSize(width: 100, height: 50)
            let regionShot = rowImage(width: 40, height: 20) { UInt8($0) }
            let displayShot = rowImage(width: 200, height: 100) { UInt8($0) }
            var requested: [CGRect] = []
            var displayCalls = 0

            let exact = service.captureRegion(
                selRect: NSRect(x: 10, y: 10, width: 20, height: 10), in: size,
                captureRect: { requested.append($0); return regionShot },
                captureDisplay: { displayCalls += 1; return displayShot }
            )
            assert(exact === regionShot, "A whole-point region capture is returned as is")
            assert(requested == [CGRect(x: 10, y: 30, width: 20, height: 10)], "Region requested in display space: \(requested)")
            assert(displayCalls == 0, "No full-display fallback when the region capture works")

            requested.removeAll()
            let fractional = service.captureRegion(
                selRect: NSRect(x: 10.5, y: 10, width: 19, height: 10), in: size,
                captureRect: { requested.append($0); return regionShot },
                captureDisplay: { displayShot }
            )
            assert(requested == [CGRect(x: 10, y: 30, width: 20, height: 10)], "Fractional selection captures whole points")
            assert(fractional?.width == 38 && fractional?.height == 20, "Result cropped to the exact pixels")

            let fallback = service.captureRegion(
                selRect: NSRect(x: 0, y: 0, width: 50, height: 25), in: size,
                captureRect: { _ in nil },
                captureDisplay: { displayCalls += 1; return displayShot }
            )
            assert(displayCalls == 1 && fallback?.width == 100 && fallback?.height == 50, "Fallback crops the full display")

            let nothing = service.captureRegion(
                selRect: NSRect(x: 0, y: 0, width: 50, height: 25), in: size,
                captureRect: { _ in nil }, captureDisplay: { nil }
            )
            assert(nothing == nil, "No capture at all gives nil")

            let invalid = service.captureRegion(
                selRect: NSRect(x: 500, y: 0, width: 10, height: 10), in: size,
                captureRect: { _ in assertionFailure("Must not capture"); return nil },
                captureDisplay: { assertionFailure("Must not capture"); return nil }
            )
            assert(invalid == nil, "An off-display selection captures nothing")
        }

        testRunner("Capture: CaptureService - Window List Parsing and Window Images") {
            let bounds = CGRect(x: 10, y: 20, width: 300, height: 200).dictionaryRepresentation as NSDictionary
            let good: [String: Any] = [
                kCGWindowLayer as String: NSNumber(value: 0), kCGWindowOwnerPID as String: NSNumber(value: 7),
                kCGWindowNumber as String: NSNumber(value: 99), kCGWindowBounds as String: bounds
            ]
            assert(CaptureService.isCapturableWindow(good, excludingPID: 42), "Normal window of another app")
            assert(!CaptureService.isCapturableWindow(good, excludingPID: 7), "Own windows are excluded")
            var menu = good
            menu[kCGWindowLayer as String] = NSNumber(value: 25)
            assert(!CaptureService.isCapturableWindow(menu, excludingPID: 42), "Other layers are excluded")
            var hidden = good
            hidden[kCGWindowAlpha as String] = NSNumber(value: 0.0)
            assert(!CaptureService.isCapturableWindow(hidden, excludingPID: 42), "Transparent windows are excluded")

            assert(CaptureService.windowInfo(from: good, excludingPID: 42)
                   == CaptureService.WindowInfo(id: 99, bounds: CGRect(x: 10, y: 20, width: 300, height: 200)), "Parsed window")
            var noID = good
            noID[kCGWindowNumber as String] = nil
            assert(CaptureService.windowInfo(from: noID, excludingPID: 42) == nil, "Windows without a number are skipped")
            var tiny = good
            tiny[kCGWindowBounds as String] = CGRect(x: 0, y: 0, width: 0.5, height: 10).dictionaryRepresentation
            assert(CaptureService.windowInfo(from: tiny, excludingPID: 42) == nil, "Sub-point windows are skipped")
            assert(CaptureService.atLeastOnePoint(CGRect(x: 0, y: 0, width: 1, height: 0.5)) == nil, "Too short")
            assert(CaptureService.windowBounds(in: [:]) == nil, "Missing bounds")
            assert(CaptureService.windows(fromWindowList: [good, menu, tiny], excludingPID: 42).map(\.id) == [99], "Only capturable windows")

            assert(CaptureService.firstWindowBounds(in: nil) == nil, "No window list")
            assert(CaptureService.firstWindowBounds(in: []) == nil, "Empty window list")
            assert(CaptureService.firstWindowBounds(in: [tiny, good]) == CGRect(x: 0, y: 0, width: 0.5, height: 10), "First entry's bounds, unfiltered")

            let image = rowImage(width: 4, height: 4) { _ in 0 }
            assert(CaptureService.usableWindowImage(image) === image, "A real window image is kept")
            assert(CaptureService.usableWindowImage(rowImage(width: 1, height: 4) { _ in 0 }) == nil, "1 px wide images mean the window is gone")
            assert(CaptureService.usableWindowImage(rowImage(width: 4, height: 1) { _ in 0 }) == nil, "1 px tall images mean the window is gone")
            assert(CaptureService.usableWindowImage(nil) == nil, "No image")
        }

        testRunner("Capture: CaptureService - Window Capture With Cursor (Injected)") {
            let service = CaptureService.shared
            let shot = rowImage(width: 30, height: 20) { _ in 50 }
            let marked = rowImage(width: 30, height: 20) { _ in 0 }
            let windowRect = CGRect(x: 5, y: 6, width: 30, height: 20)
            var boundsCalls = 0
            var composited: [CGRect] = []
            func capture(_ id: CGWindowID, includeCursor: Bool, image: CGImage?, bounds: CGRect?) -> CGImage? {
                service.captureWindowWithCursor(
                    id, includeCursor: includeCursor,
                    capture: { assert($0 == id); return image },
                    windowBounds: { _ in boundsCalls += 1; return bounds },
                    composite: { composited.append($1); return $0 === shot ? marked : $0 }
                )
            }
            assert(capture(1, includeCursor: true, image: nil, bounds: windowRect) == nil, "A closed window gives nil")
            assert(boundsCalls == 0, "No bounds lookup without an image")
            assert(capture(2, includeCursor: false, image: shot, bounds: windowRect) === shot, "Cursor off keeps the window image")
            assert(boundsCalls == 0 && composited.isEmpty, "No bounds lookup or compositing with the cursor off")
            assert(capture(3, includeCursor: true, image: shot, bounds: nil) === shot, "Unknown bounds keep the window image")
            assert(boundsCalls == 1 && composited.isEmpty, "Bounds looked up once, no compositing without them")
            assert(capture(4, includeCursor: true, image: shot, bounds: windowRect) === marked, "Cursor composited")
            assert(composited == [windowRect], "Compositing gets the window bounds")
        }

        testRunner("Capture: CaptureService - Cursor Compositing Geometry") {
            let service = CaptureService.shared
            let local = CaptureService.screenLocalRect(
                ofCGRect: CGRect(x: 1500, y: 100, width: 200, height: 300), primaryHeight: 1000,
                screenFrame: NSRect(x: 1440, y: 0, width: 1920, height: 1080)
            )
            assert(local == NSRect(x: 60, y: 600, width: 200, height: 300), "CG rect to screen-local AppKit rect, got \(local)")
            assert(CaptureService.primaryScreenHeight == (NSScreen.screens.first?.frame.height ?? 0), "Primary height")

            let screenFrame = NSRect(x: 100, y: 50, width: 400, height: 300)
            assert(CaptureService.targetLogicalRect(screenFrame: screenFrame, cropRect: nil) == screenFrame, "Whole screen")
            assert(CaptureService.targetLogicalRect(screenFrame: screenFrame, cropRect: NSRect(x: 10, y: 20, width: 30, height: 40))
                   == NSRect(x: 110, y: 70, width: 30, height: 40), "Crop rect offset by the screen origin")
            let pixel = CaptureService.cursorPixelRect(
                mouseLocation: NSPoint(x: 150, y: 100), targetLogicalRect: NSRect(x: 100, y: 50, width: 200, height: 100),
                pixelSize: CGSize(width: 400, height: 200), cursorSize: NSSize(width: 16, height: 24), hotSpot: NSPoint(x: 4, y: 2)
            )
            assert(pixel == CGRect(x: 92, y: 56, width: 32, height: 48), "Cursor placed by hot spot at 2x, got \(pixel)")

            assert(CaptureService.isPlaceholderSize(NSSize(width: 1, height: 1)), "1x1 is a placeholder")
            assert(!CaptureService.isPlaceholderSize(NSSize(width: 1, height: 5)), "Tall image is not a placeholder")
            assert(CaptureService.hasPositiveSize(NSSize(width: 2, height: 2)) && !CaptureService.hasPositiveSize(NSSize(width: 0, height: 5)), "Size checks")
            let placeholder = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
            let arrow = NSCursor.arrow
            let drawn = CaptureService.drawableCursor(placeholder)
            // The arrow's image is empty until an NSApplication exists, and then it cannot be drawn either
            let arrowDrawable = arrow.image.size.width > 0 && arrow.image.size.height > 0
            assert(drawn === (arrowDrawable ? arrow : nil), "Placeholder cursors draw as the arrow")
            let flat = NSCursor(image: NSImage(size: NSSize(width: 0, height: 5)), hotSpot: .zero)
            // With an NSApplication, NSCursor reports an empty image as 0x0 (a placeholder, so the arrow is used)
            let flatIsPlaceholder = CaptureService.isPlaceholderSize(flat.image.size)
            let flatExpected: NSCursor? = flatIsPlaceholder && arrowDrawable ? arrow : nil
            assert(CaptureService.drawableCursor(flat) === flatExpected, "A cursor without area is never drawn as itself")
            let flatIsEmpty = flatExpected == nil
            let real = NSCursor(image: NSImage(size: NSSize(width: 16, height: 16)), hotSpot: NSPoint(x: 1, y: 1))
            assert(CaptureService.drawableCursor(real) === real, "A real cursor is drawn as is")

            let gray = grayImage(width: 8, height: 8)
            assert(isSRGB(CaptureService.rgbColorSpace(of: gray)), "Gray captures composite in sRGB")
            let rgb = rowImage(width: 8, height: 8) { _ in 0 }
            assert(CaptureService.rgbColorSpace(of: rgb) === rgb.colorSpace, "RGB captures keep their colour space")

            guard let screen = NSScreen.screens.first else {
                NSLog("Cursor compositing checks skipped: no screen")
                return
            }
            let base = rowImage(width: 100, height: 100) { _ in 255 }
            let blackCursor = NSCursor(
                image: NSImage(cgImage: rowImage(width: 16, height: 16) { _ in 0 }, size: NSSize(width: 16, height: 16)),
                hotSpot: NSPoint(x: 1, y: 1)
            )
            let unchanged = service.compositeCursor(on: base, screen: screen, cropRect: nil, mouseLocation: NSPoint(x: -1e6, y: -1e6), cursor: blackCursor)
            assert(unchanged === base, "Cursor outside the capture leaves it untouched")
            if flatIsEmpty {
                let undrawable = service.compositeCursor(on: base, screen: screen, mouseLocation: NSPoint(x: screen.frame.midX, y: screen.frame.midY), cursor: flat)
                assert(undrawable === base, "An undrawable cursor leaves the capture untouched")
            }

            // A window covering the screen's bottom-left 100x100 points, cursor in its middle
            let primaryHeight = CaptureService.primaryScreenHeight
            let windowCG = CGRect(x: screen.frame.minX, y: primaryHeight - screen.frame.minY - 100, width: 100, height: 100)
            let mouse = NSPoint(x: screen.frame.minX + 50, y: screen.frame.minY + 50)
            let withCursor = service.cursorComposited(on: base, windowBounds: windowCG, mouseLocation: mouse, cursor: blackCursor)
            assert(withCursor !== base && withCursor.width == 100 && withCursor.height == 100, "Cursor drawn into a same-size image")
            assert(pixelBytes(withCursor) != pixelBytes(base), "Cursor pixels must change the capture")
            let away = service.cursorComposited(on: base, windowBounds: windowCG, mouseLocation: NSPoint(x: mouse.x + 500, y: mouse.y), cursor: blackCursor)
            assert(away === base, "Cursor outside the window leaves the image untouched")
            assert(sameScreen(service.screenOrMain(containingCGPoint: CGPoint(x: windowCG.midX, y: windowCG.midY)), screen), "Window centre is on the screen")
            assert(sameScreen(service.screenOrMain(containingCGPoint: CGPoint(x: -1e7, y: -1e7)), NSScreen.main), "Off-screen points fall back to main")
        }

        // MARK: - RecognitionService

        testRunner("Capture: RecognitionService - Symbology Names and Barcode Hit Selection") {
            let service = RecognitionService.shared
            let expected: [(VNBarcodeSymbology, String)] = [
                (.code128, "Code 128"), (.code39, "Code 39"), (.code39Checksum, "Code 39"), (.code39FullASCII, "Code 39"),
                (.code39FullASCIIChecksum, "Code 39"), (.code93, "Code 93"), (.code93i, "Code 93"), (.ean13, "EAN-13"),
                (.ean8, "EAN-8"), (.upce, "UPC-E"), (.codabar, "Codabar"), (.i2of5, "Interleaved 2 of 5"),
                (.i2of5Checksum, "Interleaved 2 of 5"), (.itf14, "ITF-14"), (.qr, "QR")
            ]
            for (symbology, name) in expected {
                assert(service.friendlySymbologyName(for: symbology) == name, "\(symbology.rawValue) -> \(name)")
            }
            assert(service.friendlySymbologyName(for: .aztec) == VNBarcodeSymbology.aztec.rawValue, "Unknown symbologies keep their raw name")

            typealias Hit = RecognitionService.BarcodeHit
            assert(Hit(symbology: .qr, payload: "", confidence: 1).nonEmptyPayload == nil, "Empty payload")
            assert(Hit(symbology: .qr, payload: nil, confidence: 1).nonEmptyPayload == nil, "Missing payload")
            assert(!Hit(symbology: .microQR, payload: "x", confidence: 1).isOneDimensional, "Micro QR is 2D")
            assert(Hit(symbology: .ean8, payload: "x", confidence: 1).isOneDimensional, "EAN-8 is 1D")

            let hits = [
                Hit(symbology: .ean13, payload: "123", confidence: 0.5),
                Hit(symbology: .qr, payload: "", confidence: 0.9),
                Hit(symbology: .qr, payload: "a", confidence: 0.8),
                Hit(symbology: .qr, payload: "a", confidence: 0.7),
                Hit(symbology: .microQR, payload: "m", confidence: 0.6),
                Hit(symbology: .code128, payload: "123", confidence: 0.4),
                Hit(symbology: .ean13, payload: "123", confidence: 0.3),
                Hit(symbology: .code39, payload: nil, confidence: 0.2)
            ]
            let qr = RecognitionService.qrItems(from: hits)
            assert(qr == [RecognitionItem(type: .qrCode, payload: "a", confidence: 0.8, symbology: "QR")], "First of each QR payload: \(qr)")
            let oneD = RecognitionService.barcodeItems(from: hits)
            assert(oneD == [
                RecognitionItem(type: .barcode, payload: "123", confidence: 0.5, symbology: "EAN-13"),
                RecognitionItem(type: .barcode, payload: "123", confidence: 0.4, symbology: "Code 128")
            ], "First of each symbology and payload: \(oneD)")
            assert(RecognitionService.preferredBarcodeItem(in: hits)?.type == .qrCode, "QR codes win over 1D barcodes")
            assert(RecognitionService.preferredBarcodeItem(in: Array(hits.prefix(2)))?.symbology == "EAN-13", "1D barcode without a QR code")
            assert(RecognitionService.preferredBarcodeItem(in: []) == nil, "No hits")
            assert(RecognitionService.barcodeHits(nil).isEmpty, "No observations")
        }

        testRunner("Capture: RecognitionService - Text Items, Line Grouping and Combined Text") {
            assert(RecognitionService.textItem(string: " \n\t", confidence: 1) == nil, "Whitespace is dropped")
            assert(RecognitionService.textItem(string: "Hi", confidence: 0.5)
                   == RecognitionItem(type: .text, payload: "Hi", confidence: 0.5), "Text item")
            assert(RecognitionService.combinedTextItem([]) == nil, "No text")
            let combined = RecognitionService.combinedTextItem([
                RecognitionItem(type: .text, payload: "one", confidence: 0.5),
                RecognitionItem(type: .text, payload: "two", confidence: 1.0)
            ])
            assert(combined == RecognitionItem(type: .text, payload: "one\ntwo", confidence: 0.75), "Lines joined, confidence averaged")

            let anchor = CGRect(x: 0, y: 100, width: 50, height: 20)
            assert(RecognitionService.isSameLine(CGRect(x: 60, y: 105, width: 50, height: 20), anchor), "Centre inside the anchor")
            assert(RecognitionService.isSameLine(CGRect(x: 60, y: 90, width: 50, height: 60), anchor), "Anchor centre inside a tall box")
            assert(!RecognitionService.isSameLine(CGRect(x: 60, y: 60, width: 50, height: 20), anchor), "Separate lines")
            let boxes = [
                CGRect(x: 100, y: 100, width: 40, height: 20), CGRect(x: 10, y: 102, width: 40, height: 20),
                CGRect(x: 10, y: 50, width: 40, height: 20)
            ]
            assert(RecognitionService.readingOrder(of: boxes) == [1, 0, 2], "Rows top to bottom, left to right")
        }

        testRunner("Capture: RecognitionService - Vision On Synthetic Images") {
            let service = RecognitionService.shared
            let blank = rowImage(width: 128, height: 128) { _ in 255 }
            let blankItem = try service.recognizeUnified(in: blank)
            assert(blankItem == nil, "A blank image recognizes nothing")
            let blankQR = try service.recognizeQRCodes(in: blank)
            assert(blankQR.isEmpty, "No QR codes on a blank image")

            var asyncResult: Result<RecognitionItem?, Error>?
            service.recognizeUnifiedAsync(in: blank) { result in
                assert(Thread.isMainThread, "Async recognition completes on the main thread")
                asyncResult = result
            }
            let deadline = Date().addingTimeInterval(10)
            while asyncResult == nil && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
            }
            if case .success(let item)? = asyncResult {
                assert(item == nil, "Async recognition of a blank image finds nothing")
            } else {
                assertionFailure("Async recognition must succeed within the deadline: \(String(describing: asyncResult))")
            }

            let filter = CIFilter(name: "CIQRCodeGenerator")
            filter?.setValue("capture-tests".data(using: .utf8), forKey: "inputMessage")
            if let output = filter?.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)),
               let qr = CIContext().createCGImage(output, from: output.extent) {
                let item = try service.recognizeUnified(in: qr)
                assert(item?.type == .qrCode && item?.payload == "capture-tests", "Unified recognition prefers the QR code")
            } else {
                assertionFailure("Could not render a QR code")
            }
        }

        // MARK: - CaptureManager

        testRunner("Capture: CaptureManager - Record Screens and Countdown Screen Choice") {
            let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            assert(LastCaptureRecord.Mode.fullscreen.screenFrame == nil, "Fullscreen follows the active screen")
            assert(LastCaptureRecord.Mode.region(rect: .zero, screenFrame: frame, displayID: 1).screenFrame == frame, "Region")
            assert(LastCaptureRecord.Mode.scrolling(rect: .zero, screenFrame: frame, displayID: 1).screenFrame == frame, "Scrolling")
            assert(LastCaptureRecord.Mode.ocr(rect: .zero, screenFrame: frame, displayID: 1).screenFrame == frame, "OCR")
            assert(LastCaptureRecord.Mode.window(windowID: 3, screenFrame: frame, isOCR: true).screenFrame == frame, "Window")

            guard let first = NSScreen.screens.first else {
                NSLog("Countdown screen checks skipped: no screen")
                return
            }
            let other = NSScreen.screens.last ?? first
            assert(CaptureManager.countdownScreen(explicit: first, active: { other }) === first, "Requested screen wins")
            assert(CaptureManager.countdownScreen(explicit: nil, active: { other }) === other, "Active screen next")
            assert(sameScreen(CaptureManager.countdownScreen(explicit: nil, active: { nil }), NSScreen.main), "Main screen last")

            let screens = NSScreen.screens
            assert(CaptureManager.countdownScreen(for: .fullscreen, screens: screens, active: { other }) === other, "Fullscreen uses the active screen")
            assert(sameScreen(CaptureManager.countdownScreen(for: .fullscreen, screens: screens, active: { nil }), NSScreen.main), "Fullscreen falls back to main")
            let recorded = LastCaptureRecord.Mode.region(rect: .zero, screenFrame: first.frame, displayID: 1)
            assert(CaptureManager.countdownScreen(for: recorded, screens: screens, active: { nil }) === first, "Recorded screen")
            let gone = LastCaptureRecord.Mode.ocr(rect: .zero, screenFrame: NSRect(x: -9999, y: 0, width: 1, height: 1), displayID: 1)
            assert(sameScreen(CaptureManager.countdownScreen(for: gone, screens: screens, active: { other }), NSScreen.main), "Disconnected screen falls back to main")
        }

        testRunner("Capture: CaptureManager - Recognition Results Only Publish The Newest Generation") {
            struct Failure: Error {}
            let item = RecognitionItem(type: .text, payload: "hello")
            var published: [String] = []
            var completed: [RecognitionItem?] = []
            let before = CaptureManager.ocrGeneration
            let generation = CaptureManager.nextOCRGeneration()
            assert(generation == before + 1 && CaptureManager.ocrGeneration == generation, "Generations increase")

            CaptureManager.handleRecognitionResult(.success(item), generation: generation, label: "Test",
                                                   publish: { published.append($0.payload) }, completion: { completed.append($0) })
            assert(published == ["hello"] && completed == [item], "The newest result is published and completed")

            CaptureManager.handleRecognitionResult(.success(item), generation: generation - 1, label: "Test",
                                                   publish: { published.append($0.payload) }, completion: { completed.append($0) })
            assert(published == ["hello"] && completed == [item, item], "A stale result completes without publishing")

            CaptureManager.handleRecognitionResult(.success(nil), generation: generation, label: "Test",
                                                   publish: { published.append($0.payload) }, completion: { completed.append($0) })
            CaptureManager.handleRecognitionResult(.failure(Failure()), generation: generation, label: "Test",
                                                   publish: { published.append($0.payload) }, completion: { completed.append($0) })
            assert(published == ["hello"] && completed == [item, item, nil, nil], "Nothing found and failures complete with nil")
            CaptureManager.handleRecognitionResult(.failure(Failure()), generation: generation, label: "Test",
                                                   publish: { _ in assertionFailure("Must not publish") }, completion: nil)
        }

        testRunner("Capture: CaptureManager - Capture Pipeline Order and Clipboard Switch") {
            let image = rowImage(width: 4, height: 4) { _ in 0 }
            let data = Data([1, 2, 3])
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("capture-tests.png")
            var events: [String] = []

            CaptureManager.runCapturePipeline(
                image, format: .png, copyToClipboard: true,
                encode: { _ in events.append("encode"); return nil },
                save: { _ in events.append("save"); return url },
                present: { _ in events.append("present") },
                copy: { _, _ in events.append("copy") }
            )
            assert(events == ["encode"], "A failed encode stops the pipeline: \(events)")

            events.removeAll()
            CaptureManager.runCapturePipeline(
                image, format: .jpg, copyToClipboard: true,
                encode: { assert($0 === image); events.append("encode"); return data },
                save: { assert($0 == data); events.append("save"); return url },
                present: { assert($0 == url); events.append("present") },
                copy: { assert($0 == data && $1 == url); events.append("copy") }
            )
            assert(events == ["encode", "save", "present", "copy"], "Encode, save, present, copy: \(events)")

            events.removeAll()
            CaptureManager.runCapturePipeline(
                image, format: .png, copyToClipboard: false,
                encode: { _ in events.append("encode"); return data },
                save: { _ in events.append("save"); return nil },
                present: { assert($0 == nil); events.append("present") },
                copy: { _, _ in events.append("copy") }
            )
            assert(events == ["encode", "save", "present"], "No clipboard copy when disabled; unsaved images still present: \(events)")
        }

        // MARK: - AutoscrollCaptureCoordinator

        testRunner("Capture: Autoscroll - HUD Keys, Actions and Monitor Removal") {
            assert(AutoscrollCaptureCoordinator.hudKeyAction(forKeyCode: 53) == .abort, "Esc aborts")
            assert(AutoscrollCaptureCoordinator.hudKeyAction(forKeyCode: 36) == .finish, "Return finishes")
            assert(AutoscrollCaptureCoordinator.hudKeyAction(forKeyCode: 49) == .finish, "Space finishes")
            assert(AutoscrollCaptureCoordinator.hudKeyAction(forKeyCode: 0) == nil, "Other keys are ignored")

            var actions: [AutoscrollCaptureCoordinator.HUDKeyAction] = []
            let esc = keyDown(53, "\u{1b}")
            assert(AutoscrollCaptureCoordinator.handleLocalKeyDown(esc) { actions.append($0) } == nil, "Esc is swallowed")
            assert(AutoscrollCaptureCoordinator.handleLocalKeyDown(keyDown(49, " ")) { actions.append($0) } == nil, "Space is swallowed")
            let other = keyDown(0, "a")
            assert(AutoscrollCaptureCoordinator.handleLocalKeyDown(other) { actions.append($0) } === other, "Other keys pass through")
            assert(actions == [.abort, .finish], "Actions dispatched: \(actions)")

            let coordinator = AutoscrollCaptureCoordinator.shared
            let prevAborted = coordinator.isAborted, prevFinished = coordinator.isFinishedEarly
            defer {
                coordinator.isAborted = prevAborted
                coordinator.isFinishedEarly = prevFinished
            }
            coordinator.isAborted = false
            coordinator.isFinishedEarly = false
            coordinator.perform(.finish)
            assert(coordinator.isFinishedEarly && !coordinator.isAborted, "Finish ends the session early")
            coordinator.perform(.abort)
            assert(coordinator.isAborted, "Abort discards the session")
            // Let the scheduled HUD dismissals run (no HUD is shown)
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))

            var removed: [String] = []
            var monitor: Any? = "monitor"
            AutoscrollCaptureCoordinator.removeMonitor(&monitor) { removed.append($0 as! String) }
            assert(removed == ["monitor"] && monitor == nil, "An installed monitor is removed and cleared")
            AutoscrollCaptureCoordinator.removeMonitor(&monitor) { _ in assertionFailure("Nothing to remove") }
        }

        testRunner("Capture: Autoscroll - Stepper Appends Scrolled Rows and Stops At The Bottom") {
            assert(AutoscrollStepper.expectedShift(scrollPixels: -100, frameHeight: 400, regionHeight: 200) == 200, "Backing scale applied")
            assert(AutoscrollStepper.expectedShift(scrollPixels: 30, frameHeight: 400, regionHeight: 0) == 30, "No region height: 1 px per point")

            let document = [105, 210, 330, 420, 470].flatMap { top in [(15, top, 30, 12), (75, top, 30, 12)] }
            let f0 = renderBlocks(document, width: 600, height: 400, offset: 0)
            let f1 = renderBlocks(document, width: 600, height: 400, offset: 50)
            let f2 = renderBlocks(document, width: 600, height: 400, offset: 100)

            let stepper = AutoscrollStepper(firstFrame: f0, maxHeight: 20_000, expectedShift: 50)
            assert(!stepper.consume(f0), "One unmoved frame does not stop")
            assert(stepper.consecutiveIdenticalCount == 1, "Unmoved frames are counted")
            assert(!stepper.consume(f1), "A scrolled frame continues")
            assert(stepper.consecutiveIdenticalCount == 0 && stepper.stitcher.height == 450, "Scrolled rows appended, count reset")
            assert(!stepper.consume(f2), "Another scroll continues")
            assert(stepper.stitcher.height == 500, "Second scroll appended")
            assert(!stepper.consume(f2), "First unmoved frame continues")
            assert(stepper.consume(f2), "Two unmoved frames in a row reach the bottom")
            assert(stepper.stitcher.makeImage()?.height == 500, "Stitched image covers the scrolled document")

            assert(AutoscrollStepper(firstFrame: f0, maxHeight: 20_000, expectedShift: 0).consume(nil), "A failed capture stops")
            let capped = AutoscrollStepper(firstFrame: f0, maxHeight: 420, expectedShift: 0)
            assert(capped.consume(f1), "Reaching the height cap stops")
        }

        // MARK: - CaptureManager With Injected System Calls

        testRunner("Capture: CaptureManager - Triggers Stop Without Permission") {
            let rec = CaptureRecorder()
            rec.permitted = false
            let manager = CaptureManager(environment: rec.environment())
            var delivered: [CGImage] = []
            manager.imageSink = { delivered.append($0) }
            var results: [String] = []
            manager.startRegionCapture()
            manager.startOCRRecognition { results.append("ocr \($0 == nil)") }
            manager.startRuler { results.append("ruler \($0 == nil)") }
            manager.startColorPicker { results.append("picker \($0 == nil)") }
            manager.startScrollingCapture { results.append("scroll \($0 == nil)") }
            manager.captureFullscreen()
            manager.lastCapture = LastCaptureRecord(mode: .fullscreen)
            manager.repeatPreviousScreenshot()
            let expected = ["ocr true", "ruler true", "picker true", "scroll true"]
            assert(results == expected, "Denied triggers complete with nil: \(results)")
            assert(rec.selections.isEmpty && rec.events.isEmpty && rec.countdowns.isEmpty && delivered.isEmpty, "Nothing starts: \(rec.events)")
            assert(rec.permissionRequests == [
                "Area Screenshot", "OCR Recognition", "Screen Ruler", "Color Picker", "Scrolling Capture",
                "Fullscreen Screenshot", "Repeat Screenshot"
            ], "Each trigger asks for its tool: \(rec.permissionRequests)")

            // Granted when triggered, revoked by the time the action runs
            let revoked = CaptureRecorder()
            let late = CaptureManager(environment: revoked.environment())
            late.imageSink = { delivered.append($0) }
            results.removeAll()
            revoked.answers = [true, false]
            late.startRegionCapture(delay: 0)
            revoked.answers = [true, false]
            late.startOCRRecognition { results.append("ocr \($0 == nil)") }
            revoked.answers = [true, false]
            late.startRuler { results.append("ruler \($0 == nil)") }
            revoked.answers = [true, false]
            late.startColorPicker { results.append("picker \($0 == nil)") }
            revoked.answers = [true, false]
            late.startScrollingCapture { results.append("scroll \($0 == nil)") }
            revoked.answers = [true, false]
            late.captureFullscreen(delay: 0)
            assert(late.lastCapture == nil, "A revoked fullscreen capture records nothing")
            late.lastCapture = LastCaptureRecord(mode: .fullscreen)
            revoked.answers = [true, false]
            late.repeatPreviousScreenshot()
            assert(results == expected, "Revoked actions complete with nil: \(results)")
            assert(revoked.selections.isEmpty && revoked.events.isEmpty && delivered.isEmpty, "Nothing runs: \(revoked.events)")
            assert(revoked.capturedDisplays.isEmpty, "No display is captured")
        }

        testRunner("Capture: CaptureManager - Area, OCR, Ruler, Picker and Scrolling Hand-offs") {
            let rec = CaptureRecorder()
            rec.delay = 3
            let manager = CaptureManager(environment: rec.environment())
            var delivered: [CGImage] = []
            manager.imageSink = { delivered.append($0) }
            let image = rowImage(width: 4, height: 4) { _ in 0 }

            manager.startRegionCapture()
            manager.startRegionCapture(delay: 1)
            assert(rec.selections.map { "\($0.mode.rawValue) \($0.delay)" } == ["Area 3", "Area 1"], "Settings delay unless given")
            rec.selections[0].completion(nil)
            assert(delivered.isEmpty, "A cancelled selection delivers nothing")
            rec.selections[1].completion(image)
            assert(delivered.count == 1 && delivered[0] === image, "The selected image is delivered")

            var ocrResults: [RecognitionItem?] = []
            let item = RecognitionItem(type: .text, payload: "scan")
            rec.recognizeResult = .success(item)
            manager.startOCRRecognition { ocrResults.append($0) }
            assert(rec.selections.count == 3 && rec.selections[2].mode == .ocr && rec.selections[2].delay == 0, "OCR selection")
            rec.selections[2].completion(nil)
            assert(ocrResults == [nil] && rec.recognized.isEmpty, "A cancelled OCR selection completes with nil")
            rec.selections[2].completion(image)
            assert(rec.recognized.count == 1 && rec.recognized[0] === image, "The selection is recognized")
            assert(ocrResults == [nil, item] && rec.published == ["scan"], "The newest result is published: \(rec.published)")
            assert(delivered.count == 1, "OCR images are not saved")

            var strings: [String?] = []
            manager.startRuler { strings.append($0) }
            manager.startColorPicker { strings.append($0) }
            assert(strings == ["ruler", "#FFFFFF"], "Ruler and picker results reach the caller: \(strings)")
            rec.autoscrollImage = image
            var scrolled: [CGImage?] = []
            manager.startScrollingCapture { scrolled.append($0) }
            assert(scrolled.count == 1 && scrolled[0] === image, "Autoscroll result reaches the caller")
            assert(rec.events == ["ruler", "picker", "autoscroll"], "\(rec.events)")

            assert(manager.processScrollingFrames([]) == nil, "No frames, no image")
            let document = [105, 210, 330, 420, 470].flatMap { top in [(15, top, 30, 12), (75, top, 30, 12)] }
            let f0 = renderBlocks(document, width: 600, height: 400, offset: 0)
            let f1 = renderBlocks(document, width: 600, height: 400, offset: 50)
            let kept = manager.processScrollingFrames([f0, f1])
            assert(kept?.height == 450 && delivered.count == 1, "Stitched without dispatch")
            let sent = manager.processScrollingFrames([f0, f1], dispatch: true)
            assert(sent?.height == 450 && delivered.count == 2 && delivered[1] === sent, "Stitched and dispatched")
        }

        testRunner("Capture: CaptureManager - Fullscreen Capture, Countdown, Cursor and Fallback") {
            let rec = CaptureRecorder()
            let screen = NSScreen()
            let mainID = CGMainDisplayID()
            let shotImage = rowImage(width: 4, height: 4) { _ in 1 }
            let mainImage = rowImage(width: 4, height: 4) { _ in 2 }
            let cursorImage = rowImage(width: 4, height: 4) { _ in 3 }
            rec.displayIDs = [ObjectIdentifier(screen): 777]
            rec.displayImages = [777: shotImage, mainID: mainImage]
            let manager = CaptureManager(environment: rec.environment())
            var delivered: [CGImage] = []
            manager.imageSink = { delivered.append($0) }

            manager.captureFullscreen(screen: screen, delay: 0)
            assert(delivered.count == 1 && delivered[0] === shotImage, "The requested screen's display is captured")
            assert(rec.capturedDisplays == [777] && rec.countdowns.isEmpty, "No countdown without delay")
            assert(manager.lastCapture?.mode == .fullscreen, "Fullscreen is recorded")

            rec.includeCursor = true
            rec.compositeResult = cursorImage
            manager.captureFullscreen(screen: screen, delay: 0)
            assert(delivered.last === cursorImage, "Cursor composited when enabled")
            assert(rec.composited.last?.screen === screen && rec.composited.last?.cropRect == nil, "Whole screen, no crop")
            rec.compositeResult = nil
            manager.captureFullscreen(screen: screen, delay: 0)
            assert(delivered.last === shotImage, "A failed composite keeps the capture")
            rec.includeCursor = false

            rec.delay = 2
            rec.runCountdowns = false
            manager.captureFullscreen(screen: screen)
            assert(rec.countdowns.count == 1 && rec.countdowns[0].seconds == 2 && rec.countdowns[0].screen === screen, "Countdown on the screen")
            let beforeCountdown = delivered.count
            rec.countdowns[0].action()
            assert(delivered.count == beforeCountdown + 1, "The capture runs when the countdown ends")
            rec.active = screen
            manager.captureFullscreen(delay: 1)
            assert(rec.countdowns.last?.seconds == 1 && rec.countdowns.last?.screen === screen, "Countdown on the active screen")
            rec.delay = 0

            rec.capturedDisplays.removeAll()
            manager.captureFullscreen(screen: NSScreen(), delay: 0)
            assert(rec.capturedDisplays == [mainID] && delivered.last === mainImage, "A screen without ID captures the main display")

            rec.displayImages = [mainID: mainImage]
            rec.capturedDisplays.removeAll()
            manager.captureFullscreen(screen: screen, delay: 0)
            assert(rec.capturedDisplays == [777, mainID] && delivered.last === mainImage, "Failed capture falls back to the main display")

            rec.displayImages = [:]
            var count = delivered.count
            manager.captureFullscreen(screen: screen, delay: 0)
            assert(delivered.count == count, "Nothing is delivered when the fallback fails too")

            rec.activeShot = (shotImage, screen, 777)
            rec.includeCursor = true
            rec.compositeResult = cursorImage
            manager.captureFullscreen(delay: 0)
            assert(delivered.last === cursorImage && rec.composited.last?.screen === screen, "Active display with cursor")
            rec.includeCursor = false

            rec.displayImages = [mainID: mainImage]
            rec.activeShot = (nil, screen, 777)
            count = delivered.count
            manager.captureFullscreen(delay: 0)
            assert(delivered.count == count + 1 && delivered.last === mainImage, "No active image: fallback")
            rec.activeShot = nil
            manager.captureFullscreen(delay: 0)
            assert(delivered.count == count + 2 && delivered.last === mainImage, "No active display: fallback")
        }

        testRunner("Capture: CaptureManager - Repeat Each Recorded Mode") {
            let rec = CaptureRecorder()
            let screen = NSScreen()
            rec.screens = [screen]
            rec.displayIDs = [ObjectIdentifier(screen): 777]
            let manager = CaptureManager(environment: rec.environment())
            var delivered: [CGImage] = []
            manager.imageSink = { delivered.append($0) }

            manager.repeatPreviousScreenshot()
            assert(rec.events.isEmpty && rec.countdowns.isEmpty && rec.regionCalls.isEmpty, "Nothing to repeat")

            let rect = NSRect(x: 10, y: 20, width: 100, height: 50)
            let frame = screen.frame
            let regionImage = rowImage(width: 4, height: 4) { _ in 1 }
            let cursorImage = rowImage(width: 4, height: 4) { _ in 2 }

            // Region, after a countdown on the recorded screen
            manager.lastCapture = LastCaptureRecord(mode: .region(rect: rect, screenFrame: frame, displayID: 777))
            rec.regionImage = regionImage
            rec.delay = 1
            manager.repeatPreviousScreenshot()
            assert(rec.countdowns.last?.seconds == 1 && rec.countdowns.last?.screen === screen, "Countdown on the recorded screen")
            assert(rec.regionCalls.last == "777 \(rect) \(frame.size)", "Same region: \(rec.regionCalls)")
            assert(delivered.last === regionImage, "Region delivered")
            rec.delay = 0
            rec.includeCursor = true
            rec.compositeResult = cursorImage
            manager.repeatPreviousScreenshot()
            assert(delivered.last === cursorImage, "Region with cursor")
            assert(rec.composited.last?.screen === screen && rec.composited.last?.cropRect == rect, "Cursor on the display's screen, cropped")
            manager.lastCapture = LastCaptureRecord(mode: .region(rect: rect, screenFrame: frame, displayID: 5))
            manager.repeatPreviousScreenshot()
            assert(rec.composited.count == 2 && rec.composited.last?.screen !== screen, "A gone display composites on the main screen")
            rec.includeCursor = false
            rec.regionImage = nil
            var count = delivered.count
            manager.repeatPreviousScreenshot()
            assert(delivered.count == count, "A failed region capture saves nothing (no full-display fallback)")

            // Scrolling: by display, else by frame, else the main screen
            manager.lastCapture = LastCaptureRecord(mode: .scrolling(rect: rect, screenFrame: frame, displayID: 777))
            manager.repeatPreviousScreenshot()
            assert(rec.repeatedRegions.last?.screen === screen && rec.repeatedRegions.last?.rect == rect
                   && rec.repeatedRegions.last?.displayID == 777, "Scrolling repeats on the display's screen")
            manager.lastCapture = LastCaptureRecord(mode: .scrolling(rect: rect, screenFrame: frame, displayID: 5))
            manager.repeatPreviousScreenshot()
            assert(rec.repeatedRegions.last?.screen === screen && rec.repeatedRegions.last?.displayID == 5, "Found by frame")
            let gone = NSRect(x: -9000, y: 0, width: 10, height: 10)
            manager.lastCapture = LastCaptureRecord(mode: .scrolling(rect: rect, screenFrame: gone, displayID: 5))
            let repeats = rec.repeatedRegions.count
            manager.repeatPreviousScreenshot()
            if let main = NSScreen.main {
                assert(rec.repeatedRegions.count == repeats + 1 && rec.repeatedRegions.last?.screen.frame == main.frame, "Main screen")
            } else {
                assert(rec.repeatedRegions.count == repeats, "No screen at all: nothing repeats")
            }

            // OCR
            let item = RecognitionItem(type: .text, payload: "repeat")
            rec.recognizeResult = .success(item)
            rec.regionImage = regionImage
            var ocr: [RecognitionItem?] = []
            manager.lastCapture = LastCaptureRecord(mode: .ocr(rect: rect, screenFrame: frame, displayID: 777))
            manager.repeatPreviousScreenshot { ocr.append($0) }
            assert(ocr == [item] && rec.recognized.last === regionImage && rec.published.last == "repeat", "OCR region recognized")
            rec.regionImage = nil
            manager.repeatPreviousScreenshot { ocr.append($0) }
            assert(ocr == [item, nil], "Failed OCR capture completes with nil")

            // Window
            rec.windowImage = regionImage
            rec.includeCursor = true
            manager.lastCapture = LastCaptureRecord(mode: .window(windowID: 42, screenFrame: frame, isOCR: false))
            count = delivered.count
            manager.repeatPreviousScreenshot()
            assert(delivered.count == count + 1 && delivered.last === regionImage, "Window delivered")
            assert(rec.events.last == "windowWithCursor 42 true", "\(rec.events)")
            rec.windowImage = nil
            manager.repeatPreviousScreenshot()
            assert(delivered.count == count + 1, "A closed window saves nothing")
            rec.includeCursor = false
            manager.lastCapture = LastCaptureRecord(mode: .window(windowID: 42, screenFrame: frame, isOCR: true))
            manager.repeatPreviousScreenshot { ocr.append($0) }
            assert(ocr == [item, nil, nil] && rec.events.last == "window 42", "Closed OCR window completes with nil")
            rec.windowImage = regionImage
            manager.repeatPreviousScreenshot { ocr.append($0) }
            assert(ocr == [item, nil, nil, item] && rec.recognized.last === regionImage, "OCR window recognized")

            // Fullscreen follows the active screen
            manager.lastCapture = LastCaptureRecord(mode: .fullscreen)
            rec.activeShot = (regionImage, screen, 777)
            rec.active = screen
            rec.delay = 1
            count = delivered.count
            manager.repeatPreviousScreenshot()
            assert(rec.countdowns.last?.screen === screen && delivered.count == count + 1, "Fullscreen repeat on the active screen")
        }

        testRunner("Capture: CaptureManager - Open, Copy and Save Helpers") {
            let image = rowImage(width: 4, height: 4) { _ in 0 }
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("x.png")
            var calls: [String] = []
            CaptureManager.openInImpact(image, savedFileURL: url, openFile: { calls.append("file \($0.lastPathComponent)") },
                                        openImage: { _ in calls.append("image") })
            CaptureManager.openInImpact(image, savedFileURL: nil, openFile: { _ in calls.append("file") },
                                        openImage: { assert($0 === image); calls.append("image") })
            assert(calls == ["file x.png", "image"], "Saved file, else the image: \(calls)")

            calls.removeAll()
            let data = Data([1, 2, 3])
            CaptureManager.copyToClipboard(image, encodedData: data, format: .png, savedFileURL: url,
                                           copyPNG: { assert($0 === image && $1 == data && $2 == url); calls.append("png") },
                                           copyLazy: { _ in calls.append("lazy") })
            CaptureManager.copyToClipboard(image, encodedData: data, format: .jpg, savedFileURL: url,
                                           copyPNG: { _, _, _ in calls.append("png") },
                                           copyLazy: { assert($0 == data); calls.append("lazy") })
            assert(calls == ["png", "lazy"], "PNG copied with the image, JPG promised lazily: \(calls)")

            let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("capture-tests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            var recorded: [URL] = []
            let saved = CaptureManager.saveImageToDisk(data: data, format: .png, folderURL: folder,
                                                       saveService: SaveService.shared, record: { recorded.append($0) })
            assert(saved != nil && recorded == [saved!], "Saved and recorded")
            assert(saved.flatMap { try? Data(contentsOf: $0) } == data, "The bytes are on disk")
            let blocker = folder.appendingPathComponent("blocker")
            try data.write(to: blocker)
            let failed = CaptureManager.saveImageToDisk(data: data, format: .png, folderURL: blocker,
                                                        saveService: SaveService.shared, record: { recorded.append($0) })
            assert(failed == nil && recorded.count == 1, "A file in place of the folder fails without recording")
        }

        // MARK: - CountdownHUDController With Injected System Calls

        testRunner("Capture: Countdown - Ticks, Completes, Cancels and Picks Its Screen") {
            let rec = CountdownRecorder()
            let hud = CountdownHUDController(environment: rec.environment())
            var events: [String] = []
            hud.startCountdown(seconds: 0, onComplete: { events.append("now") })
            assert(events == ["now"] && !hud.isCountingDown && rec.panels.isEmpty, "Zero seconds completes at once")

            let screen = NSScreen()
            rec.active = screen
            hud.startCountdown(seconds: 2, onComplete: { events.append("done") }, onCancel: { events.append("cancel") })
            assert(hud.isCountingDown && hud.isShowingHUD && hud.hasEscapeMonitors && rec.cursorShows == 1, "Counting down")
            assert(hud.hudText.number == "2" && hud.hudText.subtitle == "Capturing in 2s", "Initial labels")
            assert(rec.panels.count == 1 && rec.panels[0].sharingType == .none, "The HUD is shown and excluded from captures")
            assert(rec.panels[0].frame.size == NSSize(width: 160, height: 160), "HUD size")
            assert(rec.panels[0].frame.midX == screen.frame.midX && rec.panels[0].frame.midY == screen.frame.midY, "Centred on the active screen")
            rec.fire()
            assert(hud.hudText.number == "1" && hud.hudText.subtitle == "Capturing in 1s" && rec.cursorShows == 2, "Tick updates the HUD")
            rec.fire()
            assert(!hud.isCountingDown && !hud.isShowingHUD && !hud.hasEscapeMonitors, "Finished countdown cleans up")
            assert(rec.removed == ["local", "global"] && rec.timer?.isValid == false, "Monitors removed, timer stopped")
            assert(events == ["now"] && rec.delayed.count == 1 && rec.delayed[0].delay == 0.06, "Completion waits for the HUD to go")
            rec.delayed[0].item.perform()
            assert(events == ["now", "done"], "Completion runs: \(events)")
            hud.cancel()
            assert(events == ["now", "done"], "Cancel when idle does nothing")

            hud.startCountdown(seconds: 3, screen: screen, onComplete: { events.append("never") }, onCancel: { events.append("esc") })
            let other = keyDown(0, "a")
            assert(rec.localHandler?(other) === other && hud.isCountingDown, "Other keys pass through")
            assert(rec.localHandler?(keyDown(53, "\u{1b}")) == nil && !hud.isCountingDown, "Esc is swallowed and cancels")
            assert(events.last == "esc", "Cancel callback runs")

            hud.startCountdown(seconds: 3, screen: screen, onComplete: { events.append("never") }, onCancel: { events.append("global esc") })
            rec.globalHandler?(other)
            rec.globalHandler?(keyDown(53, "\u{1b}"))
            assert(!hud.isCountingDown && events.last == "global esc", "Global Esc cancels: \(events)")

            hud.startCountdown(seconds: 1, screen: screen, onComplete: { events.append("late") }, onCancel: { events.append("pending cancel") })
            rec.fire()
            assert(!hud.isCountingDown && rec.delayed.count == 2, "Completion pending")
            hud.cancel()
            assert(events.last == "pending cancel" && rec.delayed[1].item.isCancelled, "Cancelling a pending completion drops it")

            assert(hud.hudScreen(requested: screen) === screen, "Requested screen wins")
            rec.active = nil
            assert(hud.hudScreen(requested: nil).frame == CountdownHUDController.mainScreen().frame, "Main screen last")
            assert(CountdownHUDController.mainScreen(screen) === screen, "The main screen when there is one")
            let imageView = NSImageView()
            CountdownHUDController.applyTimerIcon(nil, to: imageView)
            assert(imageView.image == nil, "No symbol, no icon")

            let orphanRec = CountdownRecorder()
            var orphan: CountdownHUDController? = CountdownHUDController(environment: orphanRec.environment())
            orphan?.startCountdown(seconds: 5, screen: screen, onComplete: {})
            orphan = nil
            assert(orphanRec.timer?.isValid == true, "Timer still running")
            orphanRec.fire()
            assert(orphanRec.timer?.isValid == false, "A timer outliving its controller stops itself")
        }

        // MARK: - Autoscroll Session With Injected System Calls

        testRunner("Capture: Autoscroll - HUD Placement and Global Keys") {
            let screenFrame = NSRect(x: 0, y: 0, width: 1000, height: 800)
            let above = AutoscrollCaptureCoordinator.hudFrame(regionRect: NSRect(x: 100, y: 100, width: 200, height: 100), screenFrame: screenFrame)
            assert(above == NSRect(x: 70, y: 212, width: 260, height: 36), "Above the region: \(above)")
            let below = AutoscrollCaptureCoordinator.hudFrame(regionRect: NSRect(x: 100, y: 700, width: 200, height: 90), screenFrame: screenFrame)
            assert(below == NSRect(x: 70, y: 652, width: 260, height: 36), "Below the region when there is no room above: \(below)")

            var actions: [AutoscrollCaptureCoordinator.HUDKeyAction] = []
            AutoscrollCaptureCoordinator.handleGlobalKeyDown(keyDown(0, "a")) { actions.append($0) }
            AutoscrollCaptureCoordinator.handleGlobalKeyDown(keyDown(36, "\r")) { actions.append($0) }
            AutoscrollCaptureCoordinator.handleGlobalKeyDown(keyDown(53, "\u{1b}")) { actions.append($0) }
            assert(actions == [.finish, .abort], "Global HUD keys: \(actions)")
        }

        testRunner("Capture: Autoscroll - Session Scrolls, Stitches, Records and Releases") {
            let document = [105, 210, 330, 420, 470].flatMap { top in [(15, top, 30, 12), (75, top, 30, 12)] }
            let f0 = renderBlocks(document, width: 600, height: 400, offset: 0)
            let f1 = renderBlocks(document, width: 600, height: 400, offset: 50)
            let f2 = renderBlocks(document, width: 600, height: 400, offset: 100)
            let screen = NSScreen()
            let region = SelectedRegionInfo(rect: NSRect(x: 100, y: 200, width: 600, height: 400), screen: screen, displayID: 9)
            var results: [CGImage?] = []

            let rec = AutoscrollRecorder()
            rec.frames = [f0, f1, f2, f2, f2]
            let coordinator = AutoscrollCaptureCoordinator(environment: rec.environment())
            coordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 1 && results[0]?.height == 500, "Two scrolls stitched: \(results.map { $0?.height })")
            assert(rec.processed.count == 1 && rec.processed[0] === results[0]!, "The stitched image goes to the pipeline")
            assert(rec.records.map(\.mode) == [.scrolling(rect: region.rect, screenFrame: screen.frame, displayID: 9)], "Recorded for repeat")
            let delta = ScrollingCaptureSpeed.slow.scrollDeltaPixels(forRegionHeight: 400)
            let center = CGPoint(x: screen.frame.minX + 400, y: 1000 - (screen.frame.minY + 400))
            assert(rec.scrolls.count == 4 && rec.scrolls.allSatisfy { $0.delta == delta && $0.point == center },
                   "Scrolls at the region centre until two unmoved frames: \(rec.scrolls)")
            let stepDelay = ScrollingCaptureSpeed.slow.stepDelayMicroseconds
            assert(rec.sleeps == [250_000, stepDelay, stepDelay, stepDelay, stepDelay], "Settle, then pause per step: \(rec.sleeps)")
            assert(rec.panels.count == 1 && rec.panels[0].sharingType == .none, "HUD shown, kept out of captures")
            assert(rec.removed == ["local", "global"] && coordinator.hudPanel == nil, "HUD dismissed")
            assert(!coordinator.isRunning, "Coordinator released")

            // Global Return finishes (via the main queue); unrelated keys do nothing
            rec.globalHandler?(keyDown(0, "a"))
            rec.globalHandler?(keyDown(36, "\r"))
            assert(coordinator.isFinishedEarly && !coordinator.isAborted, "Return finishes")

            // Aborted while the overlay goes away: nothing is captured
            let early = AutoscrollRecorder()
            early.frames = [f0]
            let earlyCoordinator = AutoscrollCaptureCoordinator(environment: early.environment())
            early.onSleep = { [weak earlyCoordinator] _ in earlyCoordinator?.isAborted = true }
            earlyCoordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 2 && results[1] == nil && early.captures == 0, "Abort before the first frame")
            assert(early.processed.isEmpty && early.removed == ["local", "global"] && !earlyCoordinator.isRunning, "Released")

            // First frame fails
            let failing = AutoscrollRecorder()
            let failingCoordinator = AutoscrollCaptureCoordinator(environment: failing.environment())
            failingCoordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 3 && results[2] == nil && failing.captures == 1 && failing.scrolls.isEmpty, "No first frame")

            // Esc during the session discards everything
            let aborted = AutoscrollRecorder()
            aborted.frames = [f0, f1, f2]
            let abortedCoordinator = AutoscrollCaptureCoordinator(environment: aborted.environment())
            aborted.onScroll = { [unowned aborted] in
                assert(aborted.localHandler?(keyDown(53, "\u{1b}")) == nil, "Esc is swallowed")
            }
            abortedCoordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 4 && results[3] == nil, "Aborted session completes with nil")
            assert(aborted.scrolls.count == 1 && aborted.captures == 1 && aborted.processed.isEmpty && aborted.records.isEmpty, "Nothing saved")

            // Finish button: keeps what was captured
            let finished = AutoscrollRecorder()
            finished.frames = [f0, f1]
            let finishedCoordinator = AutoscrollCaptureCoordinator(environment: finished.environment())
            finished.onScroll = { [unowned finished] in
                let button = finished.panels.last?.contentView?.subviews.compactMap { $0 as? NSButton }.first
                assert(button?.title == "Finish", "The HUD has a Finish button")
                button?.performClick(nil)
            }
            finishedCoordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 5 && results[4]?.height == 400, "Finished early keeps the first frame")
            assert(finished.processed.count == 1 && finished.records.count == 1, "Saved and recorded")
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        testRunner("Capture: Autoscroll - Start Flow, Permission and Re-entry") {
            let f0 = rowImage(width: 8, height: 8) { $0 % 2 == 0 ? 0 : 200 }
            let screen = NSScreen()
            let region = SelectedRegionInfo(rect: NSRect(x: 0, y: 0, width: 8, height: 8), screen: screen, displayID: 3)
            var results: [CGImage?] = []

            let rec = AutoscrollRecorder()
            rec.permitted = false
            let coordinator = AutoscrollCaptureCoordinator(environment: rec.environment())
            coordinator.startAutoscrollCapture { results.append($0) }
            coordinator.repeatAutoscrollCapture(region: region) { results.append($0) }
            assert(results.count == 2 && results.allSatisfy { $0 == nil } && rec.selection == nil, "Denied: nil at once")
            assert(!coordinator.isRunning, "Denied starts never claim the coordinator")

            rec.permitted = true
            coordinator.startAutoscrollCapture { results.append($0) }
            assert(coordinator.isRunning && rec.selection != nil, "Selection started, coordinator claimed")
            coordinator.startAutoscrollCapture { results.append($0) }
            assert(results.count == 3 && results[2] == nil && coordinator.isRunning, "Second start ignored")
            rec.selection?(nil)
            assert(results.count == 4 && results[3] == nil && !coordinator.isRunning, "Cancelled selection releases the coordinator")

            rec.frames = [f0, f0, f0]
            coordinator.startAutoscrollCapture { results.append($0) }
            rec.selection?(region)
            assert(results.count == 5 && results[4]?.height == 8 && !coordinator.isRunning, "Selected region captured")
            assert(rec.scrolls.count == 2, "Two unmoved frames end the session: \(rec.scrolls.count)")
        }

        // MARK: - Service Helpers

        testRunner("Capture: CaptureService - Active Fullscreen With Injected Grabber and Cursor Drawing") {
            let service = CaptureService()
            let image = rowImage(width: 4, height: 4) { _ in 0 }
            let mainID = CGMainDisplayID()
            var asked: [CGDirectDisplayID] = []
            let noScreen = service.captureActiveFullscreen(screen: nil) { asked.append($0); return image }
            assert(noScreen?.displayID == mainID && noScreen?.image === image && asked == [mainID], "No active screen: main display")
            if let main = NSScreen.main {
                assert(noScreen?.screen.frame == main.frame, "Shown on the main screen")
            }
            let blank = NSScreen()
            asked.removeAll()
            let shot = CaptureService.displayShot(of: blank, displayID: 5) { asked.append($0); return $0 == 5 ? image : nil }
            assert(shot.displayID == 5 && shot.image === image && shot.screen === blank && asked == [5], "The screen's display")
            asked.removeAll()
            let fallback = CaptureService.displayShot(of: blank, displayID: nil) { asked.append($0); return nil }
            assert(fallback.displayID == mainID && fallback.image == nil && asked == [mainID, mainID], "No ID: main display, retried")
            let mainShot = CaptureService.mainDisplayShot(main: nil) { _ in nil }
            assert(mainShot.image == nil && mainShot.displayID == mainID, "No main screen still yields a shot")
            if let first = NSScreen.screens.first {
                let active = service.captureActiveFullscreen(screen: first) { _ in image }
                assert(active?.screen === first && active?.displayID == (service.displayID(for: first) ?? mainID), "Active screen's display")
            }

            let base = rowImage(width: 32, height: 32) { _ in 255 }
            let drawn = CaptureService.drawCursor(NSCursor.arrow, at: NSPoint(x: 16, y: 16),
                                                  in: NSRect(x: 0, y: 0, width: 32, height: 32), over: base)
            assert(drawn.width == 32 && drawn.height == 32, "Same size")
            assert(pixelBytes(drawn) != pixelBytes(base), "The cursor is drawn")
        }

        testRunner("Capture: Recognition and Scroll Detection - Small Helpers") {
            assert(RecognitionService.textItems(from: nil, width: 10, height: 10).isEmpty, "No observations, no text")
            assert(RecognitionService.textItems(from: [], width: 10, height: 10).isEmpty, "Empty observations, no text")
            assert(RecognitionService.hasPixels(rowImage(width: 2, height: 2) { _ in 0 }), "A real image has pixels")

            assert(ScrollingCaptureService.rowsFit(height: 2, bpr: 16, byteStart: 0, byteCount: 16, len: 32), "Rows fit")
            assert(!ScrollingCaptureService.rowsFit(height: 2, bpr: 16, byteStart: 0, byteCount: 16, len: 31), "Last row overruns")
            assert(!ScrollingCaptureService.rowsFit(height: 2, bpr: 16, byteStart: 0, byteCount: 0, len: 32), "Empty span")
            let flat: ScrollingCaptureService.Signature = ([1, 1], [false, false])
            let content: ScrollingCaptureService.Signature = ([1, 2], [false, true])
            assert(ScrollingCaptureService.hasContent(flat, content) && ScrollingCaptureService.hasContent(content, flat), "Either frame")
            assert(!ScrollingCaptureService.hasContent(flat, flat), "Flat frames")
            assert(!ScrollingCaptureService.stillWins([]), "No candidates")
            assert(ScrollingCaptureService.stillWins([(0, 5), (10, 5)]), "No movement wins ties")
            assert(!ScrollingCaptureService.stillWins([(0, 4), (10, 5)]), "A better real shift wins")
            assert(!ScrollingCaptureService.stillWins([(10, 5)]), "Shift 0 not aligned")
            assert(ScrollingCaptureService.stillWins([(0, 1)]), "Only shift 0")
            assert(ScrollingCaptureService.RowSignatures.count(true) == 1 && ScrollingCaptureService.RowSignatures.count(false) == 0, "Counts")

            let frame = NSRect(x: 0, y: 0, width: 10, height: 10)
            let rect = NSRect(x: 1, y: 2, width: 3, height: 4)
            let area = LastCaptureRecord.AreaSelection(rect: rect, screenFrame: frame, displayID: 7)
            assert(LastCaptureRecord.Mode.region(rect: rect, screenFrame: frame, displayID: 7).areaSelection == area, "Region area")
            assert(LastCaptureRecord.Mode.scrolling(rect: rect, screenFrame: frame, displayID: 7).areaSelection == area, "Scrolling area")
            assert(LastCaptureRecord.Mode.ocr(rect: rect, screenFrame: frame, displayID: 7).areaSelection == area, "OCR area")
            assert(LastCaptureRecord.Mode.fullscreen.areaSelection == nil, "Fullscreen has no area")
            assert(LastCaptureRecord.Mode.window(windowID: 1, screenFrame: frame, isOCR: false).areaSelection == nil, "Window has no area")
        }
    }

    // MARK: - Helpers

    /// A BGRA image whose memory row r (top-down) is filled with the gray value `value(r)`
    private static func rowImage(width: Int, height: Int, value: (Int) -> UInt8) -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for r in 0..<height {
            let v = value(r)
            for x in 0..<width {
                let i = (r * width + x) * 4
                bytes[i] = v
                bytes[i + 1] = v
                bytes[i + 2] = v
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func isSRGB(_ space: CGColorSpace) -> Bool {
        (space.name as String?) == (CGColorSpace.sRGB as String)
    }

    private static func sameScreen(_ a: NSScreen?, _ b: NSScreen?) -> Bool {
        a?.frame == b?.frame
    }

    private static func grayImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private static func bgraContext(_ width: Int, _ height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )!
    }

    /// White canvas with black blocks (x, topRow, width, height) in top-down document rows, shifted up by `offset`
    private static func renderBlocks(_ blocks: [(Int, Int, Int, Int)], width: Int, height: Int, offset: Int) -> CGImage {
        let ctx = bgraContext(width, height)
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for (x, top, w, h) in blocks {
            ctx.fill(CGRect(x: x, y: height - (top - offset) - h, width: w, height: h))
        }
        return ctx.makeImage()!
    }

    /// BGRA bytes of an image, top row first
    private static func pixelBytes(_ image: CGImage) -> [UInt8] {
        let ctx = bgraContext(image.width, image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
    }

    private static func keyDown(_ keyCode: UInt16, _ characters: String) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        )!
    }
}

// MARK: - Recorders For Injected System Calls

/// Fake capture environment: records every system call and answers from its properties
private final class CaptureRecorder {
    var permitted = true
    /// Answers used (first to last) before `permitted`
    var answers: [Bool] = []
    var permissionRequests: [String] = []
    var delay = 0
    var includeCursor = false
    var screens: [NSScreen] = []
    var active: NSScreen?
    var runCountdowns = true
    var countdowns: [(seconds: Int, screen: NSScreen?, action: () -> Void)] = []
    var selections: [(mode: CaptureOverlayMode, delay: Int, completion: (CGImage?) -> Void)] = []
    var events: [String] = []
    var autoscrollImage: CGImage?
    var repeatedRegions: [SelectedRegionInfo] = []
    var recognizeResult: Result<RecognitionItem?, Error> = .success(nil)
    var recognized: [CGImage] = []
    var published: [String] = []
    var displayIDs: [ObjectIdentifier: CGDirectDisplayID] = [:]
    var displayImages: [CGDirectDisplayID: CGImage] = [:]
    var capturedDisplays: [CGDirectDisplayID] = []
    var activeShot: CaptureService.DisplayShot?
    var regionImage: CGImage?
    var regionCalls: [String] = []
    var windowImage: CGImage?
    var composited: [(screen: NSScreen, cropRect: NSRect?)] = []
    var compositeResult: CGImage?

    func environment() -> CaptureManager.Environment {
        CaptureManager.Environment(
            ensurePermissions: { [self] name in
                permissionRequests.append(name)
                return answers.isEmpty ? permitted : answers.removeFirst()
            },
            captureDelaySeconds: { [self] in delay },
            includeCursor: { [self] in includeCursor },
            screens: { [self] in screens },
            activeScreen: { [self] in active },
            countdown: { [self] seconds, screen, action in
                countdowns.append((seconds, screen, action))
                if runCountdowns { action() }
            },
            startSelection: { [self] in selections.append(($0, $1, $2)) },
            startRuler: { [self] in
                events.append("ruler")
                $0?("ruler")
            },
            startColorPicker: { [self] in
                events.append("picker")
                $0?("#FFFFFF")
            },
            startAutoscroll: { [self] in
                events.append("autoscroll")
                $0?(autoscrollImage)
            },
            repeatAutoscroll: { [self] in
                events.append("repeatAutoscroll")
                repeatedRegions.append($0)
            },
            recognize: { [self] image, completion in
                recognized.append(image)
                completion(recognizeResult)
            },
            publishRecognized: { [self] in published.append($0.payload) },
            displayID: { [self] in displayIDs[ObjectIdentifier($0)] },
            captureDisplay: { [self] in
                capturedDisplays.append($0)
                return displayImages[$0]
            },
            captureActiveFullscreen: { [self] in
                events.append("active")
                return activeShot
            },
            captureRegion: { [self] id, rect, size in
                regionCalls.append("\(id) \(rect) \(size)")
                return regionImage
            },
            captureWindow: { [self] in
                events.append("window \($0)")
                return windowImage
            },
            captureWindowWithCursor: { [self] in
                events.append("windowWithCursor \($0) \($1)")
                return windowImage
            },
            compositeCursor: { [self] _, screen, crop in
                composited.append((screen, crop))
                return compositeResult
            }
        )
    }
}

/// Fake countdown environment: a manually fired timer, recorded panels, monitors and delays
private final class CountdownRecorder {
    var cursorShows = 0
    var active: NSScreen?
    var timerBlock: ((Timer) -> Void)?
    var timer: Timer?
    var panels: [NSPanel] = []
    var localHandler: ((NSEvent) -> NSEvent?)?
    var globalHandler: ((NSEvent) -> Void)?
    var removed: [String] = []
    var delayed: [(delay: TimeInterval, item: DispatchWorkItem)] = []

    func fire() {
        if let timer = timer { timerBlock?(timer) }
    }

    func environment() -> CountdownHUDController.Environment {
        CountdownHUDController.Environment(
            showCursor: { [self] in cursorShows += 1 },
            activeScreen: { [self] in active },
            scheduleTimer: { [self] block in
                let created = Timer(timeInterval: 1, repeats: true, block: block)
                timerBlock = block
                timer = created
                return created
            },
            orderFront: { [self] in panels.append($0) },
            addLocalMonitor: { [self] in
                localHandler = $0
                return "local"
            },
            addGlobalMonitor: { [self] in
                globalHandler = $0
                return "global"
            },
            removeMonitor: { [self] in removed.append($0 as? String ?? "?") },
            onMain: { $0() },
            afterDelay: { [self] in delayed.append(($0, $1)) }
        )
    }
}

/// Fake autoscroll environment: synchronous queues, queued frames and recorded scrolls, HUD and output
private final class AutoscrollRecorder {
    var permitted = true
    var frames: [CGImage] = []
    var captures = 0
    var sleeps: [useconds_t] = []
    var scrolls: [(delta: Int32, point: CGPoint)] = []
    var onSleep: ((useconds_t) -> Void)?
    var onScroll: (() -> Void)?
    var panels: [NSPanel] = []
    var localHandler: ((NSEvent) -> NSEvent?)?
    var globalHandler: ((NSEvent) -> Void)?
    var removed: [String] = []
    var records: [LastCaptureRecord] = []
    var processed: [CGImage] = []
    var selection: ((SelectedRegionInfo?) -> Void)?

    func environment() -> AutoscrollCaptureCoordinator.Environment {
        AutoscrollCaptureCoordinator.Environment(
            ensurePermissions: { [self] _ in permitted },
            startRegionSelection: { [self] in selection = $0 },
            primaryScreenHeight: { 1000 },
            runInBackground: { $0() },
            onMain: { $0() },
            sleep: { [self] in
                sleeps.append($0)
                onSleep?($0)
            },
            captureRegion: { [self] _, _, _ in
                captures += 1
                return frames.isEmpty ? nil : frames.removeFirst()
            },
            postScroll: { [self] in
                scrolls.append(($0, $1))
                onScroll?()
            },
            scrollSpeed: { .slow },
            orderFront: { [self] in panels.append($0) },
            addLocalMonitor: { [self] in
                localHandler = $0
                return "local"
            },
            addGlobalMonitor: { [self] in
                globalHandler = $0
                return "global"
            },
            removeMonitor: { [self] in removed.append($0 as? String ?? "?") },
            recordCapture: { [self] in records.append($0) },
            process: { [self] in processed.append($0) }
        )
    }
}
