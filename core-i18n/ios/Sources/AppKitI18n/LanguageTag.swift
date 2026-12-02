import Foundation

/// A BCP-47 language tag, parsed and **normalized** once.
///
/// This type is the answer to "what did the host/user actually mean by `pt-br`?" — every other
/// type in this module compares normalized tags, never raw strings, so casing and script/region
/// quirks cannot leak into resolution.
///
/// ## Parsing contract (one canonical algorithm — the Android `:core-i18n` side mirrors it exactly)
///
/// 1. Leading/trailing whitespace is trimmed. An empty result is rejected.
/// 2. The tag is split on `-`. `_` is **not** accepted as a separator: it is not BCP-47, and
///    silently accepting it here would make `zh_CN` resolve on one platform and fail on the other.
/// 3. Every subtag must be non-empty ASCII alphanumeric, at most 8 characters (`en--US` and
///    `en-US\n` are rejected, not repaired).
/// 4. The first subtag is the language: 2…8 ASCII letters. Digits-only subtags are rejected.
/// 5. Then an optional script (exactly 4 ASCII letters) and an optional region (2 ASCII letters or
///    3 ASCII digits), in that order.
/// 6. Variants (5…8 alphanumerics, or 4 starting with a digit) are accepted and **dropped**, and
///    everything from the first singleton (`u`, `x`, …) onwards is accepted and dropped. This
///    layer only resolves language/script/region, which is also exactly the view Android's
///    `Locale.getLanguage()/getScript()/getCountry()` exposes.
/// 7. A second script or a second region is **rejected** (`en-Latn-Hans`, `en-US-GB`), never
///    guessed at. This is the step that keeps `matches(_:)` honest: a tag with two scripts has no
///    single answer.
///
/// The whole tag may be at most 35 characters (BCP-47's maximum).
///
/// ## What is deliberately *not* here
///
/// No grandfathered-tag table, no deprecated-subtag mapping (`iw` → `he`), no CLDR data. Those are
/// data questions, not logic questions; a host that needs them maps them before calling this type.
public struct LanguageTag: Hashable, Sendable, CustomStringConvertible {
    /// BCP-47's maximum total length for a well-formed tag.
    private static let maximumLength = 35
    /// The maximum length of a single subtag in BCP-47.
    private static let maximumSubtagLength = 8

    /// The normalized tag (`zh-Hans-CN`, `sr-Latn`, `pt-BR`, `en`). Always the canonical casing.
    public let raw: String

    /// Lowercase primary language subtag (`zh`, `sr`, `pt`, `en`).
    public let language: String

    /// Titlecase script subtag when the tag carried one (`Hans`, `Latn`); `nil` means "the
    /// language's default script", which is the only honest reading of `zh` or `sr`.
    public let script: String?

    /// Uppercase region subtag when the tag carried one (`CN`, `RS`, `BR`, or a UN M.49 area such
    /// as `419`); `nil` means "no region preference".
    public let region: String?

    /// Parses and normalizes a tag. Returns `nil` for anything the contract above rejects —
    /// **this type never repairs a malformed tag into a plausible one.**
    public init?(raw input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maximumLength else { return nil }

        let subtags = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard let firstSubtag = subtags.first else { return nil }
        guard subtags.allSatisfy({
            !$0.isEmpty
                && $0.count <= Self.maximumSubtagLength
                && $0.allSatisfy(Self.isASCIIAlphanumeric)
        }) else { return nil }

        guard firstSubtag.count >= 2,
              firstSubtag.count <= Self.maximumSubtagLength,
              firstSubtag.allSatisfy(Self.isASCIILetter) else { return nil }

        var index = subtags.startIndex + 1
        var script: String?
        var region: String?

        if index < subtags.endIndex, Self.isScriptSubtag(subtags[index]) {
            script = Self.canonicalScript(subtags[index])
            index += 1
        }
        if index < subtags.endIndex, Self.isRegionSubtag(subtags[index]) {
            region = subtags[index].uppercased()
            index += 1
        }

        // Variants are well-formed but carry no meaning for this layer.
        while index < subtags.endIndex, Self.isVariantSubtag(subtags[index]) {
            index += 1
        }

        // Anything left must be the start of an extension or private-use section. If it is not a
        // singleton, the tag carried a second script or a second region — reject rather than pick.
        if index < subtags.endIndex {
            guard subtags[index].count == 1 else { return nil }
        }

        self.language = firstSubtag.lowercased()
        self.script = script
        self.region = region
        var normalized = self.language
        if let script { normalized += "-" + script }
        if let region { normalized += "-" + region }
        self.raw = normalized
    }

    /// The normalized tag — same string as `raw`. Exists so `LanguageTag` reads like any other
    /// `RawRepresentable` value at a call site.
    public var rawValue: String { raw }

    public var description: String { raw }

    /// Whether the two tags are compatible, where a missing script or region means "any".
    ///
    /// - language must match;
    /// - script must match **when both tags have one** (`zh-Hans` ≠ `zh-Hant`);
    /// - region must match **when both tags have one** (`pt-BR` ≠ `pt-PT`).
    ///
    /// So `pt` matches `pt-BR` and `zh-Hans` matches `zh-Hans-CN` — a user asking for "Portuguese"
    /// is answered by a build that ships only `pt-BR`. This is the *only* widening rule in the
    /// module: `zh-Hant-TW` never matches `zh-Hans-CN`, and nothing ever matches across languages.
    public func matches(_ other: LanguageTag) -> Bool {
        guard language == other.language else { return false }
        if let script, let otherScript = other.script, script != otherScript { return false }
        if let region, let otherRegion = other.region, region != otherRegion { return false }
        return true
    }

    /// Exact equality of the normalized form. Prefer this over `raw ==` at call sites: it is the
    /// normalization the type exists to provide, spelled once.
    public func isExactly(_ other: LanguageTag) -> Bool {
        raw == other.raw
    }

    // MARK: - Subtag classification

    private static func isScriptSubtag(_ subtag: Substring) -> Bool {
        subtag.count == 4 && subtag.allSatisfy(isASCIILetter)
    }

    /// A region is 2 ASCII letters (`US`) or 3 ASCII digits (`419`).
    private static func isRegionSubtag(_ subtag: Substring) -> Bool {
        if subtag.count == 2, subtag.allSatisfy(isASCIILetter) { return true }
        return subtag.count == 3 && subtag.allSatisfy(isASCIIDigit)
    }

    /// A variant is 5…8 alphanumerics, or 4 alphanumerics whose first character is a digit
    /// (`1901`, `1996`). A 4-letter subtag is a *script*, never a variant.
    private static func isVariantSubtag(_ subtag: Substring) -> Bool {
        if (5...8).contains(subtag.count), subtag.allSatisfy(isASCIIAlphanumeric) { return true }
        return subtag.count == 4
            && subtag.allSatisfy(isASCIIAlphanumeric)
            && (subtag.first.map(isASCIIDigit) ?? false)
    }

    private static func canonicalScript(_ subtag: Substring) -> String {
        let lowered = subtag.lowercased()
        return lowered.prefix(1).uppercased() + lowered.dropFirst()
    }

    private static func isASCIILetter(_ character: Character) -> Bool {
        guard character.isASCII else { return false }
        return ("a"..."z").contains(character) || ("A"..."Z").contains(character)
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        guard character.isASCII else { return false }
        return ("0"..."9").contains(character)
    }

    private static func isASCIIAlphanumeric(_ character: Character) -> Bool {
        isASCIILetter(character) || isASCIIDigit(character)
    }
}
