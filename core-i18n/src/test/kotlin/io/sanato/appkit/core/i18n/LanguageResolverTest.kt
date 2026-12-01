package io.sanato.appkit.core.i18n

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Guards the resolution order and its two invariants: the winner is never an unsupported
 * tag, and [ResolvedLanguage.source] says which step produced it.
 */
class LanguageResolverTest {
    private val resolver =
        LanguageResolver(
            supported = listOf("en", "pt-BR", "zh-Hans", "fr", "sr-Latn"),
            defaultTag = "en",
        )

    @Test
    fun supportedOverrideWinsOverEverySystemPreference() {
        val resolved = resolver.resolve(systemPreferences = listOf("fr", "en"), override = "pt-BR")
        assertEquals("pt-BR", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.UserOverride, resolved.source)
    }

    @Test
    fun unsupportedOverrideFallsBackToTheSystem() {
        val resolved = resolver.resolve(systemPreferences = listOf("fr-CA", "zh-Hans"), override = "ja-JP")
        assertEquals("zh-Hans", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemExact, resolved.source)
    }

    @Test
    fun anOverrideThatOnlyDegradesIsIgnoredRatherThanApproximated() {
        // "pt" is not shipped, only "pt-BR" is. Degrading the *override* would silently
        // resurrect a stale pick, so it must lose to the system preference instead.
        val resolved = resolver.resolve(systemPreferences = listOf("fr"), override = "pt")
        assertEquals("fr", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemExact, resolved.source)
    }

    @Test
    fun firstSupportedSystemPreferenceBeatsALaterMoreSpecificOne() {
        // The whole list is scanned for an exact match before the degradation pass starts:
        // the second entry, verbatim, beats an approximate match to the first.
        val resolved = resolver.resolve(systemPreferences = listOf("ja-JP", "pt-BR", "en-GB"), override = null)
        assertEquals("pt-BR", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemExact, resolved.source)
    }

    @Test
    fun aLaterExactPreferenceBeatsAnEarlierDegradableOne() {
        // "pt-PT" could degrade to "pt-BR", but "pt-BR" itself is present: the exact match
        // from further down the list wins, and the source says so.
        val resolved = resolver.resolve(systemPreferences = listOf("pt-PT", "pt-BR"), override = null)
        assertEquals("pt-BR", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemExact, resolved.source)
    }

    @Test
    fun requestedPtBrWithOnlyPtSupportedDegrades() {
        val onlyPt = LanguageResolver(supported = listOf("pt", "en"), defaultTag = "en")
        val resolved = onlyPt.resolve(systemPreferences = listOf("pt-BR"), override = null)
        assertEquals("pt", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemDegraded, resolved.source)
    }

    @Test
    fun requestedPtWithOnlyPtBrSupportedDegrades() {
        val resolved = resolver.resolve(systemPreferences = listOf("pt-PT"), override = null)
        assertEquals("pt-BR", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemDegraded, resolved.source)
    }

    @Test
    fun degradationRespectsTheScript() {
        // Same language, different script: Simplified resources for a Traditional reader is
        // worse than the app default, so this must not degrade.
        val traditional = resolver.resolve(systemPreferences = listOf("zh-Hant-TW"), override = null)
        assertEquals("en", traditional.tag.toString())
        assertEquals(ResolvedLanguage.Source.AppDefault, traditional.source)

        // Script omitted on the request side, so it stays compatible.
        val plainChinese = resolver.resolve(systemPreferences = listOf("zh-CN"), override = null)
        assertEquals("zh-Hans", plainChinese.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemDegraded, plainChinese.source)
    }

    @Test
    fun nothingMatchingFallsBackToTheAppDefault() {
        val resolved = resolver.resolve(systemPreferences = listOf("ja-JP", "ko-KR"), override = "de")
        assertEquals("en", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.AppDefault, resolved.source)

        val empty = resolver.resolve(systemPreferences = emptyList(), override = null)
        assertEquals("en", empty.tag.toString())
        assertEquals(ResolvedLanguage.Source.AppDefault, empty.source)
    }

