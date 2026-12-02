# Demo parity spec — Android `:app` ↔ iOS `ios/Demo`

Both demos exist to answer one question: **does every module in this SDK actually work, on both
platforms?** They are therefore specified together, in this file, and both are checked against it.
If a demo needs to deviate, the deviation is recorded here first — not in the demo code.

## Why a spec at all

The demos used to be two unrelated prototypes: Android had a WebSocket screen and a download
screen, iOS had a settings screen, an auth screen and a handful of checks. Neither covered
`backupkit`, `safemodekit`, `core-files`, `core-flags`, telemetry, the five `Feature*` pages, or
the two Tier-3 bridges — so a regression in any of those was invisible until a host hit it. The
fix is not "add more screens"; it is to make **demo coverage equal the module list**, mechanically,
and make the two platforms comparable row by row.

## Information architecture — 4 tabs, same order, same labels

| # | Tab | What it holds |
|---|---|---|
| 1 | `Capabilities` | The module matrix — one row per module, each row performs a real operation |
| 2 | `Components` | `core-ui` / `AppKitUI` + states: theme switch, spacing scale, the four state views, typography |
| 3 | `Screens` | The five real `Feature*` pages: Settings / Auth flow / Update dialog / Feedback / Licenses |
| 4 | `Diagnostics` | The operations that need a button: log write/flush/export/scan, telemetry emit, network probes, backup + restore, download pause/resume, safe-mode state machine |

`run-demo.sh` / `run-android-demo.sh` screenshot every tab, so the tab list is also the screenshot
list. Command-line tab selection must keep working (`-demoTab <name>` on iOS; an intent extra or an
equivalent on Android) because the screenshot scripts drive it.

## The matrix

### Row ids (identical on both platforms)

```
common | init | ui | net | data | telemetry | auth | files | flags | i18n
update | log | backup | download | safemode | permissions | integrity
feature-settings | feature-feedback | feature-licenses | feature-update | feature-auth
bridge-auth-net | bridge-net-telemetry | tool-logkit-decrypt
```

Android adds rows for the modules iOS has no counterpart for, and marks them `android-only` in
`detail`:

```
debug-tools | telemetry-firebase | auth-firebase | backupkit-drive
core-common-hilt | core-init-hilt | core-data-hilt | core-telemetry-hilt
net-telemetry-hilt | auth-net-hilt | downloadkit-hilt
```

A row that cannot run on the current build is `SKIPPED` **with a stated reason** (`skipped: no
firebase config`, `skipped: CLI cannot run in-app`). A row never silently disappears.

### Row layout

`id` (monospaced, fixed width) → module name → status badge → detail (monospaced, ≤2 lines,
expandable). One card per row, one card style.

### Status vocabulary — exactly three words

`PASS` / `FAIL` / `SKIPPED`, uppercase, no synonyms. `OK`, `Success`, `Error`, `Done` are banned:
a shared vocabulary is what makes the two platforms' results greppable and diffable.

Badge colours: PASS = green, FAIL = red, SKIPPED = gray. The same three semantic roles on both
sides (`Color.green` / `.red` / `.secondary` on iOS; the equivalent M3 roles on Android).

### Section order inside `Capabilities`

Tier 1, Tier 0, Tier 2, Tier 3, tools — the same order as `ios/Docs/README.md`.

### One primary action

`Run all`, top-right of `Capabilities`. Same label on both platforms.

## The comparable artifact

Both demos write `<app Documents>/capability-matrix.json`:

```json
{
  "platform": "ios",
  "generatedAt": "2026-12-01T12:00:00Z",
  "rows": [
    {
      "id": "net",
      "module": "AppKitNet",
      "androidModule": ":core-net",
      "status": "PASS",
      "detail": "200 in 12 ms; 500 retried once; 429 honoured Retry-After"
    }
  ]
}
```

`platform` is `"ios"` or `"android"`. `module` is the target/module name for that platform;
`androidModule` is always the Android coordinate so a row can be matched across platforms.

`scripts/compare-demo-matrix.sh ios.json android.json` prints:

- rows present on only one side,
- rows whose `status` differs between the two,
- exit code 1 when either list is non-empty.

That script is the answer to "are the demos still the same?" — the point of this whole spec.

## Rules both demos obey

1. **Offline and deterministic.** No dependency on a public server, no credentials, no wall-clock
   assertions. Where a module needs HTTP (net, download, the auth bridge), use an in-process server
   bound to the loopback interface on port 0. A public endpoint may exist as an extra row, clearly
   marked optional, but its failure must not turn a gate red.
2. **Each row is a round trip, not a print.** A `PASS` means an operation produced an
   asserted-on value (a byte count, a decoded payload, a request count). "It did not crash" is not
   a pass.
3. **The demos are hosts.** They own their state; library views stay stateless. When a module's API
   makes a demo impossible, that is a finding to report, not a reason to change the SDK in the
   demo commit.
