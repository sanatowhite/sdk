import Foundation

/// The four date renderings this module is willing to produce.
///
/// An **enum, not a format string**, on purpose: a host-supplied `"YYYY-MM-dd"` is a week-year
/// (`YYYY` = week-based year, `yyyy` = calendar year) and produces "2027-01-01" for a date in
/// January 2026 — the classic New-Year-week bug, shipped silently, one line at a time. There is no
/// way to express that mistake here.
public enum DatePattern: String, CaseIterable, Sendable {
    /// Numeric date only, in the locale's own field order (`1/31/2026`, `31.1.2026`, `2026/1/31`).
    case shortDate
    /// Date with spelled-out month (`January 31, 2026`, `31. Januar 2026`, `2026年1月31日`).
    case longDate
    /// Numeric date plus time of day.
    case shortDateTime
    /// Time of day only.
    case timeOnly

    /// The CLDR skeleton each pattern resolves through.
    ///
    /// Skeletons are used instead of literal patterns so the field order and separators come from
    /// CLDR for the requested locale — writing `"d MMMM yyyy"` and calling it "long date" is how
    /// en-US users end up reading "31 January 2026". `y` (never `Y`) keeps these in calendar years.
    var skeleton: String {
        switch self {
        case .shortDate: return "yMd"
        case .longDate: return "yMMMMd"
        case .shortDateTime: return "yMdjm"
        case .timeOnly: return "jm"
        }
    }
}

/// Locale-correct number and date rendering that is a **pure function of its arguments**.
///
/// ## The invariant everything here exists for
///
/// `f(value, tag, pattern, timeZone)` must return the same string on every device, in every process,
/// no matter what `Locale.current`, `Calendar.current` or the C locale say. That is why every
/// formatter is constructed from scratch with an explicit `Locale(identifier: tag.raw)` and an
/// explicit **Gregorian** calendar — and why nothing in this file ever touches `.current` for those.
///
/// Consequences a caller should know:
///
/// - A user whose device calendar is Buddhist or Japanese-imperial still gets a Gregorian rendering:
///   epoch milliseconds are absolute, so the same instant must render the same date everywhere.
///   Localizing the calendar is a *display* choice the host can make by passing its own formatter;
///   it must never change which day a stored timestamp belongs to.
/// - The **time zone** is the one input that legitimately comes from the device, and it is the only
///   ambient value this file reads — through `formatDate`'s default argument, once, per call.
///   `formatDate` defaults to `TimeZone.current` because a user-facing date means the user's own
///   clock: rendering "the recording you made at 23:30" in UTC shows the wrong *day* for most of the
///   planet. Anywhere the output is **compared or stored** (tests, file names, log keys, snapshots),
///   pass `timeZone:` explicitly — `LocaleFormatter.utc` is the usual choice — and the function is
///   then a pure function of its four arguments.
/// - For machine-facing output (wire values, file names, log keys) pass `en-US` **and** an explicit
///   zone: with an explicit locale and a Gregorian calendar these four styles produce
///   `en_US_POSIX`-equivalent output, whereas `Locale.current` would happily produce `٢٥٪` or
///   `1.234,5`, and `TimeZone.current` would shift the day.
public enum LocaleFormatter {
    /// UTC — the explicit zone to pass when the output must be reproducible (tests, stored or
    /// compared strings). **Not** the default: see the type's doc comment.
    public static let utc = TimeZone(secondsFromGMT: 0)!

    /// Groups and decimal-separates per `tag`. Exact for up to 20 fraction digits (ICU's default cap
    /// of 3 would silently round).
    ///
    /// `en-US` → `1,234.5`, `de-DE` → `1.234,5`.
    public static func formatDecimal(_ value: Decimal, tag: LanguageTag) -> String {
        makeNumberFormatter(tag: tag, style: .decimal)
            .string(from: NSDecimalNumber(decimal: value)) ?? "\(value)"
    }

