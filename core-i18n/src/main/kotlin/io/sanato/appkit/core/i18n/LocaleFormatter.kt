package io.sanato.appkit.core.i18n

import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import java.util.Locale

/**
 * The shapes this module will format a timestamp into.
 *
 * An enum instead of a `SimpleDateFormat` pattern string on purpose: a pattern is a
 * footgun handed to every caller, and the classic one is `YYYY` (week-based year)
 * instead of `yyyy` (calendar year), which is invisible until a date lands in the
 * week that straddles New Year — 2021-01-01 formats as "2020" under `YYYY`. There is
 * no way to express that mistake here, and `LocaleFormatterTest` pins the calendar
 * year for exactly that date.
 */
enum class DatePattern {
    /** `1/1/21`, `01.01.21` — the platform's SHORT date style. */
    ShortDate,

    /** `January 1, 2021`, `1. Januar 2021` — the platform's LONG date style. */
    LongDate,

    /** SHORT date + SHORT time, e.g. `1/1/21, 12:00 AM`. */
    ShortDateTime,

    /** SHORT time only, e.g. `12:00 AM`, `00:00`. */
    TimeOnly,
}

/**
 * Number and date formatting that always uses the locale a [LanguageTag] names —
 * never `Locale.getDefault()`.
 *
 * That is the entire reason this exists. `String.format("%.1f", x)`,
 * `NumberFormat.getNumberInstance()` (no argument) and `SimpleDateFormat("...")` (no
 * argument) all silently read the process default, which on Android is *not* the app's
 * chosen language: an app pinned to `de-DE` while the device is set to `en-US` prints
 * `1.5` where its own strings promise `1,5`. Pass the tag, get that tag's conventions.
 *
 * Nothing here caches: `NumberFormat`/`DateFormat` instances are mutable and not
 * thread-safe, and formatting is not a hot path worth a `ThreadLocal`. Instances are
 * created per call.
 */
object LocaleFormatter {
    /**
     * The decimal form of [value] in [tag]'s conventions, grouping included:
     * `1234.5` → `1,234.5` (en-US) / `1.234,5` (de-DE) / `1 234,5` (fr-FR).
     *
     * At most three fraction digits — the JDK's own default for a number instance, kept
     * rather than raised so the output of this module is exactly what a plain
     * `NumberFormat` in that locale would print.
     */
    fun formatDecimal(
        value: Double,
        tag: LanguageTag,
    ): String = NumberFormat.getNumberInstance(tag.toLocale()).format(value)

    /**
     * The percent form of [value] in [tag]'s conventions. [value] is a *fraction*:
     * `0.25` → `25%` (en-US) / `25 %` (de-DE), matching `NumberFormat`'s own contract
     * and the value a progress bar or a ratio is already in.
     *
     * Zero fraction digits (again the JDK default), so `0.256` prints as `26%`.
     */
    fun formatPercent(
        value: Double,
        tag: LanguageTag,
    ): String = NumberFormat.getPercentInstance(tag.toLocale()).format(value)

    /**
     * [epochMillis] rendered in [tag]'s conventions and [pattern]'s style.
     *
     * The *time zone* is deliberately the process default: the tag names a language and
     * a region, but a `pt-BR` user travelling in Japan wants Tokyo time, and guessing a
     * zone from the region (or pinning UTC) would both be wrong. The locale, by
     * contrast, is always [tag].
     */
    fun formatDate(
        epochMillis: Long,
        tag: LanguageTag,
        pattern: DatePattern,
    ): String {
        val locale = tag.toLocale()
        val format =
            when (pattern) {
                DatePattern.ShortDate -> {
                    DateFormat.getDateInstance(DateFormat.SHORT, locale)
                }

                DatePattern.LongDate -> {
                    DateFormat.getDateInstance(DateFormat.LONG, locale)
                }

                DatePattern.ShortDateTime -> {
                    DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT, locale)
                }

                DatePattern.TimeOnly -> {
                    DateFormat.getTimeInstance(DateFormat.SHORT, locale)
                }
            }
        return format.format(Date(epochMillis))
    }
}

/**
 * [LanguageTag] → [Locale]. `Locale.Builder` rather than `Locale.forLanguageTag` because
 * the three fields are already parsed and validated here: the builder takes them
 * without re-parsing a string, so nothing can be re-interpreted on the way in.
 */
internal fun LanguageTag.toLocale(): Locale =
    Locale
        .Builder()
        .setLanguage(language)
        .apply {
            script?.let { setScript(it) }
            region?.let { setRegion(it) }
        }.build()
