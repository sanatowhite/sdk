import Foundation

/// The names of the two signals this module delivers through `Telemetry.event` rather than
/// through a typed method.
///
/// Why there are only two: reading Android's `:core-telemetry` settles the question of naming —
/// `startup`/`frame`/`anr`/`crash`/`networkRequest` are **typed methods** there, not event names,
/// so "aligning the vocabulary with Android" means calling the same typed methods with the same
/// units. The `event` escape hatch is what Android reserves for facts a fixed schema cannot carry
/// (`memory_cheap_sample`, the WebSocket lifecycle), and the two names below follow that
/// convention. Note also that Android's log backends prefix their typed records with these exact
/// words (`LogcatTelemetry.frame` logs `"frame: …"`, its `anr` branch logs `"anr: …"`), and the iOS
/// `OSLogTelemetry` mirrors it.
public enum TelemetrySignalName {
    /// One sampled frame that stalled long enough to matter (see `JankSampler`).
    public static let jank = "jank"
    /// One hang's details. The *count* of hangs goes through `Telemetry.anr`, as on Android.
    public static let anr = "anr"
}

/// When a frame counts as janky, and when a stall is worth an individual report.
public struct JankPolicy: Equatable, Sendable {
    /// A frame at or above this duration is counted into `FrameReport.jankyFrames`.
    /// Default 16 ms = one 60 Hz refresh interval; a platform running at 120 Hz should pass
    /// `8` or it will report nothing.
    public var jankyFrameMillis: Double
    /// A frame at or above this is reported as **one** `jank` event. Default 100 ms: below that
    /// a user cannot reliably perceive a stall, and *every* frame would be an event above ~16 ms.
    public var reportThresholdMillis: Double
    /// Minimum gap between two `jank` events. Android's `WebSocketMetricEvent` comment makes the
    /// argument this mirrors: a per-frame telemetry call is a frequency model that rate-limits
    /// real backends and drowns every other event out of the session.
    public var reportCooldownMillis: Double

    public init(
        jankyFrameMillis: Double = 16,
        reportThresholdMillis: Double = 100,
        reportCooldownMillis: Double = 5_000
    ) {
        self.jankyFrameMillis = jankyFrameMillis
        self.reportThresholdMillis = reportThresholdMillis
        self.reportCooldownMillis = reportCooldownMillis
    }
}

/// Turns a stream of frame durations into the two signals `AppKitTelemetry` can carry:
///
/// 1. **aggregate** — `FrameReport` per screen on `flush()`, which is the exact shape Android's
///    `ScreenJankReporter` sends (`totalFrames`/`jankyFrames`/`jankyFrameRatio`, per screen, then
///    called again on the next window);
/// 2. **episode** — one `jank` event for a frame that crossed `reportThresholdMillis`, carrying the
///    numbers the aggregate cannot (`frame_millis`, `dropped_frames`, `longest_frame_millis`).
///
/// Deliberately **framework-free**: no `UIKit`, no `CADisplayLink`, no `MetricKit`, no `Date()`.
/// The frame source is `JankFrameDriver` (see `JankMonitor`) and the clock is injected, which is
/// what lets the thresholds, the longest-frame tracking and the cooldown be tested on a macOS host
/// where `CADisplayLink` does not exist at all. Android made the same split between
/// `ScreenJankReporter` (which owns `JankStats`) and the numbers it reports.
/// `@unchecked Sendable`: `windows`, `screenOrder`, `currentScreenName` and `lastReportAtMillis` are
/// read and written only with `lock` held; `telemetry`, `policy` and `nowMillis` are `let`. This is
/// the type `DisplayLinkJankDriver` calls into from the main run loop while `flush()`/`setScreen`
/// arrive from the host's threads, so the sharing is real, not hypothetical.
public final class JankSampler: @unchecked Sendable {
    private struct Window {
        var totalFrames: Int64 = 0
        var jankyFrames: Int64 = 0
        var longestFrameMillis: Double = 0
    }

    private let telemetry: any Telemetry
    private let policy: JankPolicy
    private let nowMillis: () -> Int64

    private let lock = NSLock()
    private var windows: [String: Window] = [:]
    /// Screen labels in first-seen order. `windows` alone would make `flush()` emit reports in
    /// hash order, i.e. the order would jitter between launches for the same session — a
    /// reported list whose order is not stable is a regression magnet for anything that consumes
    /// it positionally (and it made this module's own test flaky 50% of the time).
    private var screenOrder: [String] = []
    private var currentScreenName: String
    /// `nil` until the first episode report: a sentinel like `Int64.min` would overflow in the
    /// cooldown subtraction below.
    private var lastReportAtMillis: Int64?

