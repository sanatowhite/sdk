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
struct LogRecord {
    let level: LogLevel
    let tag: String
    let message: String
    let timestampMillis: Int64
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