4. **The matrix is the gate.** Both `run-*.sh` scripts exit non-zero if any row is `FAIL`; they
   print the `id | module | status | detail` table so the result is readable without opening the
   screenshots.

## Row contract (what each row must actually do)

| id | Minimum operation |
|---|---|
| `common` | Build a failure `AppResult` + a `UiState` holding stale data; assert the derived properties |
| `init` | Run several initializers; show the observed order and that all ran |
| `ui` | Render theme + spacing + the four state views; toggle dark/light |
| `net` | Loopback GET (status + body), a 500 that really retries, a 429 with `Retry-After` |
| `data` | Write theme/telemetry/consent through the settings repository into a suite owned by the demo; read back and show the stored JSON |
| `telemetry` | Emit one of each typed signal into a recording backend; toggling the jank monitor is visible |
| `auth` | Drive a fake `AuthRepository` through `unknown → signedOut → signingIn → signedIn → signedOut` |
| `files` | `FileStore` write/read/list/purge; an `ObjectStore` v1→v2 migration; a rejected `../escape` key |
| `flags` | All four layers populated; show the winning layer per flag and one wrong-type diagnostic |
| `i18n` | Resolve a tag from a fake system-preference list; show `Source`, the fallback chain, and one RTL verdict |
| `update` | Version-code comparison, skip-a-version, day throttle — all with an injected clock |
| `log` | Write 20 records → flush → list archives → stats → export a zip (show its size) → recover from one hand-crafted corrupt frame |
| `backup` | Back up a small directory to a `FileStore`-backed remote store; show the manifest entry count; restore into a second directory and diff the bytes |
| `download` | Download ~1 MB from the loopback server; pause mid-flight (the server trickles), resume, show `overallPercent` crossing 50% |
| `safemode` | Lock state machine with an injected clock: locked → grace → unlocked; plus the hold detector driven manually |
| `permissions` | Decision matrix over statuses: prove that `OpenSettings`/`DoNothing` never call `request` |
| `integrity` | Self-check against the running binary: expected digest read from the platform's own `PackageManager` record → `Match`; a deliberately wrong digest → `Mismatch` + compromised. Root verdict is reported, never asserted (emulator and retail device legitimately differ) |
| `feature-*` | Render the real screens with demo data; a row passes when the screen rendered and the callback it fired is shown |
| `bridge-auth-net` | A 401 from the loopback server triggers exactly one refresh and one replay; show both counts |
| `bridge-net-telemetry` | One request + one WS event reach the recording telemetry; show both payloads |
| `tool-logkit-decrypt` | Cannot run in-app: assert the binary is present in the built products and show its documented flags/exit codes |

## Verification (non-negotiable)

Both demos must be verified by **running them on a simulator/emulator and looking at the result**,
not by compiling. That means: build, install, launch, drive every tab, and let the script's exit
code decide. The machine notes for iOS: `Simulator.app` is now `DeviceHub.app`
(`/Applications/Xcode.app/Contents/Applications/DeviceHub.app`), `xcrun simctl` still works, and a
raw `xcodebuild` product is a bare Mach-O that has to be wrapped into a `.app` before `simctl
install` (the iOS demo script already does this).

## Android implementation notes — deviations, recorded here first

Everything below is a place where the Android demo does something other than the row contract above.
Each item names the module and the seam involved; none of them changed a published API.

Items 1, 3, 4 and the caveat in 5 are **resolved** — the module made the missing seam public and the
row now asserts the real thing. They are kept (rather than deleted) because the reason the gap
existed is the useful part: it tells the next host which parts of these modules were once unobservable
from outside, and why a row could not simply be "trust the unit tests".

