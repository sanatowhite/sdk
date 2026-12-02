import Foundation
import XCTest

#if canImport(Network)
import Network
#endif

@testable import AppKitNet

/// `NetworkMonitor` is a protocol precisely so a decision never has to consult the real path.
///
/// What is provable here is narrow, and deliberately stated as such: `NWPath` has **no public
/// initializer** (it is a struct the framework hands you), so no fake can fabricate a path and
/// drive `pathUpdateHandler`. Value transitions therefore cannot be unit-tested through the
/// existing seam. The two things that *can* be pinned are the documented "unknown reads as
/// offline" semantic and the fact that a subscription — not `init` — is what starts a monitor.
final class NetworkMonitorTests: XCTestCase {
    func testAlwaysOnlineReportsOnlineImmediately() async {
        let monitor = AlwaysOnlineNetworkMonitor()

        XCTAssertTrue(monitor.currentIsOnline, "a monitor that knows it is connected says so before subscribing")

        // First element arrives with no external event: the stream is seeded at creation, so a
        // caller's first frame never renders an "unknown" state.
        var iterator = monitor.isOnline().makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, true)
    }

    #if canImport(Network)
    func testAPathMonitorReportsOfflineUntilItHasActuallySeenAPath() {
        // ⚠️ Deliberate semantic, pinned: `currentIsOnline` answers "what we know", not "the truth".
        // A freshly constructed monitor has received nothing, and `NWPathMonitor` only delivers
        // after `start(queue:)` — which only `isOnline()` does. Reading `false` on a perfectly
        // connected device is the documented behaviour, and Android differs (its callback seeds the
        // value synchronously), so a decision that must not read "unknown" as "offline" has to
        // subscribe first.
        let monitor = NWPathNetworkMonitor()
        XCTAssertFalse(monitor.currentIsOnline)
    }

    func testConstructingAMonitorDoesNotStartOneAndEachSubscriptionDoes() {
        let factory = CountingMonitorFactory()
        let monitor = NWPathNetworkMonitor(monitorFactory: factory.make)

        // Nothing is created in `init`: a monitor nobody ever subscribes to must not exist (it
        // would be a running path monitor with no owner and no `cancel()`).
        XCTAssertEqual(factory.count, 0)

        var stream: AsyncStream<Bool>? = monitor.isOnline()
        XCTAssertEqual(factory.count, 1, "one monitor per subscription")

        // Dropping the stream terminates it, which is what runs `onTermination`'s `cancel()`. The
        // cancellation itself is not observable (an `NWPathMonitor` exposes no state), so this
        // asserts the part that is: nothing is created a second time, and teardown does not crash.
        stream = nil
        XCTAssertNil(stream)
        XCTAssertEqual(factory.count, 1)
    }

    func testEachSubscriptionGetsItsOwnPathMonitor() {
        // Two subscribers (a screen and a background sync) must not share one cancelled monitor.
        let factory = CountingMonitorFactory()
        let monitor = NWPathNetworkMonitor(monitorFactory: factory.make)

        var first: AsyncStream<Bool>? = monitor.isOnline()
        var second: AsyncStream<Bool>? = monitor.isOnline()
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(factory.count, 2)

        first = nil
        second = nil
        XCTAssertEqual(factory.count, 2)
    }
    #endif
}

#if canImport(Network)
/// Counts how many path monitors a subscription asks for.
private final class CountingMonitorFactory {
    private let lock = NSLock()
    private var storage = 0

    func make() -> NWPathMonitor {
        lock.lock()
        storage += 1
        lock.unlock()
        return NWPathMonitor()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
#endif
