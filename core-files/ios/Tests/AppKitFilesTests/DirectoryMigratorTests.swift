import Foundation
import XCTest
@testable import AppKitFiles

/// The migrator's whole contract is "the marker only moves forward, and an interrupted run is
/// repaired by running again", so each assertion below is about the marker, not about the steps'
/// side effects.
final class DirectoryMigratorTests: FileStoreTestCase {
    private func makeMigrator(
        store: FileStore,
        recorded: @escaping (String) -> Void
    ) -> DirectoryMigrator {
        DirectoryMigrator(
            store: store,
            steps: [
                Migration(fromVersion: 1, toVersion: 2) { store in
                    try? Data("step-1".utf8).write(to: store.config.rootDirectory.appendingPathComponent("step1"))
                    recorded("1->2")
                },
                Migration(fromVersion: 2, toVersion: 3) { store in
                    try? Data("step-2".utf8).write(to: store.config.rootDirectory.appendingPathComponent("step2"))
                    recorded("2->3")
                },
            ]
        )
    }

    private func markerValue() throws -> String? {
        let url = root.appendingPathComponent(".version")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testFreshDirectoryStartsAtVersionZero() async throws {
        let store = makeStore()
        let migrator = makeMigrator(store: store) { _ in }
        let version = try unwrap(await migrator.currentVersion())
        XCTAssertEqual(version, 0)
        XCTAssertNil(try markerValue(), "a fresh directory has no marker at all")
    }

    func testFreshDirectoryRunsEveryStepInAscendingOrder() async throws {
        let store = makeStore()
        var order: [String] = []
        let migrator = makeMigrator(store: store) { order.append($0) }

        let resulting = try unwrap(await migrator.run())
        XCTAssertEqual(resulting, 3)
        XCTAssertEqual(order, ["1->2", "2->3"], "steps must run in ascending version order")
        XCTAssertEqual(try markerValue(), "3", "the marker records the last completed step")
        await assertValue(await migrator.currentVersion(), equals: 3)
    }

    func testSecondRunExecutesNothing() async throws {
        let store = makeStore()
        var order: [String] = []
        let migrator = makeMigrator(store: store) { order.append($0) }

        try unwrap(await migrator.run())
        order.removeAll()
        let second = try unwrap(await migrator.run())

        XCTAssertEqual(second, 3)
        XCTAssertEqual(order, [], "nothing is pending once the marker is current")
    }

    func testPartiallyMigratedDirectoryOnlyRunsTheRemainingSteps() async throws {
        let store = makeStore()
        try writeVersionMarker("2")
        var order: [String] = []
        let migrator = makeMigrator(store: store) { order.append($0) }

        await assertValue(await migrator.run(), equals: 3)
        XCTAssertEqual(order, ["2->3"], "a step whose fromVersion is below the disk version is already applied")
    }

    /// A throwing step must stop the sequence *and* leave the marker at the previous step, so the next
    /// launch retries exactly that step. This is the whole reason steps are documented as idempotent.
    func testThrowingStepKeepsTheMarkerAndIsRetriedOnTheNextRun() async throws {
        let store = makeStore()
        enum StepFailure: Error { case boom }
        var order: [String] = []
        var shouldFail = true

        let migrator = DirectoryMigrator(
            store: store,
            steps: [
                Migration(fromVersion: 1, toVersion: 2) { _ in order.append("1->2") },
                Migration(fromVersion: 2, toVersion: 3) { _ in
                    order.append("2->3")
                    if shouldFail { throw StepFailure.boom }
                },
                Migration(fromVersion: 3, toVersion: 4) { _ in order.append("3->4") },
            ]
        )

        guard case let .migrationFailed(step, underlying) = try expectFailure(await migrator.run()) else {
            return XCTFail("expected .migrationFailed")
        }
        XCTAssertEqual(step, 2, "the failing step is identified by its fromVersion")
        XCTAssertTrue(underlying is StepFailure)
        XCTAssertEqual(order, ["1->2", "2->3"], "steps after the failure must not run")
        XCTAssertEqual(try markerValue(), "2", "the marker stays at the last successful step")
        await assertValue(await migrator.currentVersion(), equals: 2)

        // Next launch: the failed step runs again (and the ones after it), the completed ones do not.
        shouldFail = false
        order.removeAll()
        await assertValue(await migrator.run(), equals: 4)
        XCTAssertEqual(order, ["2->3", "3->4"])
        XCTAssertEqual(try markerValue(), "4")
    }

    func testDirectoryFromANewerBuildIsRefused() async throws {
        let store = makeStore()
        try writeVersionMarker("7")
        var order: [String] = []
        let migrator = makeMigrator(store: store) { order.append($0) }

        guard case let .newerSchema(found, supported) = try expectFailure(await migrator.run()) else {
            return XCTFail("expected .newerSchema")
        }
        XCTAssertEqual(found, 7)
        XCTAssertEqual(supported, 3)
        XCTAssertEqual(order, [], "no step may run over a directory from a newer build")
        XCTAssertEqual(try markerValue(), "7", "and the marker must be left untouched")
    }

    func testCorruptMarkerIsReportedInsteadOfTreatedAsZero() async throws {
        let store = makeStore()
        try writeVersionMarker("not-a-number")
        var order: [String] = []
        let migrator = makeMigrator(store: store) { order.append($0) }

        guard case .io = try expectFailure(await migrator.run()) else {
            return XCTFail("a corrupt marker must not be silently read as version 0")
        }
        XCTAssertEqual(order, [], "re-running every step over an unknown state is exactly what must not happen")
    }

    func testEmptyStepListReportsTheDiskVersion() async throws {
        let store = makeStore()
        let migrator = DirectoryMigrator(store: store, steps: [])
        await assertValue(await migrator.run(), equals: 0)
        XCTAssertNil(try markerValue(), "nothing ran, so there is nothing to record")
    }

    func testMarkerIsWrittenAtomicallyAndLeftInPlace() async throws {
        let store = makeStore()
        let migrator = makeMigrator(store: store) { _ in }
        try unwrap(await migrator.run())

        let entries = try rootContents()
        XCTAssertEqual(
            entries.filter { $0.hasSuffix(store.config.temporarySuffix) },
            [],
            "writing the marker must not leave a temp file behind"
        )
        XCTAssertTrue(entries.contains(".version"))
    }

    func testMarkerIsNotListedAsAnObject() async throws {
        let store = makeStore()
        // A step with no side effects: `makeMigrator`'s steps write scratch files into the root, and
        // those are legitimate objects — this test is only about the marker.
        let migrator = DirectoryMigrator(
            store: store,
            steps: [Migration(fromVersion: 1, toVersion: 2) { _ in }]
        )
        await assertValue(await migrator.run(), equals: 2)

        try unwrap(await store.write(Data("payload".utf8), forKey: "object.bin"))
        await assertKeys(await store.list(), equals: ["object.bin"])
    }
}
