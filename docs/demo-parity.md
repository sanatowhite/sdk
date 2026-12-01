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
update | log | backup | download | safemode | permissions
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

Everything below is a place where the Android demo does something other than the row contract above,
because the published module makes the literal version impossible. Each one names the module and the
seam that is missing; none of them changed a published API.

1. **`ui`** — `:core-ui`'s `LightColorScheme`, `DarkColorScheme` and `AppTypography` are Kotlin
   `internal`, so a host cannot assert on their values. The row asserts the public `Spacing` scale
   (4/8/16/24/32 dp) and reports `rendered in Components=true|false`; the theme toggle and the four
   state views are the `Components` tab, whose screenshot is the rendering evidence.
2. **`feature-*`** — the five pages are rendered (not copies) in the `Screens` tab with demo data and
   a visible callback log, but the row does **not** gate `PASS` on "a human visited that tab":
   it drives the module's real ViewModel / callbacks and asserts the resulting state, then reports
   `rendered in Screens=…`. A row that only passes after a tab is opened cannot gate CI.
3. **`safemode`** — `SafeModeLockState` and `HoldToUnlockDetector` are Kotlin `internal` in
   `:safemodekit`; the public `SafeMode` facade exposes preferences, labels and the authenticator
   only. The locked → grace → unlocked machine and the hold detector therefore stay covered by
   `:safemodekit`'s unit tests (which drive them with an injected clock), and the row asserts what a
   host *can* reach: hold/grace round-trip through prefs, the formatted labels for 0 s vs 60 s,
   `formatSeconds`, the option lists, the enable-explanation string and `canAuthenticate`.
4. **`log`** — `:logkit` has no reader (`:logkit-decrypt` decodes files, off-device), so "recover
   from a corrupt frame" cannot be done by decoding. Instead the row drops a hand-crafted corrupt
   `.logkit` file into the directory the SDK scans and asserts that the writer stays healthy, that
   export still succeeds, that the sequence keeps advancing, and that the file is what `stats()`
   reports before it is removed.
5. **`download`** — "`overallPercent`" is the iOS name; Android's `DownloadState.Running.progress` is
   the same number. The row asserts progress peaks above 50 %, that the final file is exactly
   1 MiB, and that resume issues exactly one more (ranged) request — a re-download from zero would
   show up as a second full-length request.
6. **`telemetry`** — `ScreenJankReporter.setTrackingEnabled` returns `Unit` and has no getter, so
   "toggling is visible" is shown by the tracking state on the `Diagnostics` tab plus a `flush()`
   that emits a frame report. The seven typed signals are asserted against a recording backend.
7. **`sdk-bom`** (Android-only) — a constraint-only artifact has no runtime behaviour. The row asserts
   that the demo's row list ≡ the published module set, where the published set is generated from the
   build (`subprojects` that apply `maven-publish`, plus `:logkit`) and shipped as a raw resource. The
   BOM's own constraint list is gated by `./gradlew verifySdkBomConstraints`, which the row's detail
   says out loud.
8. **`tool-logkit-decrypt`** — `run-android-demo.sh` builds the CLI, runs it against the committed
   golden fixture and pushes the transcript into the app's external files, so the row reports a real
   `exit=0`. Without that push (e.g. a plain `./gradlew installDebug`) the row is `SKIPPED` rather
   than failing, which is what keeps a hand-built matrix meaningful.
9. **Debug drawer placement** — `:debug-tools`' floating handle is drawn on top of whatever is under
   it, so it is mounted on the `Diagnostics` tab only. Over the matrix table it would cover the
   summary line in the one artifact the spec reads from a screenshot.
