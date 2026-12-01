import Foundation

/// The language an app will actually run in, plus **why** it landed there.
///
/// The `source` is not decoration: it is what a settings screen renders ("Following your device" vs
/// "Chosen by you"), and it is the only way to tell "the user picked English" from "the device
/// happened to be English". Without it a bug report saying "the app is in the wrong language" is
/// unanswerable.
public struct ResolvedLanguage: Equatable, Hashable, Sendable {
    /// Which step of the resolution produced this tag.
    public enum Source: Equatable, Hashable, Sendable {
        /// The user's explicit choice (`LanguagePreference.setOverride`), matched **exactly**.
        ///
        /// An explicit choice is never widened: a user who asks for `pt` in a build that ships only
        /// `pt-BR` has asked for something this app does not ship, and answering with a regional
        /// variant would pretend to honour a choice the user was never offered. There is
        /// deliberately no `userOverrideDegraded` case — that situation cannot arise.
        case userOverride
        /// A system preference matched a supported tag exactly.
        case systemExact
        /// A system preference matched a supported tag only after widening (`pt` → `pt-BR`,
        /// `zh-Hans` → `zh-Hans-CN`). The user asked for something this build ships a close
        /// relative of — worth knowing, because it is usually a content gap, not a bug.
        case systemDegraded
        /// Nothing matched: the app default. Also the answer when the system list is empty.
        case appDefault
    }

    /// The supported tag that won. **Never** an unsupported tag — see `LanguageResolver`.
    public let tag: LanguageTag

    public let source: Source

    public init(tag: LanguageTag, source: Source) {
        self.tag = tag
        self.source = source
    }

    /// The `Locale` to hand to formatters and to SwiftUI's environment.
    ///
    /// Constructed from the **resolved** tag, never from `Locale.current`: the whole point of
    /// resolving is that the answer does not depend on ambient process state.
    public var locale: Locale { Locale(identifier: tag.raw) }
}

/// Pure resolution: "given what the user asked for and what this build ships, which language do we
/// run in?"
///
/// No storage, no UI, no notifications — `LanguagePreference` is the stateful facade on top.
///
/// ## The one guarantee
///
/// **`resolve` never returns an unsupported tag.** Every return path ends in a member of
/// `supported`; `defaultTag` is itself such a member (clamped at construction, see `init`). A wrong
/// answer here means the UI renders with a locale whose strings do not exist, which is worse than
/// any fallback.
public struct LanguageResolver: Sendable {
    /// Supported tags, normalized and deduplicated, in the host's declaration order.
    public let supported: [LanguageTag]

    /// The tag returned when nothing matches. Always a member of `supported`.
    public let defaultTag: LanguageTag

    /// Entries of the host's `supported:` argument that did not parse (e.g. `zh_CN`).
    ///
    /// They are dropped rather than trapping, because a typo in one entry must not take down app
    /// launch — but they are **not** silently forgotten either: a host test should assert this is
    /// empty, which turns "we ship 6 languages" into something checkable.
    public let rejectedSupported: [String]

    /// - Parameters:
    ///   - supported: the BCP-47 tags this build actually ships, most-preferred first.
    ///   - defaultTag: the tag used when nothing matches. A tag that is not exactly one of
    ///     `supported` is **clamped to `supported.first`** rather than trapping — a typo in the
    ///     composition root should cost a fallback, not a launch crash. The stored value is public,
    ///     so a host test can assert it kept the tag it meant to.
    ///
    /// An **empty** `supported` is a programming error with no sensible fallback, so it traps.
    public init(supported: [String], defaultTag: String) {
        var normalized: [LanguageTag] = []
        var rejected: [String] = []
        for raw in supported {
            guard let tag = LanguageTag(raw: raw) else {
                rejected.append(raw)
                continue
            }
            if !normalized.contains(where: { $0.isExactly(tag) }) {
                normalized.append(tag)
            }
        }
        precondition(
            !normalized.isEmpty,
            "LanguageResolver requires at least one supported language tag (got \(supported))"
        )

        // Clamped, not degraded and not fatal: see the parameter docs above.
        if let requestedDefault = LanguageTag(raw: defaultTag),
           let exactDefault = Self.exactMatch(requestedDefault, in: normalized) {
            self.defaultTag = exactDefault
        } else {
            self.defaultTag = normalized[0]
        }

        self.supported = normalized
        self.rejectedSupported = rejected
    }

    /// Whether the build ships `tag` **exactly**. This is what an explicit user choice is validated
    /// against — see `ResolvedLanguage.Source.userOverride`.
    public func supports(_ tag: LanguageTag) -> Bool {
        Self.exactMatch(tag, in: supported) != nil
    }

    /// Resolves in the documented order and reports which step produced the answer:
    ///
    /// 1. the user override, when it parses and is **exactly** one of `supported`;
    /// 2. **the first** system preference, in order, that this build can answer — exactly, or by
    ///    widening (a later, more specific preference never outranks an earlier one: the system list
    ///    is a preference order, not a set);
    /// 3. the app default.
    ///
    /// The widening rule applies **only to the system pass**. An override is never widened: it is
    /// either a language this build ships or it is not a choice at all, and then the system list
    /// decides.
    ///
    /// Within a single system candidate an exact match beats a widened one; across candidates the
    /// order wins: `["pt", "en"]` with `pt-BR` + `en` supported resolves to `pt-BR`, not `en`.
    ///
    /// An override that does not parse or is unsupported is treated as absent — the facade is where
    /// "reject it and change nothing" lives, so this pure function stays total.
    public func resolve(systemPreferences: [String], override: String?) -> ResolvedLanguage {
        if let override,
           let requested = LanguageTag(raw: override),
           let matched = Self.exactMatch(requested, in: supported) {
            return ResolvedLanguage(tag: matched, source: .userOverride)
        }

        for preference in systemPreferences {
            guard let requested = LanguageTag(raw: preference),
                  let matched = match(for: requested) else { continue }
            let source: ResolvedLanguage.Source =
                matched.isExactly(requested) ? .systemExact : .systemDegraded
            return ResolvedLanguage(tag: matched, source: source)
        }

        return ResolvedLanguage(tag: defaultTag, source: .appDefault)
    }

    /// Every candidate `resolve` would try, in order: the override first (when it parses), then the
    /// system preferences, then the app default — normalized, deduplicated, malformed entries
    /// dropped.
    ///
    /// These are the *inputs*, not the resolutions: they answer "what did we look for?" (a
    /// diagnostics line, a log entry) while `resolve` answers "what did we pick?". The last element
    /// is always the default tag, so the list is never empty.
    public func fallbackChain(systemPreferences: [String], override: String?) -> [String] {
        var chain: [String] = []
        func append(_ raw: String?) {
            guard let raw, let tag = LanguageTag(raw: raw) else { return }
            if !chain.contains(tag.raw) { chain.append(tag.raw) }
        }
        append(override)
        for preference in systemPreferences { append(preference) }
        append(defaultTag.raw)
        return chain
    }

    // MARK: - Matching

    /// The supported tag that answers `tag`, preferring an exact hit over a degraded one.
    private func match(for tag: LanguageTag) -> LanguageTag? {
        Self.exactMatch(tag, in: supported) ?? supported.first(where: { $0.matches(tag) })
    }

    private static func exactMatch(_ tag: LanguageTag, in candidates: [LanguageTag]) -> LanguageTag? {
        candidates.first(where: { $0.isExactly(tag) })
    }
}
