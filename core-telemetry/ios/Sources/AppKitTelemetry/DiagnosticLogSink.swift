import Foundation

/// Severity of a diagnostic log line.
///
/// Owned by `AppKitTelemetry`; it must **not** reference `AppKitLogKit`'s `LogLevel` — the two
/// modules stay independent and the bridge maps one to the other. (Android: `:core-telemetry`
/// defines `DiagnosticLevel`, `:app` owns the mapping.)
public enum DiagnosticLevel: String, Sendable, CaseIterable {
    case debug
    case info
    case warning
    case error
    /// Written and **flushed immediately**. This is the level a crash handler uses; the
    /// sink implementation owns what "flush" means.
    case fatal
}

/// Where diagnostic log lines go.
///
/// Exists for exactly the two signals a `Telemetry` backend structurally cannot carry —
/// the same two the Android version calls out:
///
/// 1. the crash handler, which runs before any DI/composition root exists and whose own rule
///    forbids calling a `Telemetry` backend (that double-reports);
/// 2. the unresponsive-thread diagnostic dump, which is raw text, not a `Telemetry` event.
///
/// Everything else (`startup`/`frame`/`networkRequest`/`screenView`/ordinary crash count) is
/// delivered by binding a `Telemetry` backend directly, for free.
/// `Sendable` for the same reason as `Telemetry`: the crash handler writes to this sink from the
/// thread that is already dying, i.e. not the one that created it.
public protocol DiagnosticLogSink: AnyObject, Sendable {
    func log(level: DiagnosticLevel, tag: String, message: String, error: (any Error)?)
}

public final class NoOpDiagnosticLogSink: DiagnosticLogSink, Sendable {
    public static let shared = NoOpDiagnosticLogSink()

    public init() {}

    public func log(level: DiagnosticLevel, tag: String, message: String, error: (any Error)?) {}
}

/// Records lines in memory — for tests and for the debug log viewer.
/// `@unchecked Sendable`: `storage` is appended and read only with `lock` held, and `lock` itself is
/// immutable. `Line` is an immutable value type.
public final class InMemoryDiagnosticLogSink: DiagnosticLogSink, @unchecked Sendable {
    public struct Line: Equatable {
        public let level: DiagnosticLevel
        public let tag: String
        public let message: String
        public let hasError: Bool
    }

    private let lock = NSLock()
    private var storage: [Line] = []

    public init() {}

    public func log(level: DiagnosticLevel, tag: String, message: String, error: (any Error)?) {
        lock.lock()
        storage.append(Line(level: level, tag: tag, message: message, hasError: error != nil))
        lock.unlock()
    }

    public var lines: [Line] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
