import XCTest
@testable import AppKitPermissionKit

/// A scripted stand-in for the OS. Nothing here touches AVFoundation/Photos/UserNotifications, so
/// it runs on a macOS host — the real gateway needs a simulator (see the module doc's coverage
/// gaps).
///
/// It is an `actor` on purpose: the gateway protocol is `Sendable`, and the call counters must be
/// safe to read while 8 concurrent `ensure` calls are in flight.
actor FakePermissionGateway: PermissionGateway {
    private var statuses: [PermissionKind: PermissionStatus]
    /// What `request()` returns, i.e. the post-prompt status. Distinct from `statuses` so a test
    /// can encode "denied, then permanently denied after the user answers the dialog".
    private var requestResults: [PermissionKind: PermissionStatus]
    private var askable: [PermissionKind: Bool]

    private(set) var statusCalls: [PermissionKind] = []
    private(set) var requestCalls: [PermissionKind] = []
    private(set) var canAskAgainCalls: [PermissionKind] = []
    private(set) var openSettingsCalls = 0

    /// Returned by `openSettings()`; `false` models "the settings URL could not be opened".
    private var openSettingsSucceeds = true
    /// Makes `request()` take real time, so concurrent callers genuinely overlap. A real system
    /// dialog does; an instantaneous fake would hide a single-flight bug.
    private var requestDelayNanos: UInt64 = 0

    func setOpenSettingsSucceeds(_ value: Bool) {
        openSettingsSucceeds = value
    }

    func setRequestDelayNanos(_ value: UInt64) {
        requestDelayNanos = value
    }

    init(
        statuses: [PermissionKind: PermissionStatus],
        requestResults: [PermissionKind: PermissionStatus] = [:],
        askable: [PermissionKind: Bool] = [:]
    ) {
        self.statuses = statuses
        self.requestResults = requestResults
        self.askable = askable
    }

    func status(_ kind: PermissionKind) async -> PermissionStatus {
        statusCalls.append(kind)
        return statuses[kind] ?? .unsupported
    }

    func request(_ kind: PermissionKind) async -> PermissionStatus {
        requestCalls.append(kind)
        if requestDelayNanos > 0 {
            try? await Task.sleep(nanoseconds: requestDelayNanos)
        }
        let result = requestResults[kind] ?? .granted
        statuses[kind] = result
        return result
    }

    func canAskAgain(_ kind: PermissionKind) async -> Bool {
        canAskAgainCalls.append(kind)
        return askable[kind] ?? false
    }

    func openSettings() async -> Bool {
        openSettingsCalls += 1
        return openSettingsSucceeds
    }
}

/// The coordinator's reason to exist: **never call `request()` when the decision is
/// `.openSettings` or `.doNothing`.** An `ensure` call that prompts when the OS will not show a
/// dialog leaves the user with a spinner and no way to fix anything.
final class PermissionCoordinatorTests: XCTestCase {
    // MARK: - The bug this module prevents

    func testPermanentlyDeniedOpensSettingsWithoutEverRequesting() async {
        let gateway = FakePermissionGateway(statuses: [.camera: .deniedPermanently])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.camera)

