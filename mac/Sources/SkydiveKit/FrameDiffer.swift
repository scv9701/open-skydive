import Foundation

/// Finds where and when the screen changes, from a low-resolution luminance stream (LIVE.md §2.4).
///
/// Each frame is cut into a `cols`×`rows` grid and only the mean luminance per tile is kept, so
/// comparing two frames costs a few hundred subtractions and small noise (cursor blink, video
/// compression shimmer, anti-aliasing) averages out instead of lighting up a tile. A tile counts
/// as changed when its mean moves by more than `threshold` levels (0–255).
///
/// The output feeds two things: the dirty regions an observation carries (so the core and a
/// vision model can look at just what changed) and "settled" (no change for `settleMs`), which
/// replaces model-chosen `wait`s after actions that load something.
///
/// Pure Swift and clock-injectable so it can be tested without a screen. Thread-safe: frames
/// arrive on a capture queue while observations read the dirty set from elsewhere.
public final class FrameDiffer: @unchecked Sendable {
    public let cols: Int
    public let rows: Int
    /// Minimum change of a tile's mean luminance (0–255) that counts as a change.
    public let threshold: Double
    /// Quiet time after which the screen counts as settled.
    public let settleMs: UInt64

    private let clock: @Sendable () -> UInt64
    private let lock = NSLock()
    private var previous: [Double]?
    private var frameWidth = 0
    private var frameHeight = 0
    private var scale = 1.0
    private var originX = 0.0
    private var originY = 0.0
    /// Tiles changed since the last `takeDirty()` (the union over all frames in between).
    private var dirty: [Bool]
    private var lastChangeMs: UInt64?

    /// Monotonic milliseconds (unaffected by wall-clock changes).
    public static func monotonicMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

    public init(cols: Int = 32, rows: Int = 20, threshold: Double = 3, settleMs: UInt64 = 250,
                clock: @escaping @Sendable () -> UInt64 = { FrameDiffer.monotonicMs() }) {
        precondition(cols > 0 && rows > 0)
        self.cols = cols
        self.rows = rows
        self.threshold = threshold
        self.settleMs = settleMs
        self.clock = clock
        dirty = Array(repeating: false, count: cols * rows)
    }

    /// Feeds one frame of `width`×`height` luminance bytes (row-major, no padding). `scale` is
    /// screen points per frame pixel and `originX/Y` the display's top-left in global points.
    /// Returns the rectangles (`[x, y, w, h]`, points) that changed against the previous frame;
    /// the first frame is the baseline and reports nothing. A change of frame size (the display
    /// was reconfigured) counts as a change everywhere.
    @discardableResult
    public func feed(width: Int, height: Int, luma: [UInt8], scale: Double,
                     originX: Double = 0, originY: Double = 0) -> [[Double]] {
        precondition(luma.count >= width * height, "luma buffer smaller than width*height")
        let means = tileMeans(width: width, height: height, luma: luma)
        let now = clock()
        return lock.withLock {
            var changed = Array(repeating: false, count: cols * rows)
            if let previous, frameWidth == width, frameHeight == height {
                for i in 0..<means.count where abs(means[i] - previous[i]) > threshold { changed[i] = true }
            } else if previous != nil {
                changed = Array(repeating: true, count: cols * rows)
            }
            if previous == nil || changed.contains(true) { lastChangeMs = now }
            previous = means
            frameWidth = width; frameHeight = height
            self.scale = scale; self.originX = originX; self.originY = originY
            for i in 0..<changed.count where changed[i] { dirty[i] = true }
            return rects(changed)
        }
    }

    /// Union of everything that changed since the previous call, as merged rectangles; clears it.
    public func takeDirty() -> [[Double]] {
        lock.withLock {
            defer { dirty = Array(repeating: false, count: cols * rows) }
            return rects(dirty)
        }
    }

    /// Milliseconds since the last frame that changed anything (the first frame counts as a
    /// change). 0 before any frame arrived: an unwatched screen is never "settled".
    public var quietMs: UInt64 {
        let last = lock.withLock { lastChangeMs }
        guard let last else { return 0 }
        let now = clock()
        return now > last ? now - last : 0
    }

    /// No changed tile for at least `settleMs`.
    public var settled: Bool {
        lock.withLock { lastChangeMs != nil } && quietMs >= settleMs
    }

    /// Forgets the baseline and the dirty set (e.g. when the stream restarts).
    public func reset() {
        lock.withLock {
            previous = nil
            lastChangeMs = nil
            dirty = Array(repeating: false, count: cols * rows)
        }
    }

    // MARK: Internals

    private func tileMeans(width: Int, height: Int, luma: [UInt8]) -> [Double] {
        var means = Array(repeating: 0.0, count: cols * rows)
        luma.withUnsafeBufferPointer { px in
            for r in 0..<rows {
                let y0 = r * height / rows, y1 = (r + 1) * height / rows
                for c in 0..<cols {
                    let x0 = c * width / cols, x1 = (c + 1) * width / cols
                    let n = (x1 - x0) * (y1 - y0)
                    guard n > 0 else { continue } // frame narrower than the grid: empty tile
                    var sum = 0
                    for y in y0..<y1 {
                        let row = y * width
                        for x in x0..<x1 { sum += Int(px[row + x]) }
                    }
                    means[r * cols + c] = Double(sum) / Double(n)
                }
            }
        }
        return means
    }

    /// Merges marked tiles into rectangles: horizontal runs per row, then a run is stacked onto
    /// the rectangle directly above it when both span exactly the same columns. Not minimal, but
    /// cheap and good enough to keep a scrolling list or a loading page to one or two rects.
    /// Caller holds `lock`.
    private func rects(_ grid: [Bool]) -> [[Double]] {
        var open: [(c0: Int, c1: Int, r0: Int, r1: Int)] = []
        var done: [(c0: Int, c1: Int, r0: Int, r1: Int)] = []
        for r in 0..<rows {
            var runs: [(Int, Int)] = []
            var c = 0
            while c < cols {
                guard grid[r * cols + c] else { c += 1; continue }
                let start = c
                while c < cols, grid[r * cols + c] { c += 1 }
                runs.append((start, c - 1))
            }
            var next: [(c0: Int, c1: Int, r0: Int, r1: Int)] = []
            for (c0, c1) in runs {
                if let i = open.firstIndex(where: { $0.c0 == c0 && $0.c1 == c1 }) {
                    var rect = open.remove(at: i)
                    rect.r1 = r
                    next.append(rect)
                } else {
                    next.append((c0, c1, r, r))
                }
            }
            done += open // not continued in this row
            open = next
        }
        done += open
        guard frameWidth > 0, frameHeight > 0 else { return [] }
        return done.sorted { ($0.r0, $0.c0) < ($1.r0, $1.c0) }.map { t in
            let x0 = t.c0 * frameWidth / cols, x1 = (t.c1 + 1) * frameWidth / cols
            let y0 = t.r0 * frameHeight / rows, y1 = (t.r1 + 1) * frameHeight / rows
            return [originX + Double(x0) * scale, originY + Double(y0) * scale,
                    Double(x1 - x0) * scale, Double(y1 - y0) * scale].map { ($0 * 10).rounded() / 10 }
        }
    }
}
