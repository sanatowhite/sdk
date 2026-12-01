import AppKitCommon
import Foundation

/// What a failed language operation looks like. Local to this module, like every other capability
/// module's own error type (`FlagsError`, `AuthError`, `DownloadError`).
public struct I18nError: Error, LocalizedError, Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// `setOverride` was handed a string that does not parse as a BCP-47 tag.
        case invalidLanguageTag
        /// The tag parses, but it is not one of this app's supported tags. **Not** widened to a
        /// regional relative: an explicit choice the app cannot honour is rejected, and the system
        /// list keeps deciding. Nothing was persisted and nothing was applied.
        case unsupportedLanguage
        /// The preference **was** stored, but the running process keeps its current language: iOS
        /// reads `AppleLanguages` at launch only.
        ///
        /// This is reported as a failure on purpose, because it is one — "the language changed" is
        /// false. It is not an operational error: a settings screen should show "Restart to apply"
        /// rather than an error toast, so branch on `kind`.
        case relaunchRequired
    }

    public let kind: Kind
    /// The tag the caller passed, when there was one (normalized when it parsed).
    public let input: String?

    public init(kind: Kind, input: String? = nil) {
        self.kind = kind
        self.input = input
    }

    public var errorDescription: String? {
        switch kind {
        case .invalidLanguageTag:
            return "\"\(input ?? "")\" is not a well-formed BCP-47 language tag."
        case .unsupportedLanguage:
            return "\"\(input ?? "")\" is not a language this app supports."
        case .relaunchRequired:
            return "The language preference was saved; it takes effect after the app is relaunched."
        }
    }
}

/// The **persistence** half — implemented by the host, exactly like `AppKitFlags`' `FlagCache`.
///
/// `AppKitI18n` has no dependency on any storage module (`AppKitFiles`, `UserDefaults`, Keychain):
/// reading a language setting must not drag a file store — with its root directory, key policy and
/// migrations — into an app that only wants to know which language to draw. The intended
/// implementation is a one-key `UserDefaults` blob or an `AppKitFiles` `ObjectStore` adapter written
/// in the host's composition root.
///
/// Contract:
/// - `readOverride()` returns the stored tag, or `nil` for "follow the system". It never throws and
///   never returns a partial value; a corrupt entry reads as `nil`, which is the safe direction
///   (the system list decides) rather than a broken app.
/// - `writeOverride(_:)` receives `nil` to **clear** the preference. Both are `async` because real
///   implementations touch disk.
/// - There is no `Result`: like `FlagCache.write`, a storage failure has nowhere to go. The
///   in-memory resolution is the truth for this process either way (see
///   `LanguagePreference.setOverride`).
public protocol LanguageStore: Sendable {
    func readOverride() async -> String?
    func writeOverride(_ tag: String?) async
}

/// A store that remembers nothing across launches — the default, so `LanguagePreference` is
/// constructible with no wiring at all.
public struct NoLanguageStore: LanguageStore {
    public init() {}

    public func readOverride() async -> String? { nil }

    public func writeOverride(_ tag: String?) async {}
}

/// The trivial store: one lock-protected optional. For tests and previews, not for production.
public final class InMemoryLanguageStore: LanguageStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    public init(_ stored: String? = nil) {
        self.stored = stored
    }

    /// Current contents, synchronously — for assertions and debug screens.
    public var snapshot: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    public func readOverride() async -> String? { snapshot }

    public func writeOverride(_ tag: String?) async {
        // Routed through a synchronous helper so `NSLock` is never touched inside an `async` body
        // (`NSLock.lock()` is `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`).
        set(tag)
    }

    private func set(_ tag: String?) {
        lock.locked { stored = tag }
    }
}

/// The **apply** half: "make this process use `tag`".
///
/// `AppKitI18n` is a pure logic layer — it knows tags, fallbacks, RTL and formatting, not how to
/// restart a UI — so applying is a protocol the host implements. Two implementations ship:
/// `NoOpLanguageApplier` (for hosts that switch language live through SwiftUI's environment, or
/// tests) and `DefaultsLanguageApplier` (the documented `AppleLanguages` mechanism).
public protocol LanguageApplier: Sendable {
    /// Applies `tag`, or `nil` to follow the system. Returns `.failure` when the running process
    /// is **not** running in `tag` — including the honest "saved, relaunch required" case.
    func apply(_ tag: String?) async -> AppResult<Void>
}

/// Does nothing and reports success. Correct whenever the host re-renders with the resolved locale
/// itself (`Text(...).environment(\.locale, preference.currentValue.locale)`), and the default so
/// that a bare `LanguagePreference(supported:defaultTag:)` never touches the OS.
public struct NoOpLanguageApplier: LanguageApplier {
    public init() {}

    public func apply(_ tag: String?) async -> AppResult<Void> { .success(()) }
}

/// Writes the `AppleLanguages` array into `UserDefaults` — iOS's documented way to override the
/// app's language — and reports, **honestly**, that the change is not live yet.
///
/// ## Why `.failure(.relaunchRequired)` instead of `.success`
///
/// The write succeeds immediately; the *switch* does not. iOS resolves the bundle's language when
/// the process launches, so the running process keeps the language it started with. Returning
/// `.success` would tell the caller "the app is now in French" while the UI is still English — and
/// the caller would then skip the "Restart to apply" prompt that is the only correct next step.
/// The kind is deliberately distinct from an operational error so a settings screen can render it
/// as an instruction rather than a failure toast.
///
/// The value is an array of the user's preferred languages; writing a single-element array is the
/// documented mechanism and means "this app, in that order" — the system falls back to the app's
/// development region for anything the bundle does not ship.
///
/// ## Hosts that want a live switch
///
/// Do both: keep this applier (so the next launch starts in the chosen language) **and** re-render
/// with `preference.currentValue.locale` in SwiftUI's environment (so this launch does too). See
/// `Docs/modules/AppKitI18n.md`'s usage section.
public final class DefaultsLanguageApplier: LanguageApplier, @unchecked Sendable {
    /// Defaults key. Overridable for tests that must not touch the real preferences domain.
    public static let defaultKey = "AppleLanguages"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = DefaultsLanguageApplier.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public func apply(_ tag: String?) async -> AppResult<Void> {
        guard let tag else {
            // `nil` = follow the system: removing the key is what restores the launch default.
            defaults.removeObject(forKey: key)
            return .failure(I18nError(kind: .relaunchRequired))
        }
        // `LanguagePreference` validates before calling this, but a direct caller gets an honest
        // answer instead of a silent "back to the system".
        guard let normalized = LanguageTag(raw: tag) else {
            return .failure(I18nError(kind: .invalidLanguageTag, input: tag))
        }
        defaults.set([normalized.raw], forKey: key)
        return .failure(I18nError(kind: .relaunchRequired, input: normalized.raw))
    }
}
