import AppKitCommon
import Foundation

/// The stateful facade: the current language, changes to it, and the stream that reports them.
///
/// It owns three things and nothing else — the stored preference, the resolution of that preference
/// against the system's list, and the subscribers. It does **not** restart the app, reload bundles
/// or touch the view tree; that is the `LanguageApplier`'s job and the host's.
///
/// ## Where the truth lives
///
/// The **stored preference is the truth**. `setOverride` persists first, then asks the applier to
/// apply, and then publishes the new resolution — and it publishes it even when the applier
/// reports a failure. Two reasons:
///
/// - A failing applier cannot un-store a preference the user asked for; rolling back would mean the
///   user retries, gets the same failure, and ends up with a preference that silently reverts at
///   the next launch. Divergence between "what we will do next launch" and "what we say we chose" is
///   the worse bug.
/// - `DefaultsLanguageApplier` **always** reports `.relaunchRequired` — that is its honest answer,
///   not an exception. Treating it as "the change did not happen" would make the ordinary iOS path
///   look like a broken one.
///
/// What subscribers therefore observe is "the resolved preference changed", not "the UI has already
/// switched". A host that wants both keeps `DefaultsLanguageApplier` (next launch) and re-renders
/// with `currentValue.locale` (this launch).
///
/// ## Synchronous read, asynchronous stream
///
/// `currentValue` is synchronous because it is read inside SwiftUI `body`, from value-type
/// initialisers, and from `static let`s — the same reasoning as `Flags.value(_:)`. That is also why
/// this is a `final class` with an `NSLock` rather than an `actor`.
public final class LanguagePreference: @unchecked Sendable {
    /// Pure resolution logic. Public so a host can ask hypothetical questions ("what would change if
    /// the system list were X?") without mutating any state.
    public let resolver: LanguageResolver

    private let store: LanguageStore
    private let applier: LanguageApplier
    private let systemPreferences: @Sendable () -> [String]

    /// Serializes every in-memory transition. Never held across an `await`.
    private let lock = NSLock()

    /// The resolution for `(stored override, systemPreferences())`. Kept so `currentValue` is
    /// synchronous — the stored override itself is not cached: the store is the truth, and this
    /// object only ever knows the resolution it produced.
    private var resolved: ResolvedLanguage

    private var observers: [UUID: AsyncStream<ResolvedLanguage>.Continuation] = [:]

    /// - Parameters:
    ///   - supported: BCP-47 tags this build ships; see `LanguageResolver.init`.
    ///   - defaultTag: used when nothing matches. A tag that is not exactly one of `supported` is
    ///     clamped to `supported.first` (see `LanguageResolver.init`) rather than trapping.
    ///   - store: persistence, host-injected. Defaults to `NoLanguageStore` (nothing survives a
    ///     relaunch), so a bare construction is valid.
    ///   - applier: how to make the change take effect. Defaults to `NoOpLanguageApplier`: a host
    ///     that re-renders with `currentValue.locale` needs nothing else, and no default behaviour
    ///     ever writes to `UserDefaults` behind the host's back.
    ///   - systemPreferences: **injectable on purpose**, so tests never read the real OS list and a
    ///     host can model "the user's iOS languages are …". Defaults to `Locale.preferredLanguages`.
    ///
    /// `init` is synchronous and resolves against the system list with **no** stored override. Call
    /// `load()` early (the deferred `AppInitializer` group) to pick the stored preference up; until
    /// then `currentValue` is the system's answer, which is a correct — if possibly stale — reading.
    public init(
        supported: [String],
        defaultTag: String,
        store: LanguageStore = NoLanguageStore(),
        applier: LanguageApplier = NoOpLanguageApplier(),
        systemPreferences: @escaping @Sendable () -> [String] = { Locale.preferredLanguages }
    ) {
        let resolver = LanguageResolver(supported: supported, defaultTag: defaultTag)
        self.resolver = resolver
        self.store = store
        self.applier = applier
        self.systemPreferences = systemPreferences
        self.resolved = resolver.resolve(systemPreferences: systemPreferences(), override: nil)
    }

