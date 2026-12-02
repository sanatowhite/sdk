package io.sanato.appkit.core.i18n

/**
 * Failure modes of the pure-logic half of this module.
 *
 * Every one of them is a *value* a caller can match on, never an exception thrown
 * across the API: a host that shows a language picker needs to distinguish "this is
 * not a language tag at all" from "this tag is fine but this build does not ship it",
 * because the first is a programming error on the host side and the second is a stale
 * preference left over from a previous release.
 */
sealed class LanguageError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    /** [raw] is not a BCP-47 tag this module accepts — see [LanguageTag.parse]. */
    class InvalidTag(
        val raw: String,
    ) : LanguageError("Not a supported BCP-47 language tag: \"$raw\"")

    /**
     * [raw] parses as a language tag but is not among the resolver's supported tags,
     * so accepting it would put the app in a locale it has no resources for.
     */
    class UnsupportedLanguage(
        val raw: String,
    ) : LanguageError("Language tag is not supported by this app: \"$raw\"")

    /**
     * The host's [LanguageStore] threw on write, so nothing changed: no new override
     * is stored, the platform is not touched and [LanguagePreference.current] keeps
     * its previous value. [tag] is `null` for the "follow the system" write.
     */
    class StoreWriteFailed(
        val tag: String?,
        cause: Throwable,
    ) : LanguageError("Failed to persist the language override \"$tag\"", cause)
}
