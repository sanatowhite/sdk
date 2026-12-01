import Foundation

#if canImport(os)
import os
#endif

/// `os.Logger` backend — the iOS equivalent of Android's `LogcatTelemetry`.
///
/// Deliberately the *same* shape as the Android logcat backend: a development-only sink that
/// makes signals visible in Console/`log stream` while a host hasn't wired a real APM yet.
/// It reports no metric, stores nothing, and is safe to leave enabled in Debug builds.
public final class OSLogTelemetry: Telemetry {
    public let isEnabled: Bool

    #if canImport(os)
    private let logger: Logger
    #endif

    /// - Parameter enabled: pass `AppBuildInfo.isDebugBuild` in a composition root; a
    ///   Release build normally wants this off, because these lines go to the device log.
    public init(subsystem: String, category: String = "telemetry", enabled: Bool = true) {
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
        logger.log(level: level, "\(message, privacy: .public)")
        #else
        _ = message
        _ = level
        #endif
    }
}
