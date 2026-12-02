import AppKitInit
import Foundation

/// The one launch-time job `AppKitTelemetry` owns: report startup timing.
///
/// This is also the module's justification for its `AppKitInit` dependency (Android:
/// `:core-telemetry → :core-init`, because its collectors are `AppInitializer`s). Detection
/// never self-registers; the composition root hands this to `AppInitializers`.
public final class StartupReportingInitializer: AppInitializer, Sendable {
    public let group: InitializerGroup = .eager

    private let telemetry: any Telemetry
    private let launchType: LaunchType

    public init(telemetry: any Telemetry, launchType: LaunchType = .cold) {
        self.telemetry = telemetry
        self.launchType = launchType
    }

    public func initialize(_ context: AppLaunchContext) {
        telemetry.startup(
            StartupReport(
                launchType: launchType,
                timeToInitialDisplayMillis: context.elapsedSinceLaunchMillis()
            )
        )
    }
}

/// Bridges a `DiagnosticLogSink` into a `Telemetry` backend's `crash`/`event` channel for the
/// crash-handler path.
///
/// Kept inside this module (not a separate `-hilt`-style target) because it touches only types
/// this module already owns. The *reverse* bridge — `DiagnosticLogSink` writing into
/// `AppKitLogKit` — deliberately does **not** live here: that would give `AppKitTelemetry` a
/// dependency on `AppKitLogKit` and break its "zero glue" rule. It lives in the composition
/// root (`docs/examples/ios`).
public final class TelemetryDiagnosticLogSink: DiagnosticLogSink, Sendable {
    private let telemetry: any Telemetry
    private let tagPrefix: String

    public init(telemetry: any Telemetry, tagPrefix: String = "") {
        self.telemetry = telemetry
        self.tagPrefix = tagPrefix
    }

    public func log(level: DiagnosticLevel, tag: String, message: String, error: (any Error)?) {
        let renderedTag = tagPrefix.isEmpty ? tag : "\(tagPrefix)/\(tag)"
        telemetry.event(
            "diagnostic_log",
            params: [
                "level": level.rawValue,
                "tag": renderedTag,
                "message": message,
                "has_error": error == nil ? "0" : "1",
            ]
        )
        if let error, level == .fatal || level == .error {
            telemetry.crash(error, fatal: level == .fatal)
        }
    }
}
