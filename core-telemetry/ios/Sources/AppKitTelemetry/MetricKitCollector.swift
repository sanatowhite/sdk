import Foundation

#if canImport(MetricKit) && os(iOS)
import MetricKit
#endif

/// The iOS half of Android's crash/ANR reaping: MetricKit's daily payloads, replayed into
/// `Telemetry`.
///
/// **Why MetricKit is the right counterpart.** Android's `CrashRecorder` writes a marker file
/// during the crash and reports it on the *next* launch; `AnrExitInfoReaper` asks the system for
/// `ApplicationExitInfo` records afterwards. iOS has exactly one supported way to learn about a
/// termination or a hang after the fact, and it is MetricKit: the OS aggregates and delivers
/// `MXDiagnosticPayload` (crashes, hangs) plus `MXMetricPayload` (launch, responsiveness) roughly
/// once per day, and `MXMetricManager.pastPayloads` replays what arrived while the app was not
/// running. Nothing is written by this module and nothing is read at launch — the OS already did
/// the recording.
///
/// **Default off, and never self-registering.** `enabled` defaults to `false`, and nothing is
/// subscribed until the host calls `install()`. That is the iOS form of Android's "collectors never
/// self-register": there is no `+load`, no `ContentProvider`, no global. A host that never installs
/// this pays nothing and receives nothing.
///
/// **What degrades, and where.** On macOS (where this package is built and tested) `MetricKit`
/// either does not exist or is a different, newer API surface, so `install()` is a documented
/// no-op returning `false` and `isRunning` stays `false`. The mapping logic is *not* behind the
/// `#if` — it lives in `MetricKitReport.swift` in terms of plain summaries, so it is tested on
/// macOS. Only the `MX*` reading and the subscriber registration are gated.
///
/// **Why still `MX*` with an iOS 27 floor.** The SDK already marks `MXMetricPayload` /
/// `MXDiagnosticPayload` as `API_TO_BE_DEPRECATED("Use MetricReport instead.")`, i.e. the successor
/// is announced but not yet deprecated-enforced. Moving to `MetricReport` / `DiagnosticReport` would
/// change the delivery model (they are async report streams, not a subscriber callback) and is a
/// separate design change, not a rename. The `@available(iOS 14.0, *)` guards stay even though the
/// package floor is now higher: they are what keeps the `MX*` block honest about when that API
/// actually exists, and they cost nothing.
/// `@unchecked Sendable`: `running` and `subscriber` are only touched with `lock` held; `reporter`
/// and `enabled` are `let`. `MXMetricManager.add/remove` are called after the lock is released so a
/// re-entrant delegate callback cannot deadlock.
public final class MetricKitCollector: @unchecked Sendable {
    private let reporter: MetricKitReporter
    private let enabled: Bool
    private let lock = NSLock()
    private var running = false

    #if canImport(MetricKit) && os(iOS)
    /// Retained here because `MXMetricManager` does not keep its subscribers alive.
    private var subscriber: AnyObject?
    #endif

    /// - Parameters:
    ///   - reporter: the mapper (framework-free) this collector feeds.
    ///   - enabled: the host's consent/gate. `false` (the default) makes `install()` a no-op, so a
    ///     build that ships the collector before the consent screen exists cannot accidentally
    ///     collect.
    public init(reporter: MetricKitReporter, enabled: Bool = false) {
        self.reporter = reporter
        self.enabled = enabled
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// Subscribes to MetricKit.
    ///
    /// - Returns: `true` when a subscription actually exists. `false` means one of: the host did not
    ///   enable it, this platform has no usable MetricKit, or it was already installed.
    @discardableResult
    public func install() -> Bool {
        guard enabled else { return false }

        #if canImport(MetricKit) && os(iOS)
        if #available(iOS 14.0, *) {
            lock.lock()
            if running {
                lock.unlock()
                return true
            }
            let subscriber = MetricKitSubscriber(reporter: reporter)
            self.subscriber = subscriber
            running = true
            lock.unlock()
            MXMetricManager.shared.add(subscriber)
            return true
        }
        #endif

        return false
    }

    /// Unsubscribes. Idempotent, and safe to call on a platform that never installed.
    public func uninstall() {
        #if canImport(MetricKit) && os(iOS)
        if #available(iOS 14.0, *) {
            lock.lock()
            let subscriber = self.subscriber
            self.subscriber = nil
            running = false
            lock.unlock()
            if let subscriber = subscriber as? MetricKitSubscriber {
                MXMetricManager.shared.remove(subscriber)
            }
        }
        #endif
    }
}