    /// Renders a **fraction** as a percentage: `0.25` → `25%`. The multiplication by 100 is
    /// `NumberFormatter`'s percent style, not this module's arithmetic.
    ///
    /// Sign position and spacing come from the locale (`25%`, `25 %`, `٢٥٪`).
    public static func formatPercent(_ fraction: Double, tag: LanguageTag) -> String {
        makeNumberFormatter(tag: tag, style: .percent)
            .string(from: NSNumber(value: fraction)) ?? "\(fraction)"
    }

    /// Renders epoch milliseconds through a fixed pattern table, in a Gregorian calendar.
    ///
    /// - Parameter timeZone: `TimeZone.current` by default — a user-facing date means the user's own
    ///   clock. Pass an explicit zone (usually `LocaleFormatter.utc`) whenever the result is
    ///   compared, snapshotted or stored; only then is the output a pure function of the arguments.
    ///   A 23:30 instant is "yesterday" in UTC and "today" at UTC+9, so this parameter is what
    ///   decides which day the user sees.
    public static func formatDate(
        epochMillis: Int64,
        tag: LanguageTag,
        pattern: DatePattern,
        timeZone: TimeZone = .current
    ) -> String {
        let date = Date(timeIntervalSince1970: Double(epochMillis) / 1000)
        return makeDateFormatter(tag: tag, pattern: pattern, timeZone: timeZone).string(from: date)
    }

    /// The concrete ICU pattern a `DatePattern` resolves to for `tag`, after the week-year guard.
    ///
    /// Public so a host (or a test) can *assert* properties of the rendering instead of guessing at
    /// it: `dateFormatPattern(.shortDate, tag: enUS)` is `"M/d/y"`. It never contains an unquoted
    /// `Y`.
    public static func dateFormatPattern(_ pattern: DatePattern, tag: LanguageTag) -> String {
        makeDateFormatter(tag: tag, pattern: pattern, timeZone: utc).dateFormat
    }

    // MARK: - Formatter construction

    private static func makeNumberFormatter(
        tag: LanguageTag,
        style: NumberFormatter.Style
    ) -> NumberFormatter {
        let formatter = NumberFormatter()
        // Explicit locale: the only source of separators, digit shapes and grouping rules.
        formatter.locale = Locale(identifier: tag.raw)
        formatter.numberStyle = style
        // ICU rounds to 3 fraction digits by default; that silently changes stored values.
        formatter.maximumFractionDigits = 20
        return formatter
    }

    private static func makeDateFormatter(
        tag: LanguageTag,
        pattern: DatePattern,
        timeZone: TimeZone
    ) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: tag.raw)

        // Pinned, never `Calendar.current`: a Buddhist-calendar device must not render a different
        // year for the same instant.
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: tag.raw)
        calendar.timeZone = timeZone
        formatter.calendar = calendar
        formatter.timeZone = timeZone

        formatter.setLocalizedDateFormatFromTemplate(pattern.skeleton)

        // Second lock on the week-year bug: ICU is *usually* well-behaved here, but "usually" is not
        // an invariant, and CLDR data differs per OS version. Rewrite any unquoted `Y` (week-based
        // year) to `y` (calendar year) so the guarantee holds by construction, whatever ICU ships.
        formatter.dateFormat = replacingWeekYearUnits(in: formatter.dateFormat)
        return formatter
    }

    /// `Y` → `y` outside quoted literals. A pattern's quoted section is text, not field units.
    private static func replacingWeekYearUnits(in pattern: String) -> String {
        var result = ""
        var insideQuote = false
        var index = pattern.startIndex

        while index < pattern.endIndex {
            let character = pattern[index]
            let next = pattern.index(after: index)

            if character == "'" {
                if next < pattern.endIndex, pattern[next] == "'" {
                    result += "''" // escaped literal quote: stays quoted-state-neutral
                    index = pattern.index(after: next)
                    continue
                }
                insideQuote.toggle()
                result.append(character)
                index = next
                continue
            }

            result.append(character == "Y" && !insideQuote ? "y" : character)
            index = next
        }
        return result
    }
}
