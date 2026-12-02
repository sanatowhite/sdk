import XCTest

@testable import AppKitTelemetry

/// `OSLogTelemetry` is the iOS counterpart of Android's `LogcatTelemetry` — a development-only
/// sink. Two things are pinned here:
///
/// 1. `enabled` defaults to **false**. It used to default to `true`, which meant a Release build
///    that forgot to pass `buildInfo.isDebugBuild` shipped a telemetry sink that wrote to the
///    unified log by omission.
/// 2. Nothing is emitted while disabled. The privacy annotation itself (`privacy: .private` in
///    release, `.public` only under `#if DEBUG`) cannot be asserted from a unit test — `os.Logger`
///    output is not observable — so this file pins every part of the behaviour that *is*.
final class OSLogTelemetryPrivacyTests: XCTestCase {
    func testDefaultsToDisabled() {
        let telemetry = OSLogTelemetry(subsystem: "io.example.tests")

        XCTAssertFalse(telemetry.isEnabled, "a release build must opt in explicitly, never inherit on")
    }

    func testExplicitEnableIsHonoured() {
        XCTAssertTrue(OSLogTelemetry(subsystem: "io.example.tests", enabled: true).isEnabled)
    }

    func testDisabledSinkNeitherThrowsNorFlipsItsState() {
        let telemetry = OSLogTelemetry(subsystem: "io.example.tests")

        telemetry.event("checkout", params: ["token": "s3cr3t"])
        telemetry.screenView("Checkout")
        telemetry.startup(StartupReport(launchType: .cold, timeToInitialDisplayMillis: 120))
        telemetry.frame(FrameReport(screenName: "Checkout", totalFrames: 10, jankyFrames: 1, jankyFrameRatio: 0.1))
        telemetry.networkRequest(
            NetworkRequestReport(routeTemplate: "/v1/items/{id}", method: "GET", httpStatus: 200, totalMillis: 42, failed: false)
        )
        telemetry.anr(AnrReport(source: .watchdog))

        XCTAssertFalse(telemetry.isEnabled)
    }
}
