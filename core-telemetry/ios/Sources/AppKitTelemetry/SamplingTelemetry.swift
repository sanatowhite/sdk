import Foundation

/// Session-level sampling — **not** per-event randomness.
///
/// Same argument as Android's `SamplingTelemetry`: if events A and B of the same funnel are
/// sampled independently, the funnel is distorted. So one draw decides the whole session.
///
/// `randomValue` is injected instead of computed internally purely so this is testable; in
/// production pass `Double.random(in: 0..<1)` once per launch.
/// `Sendable`: both stored properties are `let`, and `delegate` is itself `Sendable`.
public final class SamplingTelemetry: Telemetry, Sendable {
    private let delegate: any Telemetry
    private let sessionSampledIn: Bool

    public init(delegate: any Telemetry, sampleRate: Double, randomValue: Double) {
        self.delegate = delegate
        let clamped = min(max(sampleRate, 0), 1)
        self.sessionSampledIn = randomValue < clamped
    }

    /// Whether this session is being reported at all — useful for debug overlays.
    public var isSessionSampledIn: Bool { sessionSampledIn }

    public var isEnabled: Bool { sessionSampledIn && delegate.isEnabled }

    private func ifSampledIn(_ action: () -> Void) {
        guard sessionSampledIn else { return }
        action()
    }

    public func event(_ name: String, params: [String: String]) {
        ifSampledIn { delegate.event(name, params: params) }
    }

    public func screenView(_ screenName: String) {
        ifSampledIn { delegate.screenView(screenName) }
    }

    public func startup(_ report: StartupReport) {
        ifSampledIn { delegate.startup(report) }
    }

    public func frame(_ report: FrameReport) {
        ifSampledIn { delegate.frame(report) }
    }

    public func networkRequest(_ report: NetworkRequestReport) {
        ifSampledIn { delegate.networkRequest(report) }
    }

    /// Crashes bypass sampling with no exception — sampling crash reports systematically
    /// under-reports the crash rate.
    public func crash(_ error: any Error, fatal: Bool) {
        delegate.crash(error, fatal: fatal)
    }

    public func anr(_ report: AnrReport) {
        ifSampledIn { delegate.anr(report) }
    }
}
