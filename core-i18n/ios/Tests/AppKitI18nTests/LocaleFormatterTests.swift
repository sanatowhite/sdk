import AppKitI18n
import Foundation
import XCTest

#if canImport(Darwin)
import Darwin
#endif

/// Formatting: locale-correct **and** a pure function of the arguments.
///
/// 2026-03-05T09:30:00Z, the instant most of these tests render.
private let sampleMillis: Int64 = 1_772_703_000_000
/// 2028-01-01T00:00:00Z — calendar year 2028, **ISO week-year 2027**. The week-year trap.
private let weekYearSeamMillis: Int64 = 1_830_297_600_000
/// 2026-12-31T23:30:00Z — the last half hour of 2026, which belongs to 2027 for any time zone east
/// of UTC.
private let lastHalfHourMillis: Int64 = 1_798_759_800_000

final class LocaleFormatterTests: XCTestCase {
    private let enUS = LanguageTag(raw: "en-US")!
    private let deDE = LanguageTag(raw: "de-DE")!
    private let jaJP = LanguageTag(raw: "ja-JP")!
    private let arEG = LanguageTag(raw: "ar-EG")!

    // MARK: - Numbers

    func testDecimalSeparatorFollowsTheTag() {
        XCTAssertEqual(LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: enUS), "1,234.5")
        XCTAssertEqual(LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: deDE), "1.234,5")
        XCTAssertEqual(LocaleFormatter.formatDecimal(Decimal(string: "-1234.5")!, tag: enUS), "-1,234.5")
    }

    /// ICU rounds to three fraction digits by default. A formatter that silently changes stored
    /// values is a data bug wearing a display costume.
    func testDecimalIsNotRoundedToThreeFractionDigits() {
        XCTAssertEqual(LocaleFormatter.formatDecimal(Decimal(string: "0.0000001")!, tag: enUS), "0.0000001")
        XCTAssertEqual(LocaleFormatter.formatDecimal(Decimal(string: "1234567.891")!, tag: enUS), "1,234,567.891")
    }

    /// `formatPercent` takes a **fraction**, and the sign sits where the locale puts it.
    func testPercentTakesAFractionAndTrailsInLatinLocales() {
        let us = LocaleFormatter.formatPercent(0.25, tag: enUS)
        XCTAssertEqual(us, "25%")
        XCTAssertEqual(LocaleFormatter.formatPercent(0.5, tag: enUS), "50%")

        let de = LocaleFormatter.formatPercent(0.25, tag: deDE)
        XCTAssertNotEqual(de, us, "de-DE must not render like en-US")
        XCTAssertEqual(de, "25\u{00A0}%") // narrow no-break space, then the sign
        XCTAssertEqual(de.last, "%")
    }

    /// Arabic-Indic digits and the Arabic percent sign: proof that the percent sign's *shape*
    /// follows the tag rather than being hardcoded.
    func testPercentUsesTheLocaleDigitsAndSign() {
        let arabic = LocaleFormatter.formatPercent(0.25, tag: arEG)
        XCTAssertNotEqual(arabic, LocaleFormatter.formatPercent(0.25, tag: enUS))
        XCTAssertTrue(arabic.contains("\u{066A}"), "expected the Arabic percent sign, got \(arabic)")
        XCTAssertFalse(arabic.contains("%"), "ASCII percent sign must not appear in ar-EG output")
    }

    // MARK: - Dates

    func testDatePatternsFollowTheLocaleFieldOrder() {
        // Every call here passes an explicit zone: an exact string is only meaningful when the
        // device's own zone cannot move the day (see `testTheTimeZoneDecidesWhichDay...`).
        XCTAssertEqual(
            LocaleFormatter.formatDate(
                epochMillis: weekYearSeamMillis, tag: enUS, pattern: .shortDate, timeZone: LocaleFormatter.utc
            ),
            "1/1/2028"
        )
        XCTAssertEqual(
            LocaleFormatter.formatDate(
                epochMillis: weekYearSeamMillis, tag: deDE, pattern: .shortDate, timeZone: LocaleFormatter.utc
            ),
            "1.1.2028"
        )
        XCTAssertEqual(
            LocaleFormatter.formatDate(
                epochMillis: weekYearSeamMillis, tag: jaJP, pattern: .shortDate, timeZone: LocaleFormatter.utc
            ),
            "2028/1/1"
        )
        XCTAssertEqual(
            LocaleFormatter.formatDate(
                epochMillis: sampleMillis, tag: enUS, pattern: .longDate, timeZone: LocaleFormatter.utc
            ),
            "March 5, 2026"
        )
        XCTAssertEqual(
            LocaleFormatter.formatDate(
                epochMillis: sampleMillis, tag: deDE, pattern: .longDate, timeZone: LocaleFormatter.utc
            ),
            "5. März 2026"
        )
    }

    func testTimeOnlyCarriesNoDate() {
        let utc = LocaleFormatter.utc
        let time = LocaleFormatter.formatDate(
            epochMillis: sampleMillis, tag: enUS, pattern: .timeOnly, timeZone: utc
        )
        XCTAssertFalse(time.contains("2026"))
        XCTAssertFalse(time.contains("/"))
        XCTAssertTrue(time.contains("9:30"), "expected 9:30 in \(time)")
        XCTAssertTrue(
            LocaleFormatter.formatDate(
                epochMillis: sampleMillis, tag: enUS, pattern: .shortDateTime, timeZone: utc
            ).contains(time)
        )
    }

    /// The resolved pattern itself must never use `Y` (week-based year). Asserted over every
    /// pattern × several locales, because ICU's answer is per-locale.
    func testResolvedDateFormatPatternNeverUsesAWeekYear() {
        for raw in ["en-US", "de-DE", "ja-JP", "ar-EG", "he", "zh-Hans-CN", "fr-FR"] {
            let localeTag = tag(raw)
            for pattern in DatePattern.allCases {
                let resolved = LocaleFormatter.dateFormatPattern(pattern, tag: localeTag)
                XCTAssertFalse(
                    resolved.contains("Y"),
                    "\(raw)/\(pattern) resolved to \(resolved), which uses a week-year unit"
                )
                if pattern != .timeOnly {
                    XCTAssertTrue(
                        resolved.contains("y"),
                        "\(raw)/\(pattern) resolved to \(resolved), which has no calendar year"
                    )
                }
            }
        }
    }

    /// The observable half of the same invariant: 2028-01-01 belongs to ISO week-year **2027** (the
    /// test asserts that first, so a broken fixture cannot make this pass), and it must render as
    /// 2028 anyway.
    func testJanuaryFirstRendersTheCalendarYearNotTheWeekYear() throws {
        var iso = Calendar(identifier: .gregorian)
        iso.timeZone = LocaleFormatter.utc
        iso.firstWeekday = 2
        iso.minimumDaysInFirstWeek = 4 // ISO 8601 week rules
        let instant = Date(timeIntervalSince1970: Double(weekYearSeamMillis) / 1000)
        XCTAssertEqual(
            iso.component(.yearForWeekOfYear, from: instant),
            2027,
            "fixture: this instant must sit in the previous week-year, otherwise this test proves nothing"
        )

        for localeTag in [enUS, deDE, jaJP] {
            let rendered = LocaleFormatter.formatDate(
                epochMillis: weekYearSeamMillis,
                tag: localeTag,
                pattern: .shortDate,
                timeZone: LocaleFormatter.utc
            )
            XCTAssertTrue(rendered.contains("2028"), "\(localeTag) rendered \(rendered)")
            XCTAssertFalse(rendered.contains("2027"), "\(localeTag) rendered a week-year: \(rendered)")
        }
    }

    /// The zone decides **which day** an instant belongs to: 2026-12-31T23:30Z is still the 31st in
    /// UTC and already the 1st at +09:00. This is why `timeZone:` exists as a parameter at all, and
    /// why an exact-string assertion must always pass one.
    ///
    /// Driven by an **injected** zone, never by moving `NSTimeZone.default` (that is process-global
    /// and would poison every other suite in the same `swift test` process).
    func testTheTimeZoneDecidesWhichDayAnInstantBelongsTo() {
        let inUTC = LocaleFormatter.formatDate(
            epochMillis: lastHalfHourMillis, tag: enUS, pattern: .shortDate, timeZone: LocaleFormatter.utc
        )
        XCTAssertEqual(inUTC, "12/31/2026")

        let tokyo = LocaleFormatter.formatDate(
            epochMillis: lastHalfHourMillis,
            tag: enUS,
            pattern: .shortDate,
            timeZone: TimeZone(secondsFromGMT: 9 * 3600)!
        )
        XCTAssertEqual(tokyo, "1/1/2027")
        XCTAssertEqual(
            tokyo,
            LocaleFormatter.formatDate(
                epochMillis: lastHalfHourMillis,
                tag: enUS, pattern: .shortDate, timeZone: TimeZone(identifier: "Asia/Tokyo")!
            )
        )
    }

    /// The default is the **user's** zone, not a hardcoded UTC: a user-facing date that renders the
    /// wrong day for two thirds of the planet is the bug this module exists to remove.
    ///
    /// Asserted against `TimeZone.current` itself, so it holds in any zone. Skipped where the process
    /// zone is UTC, because there the two answers are identical and the test would prove nothing.
    func testDefaultTimeZoneIsTheUsersZone() throws {
        let instant = Date(timeIntervalSince1970: Double(lastHalfHourMillis) / 1000)
        try XCTSkipIf(
            TimeZone.current.secondsFromGMT(for: instant) == 0,
            "the process time zone is UTC, so `TimeZone.current` and `LocaleFormatter.utc` are indistinguishable here"
        )

        let byDefault = LocaleFormatter.formatDate(
            epochMillis: lastHalfHourMillis, tag: enUS, pattern: .shortDate
        )
        XCTAssertEqual(
            byDefault,
            LocaleFormatter.formatDate(
                epochMillis: lastHalfHourMillis, tag: enUS, pattern: .shortDate, timeZone: .current
            )
        )
    }

    // MARK: - Independence from ambient process state

    /// Formatting must not read the process locale — the strongest form of the proof being "the app
    /// whose locale is `en-US` renders `de-DE` data as German".
    func testFormattingDoesNotFallBackToTheProcessLocale() throws {
        try XCTSkipIf(
            Locale.current.identifier.hasPrefix("de"),
            "the process locale is already German; this proof needs a different ambient locale"
        )
        XCTAssertEqual(
            LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: deDE),
            "1.234,5"
        )
    }

    /// Same value, same tag, **explicit** zone, hostile process state: the process default time zone
    /// moved 14 hours ahead and the C locale set to `de_DE`. Every output must be byte-identical.
    ///
    /// The explicit `timeZone:` is the whole point of the assertion: with it, the device's own zone
    /// cannot reach the output; without it, the day legitimately follows the user.
    func testWithAnExplicitTimeZoneOutputIgnoresTheAmbientTimeZoneAndCLocale() {
        let environment = HostileAmbientEnvironment()
        defer { environment.restore() }

        let before = snapshotOutputs()

        environment.mutateTimeZoneAndCLocale()

        // Mechanism guard, so this test can never silently degrade into "we formatted twice in the
        // same environment": a freshly built calendar reads the new default time zone.
        XCTAssertEqual(
            Calendar(identifier: .gregorian).timeZone.identifier,
            HostileAmbientEnvironment.timeZoneIdentifier
        )
        XCTAssertEqual(TimeZone(identifier: HostileAmbientEnvironment.timeZoneIdentifier), NSTimeZone.default)

        XCTAssertEqual(snapshotOutputs(), before, "output changed with the ambient environment")
    }

    /// The same, with the **process locale and calendar** moved to Thai/Buddhist — the case a user
    /// with a non-Gregorian region setting actually has. The snapshots use an explicit zone, so the
    /// mutated time zone is not what this test is asserting about.
    ///
    /// Darwin refreshes `Locale.current` in-process only when the time-zone default is touched (the
    /// mutation does both). Where an OS stops exposing that, this test skips — the assertion above
    /// still guards the formatter, and the skip is recorded as a coverage gap in the module doc.
    func testOutputIgnoresLocaleCurrentAndCalendarCurrent() throws {
        let environment = HostileAmbientEnvironment()
        defer { environment.restore() }

        let localeBefore = Locale.current.identifier
        let calendarBefore = Calendar.current.identifier
        let before = snapshotOutputs()

        environment.mutateLocaleDefaults()

        let ambientMoved = Locale.current.identifier != localeBefore
            || Calendar.current.identifier != calendarBefore
        try XCTSkipUnless(
            ambientMoved,
            "this OS did not refresh Locale.current/Calendar.current in-process (was \(localeBefore)/\(calendarBefore))"
        )

        XCTAssertEqual(snapshotOutputs(), before, "output changed with Locale.current/Calendar.current")
    }

    /// Every formatter this module exposes, for several locale tags, in one comparable list — with an
    /// **explicit** time zone.
    ///
    /// That is the honest contract now that the default is the user's zone: "given a fixed zone and a
    /// fixed tag, the process environment cannot influence the output". Leaving the zone implicit here
    /// would make these two tests pass for the wrong reason (one shared ambient zone on both sides).
    private func snapshotOutputs() -> [String] {
        let zone = LocaleFormatter.utc
        var outputs: [String] = []
        for raw in ["en-US", "de-DE", "ja-JP", "ar-EG", "he"] {
            let localeTag = tag(raw)
            outputs.append(LocaleFormatter.formatDecimal(Decimal(string: "1234.5")!, tag: localeTag))
            outputs.append(LocaleFormatter.formatPercent(0.25, tag: localeTag))
            for pattern in DatePattern.allCases {
                outputs.append(
                    LocaleFormatter.formatDate(
                        epochMillis: weekYearSeamMillis, tag: localeTag, pattern: pattern, timeZone: zone
                    )
                )
                outputs.append(
                    LocaleFormatter.formatDate(
                        epochMillis: sampleMillis, tag: localeTag, pattern: pattern, timeZone: zone
                    )
                )
                outputs.append(LocaleFormatter.dateFormatPattern(pattern, tag: localeTag))
            }
        }
        return outputs
    }
}

