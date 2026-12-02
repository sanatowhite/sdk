import Foundation

/// Log severity.
///
/// **Frozen at these five.** Android `:logkit` makes the same promise for the same reason: the
/// public API is additive-only, and adding an enum case breaks every consumer's exhaustive
/// `switch`. A sixth level would therefore be a breaking change and will not happen; use
/// `verbose`/`debug` if you think you need one.
public enum LogLevel: Int, CaseIterable, Sendable, Comparable {
    case verbose = 0
    case debug = 1
    case info = 2
    case warning = 3
    case error = 4

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var symbol: String {
        switch self {
        case .verbose: return "V"
        case .debug: return "D"
        case .info: return "I"
        case .warning: return "W"
        case .error: return "E"
        }
    }
}

/// One log line, before it is serialized.
///
/// The field set is dictated by the shared `LKF1` record layout, not by what this module finds
/// useful: `seq` is the record's total order (timestamps are display-only and may be out of order
/// with respect to `seq`), `elapsedNanos` is a monotonic anchor, and `threadID`/`threadName` are
/// what an Android engineer expects to see next to a line.
struct LogRecord {
    let seq: Int64
    let level: LogLevel
    let tag: String
    let message: String
    let threadID: Int32
    let threadName: String
    let timestampMillis: Int64
    let elapsedNanos: Int64
}

/// A line read back out of an archive.
public struct DecodedLogRecord: Equatable, Sendable {
    public let level: LogLevel
    public let tag: String
    public let message: String
    public let timestampMillis: Int64

    public init(level: LogLevel, tag: String, message: String, timestampMillis: Int64) {
        self.level = level
        self.tag = tag
        self.message = message
        self.timestampMillis = timestampMillis
    }
}
