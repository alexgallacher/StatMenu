import Foundation

/// Decides when a menu bar item whose content changed is worth redrawing.
///
/// Every new image makes macOS lay out and snapshot the item again for each menu bar copy, which costs far
/// more than sampling and drawing put together. So changes are shown at most every 5 s, and small ones
/// (a percent or two of jitter) at most every 10 s.
struct RedrawLimiter {
    static let interval: TimeInterval = 5
    static let minorInterval: TimeInterval = 10
    /// A change of this many units in any level (percentage points, degrees) counts as noticeable.
    static let noticeable = 5.0

    private var lastDraw = -TimeInterval.infinity
    private var lastLevels: [Double] = []
    /// The first readings after launch are placeholders, so the first few changes are shown at once.
    private var immediateDraws = 4

    /// Records a redraw and returns true if one is due. `force` skips the wait (e.g. a setting changed).
    mutating func shouldDraw(levels: [Double], force: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let isNoticeable = levels.count != lastLevels.count
            || zip(levels, lastLevels).contains { abs($0 - $1) >= Self.noticeable }
        let wait = isNoticeable ? Self.interval : Self.minorInterval
        // Half a second of slack, so timer leeway doesn't push a redraw back a whole tick.
        guard force || immediateDraws > 0 || now - lastDraw >= wait - 0.5 else { return false }
        if immediateDraws > 0 { immediateDraws -= 1 }
        lastDraw = now
        lastLevels = levels
        return true
    }
}
