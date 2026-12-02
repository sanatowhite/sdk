import AppKitCommon
import Foundation

/// Where the effective values currently come from.
///
/// Exactly three cases, and a `refresh()` can only ever report one of them:
/// - `.remote` — a fetch succeeded **in this process** (even if the payload was empty: "the server
///   says nothing" is a remote answer, not a cache answer);
/// - `.cache` — no successful fetch yet, but the cache has entries;
/// - `.defaults` — nothing anywhere.
///
/// It is **not** a map of "which layer each flag came from": one flag can legitimately be remote
/// while another falls through to cache and a third is a stale cached entry. Per-flag origins are
/// only reported as diagnostics (see `FlagDiagnostic.origin`), which is why that uses a different
/// type — do not add a `.localOverride` case here, a refresh can never return it.
public enum Layer: Equatable, Sendable {
    case remote
    case cache
    case defaults
}

/// The result of `Flags.refresh()` / `Flags.refreshIfStale()`.
public struct RefreshOutcome: Equatable, Sendable {
    /// `true` only when the **effective** map (overrides ⊕ remote ⊕ cache) changed. A refresh that
    /// fetched an identical snapshot reports `false`; so does a throttled `refreshIfStale()`.
    public let updated: Bool

    /// Where the values came from *after* this call (see `Layer`).
    public let layer: Layer

    /// Epoch milliseconds of the last **successful** fetch; `0` when it never happened. This is the
    /// value `refreshIfStale()` throttles against.
    public let fetchedAtMillis: Int64

    public init(updated: Bool, layer: Layer, fetchedAtMillis: Int64) {
        self.updated = updated
        self.layer = layer
        self.fetchedAtMillis = fetchedAtMillis
    }
}

/// Host-tunable policy. Passed to `Flags.init` and then immutable for that instance — a
/// mid-session change of `debugOverridesEnabled` would make "why is this flag on?" unanswerable.
public struct FlagsConfig: Equatable, Sendable {
    /// Gates the debug override layer **and** the three `…LocalOverride` mutators. Default `false`.
    ///
    /// This is a runtime switch, not a compile-time one, so it can be flipped by a host that wants
    /// a debug menu in a beta build. Release builds do not merely leave it `false`: they must not
    /// have the debug-screen code at all (see the module doc) — the flag here is the second lock,
    /// not the only one.
    public var debugOverridesEnabled: Bool

    /// Throttle window for `refreshIfStale()`, in milliseconds. `0` (the default) means "always
    /// refresh when asked". Only constrains the *stale* entry point; `refresh()` is never throttled,
    /// so a user-initiated "reload flags" always goes out.
    public var minimumRefreshIntervalMillis: Int64

    public init(debugOverridesEnabled: Bool = false, minimumRefreshIntervalMillis: Int64 = 0) {
        self.debugOverridesEnabled = debugOverridesEnabled
        self.minimumRefreshIntervalMillis = minimumRefreshIntervalMillis
    }
}

/// Which layer a diagnosed value came from.
///
/// A separate type from `Layer` because `FlagDiagnostic` needs the fourth case (a debug override)
/// that `RefreshOutcome` structurally cannot report. Do not merge the two enums.
public enum FlagOrigin: Equatable, Hashable, Sendable {
    case localOverride
    case remote
    case cache
}

/// One recorded "a layer had a value for this flag that this build cannot use".
///
/// Recorded instead of thrown/crashing because a malformed remote payload is a *backend* mistake
/// and must not be able to break the app: the value falls through to the next layer (or the
/// default) and the mismatch is remembered here so a debug screen — or a log line — can show what
/// the server is actually sending.
public struct FlagDiagnostic: Equatable, Hashable, Sendable {
    /// Why the value was rejected.
    public enum Reason: Equatable, Hashable, Sendable {
        /// The layer carried a different `FlagValue` case than the flag's type (e.g. `.string` for a
        /// `Flag<Bool>`). The lookup **continued** to the next layer.
        case wrongType
        /// Right `FlagValue` case, unusable payload — an unknown raw value for an `enumFlag`. The
        /// lookup **stopped** and returned the flag's default.
        case unmatchedValue
    }

    public let flagID: String
    public let origin: FlagOrigin
    /// What the flag wanted, for humans: `"Bool"`, `"Int"`, `"String"`, or the enum type's name.
    public let expected: String
    public let received: FlagValue
    public let reason: Reason
}

