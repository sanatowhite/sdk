import XCTest
@testable import AppKitPermissionKit

/// The parts of the *real* gateway that are pure functions, so they can be asserted on a macOS host
/// with no camera, no photo library and no ATT prompt. The framework calls around them
/// (`AVCaptureDevice.authorizationStatus`, `PHPhotoLibrary.requestAuthorization`, …) stay uncovered
/// here on purpose — see the module doc's coverage gaps for the simulator recipe.
final class SystemPermissionGatewayPolicyTests: XCTestCase {
    /// On iOS a prompt that has been answered is never shown again, so only `.notDetermined` is
    /// askable. Anything looser makes the coordinator prompt into the void.
    func testOnlyNotDeterminedIsAskable() {
        for status in PermissionStatus.allCases {
            XCTAssertEqual(
                SystemPermissionGateway.canAskAgain(for: status),
                status == .notDetermined,
                "canAskAgain(for: \(status))"
            )
        }
    }

    func testDeniedIsNotAskableWhileItsStillPossibleToOpenSettings() {
        XCTAssertFalse(SystemPermissionGateway.canAskAgain(for: .denied))
        XCTAssertEqual(
            PermissionDecision().decide(
                kind: .camera,
                status: .denied,
                canAskAgain: SystemPermissionGateway.canAskAgain(for: .denied)
            ),
            .openSettings,
            "a denied camera on iOS must lead to Settings, not to a prompt that will not appear"
        )
    }

    func testAdeniedAnswerAfterThePromptBecomesPermanentDenial() {
        XCTAssertEqual(
            SystemPermissionGateway.afterPrompt(.denied),
            .deniedPermanently,
            "the answer the user just gave is final for this install"
        )
    }

    func testAfterPromptPassesEveryOtherStatusThrough() {
        for status in PermissionStatus.allCases where status != .denied {
            XCTAssertEqual(
                SystemPermissionGateway.afterPrompt(status),
                status,
                "afterPrompt must not rewrite \(status)"
            )
        }
    }

    func testAfterPromptKeepsLimitedAsLimited() {
        XCTAssertEqual(SystemPermissionGateway.afterPrompt(.limited), .limited)
        XCTAssertEqual(
            PermissionOutcome(status: SystemPermissionGateway.afterPrompt(.limited)),
            .limited,
            "Photos' 'selected photos' answer must survive the whole chain"
        )
    }

    // MARK: - PermissionOutcome mapping

    func testOutcomeMapsEveryStatus() {
        XCTAssertEqual(PermissionOutcome(status: .granted), .granted)
        XCTAssertEqual(PermissionOutcome(status: .limited), .limited)
        XCTAssertEqual(PermissionOutcome(status: .denied), .denied)
        XCTAssertEqual(PermissionOutcome(status: .deniedPermanently), .permanentlyDenied)
        XCTAssertEqual(PermissionOutcome(status: .restricted), .restricted)
        XCTAssertEqual(PermissionOutcome(status: .unsupported), .unsupported)
        XCTAssertEqual(
            PermissionOutcome(status: .notDetermined), .denied,
            "a prompt that ended without a grant authorised nothing; never report .granted"
        )
    }

    // MARK: - Batch aggregation

    func testAggregateTakesTheWeakestState() {
        XCTAssertEqual(PermissionOutcome.aggregate([]), .unsupported)
        XCTAssertEqual(PermissionOutcome.aggregate([.granted, .granted]), .granted)
        XCTAssertEqual(PermissionOutcome.aggregate([.granted, .limited]), .limited)
        XCTAssertEqual(PermissionOutcome.aggregate([.limited, .granted]), .limited)
        XCTAssertEqual(PermissionOutcome.aggregate([.granted, .restricted]), .restricted)
        XCTAssertEqual(PermissionOutcome.aggregate([.limited, .restricted]), .restricted)
        XCTAssertEqual(PermissionOutcome.aggregate([.unsupported, .unsupported]), .unsupported)
    }

    /// An unsupported kind must not poison a batch: a capability the platform does not have cannot
    /// block a feature that does not use it.
    func testAggregateIgnoresUnsupportedKinds() {
        XCTAssertEqual(PermissionOutcome.aggregate([.granted, .unsupported]), .granted)
        XCTAssertEqual(PermissionOutcome.aggregate([.unsupported, .limited]), .limited)
    }
}