        XCTAssertEqual(outcome, .openedSettings)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [], "a permanently denied permission must never trigger request()")
        let opens = await gateway.openSettingsCalls
        XCTAssertEqual(opens, 1)
    }

    func testGrantedDoesNothingAndNeverRequests() async {
        let gateway = FakePermissionGateway(statuses: [.photos: .granted])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.photos)

        XCTAssertEqual(outcome, .granted)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
        let opens = await gateway.openSettingsCalls
        XCTAssertEqual(opens, 0, "opening Settings for an already-granted permission is a regression")
    }

    func testUnsupportedDoesNothingAndNeverRequests() async {
        let gateway = FakePermissionGateway(statuses: [.tracking: .unsupported])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.tracking)

        XCTAssertEqual(outcome, .unsupported)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [], "a kind this platform does not have must never be prompted for")
        let opens = await gateway.openSettingsCalls
        XCTAssertEqual(opens, 0)
    }

    func testRestrictedDoesNothingAndNeverRequests() async {
        let gateway = FakePermissionGateway(statuses: [.notifications: .restricted])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.notifications)

        XCTAssertEqual(outcome, .restricted)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
    }

    /// A denied permission the OS will not ask about again: Settings is the only path, so no
    /// prompt may be attempted.
    func testUnaskableDenialOpensSettingsWithoutRequesting() async {
        let gateway = FakePermissionGateway(
            statuses: [.microphone: .denied],
            askable: [.microphone: false]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.microphone)

        XCTAssertEqual(outcome, .openedSettings)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
    }

    // MARK: - The request path

    func testRequestRunsOnceAndItsStatusBecomesTheOutcome() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .notDetermined],
            requestResults: [.camera: .granted]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.camera)

        XCTAssertEqual(outcome, .granted)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [.camera], "exactly one prompt, for exactly the kind asked about")
    }

    /// The post-prompt status is what counts — not the pre-prompt one. A user who answers "don't
    /// allow" leaves the permission permanently denied, and the caller must learn that so it can
    /// offer Settings instead of re-asking forever.
    func testDeniedThatBecomesPermanentlyDeniedAfterTheRequestEndsPermanentlyDenied() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .denied],
            requestResults: [.camera: .deniedPermanently],
            askable: [.camera: true]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.camera)

        XCTAssertEqual(outcome, .permanentlyDenied)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [.camera])
    }

    /// Limited photo access must survive the whole way through: collapsing it into `.granted`
    /// makes a host believe it can read every asset and it will silently show only the few the
    /// user picked.
    func testLimitedSurvivesTheRequest() async {
        let gateway = FakePermissionGateway(
            statuses: [.photos: .notDetermined],
            requestResults: [.photos: .limited]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.photos)

        XCTAssertEqual(outcome, .limited)
    }

    func testLimitedSurvivesWhenAlreadyGranted() async {
        let gateway = FakePermissionGateway(statuses: [.photos: .limited])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure(.photos)

        XCTAssertEqual(outcome, .limited)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [], "limited access is not something to re-prompt about")
    }

    func testAskableDenialGoesThroughTheRationaleThenRequests() async {
        let gateway = FakePermissionGateway(
            statuses: [.microphone: .denied],
            requestResults: [.microphone: .granted],
            askable: [.microphone: true]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)
        let decision = await coordinator.decision(for: .microphone)

        XCTAssertEqual(decision, .showRationaleThenRequest)
        let outcome = await coordinator.ensure(.microphone)
        XCTAssertEqual(outcome, .granted)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [.microphone])
    }

    // MARK: - Batch

    func testBatchRequestsOnlyTheFirstRequestableKind() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .granted, .microphone: .notDetermined, .photos: .notDetermined],
            requestResults: [.microphone: .granted, .photos: .granted]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure([.camera, .microphone, .photos])

        XCTAssertEqual(outcome, .granted)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [.microphone], "a batch may only ever stack one system dialog")
    }

    func testBatchOpensSettingsWhenNoKindCanBeAsked() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .deniedPermanently, .microphone: .deniedPermanently]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure([.camera, .microphone])

        XCTAssertEqual(outcome, .openedSettings)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
        let opens = await gateway.openSettingsCalls
        XCTAssertEqual(opens, 1)
    }

    /// If the Settings URL cannot be opened, the honest answer is the permission's own state —
    /// never `.openedSettings`, which a caller would read as "the user is on their way to fix it".
    func testBatchReportsTheStatusWhenSettingsCannotBeOpened() async {
        let gateway = FakePermissionGateway(statuses: [.camera: .deniedPermanently])
        await setOpenSettingsSucceeds(false, on: gateway)
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure([.camera])

        XCTAssertEqual(outcome, .permanentlyDenied)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
    }

    func testBatchWithNothingToDoAggregatesTheWeakestGrant() async {
        let gateway = FakePermissionGateway(statuses: [.camera: .granted, .photos: .limited])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure([.camera, .photos])
        XCTAssertEqual(outcome, .limited)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
    }

    /// An empty batch asks for nothing, so it must report something a caller will *not* read as
    /// "go ahead": `.unsupported`, never `.granted` (vacuous truth is how a caller with an empty
    /// permission list ends up using a feature nobody authorised).
    func testEmptyBatchReportsUnsupportedAndNeverRequests() async {
        let gateway = FakePermissionGateway(statuses: [.camera: .notDetermined])
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcome = await coordinator.ensure([])
        XCTAssertEqual(outcome, .unsupported)
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests, [])
    }

    // MARK: - Single flight

    /// Eight concurrent `ensure` calls for one kind must produce exactly one system prompt. Stacked
    /// prompts are the visible symptom; the real damage is that only the last answer survives while
    /// seven callers carry on with a stale status.
    func testConcurrentEnsureForTheSameKindPromptsExactlyOnce() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .notDetermined],
            requestResults: [.camera: .granted],
            askable: [.camera: true]
        )
        await setRequestDelay(20_000_000, on: gateway)  // 20 ms: long enough for the callers to pile up
        let coordinator = PermissionCoordinator(gateway: gateway)

        let outcomes = await withTaskGroup(of: PermissionOutcome.self, returning: [PermissionOutcome].self) { group in
            for _ in 0..<8 {
                group.addTask { await coordinator.ensure(.camera) }
            }
            var results: [PermissionOutcome] = []
            for await outcome in group {
                results.append(outcome)
            }
            return results
        }

        XCTAssertEqual(outcomes.count, 8)
        XCTAssertTrue(outcomes.allSatisfy { $0 == .granted }, "every caller shares the same result")
        let requests = await gateway.requestCalls
        XCTAssertEqual(requests.count, 1, "8 concurrent ensures must trigger exactly one system prompt")
    }

    /// The in-flight entry must be released: after the first `ensure` finishes, a later one must be
    /// able to prompt again (e.g. the user revoked the permission in Settings in between).
    func testSingleFlightDoesNotLatchAfterCompletion() async {
        let gateway = FakePermissionGateway(
            statuses: [.camera: .notDetermined],
            requestResults: [.camera: .notDetermined]
        )
        let coordinator = PermissionCoordinator(gateway: gateway)

        _ = await coordinator.ensure(.camera)
        _ = await coordinator.ensure(.camera)

        let requests = await gateway.requestCalls
        XCTAssertEqual(requests.count, 2, "sequential ensures are two separate attempts, not one cached answer")
    }

    // MARK: - Small helpers (the fake is an actor, its knobs are settable only from outside)

    private func setRequestDelay(_ nanos: UInt64, on gateway: FakePermissionGateway) async {
        await gateway.setRequestDelayNanos(nanos)
    }

    private func setOpenSettingsSucceeds(_ value: Bool, on gateway: FakePermissionGateway) async {
        await gateway.setOpenSettingsSucceeds(value)
    }
}