/// What a failed flag operation looks like. Kept local to this module, like every other capability
/// module's own error type (`AppError`, `AuthError`, `UserSettingsError`).
public struct FlagsError: Error, LocalizedError, Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// `setLocalOverride` / `clearLocalOverride` / `clearAllLocalOverrides` were called while
        /// `FlagsConfig.debugOverridesEnabled` is `false`. Nothing was changed.
        case overridesDisabled
    }

    public let kind: Kind
    /// The flag the caller was touching, when there was one (`clearAllLocalOverrides()` has none).
    public let flagID: String?

    public init(kind: Kind, flagID: String? = nil) {
        self.kind = kind
        self.flagID = flagID
    }

    public var errorDescription: String? {
        switch kind {
        case .overridesDisabled:
            if let flagID {
                return "Local override for '\(flagID)' is disabled (FlagsConfig.debugOverridesEnabled == false)."
            }
            return "Local overrides are disabled (FlagsConfig.debugOverridesEnabled == false)."
        }
    }
}

/// The flag resolver: one instance per process, shared by everything that reads a flag.
///
/// ## Why a `final class` + `NSLock` and not an `actor`
///
/// `value(_:)` and `observe()` are **synchronous** by contract, and that is not cosmetic: a flag is
/// read while building a SwiftUI `body`, inside `init` of a value type, and in a `static let` — none
/// of which can `await`. An `actor` would make every read `async` and force every call site into a
/// `Task`, which is exactly the kind of "flags are slow" reputation the whole design is trying to
/// avoid.
///
/// What an actor would have bought — serialized mutation — is provided instead by:
/// - the lock for every in-memory transition (no `await` ever happens while it is held), and
/// - **single-flight `refresh()`**: overlapping callers share one in-flight `Task` instead of
///   racing two fetches into the cache (the same mechanism as
///   `AppKitAuthNetBridge.SingleFlightTokenRefresh`). Two concurrent refreshes therefore cannot
///   interleave a read-modify-write on the cache.
///
/// ## Precedence (the one rule to remember)
///
/// `localOverride` (only when `debugOverridesEnabled`) **>** `remote` **>** `cache` **>** `default`.
///
/// A layer whose value cannot be decoded for that flag does not win: a wrong `FlagValue` case falls
/// through to the next layer and is recorded as a `FlagDiagnostic`; an unknown enum raw value stops
/// at the default (see `Flag.enumFlag`). Nothing is ever coerced, thrown or trapped.
///
/// ## The one thing this class refuses to do
///
/// **A failed refresh never blanks the flags.** A network error, a 500 from the backend, a
/// cancelled request: the previous remote map stays exactly as it was and the effective values do
/// not change. The alternative — "no data means empty" — turns every flaky network moment into
/// every feature being switched off at once.
public final class Flags: @unchecked Sendable {
    private let source: FlagSource?
    private let cache: FlagCache
    public let config: FlagsConfig
    private let now: @Sendable () -> Int64

    /// Serializes every in-memory transition. Never held across an `await`.
    private let lock = NSLock()

    private var remote: [String: FlagValue] = [:]
    private var cached: [String: FlagValue] = [:]
    private var overrides: [String: FlagValue] = [:]
    /// `nil` means "no successful fetch in this process".
    ///
    /// An `Int64` sentinel (`> 0`) would be wrong: a test — or a host with an injected clock — may
    /// legitimately report epoch `0`, which would then read as "never fetched" and make the layer
    /// and the throttle both lie.
    private var lastFetchedAtMillis: Int64?

    private var observers: [UUID: AsyncStream<[String: FlagValue]>.Continuation] = [:]

    private var diagnostics: [FlagDiagnostic] = []
    private var diagnosedKeys: Set<FlagDiagnostic> = []

    /// Single-flight refresh: `(id, task)`. The id (not task identity) is how a finishing caller
    /// knows it is allowed to clear the slot — a `Task` has no comparable identity to rely on.
    private var inFlight: (id: Int, task: Task<AppResult<RefreshOutcome>, Never>)?
    private var nextInFlightID = 0

    /// - Parameters:
    ///   - source: the remote half. `nil` means "never fetch" — every read stays on
    ///     cache/defaults, which is exactly what the tests for the default floor use.
    ///   - cache: the persistence half. Defaults to an `InMemoryFlagCache`, so
    ///     `Flags(source: mySource)` is a valid construction; a production host passes a real one.
    ///   - config: see `FlagsConfig`.
    ///   - now: **epoch milliseconds**, injectable so `refreshIfStale()` is testable without
    ///     sleeping. Do not read the clock anywhere else in this class.
    public init(
        source: FlagSource? = nil,
        cache: FlagCache = InMemoryFlagCache(),
        config: FlagsConfig = FlagsConfig(),
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.source = source
        self.cache = cache
        self.config = config
        self.now = now
    }

