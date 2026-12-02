package io.sanato.appkit.core.i18n

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Guards the parsing/normalization contract: one accepted shape, canonical casing out,
 * everything else rejected with [LanguageError.InvalidTag].
 */
class LanguageTagTest {
    @Test
    fun canonicalizesEveryAcceptedShape() {
        // "input to canonical form" — the whole matrix in one table so a regression in
        // any single branch shows up as one clear diff.
        val cases =
            mapOf(
                "en" to "en",
                "en-US" to "en-US",
                "zh-Hans-CN" to "zh-Hans-CN",
                "SR-latn-rs" to "sr-Latn-RS",
                "pt-br" to "pt-BR",
                "ZH-hANS-cn" to "zh-Hans-CN",
                "sr-Latn" to "sr-Latn",
                "es-419" to "es-419",
                "  de-DE  " to "de-DE",
                "fil" to "fil",
            )
        for ((input, expected) in cases) {
            val parsed = LanguageTag.parse(input).requireSuccess()
            assertEquals("toString for \"$input\"", expected, parsed.toString())
        }
    }

    @Test
    fun exposesTheParsedFieldsSeparately() {
        val tag = LanguageTag.parse("zh-Hans-CN").requireSuccess()
        assertEquals("zh-Hans-CN", tag.raw)
        assertEquals("zh", tag.language)
        assertEquals("Hans", tag.script)
        assertEquals("CN", tag.region)

        val bare = LanguageTag.parse("EN").requireSuccess()
        assertEquals("EN", bare.raw)
        assertEquals("en", bare.language)
        assertNull(bare.script)
        assertNull(bare.region)
    }

    @Test
    fun rejectsEveryMalformedTag() {
        val rejected =
            listOf(
                "",
                "   ",
                "en--US",
                "en-",
                "-en",
                "en-US-POSIX-x",
                "zh-Hans-Latn-CN",
                "en-a-bbb",
                "123",
                "en_US",
                "en US",
                "e",
                "e".repeat(36),
                "en-" + "a".repeat(40),
                "é-ES",
                "en-12",
                "en-US-419",
            )
        for (input in rejected) {
            val error = LanguageTag.parse(input).requireFailure()
            assertTrue("\"$input\" must fail with InvalidTag, got $error", error is LanguageError.InvalidTag)
        }
    }

    @Test
    fun equalityIsCaseInsensitiveButKeepsTheOriginalRawForDiagnostics() {
        val lower = LanguageTag.parse("pt-br").requireSuccess()
        val upper = LanguageTag.parse("pt-BR").requireSuccess()
        assertEquals(lower, upper)
        assertEquals(lower.hashCode(), upper.hashCode())
        assertEquals("pt-br", lower.raw)
        assertEquals("pt-BR", upper.raw)
    }

    @Test
    fun matchesIgnoresFieldsOnlyOneSideDeclares() {
        assertTrue(tag("pt").matches(tag("pt-BR")))
        assertTrue(tag("pt-BR").matches(tag("pt")))
        assertTrue(tag("sr-Latn-RS").matches(tag("sr-Latn")))
        assertTrue(tag("zh-Hans-CN").matches(tag("zh-Hans")))
    }

    @Test
    fun matchesFailsWhenBothSidesDisagree() {
        assertFalse(tag("zh-Hans").matches(tag("zh-Hant")))
        assertFalse(tag("en-US").matches(tag("en-GB")))
        assertFalse(tag("sr-Latn").matches(tag("sr-Cyrl")))
        assertFalse(tag("en").matches(tag("de")))
    }
}
