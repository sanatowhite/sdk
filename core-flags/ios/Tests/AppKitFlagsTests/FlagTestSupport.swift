import AppKitCommon
import AppKitFlags
import XCTest

/// The domain error the fake source fails with. A real host would use its own type — the module
/// only promises to pass it through unchanged.
enum FlagsTestError: Error, Equatable {
    case offline
}

/// The flags the test suites resolve. Declared as values, exactly the way a host declares them —
/// there is no registry to add them to (that is the point of `Flag`).
enum TestFlags {
    static var debugBanner: Flag<Bool> {
        boolFlag("debug_banner", defaultValue: false, description: "Shows the debug banner.")
    }

    static var maxRetries: Flag<Int> {
        intFlag("max_retries", defaultValue: 3, description: "Upload retry budget.")
    }

    static var greeting: Flag<String> {
        stringFlag("greeting", defaultValue: "default", description: "Greeting copy.")
    }

    static var theme: Flag<Theme> {
        enumFlag("theme", defaultValue: .light, description: "Forced colour scheme.")
    }

    enum Theme: String {
        case light
        case dark
    }
}

/// A source whose answers are scripted per call; the last one repeats forever.
///
/// `@unchecked Sendable` is honest here: every mutable field is behind the lock.
final class ScriptedFlagSource: FlagSource, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [AppResult<[String: FlagValue]>]
    private var fetchCount = 0

    /// Artificial latency before each answer, so overlapping `refresh()` calls really overlap.
    var delayNanos: UInt64 = 0

    init(_ script: [AppResult<[String: FlagValue]>]) {
        precondition(!script.isEmpty)
        self.script = script
    }

    convenience init(_ result: AppResult<[String: FlagValue]>) {
        self.init([result])
    }

    convenience init(remote values: [String: FlagValue]) {
        self.init(.success(values))
    }

    var calls: Int {
        lock.locked { fetchCount }
    }

    func fetch() async -> AppResult<[String: FlagValue]> {
        if delayNanos > 0 {
            try? await Task.sleep(nanoseconds: delayNanos)
        }
        return lock.locked { () -> AppResult<[String: FlagValue]> in
            fetchCount += 1
            if script.count > 1 { return script.removeFirst() }
            return script[0]
        }
    }
}

/// A cache that also remembers **every** write, so "a whole snapshot at a time, never a partial
/// map" can be asserted instead of assumed.
final class RecordingFlagCache: FlagCache, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: FlagValue]
    private var written: [[String: FlagValue]] = []
    private var readCount = 0

    init(_ values: [String: FlagValue] = [:]) {
        self.storage = values
    }

    var snapshot: [String: FlagValue] {
        lock.locked { storage }
    }

    var allWrites: [[String: FlagValue]] {
        lock.locked { written }
    }

    var reads: Int {
        lock.locked { readCount }
    }

    func read() async -> [String: FlagValue] {
        lock.locked {
            readCount += 1
            return storage
        }
    }

    func write(_ values: [String: FlagValue]) async {
        lock.locked {
            written.append(values)
            storage = values
        }
    }
}

/// An injected clock, in epoch milliseconds. Tests move it by hand; production passes `Date()`.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(_ startMillis: Int64) {
        self.value = startMillis
    }

    var current: Int64 {
        lock.locked { value }
    }

    func advance(_ millis: Int64) {
        set(current + millis)
    }

    func set(_ millis: Int64) {
        lock.locked { value = millis }
    }
}

/// `lock()`/`unlock()` around a non-async body.
///
/// Hand-rolled because `NSLock.lock()` is `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`: calling it directly
/// inside an `async` test double is a warning today and an error in Swift 6. Keeping the body in a
/// non-`async` closure makes "this lock is never held across a suspension point" checkable.
extension NSLock {
    func locked<R>(_ body: () -> R) -> R {
        lock()
        defer { unlock() }
        return body()
    }
}

/// A persistent subscription for multi-emission assertions.
///
/// A one-shot `firstElement(of:)` cannot answer "did this **not** emit?", and re-calling
/// `observe()` would open a fresh subscription whose first element is always the current map — a
/// vacuous assertion. This holds one iterator across several `next()` calls, each with a deadline.
final class StreamProbe<T: Sendable>: @unchecked Sendable {
    private var iterator: AsyncStream<T>.AsyncIterator

    init(_ stream: AsyncStream<T>) {
        iterator = stream.makeAsyncIterator()
    }

    /// Next element, or `nil` when the stream finished **or** the deadline passed.
    func next(timeoutMillis: UInt64 = 3_000) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { [self] in await iterator.next() }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutMillis * 1_000_000)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }
}

/// `AsyncStream`'s first element, with a deadline.
///
/// The deadline is the point: "the current map is delivered immediately on subscription" is only
/// worth asserting if a regression that makes the subscriber wait for a refresh **fails** instead of
/// hanging the suite.
func firstElement<T: Sendable>(
    of stream: AsyncStream<T>,
    timeoutMillis: UInt64 = 3_000
) async -> T? {
    await StreamProbe(stream).next(timeoutMillis: timeoutMillis)
}
