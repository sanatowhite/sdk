# `:app` — the four-tab demo host

`:app` is the SDK's demo **host**, not another SDK module: it consumes every published module through
`project(...)` dependencies and proves each one works on a device. It is specified together with the
iOS demo in [`docs/demo-parity.md`](../docs/demo-parity.md) — that file is authoritative; this README
only says how to run the Android half.

## Run it

```bash
./run-android-demo.sh                       # build, install on the first ready emulator, tour 4 tabs, gate on the matrix
./run-android-demo.sh --tab capabilities    # one tab only
./run-android-demo.sh --serial emulator-5554 --out /tmp/shots --skip-build
```

The script exits non-zero when any matrix row is `FAIL`, so it is a gate, not a screenshot tool. It
prints `id | module | status | detail` and lists every `SKIPPED` row with its reason.

It also pushes two artefacts into the app's external files directory before running the matrix: the
`logkit-decrypt` transcript (the `tool-logkit-decrypt` row) and `logkit/android/keys/debug-private-key.pem`
(the `log` row, which has to decode what the writer produced). Neither is packaged into an APK — a
plain `./gradlew installDebug` run still produces a valid matrix, with those two rows reporting their
`SKIPPED` / wrong-key branches instead.

## The four tabs

| Tab | Holds |
|---|---|
| `Capabilities` | The module matrix — one card per module, `Run all` top-right, each row a real round trip |
| `Components` | `:core-ui`: dark/light switch, spacing scale, the four state views, the typography ramp |
| `Screens` | The five real `Feature*` pages with demo data + a visible callback log |
| `Diagnostics` | The button-driven half: log write/flush/export/stats, telemetry emit, loopback probes, backup→restore, download start/pause/resume, safe-mode grace, permission decisions |

Tab selection is an intent extra — the Android equivalent of the iOS `-demoTab` argument:

```bash
adb shell am start -n io.sanato.apptemplate.debug/io.sanato.apptemplate.MainActivity \
  --es demoTab diagnostics
adb shell am start -n io.sanato.apptemplate.debug/io.sanato.apptemplate.MainActivity \
  --es demoTab capabilities --ez demoRunAll true     # run every probe + write the matrix
```

`MainActivity` is `launchMode="singleTop"`, so re-launching with a different `demoTab` switches tabs
inside the running process — that is what keeps the "this screen rendered" flags alive across the
tab tour the script performs.

## The artifact

`capability-matrix.json` is written to **both** `filesDir` and `getExternalFilesDir(null)`, so
`adb exec-out cat /sdcard/Android/data/<pkg>/files/capability-matrix.json` works without `run-as`.

```json
{ "platform": "android", "generatedAt": "…", "rows": [
  { "id": "net", "module": ":core-net", "androidModule": ":core-net", "status": "PASS", "detail": "…" } ] }
```

36 rows on Android: the 24 ids shared with iOS, 11 Android-only ids (`:debug-tools`,
`:telemetry-firebase`, `:auth-firebase`, `:backupkit-drive` and the seven `*-hilt` companions) and
`sdk-bom`. Diff the two platforms with `tools/compare-demo-matrix.sh ios.json android.json`.

## Layout

```
demo/                     the host's own code (nothing here is published)
  CapabilityMatrix.kt     row/matrix model + writer (schema shared with iOS)
  CapabilityRunner.kt     id → module table, section order, probe dispatcher
  DemoModule.kt           one Hilt node: resolves every *-hilt binding the rows report on
  DemoDeps.kt             those injections + per-run scratch state + the loopback server
  LoopbackServer.kt       in-process ServerSocket: 200/500-retry/429-Retry-After/401/1 MiB trickle/WS
  LogKitKeys.kt           recipient-key loading + the one-frame corruptor the `log` row uses
  DemoFakes.kt            the fakes the spec asks for (auth repo, permission gateway, FileStore remote)
  ProbesTier1/0/2/3.kt    the probes, one per row
  ui/                     shell + the four stateless screens + their ViewModels
```

Everything is offline and deterministic: the only HTTP peer is `LoopbackServer` bound to
`127.0.0.1:0`, clocks are injected or fixed fixtures, and no row asserts on wall-clock time.

`app/android/src/{debug,release,staging}/…/demo/DebugToolsProbe.kt` is the one build-type split: `:debug-tools`
is a `debugImplementation` dependency, so the release/staging flavours report that row as `SKIPPED`
instead of referencing a module that is not on their classpath.
