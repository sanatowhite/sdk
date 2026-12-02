import Foundation

/// A framework-free stand-in for `MetricKit`'s payloads.
///
/// **Why this exists at all.** `MetricKit` does not exist on the macOS host this package is built
/// and tested on, and even on iOS its payload types cannot be constructed by hand (their
/// properties are `readonly` and they are only vended by the OS). So the part that *decides* what
/// a payload means lives here, in plain structs, and the part that *reads* `MX*` objects lives
/// behind `#if canImport(MetricKit) && os(iOS)` in `MetricKitCollector.swift`. The mapping is then
/// testable on macOS with hand-built summaries — the same trade Android makes by reporting a
/// framework-free `FrameReport` instead of `androidx.metrics.FrameData`.
///
/// Nothing here imports `MetricKit`, and no `MX*` type appears in this file.

/// One histogram bucket, already reduced to a millisecond upper bound.
///
/// MetricKit histograms are bucketised (`MXHistogram<NSUnitDuration>`), so the exact sample values
/// are unrecoverable by design. Using the **upper bound** of the bucket as its representative value
/// over-estimates rather than under-estimates — the correct bias for a latency metric whose whole
/// purpose is catching regressions.
public struct MetricKitHistogramBucket: Equatable, Sendable {
    public let upperBoundMillis: Double
    public let count: Int64

    public init(upperBoundMillis: Double, count: Int64) {
        self.upperBoundMillis = upperBoundMillis
        self.count = count
    }
}

public struct MetricKitHistogram: Equatable, Sendable {
    public let buckets: [MetricKitHistogramBucket]

    public init(buckets: [MetricKitHistogramBucket]) {
        self.buckets = buckets
    }

    public var sampleCount: Int64 {
        buckets.reduce(0) { $0 + $1.count }
    }

    /// Count-weighted mean of the bucket upper bounds. `nil` for an empty histogram — reporting `0`
    /// would be a fabricated "instant launch".
    public var meanMillis: Int64? {
        let samples = sampleCount
        guard samples > 0 else { return nil }
        let total = buckets.reduce(0.0) { $0 + $1.upperBoundMillis * Double($1.count) }
        return Int64((total / Double(samples)).rounded())
    }

    /// Count-weighted sum — "how many milliseconds of hanging happened in this window".
    public var totalMillis: Int64? {
        let samples = sampleCount
        guard samples > 0 else { return nil }
        return Int64(buckets.reduce(0.0) { $0 + $1.upperBoundMillis * Double($1.count) }.rounded())
    }
}

/// Launch numbers from `MXAppLaunchMetric`, already in milliseconds.
public struct MetricKitLaunchSummary: Equatable, Sendable {
    /// `histogrammedTimeToFirstDraw` — Android's TTID.
    public let timeToFirstDrawMillis: Int64?
    /// `histogrammedApplicationResumeTime` — a *warm* launch, hence its own `StartupReport`.
    public let timeToResumeMillis: Int64?

    public init(timeToFirstDrawMillis: Int64?, timeToResumeMillis: Int64?) {
        self.timeToFirstDrawMillis = timeToFirstDrawMillis
        self.timeToResumeMillis = timeToResumeMillis
    }
}

/// Hang numbers from `MXAppResponsivenessMetric`.
public struct MetricKitHangSummary: Equatable, Sendable {
    public let meanHangMillis: Int64?
    public let totalHangMillis: Int64?
    public let hangCount: Int64

    public init(meanHangMillis: Int64?, totalHangMillis: Int64?, hangCount: Int64) {
        self.meanHangMillis = meanHangMillis
        self.totalHangMillis = totalHangMillis
        self.hangCount = hangCount
    }
}

/// Everything `MXMetricPayload` can say that this module forwards.
public struct MetricKitMetricSummary: Equatable, Sendable {
    public let launch: MetricKitLaunchSummary?
    public let hang: MetricKitHangSummary?

    public init(launch: MetricKitLaunchSummary? = nil, hang: MetricKitHangSummary? = nil) {
        self.launch = launch
        self.hang = hang
    }
}

