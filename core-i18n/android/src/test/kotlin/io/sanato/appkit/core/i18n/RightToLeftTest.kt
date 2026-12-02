package io.sanato.appkit.core.i18n

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Guards the two closed tables in [RightToLeft] and the precedence between them. There is
 * no heuristic to test: adding a language to either set without adding it here is the only
 * way this test can be wrong, which is the point.
 */
class RightToLeftTest {
    @Test
    fun rtlLanguagesWithoutAnExplicitScript() {
        val rtl = listOf("ar", "he", "fa", "ur", "ar-EG", "ps", "sd", "ug", "yi", "dv", "ckb", "iw", "ji")
        for (raw in rtl) {
            assertTrue("$raw must be RTL", RightToLeft.isRightToLeft(tag(raw)))
        }
    }

    @Test
    fun ltrLanguages() {
        val ltr = listOf("en", "en-US", "de-DE", "pt-BR", "zh-Hans-CN", "ja", "ru", "tr", "az-Latn", "ku")
        for (raw in ltr) {
            assertFalse("$raw must not be RTL", RightToLeft.isRightToLeft(tag(raw)))
        }
    }

    @Test
    fun explicitScriptDecidesInBothDirections() {
        // Script present and RTL, language not in the table at all.
        assertTrue(RightToLeft.isRightToLeft(tag("az-Arab")))
        assertTrue(RightToLeft.isRightToLeft(tag("pa-Arab")))
        assertFalse(RightToLeft.isRightToLeft(tag("ks-Deva"))) // Devanagari is LTR

        // Script present and LTR, language that would otherwise be RTL: the script wins.
        assertFalse(RightToLeft.isRightToLeft(tag("ar-Latn")))
        assertFalse(RightToLeft.isRightToLeft(tag("ur-Latn")))
        assertFalse(RightToLeft.isRightToLeft(tag("az-Latn")))
    }

    @Test
    fun everyRtlScriptIsCovered() {
        val scripts = listOf("Arab", "Hebr", "Thaa", "Nkoo", "Adlm")
        for (script in scripts) {
            // `en` would otherwise be LTR, so only the script can be making this true.
            assertTrue("en-$script must be RTL", RightToLeft.isRightToLeft(tag("en-$script")))
        }
    }

    @Test
    fun theCheckIsCaseInsensitiveBecauseTheTagIsAlreadyCanonicalized() {
        assertEquals(RightToLeft.isRightToLeft(tag("ar-EG")), RightToLeft.isRightToLeft(tag("AR-eg")))
        assertEquals(RightToLeft.isRightToLeft(tag("az-Arab")), RightToLeft.isRightToLeft(tag("AZ-arab")))
    }
}
