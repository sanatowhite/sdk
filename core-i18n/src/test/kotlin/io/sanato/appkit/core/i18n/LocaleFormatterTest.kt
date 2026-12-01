package io.sanato.appkit.core.i18n

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.text.NumberFormat
import java.util.Locale
import java.util.TimeZone

/**
 * Guards the one regression this module exists to prevent: formatting that follows the
 * *process* locale instead of the app's chosen language.
 */
class LocaleFormatterTest {
    private val originalDefaultLocale: Locale = Locale.getDefault()
    private val originalDefaultTimeZone: TimeZone = TimeZone.getDefault()

    @After
    fun restoreProcessDefaults() {
        Locale.setDefault(originalDefaultLocale)
        TimeZone.setDefault(originalDefaultTimeZone)
    }

    @Test
    fun theSameNumberUsesEachLanguageSeparator() {
        assertEquals("1,234.5", LocaleFormatter.formatDecimal(1234.5, tag("en-US")))
        assertEquals("1.234,5", LocaleFormatter.formatDecimal(1234.5, tag("de-DE")))
        assertNotEquals(
            LocaleFormatter.formatDecimal(1234.5, tag("en-US")),
            LocaleFormatter.formatDecimal(1234.5, tag("de-DE")),
        )
        // A language without a region still gets that language's conventions.
        assertEquals("1.234,5", LocaleFormatter.formatDecimal(1234.5, tag("de")))
    }

    @Test
    fun percentKeepsTheNumberBeforeTheSignInEveryLanguage() {
        val en = LocaleFormatter.formatPercent(0.25, tag("en-US"))
        val de = LocaleFormatter.formatPercent(0.25, tag("de-DE"))

        assertEquals("25%", en)
        assertTrue("de percent must still end with the sign: $de", de.endsWith("%"))
        assertTrue("the number must come first: $de", de.indexOf("25") < de.indexOf('%'))
        assertNotEquals(en, de)
    }

    @Test
    fun everyDatePatternProducesSomething() {
        val epoch = 1_609_459_200_000L // 2021-01-01T00:00:00Z
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))

        for (pattern in DatePattern.values()) {
            val formatted = LocaleFormatter.formatDate(epoch, tag("en-US"), pattern)
            assertTrue("$pattern produced an empty string", formatted.isNotBlank())
        }

        val shortDate = LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.ShortDate)
        val timeOnly = LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.TimeOnly)
        val both = LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.ShortDateTime)
        assertTrue("$both must contain $shortDate", both.contains(shortDate))
        assertTrue("$both must contain $timeOnly", both.contains(timeOnly))
        assertFalse("TimeOnly must not carry a date: $timeOnly", timeOnly.contains("/"))
    }

    @Test
    fun aDatePatternNeverProducesAWeekYear() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        // 2021-01-01 falls in ISO week-year 2020: a "YYYY" pattern would print 2020 here.
        val epoch = 1_609_459_200_000L

        assertEquals("January 1, 2021", LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.LongDate))

        val de = LocaleFormatter.formatDate(epoch, tag("de-DE"), DatePattern.LongDate)
        assertTrue("de long date must carry the calendar year: $de", de.contains("2021"))
        assertFalse("de long date must not carry the week-year: $de", de.contains("2020"))
    }

    @Test
    fun datesFollowTheAppLanguageNotTheProcessLocale() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val epoch = 1_609_459_200_000L
        val en = LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.LongDate)
        val de = LocaleFormatter.formatDate(epoch, tag("de-DE"), DatePattern.LongDate)
        assertEquals("January 1, 2021", en)
        assertEquals("1. Januar 2021", de)
        assertNotEquals(en, de)
    }

    @Test
    fun outputIgnoresLocaleSetDefault() {
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
        val epoch = 1_609_459_200_000L

        fun snapshot(): List<String> =
            listOf(
                LocaleFormatter.formatDecimal(1234.5, tag("en-US")),
                LocaleFormatter.formatDecimal(1234.5, tag("de-DE")),
                LocaleFormatter.formatPercent(0.25, tag("en-US")),
                LocaleFormatter.formatPercent(0.25, tag("de-DE")),
                LocaleFormatter.formatDate(epoch, tag("en-US"), DatePattern.LongDate),
                LocaleFormatter.formatDate(epoch, tag("de-DE"), DatePattern.ShortDate),
                LocaleFormatter.formatDate(epoch, tag("ar-EG"), DatePattern.LongDate),
            )

        val before = snapshot()

        // Arabic-Egypt is exotic on purpose: default digits become Arabic-Indic, so any
        // code path that reads the process locale fails loudly instead of subtly.
        Locale.setDefault(Locale.forLanguageTag("ar-EG"))
        val processLocaleOutput = NumberFormat.getNumberInstance(Locale.getDefault()).format(1234.5)
        assertNotEquals(
            "control: the process locale must really be exotic now",
            "1,234.5",
            processLocaleOutput,
        )

        assertEquals(before, snapshot())
        assertEquals("1,234.5", LocaleFormatter.formatDecimal(1234.5, tag("en-US")))
    }
}