    @Test
    fun garbledSystemPreferencesAreSkippedNotFatal() {
        val resolved = resolver.resolve(systemPreferences = listOf("!!", "en--US", "", "fr"), override = "")
        assertEquals("fr", resolved.tag.toString())
        assertEquals(ResolvedLanguage.Source.SystemExact, resolved.source)
    }

    @Test
    fun resolutionNeverReturnsAnUnsupportedTag() {
        val systemPool = listOf("en", "pt", "pt-PT", "pt-BR", "zh", "zh-Hant-TW", "fr-CA", "sr", "de", "!!", "")
        val overridePool = listOf(null, "en", "pt-BR", "pt", "zh-Hans", "sr-Latn", "de", "xx", "")

        // Every 0/1/2-preference OS list against every override: 122 * 9 resolutions.
        val lists = mutableListOf(emptyList<String>())
        systemPool.forEach { lists += listOf(it) }
        systemPool.forEach { first -> systemPool.forEach { second -> lists += listOf(first, second) } }

        for (override in overridePool) {
            for (preferences in lists) {
                val resolved = resolver.resolve(preferences, override)
                assertTrue(
                    "resolved ${resolved.tag} for $preferences / $override is not supported",
                    resolver.supportedTags.contains(resolved.tag.toString()),
                )
                assertTrue(resolver.isSupported(resolved.tag))
            }
        }
    }

    @Test
    fun aDefaultTagTheAppDoesNotShipDegradesToTheFirstSupportedTag() {
        val misconfigured = LanguageResolver(supported = listOf("de", "en"), defaultTag = "ja")
        assertEquals("de", misconfigured.defaultTag.toString())
        assertEquals("de", misconfigured.resolve(emptyList(), null).tag.toString())
    }

    @Test
    fun supportedTagsAreCanonicalizedAndDeduplicated() {
        val messy = LanguageResolver(supported = listOf("pt-br", "PT-BR", "en", "!!"), defaultTag = "en")
        assertEquals(listOf("pt-BR", "en"), messy.supportedTags)
        assertEquals("pt-BR", messy.resolve(listOf("pt-BR"), null).tag.toString())
    }

    @Test
    fun aResolverWithNothingToResolveToIsRejectedAtConstruction() {
        assertThrows(IllegalArgumentException::class.java) {
            LanguageResolver(supported = listOf("!!", ""), defaultTag = "en")
        }
    }

    @Test
    fun fallbackChainIsExactlyTheOrderTriedAndEveryEntryIsALegalTag() {
        val chain = resolver.fallbackChain(systemPreferences = listOf("ja-JP", "pt-BR", "en"), override = "fr")
        assertEquals(listOf("fr", "ja-JP", "pt-BR", "en"), chain)
        for (entry in chain) {
            // Re-parsing every entry proves none of them is a string only this method can read.
            assertEquals(entry, LanguageTag.parse(entry).requireSuccess().toString())
        }

        // The winner for an exact-match resolution is the first *supported* entry of the chain.
        val resolved = resolver.resolve(listOf("ja-JP", "pt-BR", "en"), "fr")
        assertEquals(chain.first { resolver.supportedTags.contains(it) }, resolved.tag.toString())
    }

    @Test
    fun fallbackChainAlwaysEndsWithTheDefaultAndDropsGarbage() {
        val chain = resolver.fallbackChain(systemPreferences = listOf("", "!!", "pt-br", "pt-BR"), override = "  ")
        assertEquals(listOf("pt-BR", "en"), chain)
        assertEquals("en", resolver.fallbackChain(emptyList(), null).single())
    }

    @Test
    fun candidateOverloadMatchesTheTwoArgumentForm() {
        val candidate = LanguageCandidate(systemPreferences = listOf("zh-Hant-TW", "pt-BR"), override = "de")
        assertEquals(resolver.resolve(candidate.systemPreferences, candidate.override), resolver.resolve(candidate))
        assertEquals(
            resolver.fallbackChain(candidate.systemPreferences, candidate.override),
            resolver.fallbackChain(candidate),
        )
    }
}
