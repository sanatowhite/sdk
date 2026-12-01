package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult

/**
 * The resolution input: what the OS says it wants, and what the user asked for.
 *
 * The third input — the app's own supported tags and its default — lives on
 * [LanguageResolver] instead, because it is a build-time fact of the app, not
 * something that varies per resolution. Keeping it there is also what makes
 * "never return an unsupported tag" checkable: the resolver owns the only list that
 * can legally come out of [LanguageResolver.resolve].
 */
data class LanguageCandidate(
    /** Ordered exactly as the OS reports them (API 33 `LocaleManager` / `LocaleList`). */
    val systemPreferences: List<String> = emptyList(),
    /** The user's pick, or `null` for "follow the system". */
    val override: String? = null,
)

/**
 * The outcome of [LanguageResolver.resolve] — the tag *and* why it won.
 *
 * [source] is not decoration: a debug screen renders it next to the language picker so
 * "跟随系统 is on, the app is showing English because the OS prefers it" is
 * distinguishable from "the user picked English". Without it those two are the same
 * string on screen and nobody can tell a stale override from a system fallback.
 */
data class ResolvedLanguage(
    val tag: LanguageTag,
    val source: Source,
) {
    /** Which layer produced [ResolvedLanguage.tag]. Exactly one of these is always true. */
    enum class Source {
        /** The user's override, matched one of the supported tags exactly. */
        UserOverride,

        /** A system preference matched a supported tag exactly. */
        SystemExact,

        /** No exact match; a system preference matched a supported tag on language (+ script), region ignored. */
        SystemDegraded,

        /** Nothing matched. The app's default tag — the floor every path ends at. */
        AppDefault,
    }
}

/**
 * Turns "what the OS prefers + what the user picked" into exactly one supported tag.
 *
 * Pure: no context, no storage, no coroutines. The order it applies is the order
 * [fallbackChain] reports:
 *
 * 1. the override, when it is *exactly* one of [supportedTags] → [ResolvedLanguage.Source.UserOverride];
 * 2. the system preferences in order, first exact match → [ResolvedLanguage.Source.SystemExact];
 * 3. the system preferences again, first language-compatible supported tag →
 *    [ResolvedLanguage.Source.SystemDegraded];
 * 4. [defaultTag] → [ResolvedLanguage.Source.AppDefault].
 *
 * Step 2 runs over the whole list before step 3 starts, so a later-but-exact preference
 * beats an earlier-but-only-degradable one: "the OS's second choice, verbatim" is a
 * better answer than "an approximate match to its first choice".
 *
 * **The override is not degraded.** An override that no supported tag matches exactly is
 * ignored, not approximated — otherwise a stale override from an older release would
 * silently keep winning over the user's actual system setting, and there is no
 * [ResolvedLanguage.Source] value that could honestly describe that. Degradation is a
 * property of the *system* list, which is why its source is called `SystemDegraded`.
 */
class LanguageResolver(
    supported: List<String>,
    defaultTag: String,
) {
    private val supportedTagObjects: List<LanguageTag> =
        supported.mapNotNull { parseOrNull(it) }.distinct().also { tags ->
            require(tags.isNotEmpty()) {
                "LanguageResolver needs at least one supported language tag; got $supported"
            }
        }

    /** [supported] canonicalized, order-preserving, de-duplicated; unparseable entries are dropped. */
    val supportedTags: List<String> = supportedTagObjects.map { it.toString() }

    /**
     * The tag the last resolution step returns. Forced into [supportedTags] at construction:
     * a `defaultTag` the app does not ship degrades to the first supported tag, because
     * "never return an unsupported tag" outranks "return exactly what the caller wrote".
     */
    val defaultTag: LanguageTag =
        parseOrNull(defaultTag)?.takeIf { candidate -> supportedTagObjects.contains(candidate) }
            ?: supportedTagObjects.first()

    /** [resolve] over the two-argument shape, for callers that already hold a [LanguageCandidate]. */
    fun resolve(candidate: LanguageCandidate): ResolvedLanguage =
        resolve(candidate.systemPreferences, candidate.override)

    /**
     * Never returns an unsupported tag: every branch below only ever yields a member of
     * [supportedTags], and the last branch yields [defaultTag], which the constructor
     * forced into that set.
     */
    fun resolve(
        systemPreferences: List<String>,
        override: String?,
    ): ResolvedLanguage {
        val overrideTag = override?.let(::parseOrNull)
        if (overrideTag != null && supportedTagObjects.contains(overrideTag)) {
            return ResolvedLanguage(overrideTag, ResolvedLanguage.Source.UserOverride)
        }

        val preferences = systemPreferences.mapNotNull(::parseOrNull)

        preferences.firstOrNull { supportedTagObjects.contains(it) }?.let {
            return ResolvedLanguage(it, ResolvedLanguage.Source.SystemExact)
        }

        for (preference in preferences) {
            supportedTagObjects.firstOrNull { it.isScriptCompatibleWith(preference) }?.let {
                return ResolvedLanguage(it, ResolvedLanguage.Source.SystemDegraded)
            }
        }

        return ResolvedLanguage(defaultTag, ResolvedLanguage.Source.AppDefault)
    }

    /**
     * The candidate tags that will be tried, in order: the override, then each system
     * preference, then [defaultTag] — canonicalized, unparseable entries dropped, and
     * duplicates collapsed to their first occurrence (the later ones are never reached).
     *
     * This is the line a debug screen prints. It is deliberately the *requested* tags,
     * not every supported tag the degradation step probed: [resolve] already reports
     * whether the winner was exact or degraded, and enumerating a 30-language app's
     * whole catalogue would bury the two facts that matter.
     */
    fun fallbackChain(
        systemPreferences: List<String>,
        override: String?,
    ): List<String> = fallbackChain(LanguageCandidate(systemPreferences, override))

    fun fallbackChain(candidate: LanguageCandidate): List<String> =
        buildList {
            candidate.override?.let { add(it) }
            addAll(candidate.systemPreferences)
            add(defaultTag.toString())
        }.mapNotNull { parseOrNull(it)?.toString() }
            .distinct()

    /** Whether [tag] is one of [supportedTags] exactly — the check a language picker must apply. */
    fun isSupported(tag: LanguageTag): Boolean = supportedTagObjects.contains(tag)
}

/** Parses without throwing; `null` covers both "invalid" and "the host passed garbage". */
private fun parseOrNull(raw: String): LanguageTag? =
    when (val result = LanguageTag.parse(raw)) {
        is AppResult.Success -> result.data
        is AppResult.Failure -> null
    }
