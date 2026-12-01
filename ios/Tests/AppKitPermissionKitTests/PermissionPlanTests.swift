import XCTest
@testable import AppKitPermissionKit

/// The batch form of the decision. Its whole job is "never stack two system dialogs": a batch may
/// ask for exactly one kind, and `openSettings` only wins when no kind can be asked at all.
final class PermissionPlanTests: XCTestCase {
    private let decision = PermissionDecision()

    private func plan(
        _ kinds: [PermissionKind],
        _ statuses: [PermissionKind: PermissionStatus],
        askable: [PermissionKind: Bool] = [:]
    ) -> PermissionAction {
        decision.plan(for: kinds, statuses: statuses, statusesCanAskAgain: askable)
    }

    func testEmptyBatchDoesNothing() {
        XCTAssertEqual(plan([], [:]), .doNothing)
    }

    func testAllGrantedDoesNothing() {
        XCTAssertEqual(
            plan(
                [.camera, .microphone, .photos],
                [.camera: .granted, .microphone: .granted, .photos: .granted]
            ),
            .doNothing
        )
    }

    func testAllGrantedOrLimitedDoesNothing() {
        XCTAssertEqual(
            plan([.camera, .photos], [.camera: .granted, .photos: .limited]),
            .doNothing,
            "limited photo access is a usable state, not something to prompt about"
        )
    }

    func testOneNotDeterminedAmongGrantedRequests() {
        XCTAssertEqual(
            plan(
                [.camera, .microphone, .photos],
                [.camera: .granted, .microphone: .notDetermined, .photos: .granted]
            ),
            .request
        )
    }

    /// The row that makes `openSettings` safe: a permanently-denied kind must not hijack a batch
    /// that still has a kind the OS can ask about. Sending the user to Settings while another
    /// permission has never been requested is both useless and confusing.
    func testPermanentlyDeniedPlusNotDeterminedRequests() {
        XCTAssertEqual(
            plan([.camera, .microphone], [.camera: .deniedPermanently, .microphone: .notDetermined]),
            .request
        )
        XCTAssertEqual(
            plan([.microphone, .camera], [.camera: .deniedPermanently, .microphone: .notDetermined]),
            .request
        )
    }

    func testOnlyPermanentlyDeniedOpensSettings() {
        XCTAssertEqual(
            plan([.camera, .microphone], [.camera: .deniedPermanently, .microphone: .deniedPermanently]),
            .openSettings
        )
        XCTAssertEqual(plan([.camera], [.camera: .deniedPermanently]), .openSettings)
    }

    func testOnlyAskableDeniedShowsRationaleThenRequest() {
        XCTAssertEqual(
            plan([.camera], [.camera: .denied], askable: [.camera: true]),
            .showRationaleThenRequest
        )
    }

    func testOnlyUnaskableDeniedOpensSettings() {
        XCTAssertEqual(
            plan([.camera], [.camera: .denied], askable: [.camera: false]),
            .openSettings
        )
    }

    /// A missing `canAskAgain` entry must read as "not askable": guessing `true` would pop a
    /// dialog the caller never asked about.
    func testDeniedWithNoAskableEntryOpensSettingsInsteadOfGuessing() {
        XCTAssertEqual(plan([.camera], [.camera: .denied]), .openSettings)
    }

    func testRestrictedOnlyDoesNothing() {
        XCTAssertEqual(plan([.camera], [.camera: .restricted]), .doNothing)
    }

    func testUnsupportedAndGrantedMixDoesNothing() {
        XCTAssertEqual(
            plan([.tracking, .camera], [.tracking: .unsupported, .camera: .granted]),
            .doNothing
        )
    }

    func testRestrictedDoesNotStopAnotherKindFromBeingRequested() {
        XCTAssertEqual(
            plan([.camera, .microphone], [.camera: .restricted, .microphone: .notDetermined]),
            .request
        )
    }

