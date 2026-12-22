import Foundation

/// Limits how often an expensive reading is taken. Based on time rather than tick counts, so choosing a
/// faster refresh interval doesn't also speed up readings that never needed it.
struct Cadence {
    private var last = -TimeInterval.infinity

    /// True when at least `seconds` have passed since the last time this returned true. Half a second of
    /// slack absorbs timer leeway, so a reading due every 10 s isn't pushed back a whole tick.
    mutating func isDue(every seconds: TimeInterval) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= seconds - 0.5 else { return false }
        last = now
        return true
    }

    /// Makes the next `isDue` return true.
    mutating func reset() { last = -.infinity }
}
