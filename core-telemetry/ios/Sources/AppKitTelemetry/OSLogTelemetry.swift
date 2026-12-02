import Foundation

#if canImport(os)
import os
#endif

/// `os.Logger` backend — the iOS equivalent of Android's `LogcatTelemetry`.
///
/// Deliberately the *same* shape as the Android logcat backend: a development-only sink that
/// makes signals visible in Console/`log stream` while a host hasn't wired a real APM yet.
/// It reports no metric, stores nothing, and is safe to leave enabled in Debug builds.
///
/// ## Privacy
///
/// Everything this type writes used to be interpolated with `privacy: .public`, which puts event
/// params, screen names, route templates and `String(describing: error)` verbatim into the unified
/// log — where `sysdiagnose` collects them and any attached debugger can read them back out. Those
/// are exactly the values a host is most likely to fill with user data (`authorization`, emails,
/// resource ids).
///
/// Now every line is `.private` unless the build is `DEBUG`: release builds still get the *fact*
/// that a line was emitted with a redacted payload, Debug builds keep full readability because
/// that is the whole point of this sink. `#if DEBUG` rather than a runtime flag on purpose — a
/// runtime flag can be flipped by a misconfiguration, a compile-time one cannot ship.
///
/// `enabled` defaults to `false`, mirroring Android's rule that the logcat backend is only ever
/// installed on debuggable builds: a composition root passes `buildInfo.isDebugBuild`.
/// `Sendable`: `isEnabled` and `logger` are both `let`, and `os.Logger` is documented as safe to use
/// from any thread (`Logger` itself conforms to `Sendable`).
public final class OSLogTelemetry: Telemetry, Sendable {
    public let isEnabled: Bool

    #if canImport(os)
    private let logger: Logger
    #endif

    /// - Parameter enabled: pass `AppBuildInfo.isDebugBuild` in a composition root. It defaults to
    ///   `false` — a Release build must opt in explicitly, never inherit "on" by omission.
    public init(subsystem: String, category: String = "telemetry", enabled: Bool = false) {
        self.isEnabled = enabled
        #if canImport(os)
        self.logger = Logger(subsystem: subsystem, category: category)
        #endif
    }

    public func event(_ name: String, params: [String: String]) {
        guard isEnabled else { return }
        let rendered = params
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        log("event \(name) \(rendered)")
    }

    public func screenView(_ screenName: String) {
        guard isEnabled else { return }
        log("screen \(screenName)")
    }

    public func startup(_ report: StartupReport) {
        guard isEnabled else { return }
        log(
            "startup \(report.launchType.rawValue) ttid=\(report.timeToInitialDisplayMillis)ms"
                + (report.timeToFullDisplayMillis.map { " ttfd=\($0)ms" } ?? "")
        )
    }

    public func frame(_ report: FrameReport) {
        guard isEnabled else { return }
        log(
            "jank \(report.screenName) \(report.jankyFrames)/\(report.totalFrames) "
                + "ratio=\(String(format: "%.3f", report.jankyFrameRatio))"
        )
    }

    public func networkRequest(_ report: NetworkRequestReport) {
        guard isEnabled else { return }
        log(
            "net \(report.method) \(report.routeTemplate) status=\(report.httpStatus.map(String.init) ?? "-") "
                + "\(report.totalMillis)ms failed=\(report.failed)"
        )
    }

    public func crash(_ error: any Error, fatal: Bool) {
        // Crashes bypass `isEnabled` — matching every other backend in this module. A
        // disabled log backend is not a reason to lose the crash line.
        log("crash fatal=\(fatal) \(String(describing: error))", level: .fault)
    }

    public func anr(_ report: AnrReport) {
        guard isEnabled else { return }
        log("anr source=\(report.source.rawValue)", level: .fault)
    }

    private func log(_ message: String, level: OSLogType = .default) {
        #if canImport(os)
        #if DEBUG
        // Debug builds: fully readable, that is what this sink is for.
        logger.log(level: level, "\(message, privacy: .public)")
        #else
        // Release builds: the message includes event params / screen names / route templates /
        // error descriptions, i.e. possibly user data. `.private` keeps it out of `sysdiagnose`
        // and out of any other process's view of the unified log.
        logger.log(level: level, "\(message, privacy: .private)")
        #endif
        #else
        _ = message
        _ = level
        #endif
    }
}
