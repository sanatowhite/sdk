import AppKitCommon
import Foundation

/// The **remote** half of the flag pipeline — implemented by the host, never by this module.
///
/// There is no vendor SDK here and there never will be: a Firebase Remote Config adapter is five
/// lines in the host's composition root (see `core-flags/ios/README.md`), while a dependency
/// here would push that SDK onto every consumer of `AppKitFlags` — including the ones that ship
/// flags from their own backend or not at all. Same reasoning as `AppKitUpdateChecker`'s single
/// `ConfigFetcher` protocol.
///
/// Contract:
/// - `fetch()` never throws — a failure is `.failure(any Error)` (the `AppResult` convention every
///   capability module in this package uses). The error instance is passed through unchanged so the
///   host can still pattern-match its own type.
/// - It must not be called on the main thread by an implementation that blocks; `Flags` awaits it
///   from a `Task`, and a `suspend`/callback-based vendor SDK is bridged with
///   `withChecked(Throwing)Continuation` inside the host's implementation.
/// - A payload of the wrong `FlagValue` case for a given flag is **not** an error. `fetch()` is
///   untyped by design (`[String: FlagValue]`); per-flag type checking happens in `Flags`, where it
///   can fall through layer by layer and be diagnosed per flag. Rejecting the whole snapshot
///   because one id is malformed would throw away every good flag in it.
public protocol FlagSource: Sendable {
    func fetch() async -> AppResult<[String: FlagValue]>
}

/// The **persistence** half of the pipeline — also implemented by the host.
///
/// `AppKitFlags` deliberately has no dependency on any storage module (`AppKitFiles`,
/// `UserDefaults`, Keychain): the intended implementation is a thin adapter over an
/// `AppKitFiles` `ObjectStore` or a one-key `UserDefaults` blob, written in the host's composition
/// root. Two Tier-1 modules that know each other only through a protocol is the point — it keeps
/// this module liftable on its own and keeps the storage policy where the host's platform
/// conventions live.
///
/// Contract:
/// - `read()` returns the last snapshot, or an empty map. It must never throw and never return a
///   *partial* map: a half-written cache is worse than an empty one, because it would look like
///   "the server removed those flags".
/// - `write(_:)` receives the **entire** fetched map in one call, so an atomic implementation
///   (write-temp-then-rename, or one JSON blob under one key) is possible. Do not split it.
/// - Both are `async` because the real implementations touch disk; `Flags` never holds a lock
///   across either.
/// - There is no timestamp in this protocol. Consequence (documented in the module doc): a cache
///   only populates the `cache` layer, and `refreshIfStale()` treats "cached but never fetched in
///   this process" as stale. A host that wants cross-launch throttling stores the fetch time inside
///   its own cache blob and skips calling `refreshIfStale()`; do not invent a second protocol here.
public protocol FlagCache: Sendable {
    func read() async -> [String: FlagValue]
    func write(_ values: [String: FlagValue]) async
}

/// The trivial cache: a lock-protected dictionary.
///
/// Exists so `Flags` can be constructed with nothing but a source (`Flags(source: mySource)`), and
/// so tests do not need a filesystem. Not a production cache — it says nothing across launches,
/// which means every cold start begins at the `defaults` layer until the first refresh lands.
public final class InMemoryFlagCache: FlagCache, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: FlagValue]

    public init(_ values: [String: FlagValue] = [:]) {
        self.storage = values
    }

    /// Current contents, synchronously — for debug screens and test assertions.
    public var snapshot: [String: FlagValue] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    public func read() async -> [String: FlagValue] {
        snapshot
    }

    /// Replaces the whole snapshot. A partial write is impossible by construction.
    public func write(_ values: [String: FlagValue]) async {
        // Routed through a synchronous helper so `NSLock` is never touched inside an `async` body
        // (`NSLock.lock()` is `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`).
        replace(with: values)
    }

    private func replace(with values: [String: FlagValue]) {
        lock.lock()
        storage = values
        lock.unlock()
    }
}
