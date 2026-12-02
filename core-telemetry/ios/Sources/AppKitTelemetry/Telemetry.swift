import Foundation

/// The pluggable analytics/crash/perf sink.
///
/// Mirrors Android `:core-telemetry`'s `Telemetry` interface: fixed-schema signals
/// (`startup`/`frame`/`networkRequest`/`crash`/`anr`) as typed methods, plus `event(_:)` as
/// the general escape hatch. Collectors never self-register; a composition root decides which
/// backends exist (Android: `Set<Telemetry>` multibinding).
///
/// One deliberate deviation from Android: `event` params are `[String: String]` rather than
/// `[String: Any?]`. `Any` makes the type non-`Sendable` and invites boxing at every call
/// site; analytics values are scalars in practice, so a string dictionary is both honest and
/// safe. Numbers are formatted by the caller.
/// `Sendable` because a backend instance is handed to every collector in the process — the
/// network metrics sink, the jank sampler, the ANR reaper, the crash bridge — and those write from
/// whatever thread the signal arrives on. Declaring it here is what makes the implementations
/// prove it instead of each call site scattering `@unchecked`.
public protocol Telemetry: AnyObject, Sendable {
    /// `false` means the backend is off (consent withdrawn, sampling excluded the session,
    /// no SDK configured). Callers use `eventIfEnabled` to skip param construction entirely.
    var isEnabled: Bool { get }

    func event(_ name: String, params: [String: String])
    func screenView(_ screenName: String)
    func startup(_ report: StartupReport)
    func frame(_ report: FrameReport)
    func networkRequest(_ report: NetworkRequestReport)
    /// Crashes are **never** sampled — see `SamplingTelemetry`.
    func crash(_ error: any Error, fatal: Bool)
    func anr(_ report: AnrReport)
}

extension Telemetry {
    public func event(_ name: String) {
        event(name, params: [:])
    }

    /// Builds `params` only when the backend is on, so a disabled backend costs nothing.
    public func eventIfEnabled(_ name: String, params: () -> [String: String]) {
        guard isEnabled else { return }
        event(name, params: params())
    }
}

public enum LaunchType: String, Sendable {
    case cold
    case warm
}

public struct StartupReport: Equatable, Sendable {
    public let launchType: LaunchType
    public let timeToInitialDisplayMillis: Int64
    public let timeToFullDisplayMillis: Int64?

    public init(
        launchType: LaunchType,
        timeToInitialDisplayMillis: Int64,
        timeToFullDisplayMillis: Int64? = nil
    ) {
        self.launchType = launchType
        self.timeToInitialDisplayMillis = timeToInitialDisplayMillis
        self.timeToFullDisplayMillis = timeToFullDisplayMillis
    }
}

/// Deliberately framework-free: Android's version refuses to expose `androidx.metrics.FrameData`
/// so every `Telemetry` implementation isn't forced onto JankStats. Same here — no `CADisplayLink`
/// or `MetricKit` type appears.
public struct FrameReport: Equatable, Sendable {
    public let screenName: String
    public let totalFrames: Int64
    public let jankyFrames: Int64
    public let jankyFrameRatio: Double

    public init(screenName: String, totalFrames: Int64, jankyFrames: Int64, jankyFrameRatio: Double) {
        self.screenName = screenName
        self.totalFrames = totalFrames
        self.jankyFrames = jankyFrames
        self.jankyFrameRatio = jankyFrameRatio
    }
}

public struct NetworkRequestReport: Equatable, Sendable {
    public let routeTemplate: String
    public let method: String
    public let httpStatus: Int?
    public let totalMillis: Int64
    public let failed: Bool

    public init(
        routeTemplate: String,
        method: String,
        httpStatus: Int?,
        totalMillis: Int64,
        failed: Bool
    ) {
        self.routeTemplate = routeTemplate
        self.method = method
        self.httpStatus = httpStatus
        self.totalMillis = totalMillis
        self.failed = failed
    }
}

/// The iOS analogue of Android's ANR (an unresponsive main thread, e.g. a watchdog
/// termination or a `MetricKit` hang diagnostic).
public enum AnrSource: String, Sendable {
    case watchdog
    case foregroundBeacon
}

public struct AnrReport: Equatable, Sendable {
    public let source: AnrSource

    public init(source: AnrSource) {
        self.source = source
    }
}

/// Discards everything. The correct default when no backend is configured — several
/// capability modules need *a* `Telemetry` to exist, and forcing an optional everywhere
/// would push nil-checks into every call site.
public final class NoOpTelemetry: Telemetry, Sendable {
    public static let shared = NoOpTelemetry()

    public init() {}

    public var isEnabled: Bool { false }
    public func event(_ name: String, params: [String: String]) {}
    public func screenView(_ screenName: String) {}
    public func startup(_ report: StartupReport) {}
    public func frame(_ report: FrameReport) {}
    public func networkRequest(_ report: NetworkRequestReport) {}
    public func crash(_ error: any Error, fatal: Bool) {}
    public func anr(_ report: AnrReport) {}
}

/// Fans out to several backends.
///
/// Android gets this for free from the `Set<Telemetry>` multibinding; Swift has no
/// multibinding, so the collection itself is the composition root's job — this type is what
/// it hands to everyone else.
/// `Sendable`: `backends` is the only stored property and it is immutable, so fan-out is a read of
/// a constant array of already-`Sendable` backends.
public final class CompositeTelemetry: Telemetry, Sendable {
    private let backends: [any Telemetry]

    public init(_ backends: [any Telemetry]) {
        self.backends = backends
    }

    public var isEnabled: Bool { backends.contains { $0.isEnabled } }

    public func event(_ name: String, params: [String: String]) {
        for backend in backends { backend.event(name, params: params) }
    }

    public func screenView(_ screenName: String) {
        for backend in backends { backend.screenView(screenName) }
    }

    public func startup(_ report: StartupReport) {
        for backend in backends { backend.startup(report) }
    }

    public func frame(_ report: FrameReport) {
        for backend in backends { backend.frame(report) }
    }

    public func networkRequest(_ report: NetworkRequestReport) {
        for backend in backends { backend.networkRequest(report) }
    }

    public func crash(_ error: any Error, fatal: Bool) {
        // Crashes fan out to **every** backend regardless of `isEnabled` — a disabled
        // analytics backend must still not swallow a crash record.
        for backend in backends { backend.crash(error, fatal: fatal) }
    }

    public func anr(_ report: AnrReport) {
        for backend in backends { backend.anr(report) }
    }
}
