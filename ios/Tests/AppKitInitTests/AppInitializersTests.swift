import XCTest
@testable import AppKitInit

private final class RecordingInitializer: AppInitializer {
    let group: InitializerGroup
    private(set) var calls = 0
    private let record: (String) -> Void
    let name: String

    init(_ name: String, group: InitializerGroup, record: @escaping (String) -> Void) {
        self.name = name
        self.group = group
        self.record = record
    }

    func initialize(_ context: AppLaunchContext) {
        calls += 1
        record(name)
    }
}

final class AppInitializersTests: XCTestCase {
    func testBucketsByDeclaredGroup() {
        var ran: [String] = []
        let eager = RecordingInitializer("eager", group: .eager) { ran.append($0) }
        let deferred = RecordingInitializer("deferred", group: .deferred) { ran.append($0) }

        let container = AppInitializers(all: [eager, deferred])
        XCTAssertEqual(container.eagerCount, 1)
        XCTAssertEqual(container.deferredCount, 1)

        container.runEager()
        XCTAssertEqual(ran, ["eager"])
        container.runDeferred()
        XCTAssertEqual(ran, ["eager", "deferred"])
    }

    func testEagerPassRunsEveryEagerInitializer() {
        // Deliberately asserts *set membership*, never order: the container makes no intra-group
        // ordering promise (Android's Dagger multibinding has the same caveat).
        var ran: Set<String> = []
        let container = AppInitializers(
            eager: (0..<4).map { index in
                RecordingInitializer("eager\(index)", group: .eager) { ran.insert($0) }
            },
            deferred: []
        )
        container.runEager()
        XCTAssertEqual(ran, ["eager0", "eager1", "eager2", "eager3"])
    }

    func testDeferredRunsAfterFirstFrameSignal() {
        var ran = false
        let firstFrame = FirstFrame()
        let container = AppInitializers(
            eager: [],
            deferred: [RecordingInitializer("deferred", group: .deferred) { _ in ran = true }]
        )
        container.runDeferredAfterFirstFrame(firstFrame)
        XCTAssertFalse(ran, "deferred work must not run before the first frame")
        firstFrame.markRendered()
        XCTAssertTrue(ran)
    }
}

final class FirstFrameTests: XCTestCase {
    func testMarkRenderedFiresPendingActionsOnce() {
        let firstFrame = FirstFrame()
        var count = 0
        firstFrame.onFirstFrame { count += 1 }
        firstFrame.onFirstFrame { count += 1 }
        XCTAssertEqual(count, 0)

        firstFrame.markRendered()
        XCTAssertEqual(count, 2)
        XCTAssertTrue(firstFrame.didFire)

        // Idempotent: a second signal (e.g. another scene becoming active) is a no-op.
        firstFrame.markRendered()
        XCTAssertEqual(count, 2)
    }

    func testActionRegisteredAfterFiringRunsImmediately() {
        let firstFrame = FirstFrame()
        firstFrame.markRendered()
        var ran = false
        firstFrame.onFirstFrame { ran = true }
        XCTAssertTrue(ran)
    }

    func testActionCanBeDroppedWhenAlreadyFired() {
        let firstFrame = FirstFrame()
        firstFrame.markRendered()
        var ran = false
        firstFrame.onFirstFrame(runImmediatelyIfFired: false) { ran = true }
        XCTAssertFalse(ran)
    }

    func testResetForTestingClearsSignal() {
        let firstFrame = FirstFrame()
        firstFrame.markRendered()
        firstFrame.resetForTesting()
        XCTAssertFalse(firstFrame.didFire)
        var ran = false
        firstFrame.onFirstFrame { ran = true }
        XCTAssertFalse(ran)
    }
}

final class AppLaunchContextTests: XCTestCase {
    func testElapsedMillisUsesMonotonicStart() {
        let context = AppLaunchContext(launchUptime: 100)
        XCTAssertEqual(context.elapsedSinceLaunchMillis(now: 100.5), 500)
        // A clock that went backwards must not produce a negative duration.
        XCTAssertEqual(context.elapsedSinceLaunchMillis(now: 90), 0)
    }
}
