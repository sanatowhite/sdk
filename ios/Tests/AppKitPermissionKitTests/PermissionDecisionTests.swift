import XCTest
@testable import AppKitPermissionKit

/// The `decide` state machine: one row per (status, canAskAgain) combination, for every kind.
///
/// This is the module's core: every host bug this kit exists to prevent is a `decide` row that
/// returns `.request` when the OS will not show a dialog (the prompt silently no-ops and the
/// feature stays broken with no way for the user to fix it).
final class PermissionDecisionTests: XCTestCase {
    private let decision = PermissionDecision()

    /// The specification, written out once, so a mutation anywhere in `decide` shows up as a
    /// named row rather than as a mysterious aggregate failure.
    private func expected(status: PermissionStatus, canAskAgain: Bool) -> PermissionAction {
        switch status {
        case .notDetermined:
            return .request
        case .denied:
            // Askable again → explain first, then ask. Not askable → only Settings can help.
            return canAskAgain ? .showRationaleThenRequest : .openSettings
        case .deniedPermanently:
            // "Permanently" means the OS will never show the dialog again; asking is dead work.
            return .openSettings
        case .restricted, .unsupported:
            return .doNothing
        case .granted, .limited:
            return .doNothing
        }
    }

    func testDecideMatrixCoversEveryStatusTimesBothAskableStatesForEveryKind() {
        var checked = 0
        for kind in PermissionKind.allCases {
            for status in PermissionStatus.allCases {
                for canAskAgain in [true, false] {
                    XCTAssertEqual(
                        decision.decide(kind: kind, status: status, canAskAgain: canAskAgain),
                        expected(status: status, canAskAgain: canAskAgain),
                        "decide(kind: \(kind), status: \(status), canAskAgain: \(canAskAgain))"
                    )
                    checked += 1
                }
            }
        }
        XCTAssertEqual(
            checked,
            PermissionKind.allCases.count * PermissionStatus.allCases.count * 2,
            "the matrix must actually iterate all 5 kinds × 7 statuses × 2 askable states"
        )
        XCTAssertEqual(checked, 70)
    }

    /// `.restricted` (parental controls / MDM) and `.unsupported` (this kind does not exist on
    /// this platform) must never turn into a prompt: asking is either impossible or pointless,
    /// and the dialog never appears, so the caller waits forever for a user decision.
    func testRestrictedAndUnsupportedNeverRequest() {
        for kind in PermissionKind.allCases {
            for status in [PermissionStatus.restricted, .unsupported] {
                for canAskAgain in [true, false] {
                    let action = decision.decide(kind: kind, status: status, canAskAgain: canAskAgain)
                    XCTAssertNotEqual(
                        action, .request,
                        "\(status) with canAskAgain: \(canAskAgain) must not request (kind: \(kind))"
                    )
                    XCTAssertNotEqual(
                        action, .showRationaleThenRequest,
                        "\(status) must not reach the request path at all (kind: \(kind))"
                    )
                }
            }
        }
    }

    /// A denied permission that can be asked again gets the rationale step *first* — never a bare
    /// `.request`, because the next thing the caller does with a bare `.request` is show the
    /// system dialog with no explanation of why.
    func testAskableDenialGoesThroughTheRationale() {
        for kind in PermissionKind.allCases {
            XCTAssertEqual(
                decision.decide(kind: kind, status: .denied, canAskAgain: true),
                .showRationaleThenRequest
            )
        }
    }

    /// `canAskAgain` is ignored for `deniedPermanently` on purpose: a stale `true` from a gateway
    /// must not resurrect the "ask again" path.
    func testPermanentDenialOpensSettingsEvenIfTheGatewayClaimsAskable() {
        for kind in PermissionKind.allCases {
            XCTAssertEqual(
                decision.decide(kind: kind, status: .deniedPermanently, canAskAgain: true),
                .openSettings
            )
        }
    }

    func testDecideIsIndependentOfTheKindBecausePerKindPolicyLivesInTheGateway() {
        for status in PermissionStatus.allCases {
            for canAskAgain in [true, false] {
                let actions = Set(PermissionKind.allCases.map {
                    decision.decide(kind: $0, status: status, canAskAgain: canAskAgain)
                })
                XCTAssertEqual(
                    actions.count, 1,
                    "decide must return the same action for every kind at status \(status)/\(canAskAgain); per-kind policy belongs in the gateway"
                )
            }
        }
    }
}
