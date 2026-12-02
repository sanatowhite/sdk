package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult

/**
 * A parsed, normalized BCP-47 language tag: `language[-Script][-Region]`.
 *
 * Deliberately *not* `java.util.Locale`: a `Locale` is mutable-ish, compares by every
 * field including extensions, and `Locale.forLanguageTag` happily accepts `en-US-u-ca-`
 * style input this module has no opinion about. This type accepts exactly one shape —
 * see [parse] — and is the only thing the resolver, the RTL check and the formatter
 * take, so "which locale are we rendering in" has one representation in the app.
 *
 * Equality is case-insensitive on the *canonical* form, not on [raw]: `pt-br` and
 * `pt-BR` are the same language and must hash the same, otherwise matching a stored
 * preference against the supported list becomes case-sensitive by accident.
 */
class LanguageTag private constructor(
    /**
     * The string this tag was parsed from, trimmed but otherwise untouched — kept for
     * diagnostics ("the OS actually reported `zh-hans-cn`") and never used for
     * matching. [toString] is the canonical form; use that for anything persistent.
     */
    val raw: String,
    /** Lowercase primary language subtag, 2–8 ASCII letters (`en`, `pt`, `fil`). */
    val language: String,
    /** Titlecase script subtag (`Hans`, `Latn`), or `null` when the tag omits it. */
    val script: String?,
    /** Uppercase alpha-2 or numeric-3 region (`US`, `BR`, `419`), or `null`. */
    val region: String?,
) {
    private val canonical: String =
        buildString(MAX_LENGTH) {
            append(language)
            script?.let { append('-').append(it) }
            region?.let { append('-').append(it) }
        }

    /**
     * Whether this tag and [other] name the same language for resource-matching
     * purposes: same language, then the script only if *both* carry one, then the
     * region only if *both* carry one.
     *
     * So `pt` matches `pt-BR` (one side is silent about the region), `zh-Hans` does
     * not match `zh-Hant` (both sides have an opinion and they disagree), and
     * `sr-Latn-RS` matches `sr-Latn`.
     */
    fun matches(other: LanguageTag): Boolean = isScriptCompatibleWith(other) && isRegionCompatibleWith(other)

    /**
     * Language + script agreement, region ignored — the rule the resolver's
     * degradation step uses. `zh-Hant-TW` never degrades to `zh-Hans-CN` even though
     * the language subtags are identical: handing a Traditional reader Simplified
     * resources is worse than falling back to the app default.
     */
    internal fun isScriptCompatibleWith(other: LanguageTag): Boolean =
        language == other.language && (script == null || other.script == null || script == other.script)

    private fun isRegionCompatibleWith(other: LanguageTag): Boolean =
        region == null || other.region == null || region == other.region

    /** The normalized tag with canonical casing, e.g. `zh-Hans-CN`, `sr-Latn`, `pt-BR`, `en`. */
    override fun toString(): String = canonical

    override fun equals(other: Any?): Boolean = other is LanguageTag && other.canonical == canonical

    override fun hashCode(): Int = canonical.hashCode()

    companion object {
        /**
         * Longest tag this module accepts. BCP-47's own ceiling is 255, but everything
         * a shipping app needs is short; a longer string is truncation damage from a
         * store, not a language, and should be rejected instead of reaching `Locale`.
         */
        const val MAX_LENGTH: Int = 35

        /**
         * Parses `language[-Script][-Region]`.
         *
         * Rejected, with [LanguageError.InvalidTag]: an empty or blank string, anything
         * longer than [MAX_LENGTH], any non-ASCII-alphanumeric subtag (`en_US`, `en US`),
         * empty subtags (`en--US`, `-en`, `en-`), a language subtag that is not 2–8
         * letters (`123`), a fourth-position subtag that is neither a 4-letter script
         * nor a region (`en-US-POSIX-x`, `zh-Hans-Latn-CN`), and variants/extensions/
         * private use in general (`en-a-bbb`), because this module has no data for them.
         *
         * Accepted and normalized: `en` → `en`, `EN-us` → `en-US`, `SR-latn-rs` →
         * `sr-Latn-RS`, `pt-br` → `pt-BR`, `zh-hans-cn` → `zh-Hans-CN`, `es-419` → `es-419`.
         */
        fun parse(raw: String): AppResult<LanguageTag> {
            val trimmed = raw.trim()
            if (trimmed.isEmpty() || trimmed.length > MAX_LENGTH) return invalid(raw)

            val subtags = trimmed.split(SEPARATOR)
            // split() keeps empty pieces, so this also covers a leading/trailing separator.
            if (subtags.any { it.isEmpty() || !it.isAsciiAlphanumeric() }) return invalid(raw)

            val language = subtags[0]
            if (language.length !in 2..8 || !language.isAsciiAlpha()) return invalid(raw)

            var index = 1
            var script: String? = null
            var region: String? = null

            val scriptSubtag = subtags.getOrNull(index)
            if (scriptSubtag != null && scriptSubtag.length == 4 && scriptSubtag.isAsciiAlpha()) {
                script = scriptSubtag.lowercase().replaceFirstChar { it.uppercaseChar() }
                index++
            }

            val regionSubtag = subtags.getOrNull(index)
            if (regionSubtag != null && regionSubtag.isRegionSubtag()) {
                region = regionSubtag.uppercase()
                index++
            }

            // Anything left over is a variant, an extension or private use — or a
            // second script/region, which the ordered grammar just refused to consume.
            if (index != subtags.size) return invalid(raw)

            return AppResult.Success(
                LanguageTag(raw = trimmed, language = language.lowercase(), script = script, region = region),
            )
        }

        private fun invalid(raw: String): AppResult<LanguageTag> = AppResult.Failure(LanguageError.InvalidTag(raw))

        /** `US` (alpha-2) or `419` (numeric-3) — the only two region shapes BCP-47 defines. */
        private fun String.isRegionSubtag(): Boolean =
            (length == 2 && isAsciiAlpha()) || (length == 3 && all { it in '0'..'9' })

        private const val SEPARATOR = '-'
    }
}

/**
 * ASCII-only on purpose: `Character.isLetterOrDigit` accepts `é` and full-width forms,
 * and a locale tag that reaches `Locale.Builder` with those in it either throws or
 * silently canonicalizes into something nobody wrote.
 */
internal fun String.isAsciiAlphanumeric(): Boolean = all { it.isAsciiAlphanumericChar() }

internal fun String.isAsciiAlpha(): Boolean = all { it.isAsciiAlphaChar() }

internal fun Char.isAsciiAlphaChar(): Boolean = this in 'a'..'z' || this in 'A'..'Z'

internal fun Char.isAsciiAlphanumericChar(): Boolean = isAsciiAlphaChar() || this in '0'..'9'