    // MARK: - Reading

    /// Resolves one flag. **Synchronous and infallible** — see the type's doc comment.
    ///
    /// Precedence is applied per flag, not per snapshot: a layer is consulted only if it has an
    /// entry for this id, and an entry that cannot be decoded for this flag falls through (it is
    /// recorded as a diagnostic rather than coerced or thrown).
    public func value<T>(_ flag: Flag<T>) -> T {
        for (origin, raw) in candidateLayers(for: flag.id) {
            switch flag.decode(raw) {
            case let .value(decoded):
                return decoded
            case .wrongType:
                record(FlagDiagnostic(
                    flagID: flag.id,
                    origin: origin,
                    expected: flag.typeName,
                    received: raw,
                    reason: .wrongType
                ))
            case .unmatchedValue:
                record(FlagDiagnostic(
                    flagID: flag.id,
                    origin: origin,
                    expected: flag.typeName,
                    received: raw,
                    reason: .unmatchedValue
                ))
                // Deliberate asymmetry with `wrongType`: the id was answered in this build's own
                // encoding, the payload merely is not a case we know, so the default is the answer.
                return flag.defaultValue
            }
        }
        return flag.defaultValue
    }

    /// Every layer's value for `id`, highest priority first. Read under the lock so the returned
    /// array is one consistent view; decoding happens outside it.
    private func candidateLayers(for id: String) -> [(FlagOrigin, FlagValue)] {
        lock.lock()
        defer { lock.unlock() }
        var layers: [(FlagOrigin, FlagValue)] = []
        if config.debugOverridesEnabled, let value = overrides[id] {
            layers.append((.localOverride, value))
        }
        if let value = remote[id] { layers.append((.remote, value)) }
        if let value = cached[id] { layers.append((.cache, value)) }
        return layers
    }

    /// The merged map a screen would render: cache, overlaid by remote, overlaid by overrides when
    /// they are enabled. Must be called with `lock` held.
    private func effectiveLocked() -> [String: FlagValue] {
        var merged = cached
        for (id, value) in remote { merged[id] = value }
        if config.debugOverridesEnabled {
            for (id, value) in overrides { merged[id] = value }
        }
        return merged
    }

    private func currentLayerLocked() -> Layer {
        if lastFetchedAtMillis != nil { return .remote }
        return cached.isEmpty ? .defaults : .cache
    }

    private func currentLayer() -> Layer {
        lock.lock()
        defer { lock.unlock() }
        return currentLayerLocked()
    }

    // MARK: - Observing

