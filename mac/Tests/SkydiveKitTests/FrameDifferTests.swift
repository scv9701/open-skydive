import Foundation
import XCTest
@testable import SkydiveKit

/// Settable clock for settle timing.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: UInt64 = 1_000
    var now: UInt64 { lock.withLock { ms } }
    func advance(_ d: UInt64) { lock.withLock { ms += d } }
}

final class FrameDifferTests: XCTestCase {
    // 320×200 frame, 32×20 grid => 10×10 px tiles; scale 4 => 40×40 pt tiles.
    let w = 320, h = 200

    func frame(_ base: UInt8 = 100) -> [UInt8] { Array(repeating: base, count: 320 * 200) }

    /// Fills tile (c, r) of `f` with `v`.
    func paint(_ f: inout [UInt8], col c: Int, row r: Int, _ v: UInt8) {
        for y in (r * 10)..<(r * 10 + 10) { for x in (c * 10)..<(c * 10 + 10) { f[y * 320 + x] = v } }
    }

    func testFirstFrameIsBaselineAndIdenticalFramesReportNothing() {
        let d = FrameDiffer()
        XCTAssertEqual(d.feed(width: w, height: h, luma: frame(), scale: 4), [])
        XCTAssertEqual(d.feed(width: w, height: h, luma: frame(), scale: 4), [])
        XCTAssertEqual(d.takeDirty(), [])
    }

    func testSingleTileChangeInScreenPoints() {
        let d = FrameDiffer()
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        var f = frame()
        paint(&f, col: 3, row: 2, 200)
        XCTAssertEqual(d.feed(width: w, height: h, luma: f, scale: 4), [[120, 80, 40, 40]])
        // With a display origin (secondary display left of the main one).
        let e = FrameDiffer()
        e.feed(width: w, height: h, luma: frame(), scale: 4, originX: -1280, originY: 0)
        XCTAssertEqual(e.feed(width: w, height: h, luma: f, scale: 4, originX: -1280, originY: 0), [[-1160, 80, 40, 40]])
    }

    func testNoiseBelowThresholdIsIgnored() {
        let d = FrameDiffer()
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        // Every pixel +1 level (compression shimmer) plus a blinking text caret, which after the
        // 4× downscale is a 1×3 px smudge at about a quarter of full contrast.
        var f = frame(101)
        for y in 50..<53 { f[y * 320 + 55] = 140 }
        XCTAssertEqual(d.feed(width: w, height: h, luma: f, scale: 4), [])
        XCTAssertEqual(d.takeDirty(), [])
    }

    func testAdjacentTilesMergeIntoRectangles() {
        let d = FrameDiffer()
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        var f = frame()
        // A 3×2 block of tiles (cols 4–6, rows 1–2) and a separate single tile at (20, 10).
        for r in 1...2 { for c in 4...6 { paint(&f, col: c, row: r, 30) } }
        paint(&f, col: 20, row: 10, 30)
        XCTAssertEqual(d.feed(width: w, height: h, luma: f, scale: 4),
                       [[160, 40, 120, 80], [800, 400, 40, 40]])
    }

    func testDirtyAccumulatesUntilTaken() {
        let d = FrameDiffer()
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        var f1 = frame()
        paint(&f1, col: 0, row: 0, 0)
        d.feed(width: w, height: h, luma: f1, scale: 4)
        var f2 = f1
        paint(&f2, col: 0, row: 1, 0)
        // Only the newly changed tile is reported for this frame ...
        XCTAssertEqual(d.feed(width: w, height: h, luma: f2, scale: 4), [[0, 40, 40, 40]])
        // ... but the dirty union covers both frames, merged vertically.
        XCTAssertEqual(d.takeDirty(), [[0, 0, 40, 80]])
        XCTAssertEqual(d.takeDirty(), [], "takeDirty clears")
    }

    func testFrameSizeChangeMarksEverythingDirty() {
        let d = FrameDiffer()
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        let small = Array(repeating: UInt8(100), count: 160 * 100)
        XCTAssertEqual(d.feed(width: 160, height: 100, luma: small, scale: 8), [[0, 0, 1280, 800]])
    }

    func testSettleTracksQuietTime() {
        let clock = TestClock()
        let d = FrameDiffer(clock: { clock.now })
        XCTAssertFalse(d.settled, "no frame yet: not settled")
        XCTAssertEqual(d.quietMs, 0)

        d.feed(width: w, height: h, luma: frame(), scale: 4)
        clock.advance(100)
        XCTAssertEqual(d.quietMs, 100)
        XCTAssertFalse(d.settled)

        // An unchanged frame does not reset quiet time.
        d.feed(width: w, height: h, luma: frame(), scale: 4)
        clock.advance(150)
        XCTAssertEqual(d.quietMs, 250)
        XCTAssertTrue(d.settled)

        // A change does.
        var f = frame()
        paint(&f, col: 1, row: 1, 0)
        d.feed(width: w, height: h, luma: f, scale: 4)
        XCTAssertEqual(d.quietMs, 0)
        XCTAssertFalse(d.settled)
        clock.advance(249)
        XCTAssertFalse(d.settled)
        clock.advance(1)
        XCTAssertTrue(d.settled)
    }

    func testCustomGridAndThreshold() {
        let d = FrameDiffer(cols: 4, rows: 2, threshold: 10)
        let base = Array(repeating: UInt8(0), count: 8 * 4) // 8×4 px => 2×2 px tiles
        d.feed(width: 8, height: 4, luma: base, scale: 1)
        var f = base
        f[0] = 40 // tile (0,0) mean +10: not more than the threshold
        XCTAssertEqual(d.feed(width: 8, height: 4, luma: f, scale: 1), [])
        f[1] = 80 // mean 10 -> 30: compared with the previous frame, not the first
        XCTAssertEqual(d.feed(width: 8, height: 4, luma: f, scale: 1), [[0, 0, 2, 2]])
    }
}