/// Mutates process-wide formatting inputs and puts them back.
///
/// `Locale.current` / `Calendar.current` on Darwin follow the `AppleLanguages` / `AppleLocale`
/// defaults, and the process-wide cache only refreshes when the time zone default is touched — which
/// is why that mutation writes the defaults **and** the time zone. Restoration runs in the opposite
/// order (defaults first, then the time zone) for the same reason, and is in `defer` because this
/// state is shared with every other suite in the same `swift test` process.
private struct HostileAmbientEnvironment {
    static let timeZoneIdentifier = "Pacific/Kiritimati"

    private let previousTimeZone = NSTimeZone.default
    private let defaults = UserDefaults.standard
    /// Read from the **persistent domain**, not with `object(forKey:)`.
    ///
    /// `UserDefaults.standard.object(forKey:)` reads *through* to `NSGlobalDomain`, so on a real
    /// machine it answers with the user's own `AppleLanguages` even when this process's domain has
    /// no such key — and the restore would then write that value into the test bundle's domain,
    /// permanently. Capture what this domain actually held; `nil` means "remove it again".
    private let previousLanguages = UserDefaults.standard
        .persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"]
    private let previousLocale = UserDefaults.standard
        .persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLocale"]
    private let previousCLocale = setlocale(LC_ALL, nil).map { String(cString: $0) }

    func mutateTimeZoneAndCLocale() {
        _ = setlocale(LC_ALL, "de_DE.UTF-8")
        NSTimeZone.default = TimeZone(identifier: Self.timeZoneIdentifier)!
    }

    func mutateLocaleDefaults() {
        defaults.set(["th-TH"], forKey: "AppleLanguages")
        defaults.set("th_TH", forKey: "AppleLocale")
        // Touching the time zone default is what makes the process-wide locale cache re-read them.
        NSTimeZone.default = TimeZone(identifier: Self.timeZoneIdentifier)!
    }

    func restore() {
        restoreDefault(previousLanguages, forKey: "AppleLanguages")
        restoreDefault(previousLocale, forKey: "AppleLocale")
        if let previousCLocale { _ = setlocale(LC_ALL, previousCLocale) }
        // Re-reading the preferences needs the same nudge in the other direction.
        NSTimeZone.default = previousTimeZone
    }

    private func restoreDefault(_ value: Any?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
