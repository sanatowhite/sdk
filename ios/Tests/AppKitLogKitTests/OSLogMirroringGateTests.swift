import Foundation
import XCTest

@testable import AppKitLogKit

/// `LogKitConfig.mirrorToOSLog` used to be honoured unconditionally, and the mirror writes
/// `message` and `tag` to the unified log with `privacy: .public` — user text, in a system-wide
/// unencrypted log, from the one module whose entire purpose is that the text is encrypted.
/// "In practice only in debug" was a comment, not a mechanism.
///
/// The mechanism is now: the switch is a *request*, and only a `DEBUG` compilation of this
/// package can honour it. `shouldMirrorToOSLog` is the whole rule as a pure function, so the
/// release half is assertable from a debug test run (which is the only kind this repo runs).
final class OSLogMirroringGateTests: XCTestCase {
    func testAReleaseCompilationIgnoresTheRequest() {
        XCTAssertFalse(
            LogKit.shouldMirrorToOSLog(requested: true, compiledInDebug: false),
            "a release build must stay structurally incapable of writing user text to os_log"
        )
    }

    func testADebugCompilationHonoursTheRequest() {
        XCTAssertTrue(LogKit.shouldMirrorToOSLog(requested: true, compiledInDebug: true))
    }

    func testTheRequestCanStillTurnItOffInDebug() {
        XCTAssertFalse(LogKit.shouldMirrorToOSLog(requested: false, compiledInDebug: true))
    }

    /// Ties the constant `install` actually reads to the compilation configuration this test
    /// file sees. Under `swift test` (debug) both are `true`; under `swift test -c release` both
    /// are `false` — so a hardcoded `true` would only be caught by the release run. That is
    /// exactly why the pure-function tests above exist alongside it.
    func testTheCompiledInConstantMatchesThisCompilationsConfiguration() {
        #if DEBUG
        XCTAssertTrue(LogKit.osLogMirroringCompiledIn)
        #else
        XCTAssertFalse(LogKit.osLogMirroringCompiledIn)
        #endif
    }
}