    /// The whole effective map, now and after every change.
    ///
    /// The **first element is yielded synchronously inside `observe()`**, so a subscriber never has
    /// to wait for a refresh to render something (the same rule as
    /// `UserDefaultsUserSettingsRepository.observe()`). Subsequent elements arrive after a
    /// successful `refresh()` that changed the map, and after any override mutation — never on a
    /// failed refresh, because nothing changed.
    ///
    /// An element is the **effective** map (overrides applied), not the raw remote payload, so a
    /// consumer can render it directly.
    public func observe() -> AsyncStream<[String: FlagValue]> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            // Yielding under the lock is safe only because `yield` does not re-enter this object
            // (it buffers into the continuation). Do not add a callback that reads `value(_:)` here.
            continuation.yield(effectiveLocked())
            observers[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                // Removal hops off the caller's thread **on purpose**: `yield` may invoke
                // `onTermination` inline while the publisher is still holding `lock`, and `NSLock`
                // is not recursive — taking it here synchronously would self-deadlock.
                Task.detached(priority: .utility) {
                    self.lock.locked { self.observers.removeValue(forKey: id) }
                }
            }
        }
    }

    private func publishLocked() {
        let map = effectiveLocked()
        observers.values.forEach { $0.yield(map) }
    }

    // MARK: - Refreshing

    /// Reads the host cache into the `cache` layer.
    ///
    /// `init` cannot do this because `FlagCache.read()` is `async` and an async `init` would force
    /// every composition root and every read site into a `Task`. Call this once at startup
    /// (`AppInitializers`' deferred group is the natural place) if you want cached values visible
    /// before the first successful fetch; skipping it is harmless — the first `refresh()` /
    /// `refreshIfStale()` loads the cache as its first step.
    ///
    /// Never throws and never fails: a cache that cannot be read is an empty cache.
    @discardableResult
    public func loadCache() async -> [String: FlagValue] {
        let values = await cache.read()
        lock.locked {
            let before = effectiveLocked()
            cached = values
            if effectiveLocked() != before { publishLocked() }
        }
        return values
    }

    /// Fetches the remote snapshot, writes it to the cache on success, and returns what changed.
    ///
    /// - On **success**: the remote layer becomes the fetched map, the fetched timestamp is taken
    ///   from the injected clock, the whole map is handed to `cache.write(_:)` in one call, and
    ///   `observe()` subscribers get the new effective map.
    /// - On **failure**: `.failure(error)` is returned with the previous maps untouched (a failed
    ///   refresh must never blank the flags) and `observe()` stays silent.
    /// - With **no source** (`source == nil`): `.success(updated: false)` — a no-op, not an error,
    ///   so a debug-only host can call it unconditionally.
    ///
    /// Concurrent calls are **single-flight**: they share one fetch rather than racing writes into
    /// the cache. A call that starts after the shared one finished starts a new fetch.
    public func refresh() async -> AppResult<RefreshOutcome> {
        let slot: (id: Int, task: Task<AppResult<RefreshOutcome>, Never>) = lock.locked {
            if let existing = inFlight { return existing }
            nextInFlightID += 1
            let created = Task<AppResult<RefreshOutcome>, Never> { [self] in await performRefresh() }
            let slot = (id: nextInFlightID, task: created)
            inFlight = slot
            return slot
        }
        let result = await slot.task.value
        lock.locked {
            // A later caller may already have replaced the slot; only the owner clears its own entry.
            if inFlight?.id == slot.id { inFlight = nil }
        }
        return result
    }

    /// Refreshes only when the last successful fetch is older than
    /// `FlagsConfig.minimumRefreshIntervalMillis`.
    ///
    /// Never fetched → always refreshes. Throttled → `.success(updated: false)` with the unchanged
    /// timestamp, so callers can treat "nothing to do" and "nothing changed" identically.
    ///
    /// **A backwards clock jump must not lock refreshing out.** If the device clock moves behind
    /// `fetchedAtMillis` the naive `now - fetchedAt < window` test stays true until wall time
    /// catches up — minutes, or days on a badly wrong clock — during which the app would never pick
    /// up a new flag. A negative delta is therefore treated as **stale** and refreshes.
    public func refreshIfStale() async -> AppResult<RefreshOutcome> {
        let throttled: RefreshOutcome? = lock.locked { () -> RefreshOutcome? in
            let window = config.minimumRefreshIntervalMillis
            guard let last = lastFetchedAtMillis, window > 0 else { return nil }
            let delta = now() - last
            let isFresh = delta >= 0 && delta < window
            guard isFresh else { return nil }
            return RefreshOutcome(updated: false, layer: currentLayerLocked(), fetchedAtMillis: last)
        }
        if let throttled { return .success(throttled) }
        return await refresh()
    }

    /// The actual work, always running as the single in-flight task.
    private func performRefresh() async -> AppResult<RefreshOutcome> {
        // 1. The cache may have changed behind our back (another process, a restored backup), and
        //    it is the layer that fills in before the first fetch — read it first, outside the lock.
        let cachedValues = await cache.read()
        let cacheChanged = lock.locked { () -> Bool in
            let before = effectiveLocked()
            cached = cachedValues
            let changed = effectiveLocked() != before
            if changed { publishLocked() }
            return changed
        }

        guard let source else {
            return .success(RefreshOutcome(
                updated: cacheChanged,
                layer: currentLayer(),
                fetchedAtMillis: currentFetchedAt()
            ))
        }

        switch await source.fetch() {
        case let .failure(error):
            // Keep everything. Recording the error nowhere is intentional: the caller owns it.
            return .failure(error)

        case let .success(values):
            let stamp = now()
            let outcome = lock.locked { () -> RefreshOutcome in
                let before = effectiveLocked()
                remote = values
                // `cached` is deliberately NOT overwritten with the fetched map.
                //
                // It is the **last snapshot the store returned**, not "what we just wrote". The
                // next `cache.read()` (first step of every refresh) picks the new snapshot up. The
                // divergence window is one refresh, and it is what makes the cache layer useful:
                // if this fetch carries a value this build cannot decode, the lookup falls through
                // to the good value cached a minute ago instead of all the way to the default.
                lastFetchedAtMillis = stamp
                let after = effectiveLocked()
                let layer = currentLayerLocked()
                if before != after { publishLocked() }
                return RefreshOutcome(updated: before != after, layer: layer, fetchedAtMillis: stamp)
            }

            // One call, whole map: an adapter that writes atomically stays atomic.
            await cache.write(values)
            return .success(outcome)
        }
    }

    private func currentFetchedAt() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return lastFetchedAtMillis ?? 0
    }

    // MARK: - Debug overrides

    /// Sets a local override for one flag id.
    ///
    /// - When `debugOverridesEnabled == false`: `.failure(FlagsError(kind: .overridesDisabled))` and
    ///   **nothing is stored**. A release build has no binding to this method at all (the debug
    ///   screen is not compiled in), so this is the second lock, not the only one.
    /// - The override is untyped (`FlagValue`), so a debug screen *can* set the wrong type. That is
    ///   deliberate: it is the only way to exercise the "malformed value" path by hand, and
    ///   `value(_:)` diagnoses and ignores it instead of crashing.
    /// - An override for an id no flag uses is accepted and simply never matches. Do not validate
    ///   ids here — the set of flags is the host's, and this class must not own a registry.
    @discardableResult
    public func setLocalOverride(id: String, value: FlagValue) -> AppResult<Void> {
        guard config.debugOverridesEnabled else {
            return .failure(FlagsError(kind: .overridesDisabled, flagID: id))
        }
        lock.lock()
        let before = effectiveLocked()
        overrides[id] = value
        if effectiveLocked() != before { publishLocked() }
        lock.unlock()
        return .success(())
    }

    /// Removes one override. Same gating as `setLocalOverride`; removing an id that was never set is
    /// a success (idempotent) and publishes nothing.
    @discardableResult
    public func clearLocalOverride(id: String) -> AppResult<Void> {
        guard config.debugOverridesEnabled else {
            return .failure(FlagsError(kind: .overridesDisabled, flagID: id))
        }
        lock.lock()
        let before = effectiveLocked()
        overrides.removeValue(forKey: id)
        if effectiveLocked() != before { publishLocked() }
        lock.unlock()
        return .success(())
    }

    /// Removes every override. Same gating as `setLocalOverride`.
    @discardableResult
    public func clearAllLocalOverrides() -> AppResult<Void> {
        guard config.debugOverridesEnabled else {
            return .failure(FlagsError(kind: .overridesDisabled))
        }
        lock.lock()
        let before = effectiveLocked()
        overrides.removeAll()
        if effectiveLocked() != before { publishLocked() }
        lock.unlock()
        return .success(())
    }

    /// The overrides currently in force — what a debug screen lists ("this flag is overridden to X
    /// for this device"). Empty when none were set. Not gated: reading an empty map is harmless and
    /// a debug screen may want to render "no overrides" without checking the config first.
    public func describeOverrides() -> [String: FlagValue] {
        lock.lock()
        defer { lock.unlock() }
        return overrides
    }

    // MARK: - Diagnostics

    /// Every distinct "a layer had a value this build cannot use" seen so far, oldest first.
    ///
    /// Deduplicated by `(flagID, origin, received, reason)` and capped at the 64 most recent
    /// entries: `value(_:)` runs on hot paths (a `body` can be evaluated many times per second), so
    /// an append-only log would both leak and drown. The goal is "one debuggable record per distinct
    /// mismatch", not an audit trail.
    public func recordedDiagnostics() -> [FlagDiagnostic] {
        lock.lock()
        defer { lock.unlock() }
        return diagnostics
    }

    private func record(_ diagnostic: FlagDiagnostic) {
        lock.lock()
        defer { lock.unlock() }
        guard diagnosedKeys.insert(diagnostic).inserted else { return }
        diagnostics.append(diagnostic)
        if diagnostics.count > 64 { diagnostics.removeFirst(diagnostics.count - 64) }
    }
}

// MARK: - Lock helpers

private extension NSLock {
    /// `lock()`/`unlock()` around a non-throwing, **non-async** body.
    ///
    /// Deliberately not `Foundation`'s `withLock`: the body of this one cannot `await` either (it is
    /// not `async`), but the distinct name makes the "this must not cross a suspension point" rule
    /// visible at every call site instead of looking like ordinary scope management.
    func locked<R>(_ body: () -> R) -> R {
        lock()
        defer { unlock() }
        return body()
    }
}
