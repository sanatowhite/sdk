# CLAUDE.md — `:core-i18n`

Directory-scoped guidance when working inside this module. Repo-wide rules (JDK 17,
spotless, the gate commands, the TDD/mutation rule) live in the root `AGENTS.md`.

## What this module is, and where the boundary runs

The **pure logic** of in-app language selection: `LanguageTag` (BCP-47 parse/normalize),
`LanguageResolver` (override > system exact > system degraded > default, with a `Source`
saying which), `RightToLeft`, `LocaleFormatter`, and the `LanguagePreference` facade.
The three host seams are `LanguageStore` (persistence), `LanguageApplier` (making the
platform switch) and the `observeSystemPreferences` lambda (reading the OS), so nothing
here knows about Activity recreation, AppCompat, Compose or storage formats.

`verifyModuleGraph` allows exactly one dependency: `:core-common`. If a change "needs"
`:core-files`/DataStore for the store, or AppCompat for the applier, the code belongs in
the host's module and the README already carries the snippet.

`FrameworkLocaleApplier` is the single deliberate platform reference (`android.app.
LocaleManager`, `android.content.Context`) — it is in its own file so the rest of the
module stays JVM-testable, and the API-33 call sits in a `@RequiresApi(33)` nested object
so API 24–32 devices never resolve the class.

## Testing quirks (all of them have caused a wrong test at least once)

- **JUnit4**, not JUnit5 (`sanato.android.library` injects JUnit4 + `kotlinx-coroutines-test`;
  the repo has no JUnit5 module and `kotlin.test`/`@Test`-from-`Testing` will not resolve).
  Test names are camelCase, like the rest of the repo, not backticked sentences.
- **Robolectric here runs at sdk 24, not the repo-wide 35.** `src/test/resources/
  robolectric.properties` in this module pins 24 on purpose: the only Robolectric test
  exists to prove the `SDK_INT < 33` guard, and a plain JVM test would pass for the wrong
  reason (`Build.VERSION.SDK_INT` reads 0 there, so the guard trips even if it is wrong).
  `FrameworkLocaleApplierTest.theTestReallyRunsOnAPre33Device` is the anti-vacuity guard —
  don't delete it as "redundant".
- **`Locale.setDefault` and `TimeZone.setDefault` leak across tests in the same JVM.**
  `LocaleFormatterTest` sets both and restores them in `@After`; any new formatting test
  must do the same or it will poison unrelated cases.
- `TestDoubles.kt` holds `RecordingLanguageStore` (write log, `failOnWrite`, `failOnRead`),
  `RecordingLanguageApplier` (apply log incl. `null`, settable result), plus
  `requireSuccess()`/`requireFailure()` and `tag("de-DE")`.

## The invariants — each one is a test, don't "optimize" them away

1. **Resolution never returns an unsupported tag.** `LanguageResolverTest.
   resolutionNeverReturnsAnUnsupportedTag` resolves ~1200 combinations. Guarded at the
   source: the constructor forces `defaultTag` into `supportedTags`
   (`aDefaultTagTheAppDoesNotShipDegradesToTheFirstSupportedTag`).
2. **The exact pass over the system list completes before the degraded pass starts.**
   `aLaterExactPreferenceBeatsAnEarlierDegradableOne` (`[pt-PT, pt-BR]` → `SystemExact`) is
   the test that breaks if someone "simplifies" it into one interleaved loop.
3. **The override is never degraded.** `anOverrideThatOnlyDegradesIsIgnoredRatherThanApproximated`.
   Degrading it would make `Source` lie (there is no `UserOverrideDegraded`) and would let a
   stale override outlive a supported-set change. If a future design decision reverses this,
   the `Source` enum has to grow a case first.
4. **Formatting never reads the default locale.** `LocaleFormatterTest.outputIgnoresLocaleSetDefault`
   sets the default to `ar-EG` (Arabic-Indic digits) and asserts every output is byte-identical.
   `NumberFormat`/`DateFormat` are created per call, never cached — they are mutable and not
   thread-safe.
5. **No week-year.** `DatePattern` is an enum so `YYYY` cannot be expressed; the test pins
   2021-01-01 (ISO week-year 2020) for both `en-US` and `de-DE`.
6. **RTL is two closed tables plus script precedence.** `ar-Latn` is LTR and `az-Arab` is RTL;
   no `Character.getDirectionality`.
7. **`setOverride` is validate → persist → publish → apply**, and each failure has a pinned
   blast radius: validation and store-write failures change *nothing*; an applier failure
   keeps the stored preference and `current` (the store is the truth, documented in the
   class KDoc and asserted in `anApplierFailureIsReportedButDoesNotRollBackTheStoredPreference`).

Mutation-checked: replacing the locale-aware `NumberFormat` with the no-arg one, interleaving
the two system passes, checking the RTL language table before the script, and lowering
`FrameworkLocaleApplier.MIN_API_LEVEL` to 21 each turn the corresponding test red. Re-run one
of those when editing any of the four, rather than trusting the green.

## Public API is additive-only

`api/core-i18n.api` is a javap snapshot, so it also contains `internal` members
(`isScriptCompatibleWith$core_i18n`, the private+marker `LanguageTag` constructor, the
`FrameworkLocaleApplier$FrameworkLocale` object). Changing those still needs `apiDump`, but
is not a consumer-facing break — same caveat as `:core-flags`.

`LanguageTag` is intentionally **not** a data class: equality is by canonical form
(`pt-br == pt-BR`) while `raw` keeps the original string for diagnostics, which a generated
`equals` would get wrong.

## The one command after touching this module

```bash
./gradlew :core-i18n:testDebugUnitTest :core-i18n:apiCheck :core-i18n:lintDebug
```

`./gradlew :core-i18n:apiDump` first if the public API intentionally changed, and commit
`core-i18n/android/api/core-i18n.api` with it.