1. **`ui`** — ~~`:core-ui`'s `LightColorScheme`, `DarkColorScheme` and `AppTypography` are Kotlin
   `internal`, so a host can only assert the `Spacing` scale and report a screenshot as evidence.~~
   **Resolved:** all three are public. The row now asserts the public `Spacing` scale *and* that light
   and dark really differ on `primary`/`secondary`/`tertiary`/`surface` (the "follows the system dark
   theme" claim), and that `AppTypography` carries a descending, non-zero ramp on
   `displaySmall`/`headlineSmall`/`titleMedium`/`bodyMedium`/`labelSmall` with a line height on
   `bodyMedium`. `rendered in Components=` stays in the detail as rendering evidence, not as the
   assertion.
2. **`feature-*`** — the five pages are rendered (not copies) in the `Screens` tab with demo data and
   a visible callback log, but the row does **not** gate `PASS` on "a human visited that tab":
   it drives the module's real ViewModel / callbacks and asserts the resulting state, then reports
   `rendered in Screens=…`. A row that only passes after a tab is opened cannot gate CI.
3. **`safemode`** — ~~`SafeModeLockState` and `HoldToUnlockDetector` are Kotlin `internal`, so the
   locked → grace → unlocked machine and the hold detector can only be covered by the module's own
   unit tests; the app asserts the preference/label surface only.~~ **Resolved:** both classes are
   public and take an injected clock, so the row drives them directly:
   - locked → unlocked → background at grace `N` → foreground at `N-1` stays unlocked, at exactly `N`
     locks (the boundary is asserted on both sides);
   - grace `0` locks on backgrounding;
   - keep-alive (`postponeBackground` / `onKeepAliveEnded`) postpones rather than cancels, inside the
     grace period it does *not* lock, at exactly `graceMs` it applies the postponed lock, and
     `cancelPostponedBackground` voids it;
   - verification in progress is not a background event;
   - the 1500 ms hold fires **exactly once** (`consumeIfSatisfied` at 1499 ms does not, at 1500 ms it
     does, and later `consumeIfSatisfied`/`onUp` from the same gesture do not), plus a short pull that
     never reaches the trigger never unlocks.

   The preference/label assertions from the first version are unchanged and still there.
4. **`log`** — ~~`:logkit` has no reader, so "recover from a corrupt frame" could only be checked by
   watching the writer stay healthy.~~ **Resolved:** `LogReader` / `LogArchive` / `LogRecord` /
   `LogFileReport` / `LogFileStatus` are public. The row now decodes what it wrote: writes 20 tagged
   records, flushes, and reads them back — `seq` strictly increasing across files, and
   `level`/`tag`/`threadName`/`wallMillis`/`sourceFile` round-tripped on the last record. It then
   copies the newest archive, flips exactly one byte of the **second** frame's ciphertext (walking the
   frame headers, so the byte lands in the payload and not in a header field), and asserts
   `authenticationFailures == 1`, exactly that frame's records lost, the neighbours and the newest
   record still present, and the file still `OK` rather than `UNREADABLE`. Finally an unrelated P-256
   key must report `KEY_MISMATCH` on every file — not an empty archive.
   *Residual gap, stated rather than hidden:* decoding needs the recipient **private** key, so the
   full-decode half runs only when one is available. It is never packaged into an APK — even the
   throwaway one — because "a private key inside the app" is exactly the mistake
   `android/logkit/keys/README.md` tells forks to avoid. Instead `run-android-demo.sh` pushes
   `android/logkit/keys/debug-private-key.pem` (the key this template deliberately commits) into the app's
   external files directory, and the row reads it from there. A run without that push (`./gradlew
   installDebug` by hand) asserts the `KEY_MISMATCH` contract plus writer health/export instead, and
   says so in its detail. Verified in both build types.
5. **`download`** — "`overallPercent`" is the iOS name; Android's `progress` is the same number.
   ~~`DownloadState.Paused` had no `progress` at all, so the pause could only be proven by the resumed
   byte offset.~~ **Resolved:** `Paused` and `Completed` now expose `progress` with `Running`'s
   semantics. The row asserts `Paused.progress` equals `bytesDownloaded/totalBytes` at the pause point
   (strictly between 0 and 1), that `Completed.progress == 1f`, that the final file is exactly 1 MiB,
   that progress peaks above 50 %, and that resume issues exactly one more ranged request — a
   re-download from zero would show up as a second full-length request.
6. **`telemetry`** — `ScreenJankReporter.setTrackingEnabled` returns `Unit` and has no getter, so
   "toggling is visible" is shown by the tracking state on the `Diagnostics` tab plus a `flush()`
   that emits a frame report. The seven typed signals are asserted against a recording backend.
7. **`update`** — resolved with the same shape as 1/3/4: ~~the row had to clear the SDK's private
   `SharedPreferences` file by name and then assert "same day ⇒ suppressed", which made its result
   depend on the calendar date.~~ `AutoCheckPolicy` / `AutoCheckStore` /
   `InMemoryAutoCheckStore` / `SharedPreferencesAutoCheckStore` are public and take an injected clock.
   The day rule is now asserted at 23:59 → marked → suppressed, then 00:01 the next day → allowed
   (the calendar-day key, not a 24-hour window), plus "skipping a version spends no day budget". The
   network half uses the loopback config and resets state through the public store instead of guessing
   the preference file name; skip → `UpToDate` and a strictly newer version → `Available`.
8. **`sdk-bom`** (Android-only) — a constraint-only artifact has no runtime behaviour. The row asserts
   that the demo's row list ≡ the published module set, where the published set is generated from the
   build (`subprojects` that apply `maven-publish`, plus `:logkit`) and shipped as a raw resource. The
   BOM's own constraint list is gated by `./gradlew verifySdkBomConstraints`, which the row's detail
   says out loud.
9. **`tool-logkit-decrypt`** — `run-android-demo.sh` builds the CLI, runs it against the committed
   golden fixture and pushes the transcript into the app's external files, so the row reports a real
   `exit=0`. Without that push (e.g. a plain `./gradlew installDebug`) the row is `SKIPPED` rather
   than failing, which is what keeps a hand-built matrix meaningful.
10. **Debug drawer placement** — `:debug-tools`' floating handle is drawn on top of whatever is under
    it, so it is mounted on the `Diagnostics` tab only. Over the matrix table it would cover the
    summary line in the one artifact the spec reads from a screenshot.