/// One crash from `MXCrashDiagnostic`.
public struct MetricKitCrashDiagnosticSummary: Equatable, Sendable {
    /// Mach exception name, e.g. `EXC_BAD_ACCESS`.
    public let exceptionType: String?
    public let signal: Int?
    public let terminationReason: String?
    /// Whether a `MXCallStackTree` came with it. The tree itself is **not** forwarded: it is a
    /// multi-kilobyte JSON blob that belongs in the crash backend / MetricKit's own export, not in
    /// an analytics parameter list.
    public let hasCallStack: Bool

    public init(
        exceptionType: String?,
        signal: Int?,
        terminationReason: String?,
        hasCallStack: Bool
    ) {
        self.exceptionType = exceptionType
        self.signal = signal
        self.terminationReason = terminationReason
        self.hasCallStack = hasCallStack
    }
}

/// One hang from `MXHangDiagnostic` — the closest iOS analogue of an Android ANR.
public struct MetricKitHangDiagnosticSummary: Equatable, Sendable {
    public let hangMillis: Int64
    public let hasCallStack: Bool

    public init(hangMillis: Int64, hasCallStack: Bool) {
        self.hangMillis = hangMillis
        self.hasCallStack = hasCallStack
    }
}

public struct MetricKitDiagnosticSummary: Equatable, Sendable {
    public let crashes: [MetricKitCrashDiagnosticSummary]
    public let hangs: [MetricKitHangDiagnosticSummary]

    public init(
        crashes: [MetricKitCrashDiagnosticSummary] = [],
        hangs: [MetricKitHangDiagnosticSummary] = []
    ) {
        self.crashes = crashes
        self.hangs = hangs
    }
}

/// The `Error` handed to `Telemetry.crash` for a MetricKit crash diagnostic.
///
/// A concrete error with real fields rather than a formatted string: a backend that binds
/// `Telemetry` should be able to read `exceptionType`/`signal` without parsing text, and the crash
/// channel is typed precisely so that information survives. `fatal` is always `true` — MetricKit
/// only reports crashes, i.e. terminations.
public struct MetricKitCrashError: Error, Equatable, CustomStringConvertible {
    public let exceptionType: String?
    public let signal: Int?
    public let terminationReason: String?
    public let hasCallStack: Bool

    public init(
        exceptionType: String?,
        signal: Int?,
        terminationReason: String?,
        hasCallStack: Bool
    ) {
        self.exceptionType = exceptionType
        self.signal = signal
        self.terminationReason = terminationReason
        self.hasCallStack = hasCallStack
    }

    public var description: String {
        var parts: [String] = ["metrickit crash"]
        if let exceptionType { parts.append("exception=\(exceptionType)") }
        if let signal { parts.append("signal=\(signal)") }
        if let terminationReason { parts.append("termination=\(terminationReason)") }
        return parts.joined(separator: " ")
    }
}

/// Maps MetricKit summaries onto the same `Telemetry` calls Android makes for the same phenomena.
///
/// **Which channel each signal uses, and why:**
///
/// | iOS signal | `Telemetry` call | Android counterpart |
/// |---|---|---|
/// | launch histogram (TTFD) | `startup(StartupReport(.cold, …))` | `StartupTracker` → `startup` |
/// | launch histogram (resume) | `startup(StartupReport(.warm, …))` | `LaunchType.WARM` |
/// | app hang histogram | `anr(AnrReport(source: .watchdog))` + `event("anr")` | `AnrExitInfoReaper` → `anr` |
/// | hang diagnostic | `anr(AnrReport(source: .watchdog))` + `event("anr")` | ditto |
/// | crash diagnostic | `crash(error, fatal: true)` | `CrashRecorder` → `crash` |
///
/// `startup`/`anr`/`crash` are **typed methods**, because that is what they are on Android — there
/// is no `"anr"` event name in `:core-telemetry`. The `anr` event is emitted *in addition* because
/// `AnrReport` is a counter with only a `source` field: the milliseconds and the kind (aggregate
/// metric vs. discrete diagnostic) have nowhere else to go. This is the same "typed method counts,
/// event carries the detail" pairing `TelemetryDiagnosticLogSink` already uses in this module.
///
/// Crashes get **no** companion event, on purpose: `SamplingTelemetry` lets `crash` through
/// unconditionally but would sample an `event`, so a crash detail event would silently disappear in
/// exactly the sessions where the crash matters. Everything a reader needs is on
/// `MetricKitCrashError`.
/// `Sendable`: the only stored property is the immutable `telemetry` backend — the "no mutable
/// state" the doc comment below promises is now checked by the compiler.
public final class MetricKitReporter: Sendable {
    private let telemetry: any Telemetry