#if canImport(MetricKit) && os(iOS)
/// Reads `MX*` objects and hands plain summaries to the reporter.
///
/// Every `MetricKit` type in this package lives inside this block. The public surface of
/// `AppKitTelemetry` stays framework-free, so a host that imports the module never needs
/// `import MetricKit` to use it — the same rule ADR 0011 states for vendor types.
@available(iOS 14.0, *)
final class MetricKitSubscriber: NSObject, MXMetricManagerSubscriber {
    private let reporter: MetricKitReporter

    init(reporter: MetricKitReporter) {
        self.reporter = reporter
        super.init()
    }

    /// Delivered on a background queue, at most about once a day.
    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            reporter.report(MetricKitPayloadReader.summary(of: payload))
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            reporter.report(MetricKitPayloadReader.summary(of: payload))
        }
    }
}

@available(iOS 14.0, *)
enum MetricKitPayloadReader {
    static func summary(of payload: MXMetricPayload) -> MetricKitMetricSummary {
        MetricKitMetricSummary(
            launch: payload.applicationLaunchMetrics.map(launchSummary(of:)),
            hang: payload.applicationResponsivenessMetrics.map(hangSummary(of:))
        )
    }

    static func summary(of payload: MXDiagnosticPayload) -> MetricKitDiagnosticSummary {
        MetricKitDiagnosticSummary(
            crashes: (payload.crashDiagnostics ?? []).map { diagnostic in
                MetricKitCrashDiagnosticSummary(
                    exceptionType: exceptionName(diagnostic.exceptionType),
                    signal: diagnostic.signal?.intValue,
                    terminationReason: diagnostic.terminationReason,
                    hasCallStack: !diagnostic.callStackTree.jsonRepresentation().isEmpty
                )
            },
            hangs: (payload.hangDiagnostics ?? []).map { diagnostic in
                MetricKitHangDiagnosticSummary(
                    hangMillis: Int64(
                        diagnostic.hangDuration.converted(to: .milliseconds).value.rounded()
                    ),
                    hasCallStack: !diagnostic.callStackTree.jsonRepresentation().isEmpty
                )
            }
        )
    }

    private static func launchSummary(of metric: MXAppLaunchMetric) -> MetricKitLaunchSummary {
        let firstDraw = histogram(of: metric.histogrammedTimeToFirstDraw)
        let resume = histogram(of: metric.histogrammedApplicationResumeTime)
        return MetricKitLaunchSummary(
            timeToFirstDrawMillis: firstDraw.meanMillis,
            timeToResumeMillis: resume.meanMillis
        )
    }

    private static func hangSummary(of metric: MXAppResponsivenessMetric) -> MetricKitHangSummary {
        let hang = histogram(of: metric.histogrammedApplicationHangTime)
        return MetricKitHangSummary(
            meanHangMillis: hang.meanMillis,
            totalHangMillis: hang.totalMillis,
            hangCount: hang.sampleCount
        )
    }

    /// `MXHistogram` is bucketised and its enumerator is the only way in — there is no
    /// `first`/`allObjects` accessor. The bucket's **end** becomes its representative value; see
    /// `MetricKitHistogramBucket`.
    private static func histogram(of histogram: MXHistogram<UnitDuration>) -> MetricKitHistogram {
        var buckets: [MetricKitHistogramBucket] = []
        let enumerator = histogram.bucketEnumerator
        while let bucket = enumerator.nextObject() as? MXHistogramBucket<UnitDuration> {
            buckets.append(
                MetricKitHistogramBucket(
                    upperBoundMillis: bucket.bucketEnd.converted(to: .milliseconds).value,
                    count: Int64(bucket.bucketCount)
                )
            )
        }
        return MetricKitHistogram(buckets: buckets)
    }

    /// `MXCrashDiagnostic.exceptionType` is the raw Mach exception number, which is unreadable in a
    /// dashboard, so it is also sent as its `EXC_*` name.
    private static func exceptionName(_ value: NSNumber?) -> String? {
        guard let value else { return nil }
        switch value.int32Value {
        case 1: return "EXC_BAD_ACCESS"
        case 2: return "EXC_BAD_INSTRUCTION"
        case 3: return "EXC_ARITHMETIC"
        case 4: return "EXC_EMULATION"
        case 5: return "EXC_SOFTWARE"
        case 6: return "EXC_BREAKPOINT"
        case 10: return "EXC_CRASH"
        case 11: return "EXC_RESOURCE"
        case 12: return "EXC_GUARD"
        default: return "EXC_\(value.int32Value)"
        }
    }
}
#endif