    /// Order is the contract: the *first* requestable kind decides, so a caller that lists its
    /// most important permission first gets that one prompted.
    func testFirstRequestableKindDecides() {
        let askableDenied: [PermissionKind: PermissionStatus] = [.microphone: .denied, .camera: .notDetermined]
        XCTAssertEqual(
            plan([.camera, .microphone], askableDenied, askable: [.microphone: true]),
            .request,
            "camera (notDetermined) is listed first, so it decides"
        )
        XCTAssertEqual(
            plan([.microphone, .camera], askableDenied, askable: [.microphone: true]),
            .showRationaleThenRequest,
            "microphone is listed first and is askable-denied, so it decides"
        )
    }

    /// A kind the caller gave no status for is treated as `.unsupported` — skipping it — rather
    /// than as `.notDetermined`, which would prompt for something nobody asked about.
    func testKindMissingFromStatusesIsSkipped() {
        XCTAssertEqual(plan([.camera], [:]), .doNothing)
        XCTAssertEqual(
            plan([.camera, .photos], [.photos: .granted]),
            .doNothing,
            "the unknown kind must not be prompted for"
        )
    }

    func testOpenSettingsDoesNotWinWhenSomeKindIsStillRequestable() {        XCTAssertEqual(
            plan(
                [.camera, .notifications, .photos],
                [.camera: .deniedPermanently, .notifications: .notDetermined, .photos: .deniedPermanently]
            ),
            .request
        )
        XCTAssertEqual(
            plan([.camera, .photos], [.camera: .deniedPermanently, .photos: .unsupported]),
            .openSettings,
            "with nothing requestable left, the permanently-denied kind wins"
        )
    }

    // MARK: - requestableKind (the single source of "which dialog" for plan *and* the coordinator)

    func testRequestableKindSkipsKindsWithoutAStatus() {
        XCTAssertNil(
            decision.requestableKind(in: [.camera], statuses: [:], statusesCanAskAgain: [:]),
            "a kind with no status must not be selected for a prompt"
        )
        XCTAssertEqual(
            decision.requestableKind(
                in: [.camera, .photos],
                statuses: [.photos: .notDetermined],
                statusesCanAskAgain: [:]
            ),
            .photos
        )
    }

    func testRequestableKindPicksTheFirstAskableKindInOrder() {
        let statuses: [PermissionKind: PermissionStatus] = [
            .camera: .granted, .microphone: .denied, .photos: .notDetermined, .notifications: .notDetermined,
        ]
        XCTAssertEqual(
            decision.requestableKind(
                in: [.camera, .microphone, .photos, .notifications],
                statuses: statuses,
                statusesCanAskAgain: [.microphone: true]
            ),
            .microphone,
            "an askable denial listed before a notDetermined kind wins"
        )
        XCTAssertEqual(
            decision.requestableKind(
                in: [.camera, .photos, .notifications],
                statuses: statuses,
                statusesCanAskAgain: [.microphone: true]
            ),
            .photos,
            "microphone is not in the list, so the first notDetermined kind wins"
        )
        XCTAssertNil(
            decision.requestableKind(
                in: [.camera, .microphone],
                statuses: statuses,
                statusesCanAskAgain: [:]
            ),
            "a denial with no askable flag is not requestable"
        )
    }

    func testBlockedKindNamesThePermissionThatJustifiesOpeningSettings() {
        XCTAssertEqual(
            decision.blockedKind(
                in: [.camera, .photos],
                statuses: [.camera: .granted, .photos: .deniedPermanently],
                statusesCanAskAgain: [:]
            ),
            .photos
        )
        XCTAssertNil(
            decision.blockedKind(
                in: [.camera, .microphone],
                statuses: [.camera: .granted, .microphone: .denied],
                statusesCanAskAgain: [.microphone: true]
            ),
            "an askable denial is not blocked; it needs a rationale, not Settings"
        )
    }
}
