import Foundation

/// Decides which of many like log lines reach the log file: the first of each kind, and then
/// one per interval.
///
/// A caller that can be made to log on demand (a peer that keeps retrying, a relay that keeps
/// handing over junk) would otherwise push every useful line out of the rotating file. The
/// lines held back still go to the unified log at debug level.
struct LogSpacing<Kind: Hashable> {
    var interval: TimeInterval = 30
    private var last: [Kind: Date] = [:]

    /// Whether a line of `kind` at `now` goes to the file. Saying yes counts as writing it.
    mutating func admits(_ kind: Kind, at now: Date = Date()) -> Bool {
        if let last = last[kind], now.timeIntervalSince(last) < interval {
            return false
        }
        last[kind] = now
        return true
    }
}
