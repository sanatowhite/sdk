package io.sanato.appkit.core.i18n

/**
 * Right-to-left detection by explicit table, never by heuristic.
 *
 * `Character.getDirectionality` (and ICU's `ULocale` equivalent) answers a different
 * question — "is the first strong character of this string RTL" — and applying it to a
 * language tag gives nonsense: `ku` comes back LTR for Kurmanji users who write Latin
 * and for Sorani users who write Arabic. Mirroring layouts on a guess is a bug users see
 * immediately, so the two sets below are the whole answer, and both are closed:
 *
 * - an explicit RTL script decides alone, in both directions (`az-Arab` is RTL,
 *   `ar-Latn` is *not*), because the tag says which script this user actually reads;
 * - otherwise the language's default script decides — the set below are the languages
 *   whose modern default script is RTL.
 *
 * Adding a language means adding it here *and* to `RightToLeftTest`; there is no data
 * file to regenerate.
 */
object RightToLeft {
    /** Scripts written right to left in their entirety. */
    private val RTL_SCRIPTS: Set<String> =
        setOf(
            "Arab", // Arabic
            "Hebr", // Hebrew
            "Thaa", // Thaana (Dhivehi)
            "Nkoo", // N'Ko
            "Adlm", // Adlam (Fulani)
        )

    /** Languages whose default (and for the purposes of a UI, only shipped) script is RTL. */
    private val RTL_LANGUAGES: Set<String> =
        setOf(
            "ar", // Arabic
            "arc", // Aramaic
            "ckb", // Central Kurdish (Sorani) — `ku` alone is deliberately absent, see the KDoc
            "dv", // Dhivehi
            "fa", // Persian
            "he", // Hebrew
            "iw", // Hebrew, pre-1989 ISO code that old stored preferences still carry
            "ji", // Yiddish, same legacy aliasing
            "nko", // N'Ko
            "ps", // Pashto
            "sd", // Sindhi
            "ug", // Uyghur
            "ur", // Urdu
            "yi", // Yiddish
        )

    /**
     * Whether a UI in [tag] must be mirrored.
     *
     * Case never matters here: [LanguageTag] already canonicalized both fields, so this is
     * a plain set lookup on the normalized values.
     */
    fun isRightToLeft(tag: LanguageTag): Boolean {
        tag.script?.let { return it in RTL_SCRIPTS }
        return tag.language in RTL_LANGUAGES
    }
}