    public init(telemetry: any Telemetry) {
        self.telemetry = telemetry
    }

    /// Metrics are delivered once a day on a background queue, so this must be thread-safe;
    /// it is: the reporter holds no mutable state and the shipped `Telemetry` backends lock.
    public func report(_ summary: MetricKitMetricSummary) {
        if let launch = summary.launch {
            if let firstDraw = launch.timeToFirstDrawMillis {
                telemetry.startup(
                    StartupReport(launchType: .cold, timeToInitialDisplayMillis: firstDraw)
                )
            }
            // A resume is a *warm* launch on Android's terms (`LaunchType.WARM`). Folding it into
            // `timeToFullDisplayMillis` of the cold report would make a cold TTID and a warm resume
            // indistinguishable in one series, which is the one thing that series is for.
            if let resume = launch.timeToResumeMillis {
                telemetry.startup(
                    StartupReport(launchType: .warm, timeToInitialDisplayMillis: resume)
                )
            }
        }
        if let hang = summary.hang, (hang.hangCount > 0 || (hang.totalHangMillis ?? 0) > 0) {
            // The aggregate payload means "the main thread was unresponsive at least once in this
            // window", which is exactly one ANR-shaped fact. `AnrReport` has no room for the
            // duration, so the event below carries it.
            telemetry.anr(AnrReport(source: .watchdog))
            telemetry.eventIfEnabled(TelemetrySignalName.anr) {
                Self.params(
                    source: .watchdog,
                    kind: "metric",
                    hangMillis: hang.totalHangMillis,
                    meanHangMillis: hang.meanHangMillis,
                    hangCount: hang.hangCount,
                    hasCallStack: nil
                )
            }
        }
    }

    public func report(_ summary: MetricKitDiagnosticSummary) {
        for crash in summary.crashes {
            telemetry.crash(
                MetricKitCrashError(
                    exceptionType: crash.exceptionType,
                    signal: crash.signal,
                    terminationReason: crash.terminationReason,
                    hasCallStack: crash.hasCallStack
                ),
                fatal: true
            )
        }
        for hang in summary.hangs {
            telemetry.anr(AnrReport(source: .watchdog))
            telemetry.eventIfEnabled(TelemetrySignalName.anr) {
                Self.params(
                    source: .watchdog,
                    kind: "diagnostic",
                    hangMillis: hang.hangMillis,
                    meanHangMillis: nil,
                    hangCount: 1,
                    hasCallStack: hang.hasCallStack
                )
            }
        }
    }

    /// Params shared by both hang paths. `nil` fields are omitted rather than sent as `""`: an empty
    /// string in a numeric column is a parse error downstream, a missing key is not.
    static func params(
        source: AnrSource,
        kind: String,
        hangMillis: Int64?,
        meanHangMillis: Int64?,
        hangCount: Int64,
        hasCallStack: Bool?
    ) -> [String: String] {
        var params: [String: String] = [
            "source": source.rawValue,
            "kind": kind,
            "framework": "metrickit",
            "hang_count": String(hangCount),
        ]
        if let hangMillis { params["hang_millis"] = String(hangMillis) }
        if let meanHangMillis { params["mean_hang_millis"] = String(meanHangMillis) }
        if let hasCallStack { params["has_call_stack"] = hasCallStack ? "1" : "0" }
        return params
    }
}