    /// - Parameters:
    ///   - screenName: initial screen label. Android's `ScreenJankReporter` labels frames per
    ///     screen instead of keeping one global "current screen", because a screen switch mid-frame
    ///     would otherwise attribute the frame to whichever screen won the race. This sampler does
    ///     the same: the label is read at `record` time and becomes part of the bucket key.
    ///   - nowMillis: injected clock (production: wall clock milliseconds). Used **only** for the
    ///     report cooldown — never for frame durations, which come from the driver.
    public init(
        telemetry: any Telemetry,
        policy: JankPolicy = JankPolicy(),
        screenName: String = JankSampler.unknownScreenName,
        nowMillis: @escaping () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }
    ) {
        self.telemetry = telemetry
        self.policy = policy
        self.currentScreenName = screenName
        self.nowMillis = nowMillis
    }

    public static let unknownScreenName = "unknown"

    public var screenName: String {
        lock.lock()
        defer { lock.unlock() }
        return currentScreenName
    }

    /// Switches the label applied to subsequent frames. Frames already accumulated under the old
    /// label stay there and are reported on the next `flush()` under their own name.
    public func setScreen(_ name: String) {
        lock.lock()
        currentScreenName = name
        lock.unlock()
    }

    /// Longest single frame seen in the current (unflushed) window, across all screens.
    public var longestFrameMillis: Double {
        lock.lock()
        defer { lock.unlock() }
        return windows.values.map(\.longestFrameMillis).max() ?? 0
    }

    /// Records one frame. `durationMillis` is the wall time between two frame callbacks.
    ///
    /// Non-finite or negative durations are ignored rather than clamped: a first `CADisplayLink`
    /// tick has no previous timestamp, and a caller that reports its absolute timestamp would
    /// otherwise inject one enormous fake frame per `start()`.
    public func record(frameDurationMillis durationMillis: Double) {
        guard durationMillis.isFinite, durationMillis >= 0 else { return }

        lock.lock()
        let screen = currentScreenName
        if windows[screen] == nil {
            screenOrder.append(screen)
        }
        var window = windows[screen] ?? Window()
        window.totalFrames += 1
        if durationMillis >= policy.jankyFrameMillis {
            window.jankyFrames += 1
        }
        window.longestFrameMillis = max(window.longestFrameMillis, durationMillis)
        windows[screen] = window
        let isEpisode = durationMillis >= policy.reportThresholdMillis
        let reportedAt = nowMillis()
        let cooldownElapsed =
            lastReportAtMillis.map { reportedAt - $0 >= Int64(policy.reportCooldownMillis) } ?? true
        if isEpisode && cooldownElapsed {
            lastReportAtMillis = reportedAt
        }
        let totals = window
        lock.unlock()

        guard isEpisode && cooldownElapsed else { return }
        telemetry.eventIfEnabled(TelemetrySignalName.jank) {
            [
                "screen_name": screen,
                "frame_millis": String(Int64(durationMillis.rounded())),
                "dropped_frames": String(Self.droppedFrames(
                    for: durationMillis,
                    budgetMillis: policy.jankyFrameMillis
                )),
                "longest_frame_millis": String(Int64(totals.longestFrameMillis.rounded())),
                "janky_frames": String(totals.jankyFrames),
                "total_frames": String(totals.totalFrames),
            ]
        }
    }

    /// Reports one `FrameReport` per screen and resets the window — the direct analogue of
    /// Android's `ScreenJankReporter.flush()` (called from `onPause` there).
    public func flush() {
        lock.lock()
        let order = screenOrder
        let pending = windows
        windows.removeAll()
        screenOrder.removeAll()
        lock.unlock()

        // First-seen screen order, not dictionary order — see `screenOrder`'s comment.
        for screen in order {
            guard let window = pending[screen], window.totalFrames > 0 else { continue }
            telemetry.frame(
                FrameReport(
                    screenName: screen,
                    totalFrames: window.totalFrames,
                    jankyFrames: window.jankyFrames,
                    jankyFrameRatio: Double(window.jankyFrames) / Double(window.totalFrames)
                )
            )
        }
    }

    /// How many frames this stall cost, assuming `budgetMillis` per frame. A duration below one
    /// budget costs nothing (it is not a stall at all), which is why this clamps instead of
    /// rounding up.
    static func droppedFrames(for durationMillis: Double, budgetMillis: Double) -> Int64 {
        guard budgetMillis > 0 else { return 0 }
        let frames = (durationMillis / budgetMillis).rounded()
        return max(0, Int64(frames) - 1)
    }
}
