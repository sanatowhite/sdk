# Demo — the capability matrix and its cross-platform contract

This package is the **host view** of the SDK: it consumes `../..` (the `SanatoAppKit` package at the
repository root) by path
and exercises every published product. It is not part of the SDK — do not add it to
`Package.swift` or to `tools/check-module-graph.swift`.

The Android demo is a mirror of this one. **This file is the contract both sides implement.**

## 1. Four tabs, same order and same labels on both platforms

| order | tab id (`-demoTab`) | shows |
|---|---|---|
| 1 | `capabilities` | the module matrix — the source of truth |
| 2 | `components` | `AppKitUI`: theme switch, spacing scale, typography, the four state views |
| 3 | `screens` | the five real `Feature*` screens (settings / feedback / licenses / update / auth) |
| 4 | `diagnostics` | the operations that need a finger: log pipeline, telemetry, network probes, backup, download pause/resume, safe mode |

## 2. The matrix

One row per library target plus the tool, in `docs/ios-index.md` order: Tier 1, Tier 0, Tier 2,
Tier 3, tooling.

Row ids (the contract — the Android mirror uses the same strings):

```
common | init | ui | net | data | telemetry | auth | files | flags | i18n
update | log | backup | download | safemode | permission
feature-settings | feature-feedback | feature-licenses | feature-update | feature-auth
bridge-auth-net | bridge-net-telemetry | tool-logkit-decrypt
```

Each row performs a **real round trip** and shows what it produced. Statuses are exactly three
words, uppercase: `PASS` / `FAIL` / `SKIPPED`. No synonyms (`OK`, `Success`, `Error` are banned) —
`tools/compare-demo-matrix.sh` diffs the two platforms by this string.

`SKIPPED` is only legal with a stated reason, and the reason goes in `detail` (e.g. the decrypt CLI
is an executable target and cannot run inside the app).

Row layout, left to right: monospaced `id` (fixed 132 pt column) → module name → status badge →
detail (monospaced, 2 lines when collapsed, tap to expand into the full fact list). Badge colours:
`PASS` green, `FAIL` red, `SKIPPED` grey.

## 3. The artifact: `Documents/capability-matrix.json`

Written on every run, same schema on both platforms:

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
      "detail": "200 decoded; 500 retried once; 429 honoured Retry-After"
    }
  ]
}
```

- `module` is the target on this platform; `androidModule` is what the *other* platform calls it,
  so a row can be cross-checked without a lookup table.
- `detail` is a short, human-readable sentence; the expanded facts stay in the app.

`run-demo.sh` prints `id | module | status | detail` from this file and exits non-zero when any row
is `FAIL`. `tools/compare-demo-matrix.sh <ios.json> <android.json>` reports rows present on one
side only, rows whose status differs, and rows whose module mapping drifted.

## 4. Ground rules for every check

- **Offline and deterministic.** No internet, no credentials, no wall-clock assertions. Anything
  that needs a server uses an in-process `NWListener` on `127.0.0.1:0` (`DemoHTTPServer.swift`);
  anything that needs a clock gets one injected.
- **Library views are stateless** (no `@State` in any `<module>/ios/Sources`); the demo is the host and owns all
  state. That is the point of the demo.
- **A screen row is checked by rendering it**: the real screen is built with demo data, attached to
  a real window and laid out (`HostRender`), and the host handler it fired is shown.
- **The demo never changes the SDK.** When a row fails, that is a finding about the SDK, reported in
  the row's facts — not something to paper over here.
