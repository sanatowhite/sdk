# CLAUDE.md — `:permissionkit`

Directory-scoped guidance for AI agents working inside this module. Only what is specific to this
module — JDK version, spotless, the gate commands live in the root `AGENTS.md`/`CLAUDE.md`.

## What this module is, and its boundary

A permission facade: `PermissionKind` / `PermissionStatus` / `PermissionAction` / `PermissionOutcome`
plus a pure decision table (`PermissionDecision`), a coordinator that obeys it
(`PermissionCoordinator`), and the Android gateway behind an injected seam
(`AndroidPermissionGateway` + `PermissionRequester`). The reason the module exists: hosts kept
calling `requestPermissions` when the OS would never show the dialog again, or when the permission
was already granted. See `README.md` for the host-facing story.

## Rules

1. **Tier 0 — zero internal module dependencies.** `verifyModuleGraph` maps `:permissionkit` to
   `emptySet()`. Do not reach for `:core-common`'s `AppResult` or `:core-files`: this module has its
   own small enums on purpose, so a consumer can take it without the assembly layer.
2. **AndroidX only.** The one non-framework dependency that is `api` is
   `androidx.activity:activity-compose`, because `ManagedActivityResultLauncher` appears in
   `LauncherPermissionRequester`'s public signature (ADR 0009: `api` for types in public
   signatures). `kotlinx-coroutines-*` comes from the `sanato.android.library` convention plugin.
3. **The decision logic is pure Kotlin and must stay that way.** Anything shaped like "given these
   values, what should happen" belongs in `PermissionDecision`, `PermissionKind`, or
   `AndroidPermissionRules` — never in `AndroidPermissionGateway`, which is allowed to do nothing
   but read the platform and delegate. That split is the only reason the module is testable without
   Robolectric.
4. **Additive-only public API**, snapshotted in `api/permissionkit.api`. The snapshot is javap-based,
   so `internal AndroidPermissionRules` is in it too — changing an internal signature still needs
   `apiDump`, but is not a consumer-facing break.
5. **No `@Composable` in this module.** The module applies `sanato.android.library` (not
   `.library.compose`) and therefore has no Compose compiler plugin; adding one would also force
   `compileSdkMinor = 1`, raising the *consumer's* minimum compileSdk from 37.0 to 37.1 for a
   module whose whole selling point is being cheap. That is why the Compose entry point is
   `LauncherPermissionRequester`, a plain class the host wires by hand (recipe in `README.md`).

## Behaviour that looks wrong but isn't

- **`decide(kind, ...)` ignores `kind`.** The rules are status-driven; the parameter is there for
  API parity with the Swift mirror and for future per-kind rules. It is `@Suppress`ed as unused — do
  not "fix" it by deleting the argument.
- **`Denied` + `canAskAgain` is `ShowRationaleThenRequest`, not `Request`.** We are past the first
  ask, so explaining first is the honest default. A host that wants the old behaviour treats both
  "ask" values identically.
- **`status` and `canAskAgain` are two inputs on purpose.** On Android
  `shouldShowRequestPermissionRationale` returns `false` both for "never asked" and for "asked too
  often", so neither value alone can distinguish `NotDetermined` from `DeniedPermanently`.
  Collapsing them into one "isPermanentlyDenied" boolean is exactly the bug this module removes.
- **Notifications below API 33 report `Granted`/`Denied`, not `Unsupported`.** There is no runtime
  permission there; the status comes from `NotificationManager.areNotificationsEnabled()`, and
  `canAskAgain` is `false`, so a denial correctly becomes `OpenSettings`. `Unsupported` is reserved
  for kinds that do not exist on the platform (`Tracking`).
- **`Photos` requests `READ_MEDIA_VISUAL_USER_SELECTED` on API 34+ even though `manifestPermission`
  says `READ_MEDIA_IMAGES`.** "Select photos…" grants only the partial permission; that is
  `PermissionStatus.Limited`, and it is not a denial. A host that does not declare the partial
  permission in its manifest just never sees `Limited`.
- **`ensure(kinds)` asks at most one kind.** `PermissionDecision.plan` picks the first requestable
  kind in list order; the others stay `NotDetermined` for the next call. Do not "helpfully" loop
  over them — two system dialogs back to back is the behaviour `plan` exists to prevent.
- **`ensure` coalesces per kind.** Two concurrent `ensure(Camera)` calls share one request (same
  shape as iOS's `SingleFlightTokenRefresh`). The in-flight map is cleaned up under `NonCancellable`
  so a cancelled caller cannot leave a deferred nobody completes.
- **`AndroidPermissionRules` is `internal`,** but its members appear `public` in `apiCheck`'s javap
  snapshot (same as `:safemodekit`'s internals). Expected.

## Coverage gaps (deliberate, stated rather than faked)

`AndroidPermissionGateway`'s platform glue is **not** unit-tested, and there is no test that
pretends otherwise:

- `openSettings()` — needs a real `Intent` (would require Robolectric) and a real settings activity.
- `shouldShowRequestPermissionRationale` / `checkSelfPermission` / `areNotificationsEnabled` — the
  mapping from their answers is covered by `AndroidPermissionRulesTest`; the calls themselves need a
  device.
- `LauncherPermissionRequester` — needs a real `ActivityResultRegistry` and `Dispatchers.Main`.

All decision-shaped code they depend on *is* covered by JVM tests. If you want more than that, add a
Robolectric/connected test in a separate source set — do not weaken the rules to make them more
"mockable".

## The one command after touching this module

```bash
./gradlew :permissionkit:testDebugUnitTest :permissionkit:apiCheck :permissionkit:lintDebug
```