    // MARK: - Reading

    /// The language to render in right now. Synchronous, never fails, safe from any thread.
    public var currentValue: ResolvedLanguage {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }

    /// The current value, now and after every change.
    ///
    /// The **first element is yielded synchronously inside this property's getter**, so a subscriber
    /// never has to wait for `load()` to render something. Later elements arrive when the resolved
    /// value — tag **and** source — actually changes: a repeated `setOverride` that lands on the same
    /// `(tag, source)` pair emits nothing (the same rule as `Flags.observe()`), and a rejected
    /// `setOverride` emits nothing at all.
    public var current: AsyncStream<ResolvedLanguage> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            // Yielding under the lock is safe only because `yield` buffers into the continuation and
            // cannot re-enter this object. Do not add a callback that reads `currentValue` here.
            continuation.yield(resolved)
            observers[id] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                // Removal hops off the caller's thread **on purpose**: `yield` may invoke
                // `onTermination` inline while the publisher still holds `lock`, and `NSLock` is not
                // recursive — taking it synchronously here would self-deadlock.
                Task.detached(priority: .utility) {
                    self.lock.locked { self.observers.removeValue(forKey: id) }
                }
            }
        }
    }

    // MARK: - Mutating

    /// Reads the stored preference and re-resolves. **Never fails**: an unreadable store reads as
    /// "follow the system", which is the safe direction.
    @discardableResult
    public func load() async -> ResolvedLanguage {
        let stored = await store.readOverride()
        return publish(resolver.resolve(systemPreferences: systemPreferences(), override: stored))
    }

    /// Sets (`tag`) or clears (`nil` = follow the system) the user's explicit choice.
    ///
    /// Order: validate → persist → apply → publish.
    ///
    /// - An invalid or unsupported tag returns `.failure` **before anything happens** — no write, no
    ///   applier call, no emission, no state change.
    /// - "Supported" means **exactly** one of the app's supported tags. An explicit choice is never
    ///   widened to a regional relative: `setOverride("pt")` against a `["en", "pt-BR"]` build fails
    ///   with `.unsupportedLanguage` and the system list keeps deciding. A settings screen offers
    ///   exactly the supported tags, so this only happens when a caller invents one.
    /// - The **normalized** tag is what gets persisted (`PT-br` → `pt-BR`), so the store never holds
    ///   two spellings of the same choice.
    /// - The applier's result is returned **unchanged**, including
    ///   `.failure(I18nError(.relaunchRequired))` from `DefaultsLanguageApplier`. The stored
    ///   preference is *not* rolled back when the applier fails — see the type's doc comment.
    public func setOverride(_ tag: String?) async -> AppResult<Void> {
        var normalized: String?
        if let tag {
            guard let parsed = LanguageTag(raw: tag) else {
                return .failure(I18nError(kind: .invalidLanguageTag, input: tag))
            }
            guard resolver.supports(parsed) else {
                return .failure(I18nError(kind: .unsupportedLanguage, input: parsed.raw))
            }
            normalized = parsed.raw
        }

        await store.writeOverride(normalized)
        let applied = await applier.apply(normalized)
        publish(resolver.resolve(systemPreferences: systemPreferences(), override: normalized))
        return applied
    }

    // MARK: - State transitions

    /// Installs a new resolution and emits it **only when it actually changed**.
    @discardableResult
    private func publish(_ next: ResolvedLanguage) -> ResolvedLanguage {
        lock.lock()
        let changed = resolved != next
        resolved = next
        if changed {
            for continuation in observers.values { continuation.yield(next) }
        }
        lock.unlock()
        return next
    }
}

/// `lock()`/`unlock()` around a non-async body.
///
/// Hand-rolled because `NSLock.lock()` is `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`: calling it directly in
/// an `async` context is a warning today and an error in Swift 6. Keeping the body in a non-`async`
/// closure makes "this lock is never held across a suspension point" checkable by construction.
extension NSLock {
    func locked<R>(_ body: () -> R) -> R {
        lock()
        defer { unlock() }
        return body()
    }
}
