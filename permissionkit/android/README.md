# :permissionkit

## What this is / what it is not

A **permission facade**: one small state machine that answers "can I ask the user for this right
now, or do I have to send them to Settings?", plus the Android wiring behind it.

Every app forked from this template wrote the same three things by hand and got at least one of them
wrong:

1. calling `requestPermissions(...)` again when the OS will never show the dialog again (button does
   nothing, user thinks the app is broken),
2. calling it when the permission is already granted (a pointless dialog, sometimes an immediate
   auto-dismiss that the code then reads as a denial),
3. collapsing "limited / partial media access" into either "granted" or "denied", so the UI lies
   about what the app can see.

This module encodes the rules once, tests them on the JVM, and never asks the OS for something the
decision table says cannot be granted.

Published coordinate `com.github.sanatowhite.sdk:permissionkit:<version>` (repo-wide SDK version). **Tier 0**: zero internal
module dependencies (no `:core-common`, no `AppResult` — the module has its own small result types),
AndroidX only, minSdk 24. No Hilt, no Compose compiler plugin, no DI framework.

**Not**:

- **Not a permissions UI.** No rationale dialog, no "Allow camera so you can record" copy. Every app
  words that differently; the SDK gives you the action, you show the screen.
- **Not a manifest.** The module declares no `<uses-permission>` of its own — you declare the ones
  you use, or manifest merging would force every consumer to ship `CAMERA` and `RECORD_AUDIO`.
- **Not a provider of platform facts Android does not have.** [PermissionKind.Tracking] always
  reports `Unsupported` on Android. It exists so host code that gates an iOS ATT prompt on it
  compiles and behaves on both platforms.
- **Not a background-permission helper.** `ACCESS_BACKGROUND_LOCATION`, exact alarms, media
  projection etc. are out of scope: they have their own multi-step OS flows.

## Why not just call `requestPermissions`

`ActivityCompat.requestPermissions(...)` (or the `RequestMultiplePermissions` contract) is not wrong
by itself — it is *incomplete*. On Android it does exactly one thing: show the dialog if the OS
permits it. It tells you nothing about:

| Situation | What `requestPermissions` does | What the user sees |
|---|---|---|
| Already granted | returns the grant immediately (no dialog) | nothing — the code takes the wrong branch if it assumed "no result = denial" |
| Denied once, `shouldShowRequestPermissionRationale` = true | shows the dialog again | a dialog with no explanation — the "nagging app" pattern |
| Denied with "Don't ask again", or denied twice on API 30+ | returns `denied` instantly, **no dialog** | a dead button |
| Blocked by device policy | returns `denied` instantly | a dead button |
| `POST_NOTIFICATIONS` on API < 33 | there is no such permission | nothing; only system settings can change it |
| API 34 photo picker "Select photos…" | returns `denied` for `READ_MEDIA_IMAGES` | the app claims it cannot see photos the user just picked some of |
| Already granted but the user turned notifications off in settings | returns `granted` | the app thinks it can post notifications; it cannot |

The rule that actually decides all of the above is:

```
status + canAskAgain  ->  Request | ShowRationaleThenRequest | OpenSettings | DoNothing
```

which is [PermissionDecision.decide]. This module owns that table and makes every caller follow it —
`PermissionCoordinator` **cannot** call the gateway's `request` unless the table answered with one of
the two "ask" values. That is the bug it removes.

## Install

```groovy
// settings.gradle: JitPack
dependencyResolutionManagement { repositories { maven { url 'https://jitpack.io' } } }

// module — <version> is the repo-wide SDK version (version.properties: sdkVersion), the same
// one every other :core-*/:feature-*/kit module publishes at
dependencies { implementation 'com.github.sanatowhite.sdk:permissionkit:<version>' }
```

`androidx.activity:activity-compose` comes with it as an `api` dependency (the launcher type is in
`LauncherPermissionRequester`'s public signature). It does **not** pull in Compose UI or the Compose
compiler: you can use this module from a View-based Activity too.

## AI wiring guide (copy-paste executable)

### 1. Manifest: declare only the kinds you use

```xml
<uses-permission android:name="android.permission.CAMERA" />
<uses-permission android:name="android.permission.RECORD_AUDIO" />
<!-- Photos: READ_MEDIA_IMAGES on API 33+, READ_EXTERNAL_STORAGE below. Declare both, each is
     ignored on the OS levels that do not know it, and add the 34+ partial-access one or you will
     never observe PermissionStatus.Limited. -->
<uses-permission android:name="android.permission.READ_MEDIA_IMAGES" />
<uses-permission android:name="android.permission.READ_MEDIA_VISUAL_USER_SELECTED" />
<uses-permission
    android:name="android.permission.READ_EXTERNAL_STORAGE"
    android:maxSdkVersion="32" />
<!-- Notifications: runtime permission from API 33 only, harmless below. -->
<uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
```

Nothing else: no provider, no activity, no service is contributed by this module.

### 2. Compose host: build the coordinator once per screen

```kotlin
@Composable
fun RecordScreen() {
    // shouldShowRequestPermissionRationale is an Activity API: the gateway needs the Activity,
    // not the Application context (LocalActivity exists in the activity-compose version this
    // module depends on).
    val activity = LocalActivity.current ?: return

    // The launcher's callback needs the requester, and the requester launches through the
    // launcher. This holder breaks that cycle; it is host-side state, so library views stay
    // stateless.
    val holder = remember { mutableStateOf<LauncherPermissionRequester?>(null) }

    val launcher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
            holder.value?.onResult(result)   // hand the OS answer back to the awaiting coroutine
        }

    val coordinator =
        remember(launcher) {
            LauncherPermissionRequester(launcher)
                .also { holder.value = it }
                .let { PermissionCoordinator(AndroidPermissionGateway(activity, it)) }
        }

    val scope = rememberCoroutineScope()

    Button(
        onClick = {
            scope.launch {
                when (coordinator.ensure(PermissionKind.Microphone)) {
                    PermissionOutcome.Granted, PermissionOutcome.Limited -> startRecording()
                    PermissionOutcome.Denied -> showInlineHint("Recording needs the microphone.")
                    PermissionOutcome.PermanentlyDenied, PermissionOutcome.Restricted ->
                        // The only way forward is App settings. Open it now, or offer a button.
                        coordinator.openSettings()
                    PermissionOutcome.OpenedSettings -> Unit // user is in Settings; re-check on resume
                    PermissionOutcome.Unsupported -> startRecording() // nothing to ask on this device
                }
            }
        },
    ) { Text("Record") }
}
```

Two rules for the screen above:

- Ask from a **user action** (`onClick`), never from `LaunchedEffect` on first composition: an
  unrequested dialog at launch is the classic Play-review complaint, and on Android the OS may
  ignore it entirely.
- `ensure` suspends until the user answers, so it must be launched from a `rememberCoroutineScope()`
  (or a ViewModel scope), not from a composable body.

### 3. A "Allow" button that knows what it will do

```kotlin
val action = coordinator.decision(PermissionKind.Camera)  // non-suspend, cheap
Text(
    when (action) {
        PermissionAction.OpenSettings -> "Enable camera in Settings"
        PermissionAction.ShowRationaleThenRequest -> "Allow camera"   // show your rationale first
        else -> "Allow camera"
    },
)
```

### 4. Several kinds at once (one dialog at most)

```kotlin
val outcome = coordinator.ensure(listOf(PermissionKind.Camera, PermissionKind.Microphone))
// At most one dialog was shown: the first requestable kind in the list order. The rest are left
// NotDetermined on purpose — ask them on the next user action, not back to back.
```

### 5. View / non-Compose host

`registerForActivityResult` in an `Activity`/`Fragment` works the same way; wrap it in the
`PermissionRequester` lambda instead of using `LauncherPermissionRequester`:

```kotlin
class MyActivity : ComponentActivity() {
    private var pending: CompletableDeferred<Map<String, Boolean>>? = null

    private val launcher =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
            pending?.complete(result)
            pending = null
        }

    private val requester =
        PermissionRequester { permissions ->
            val deferred = CompletableDeferred<Map<String, Boolean>>()
            pending = deferred
            launcher.launch(permissions.toTypedArray())
            deferred.await()
        }

    private val coordinator by lazy { PermissionCoordinator(AndroidPermissionGateway(this, requester)) }
}
```

### 6. Settings round trip

`openSettings()` returns `true` once the settings screen was launched (or `false` if no such
activity exists). The user's change arrives asynchronously: re-check when your screen resumes —
`coordinator.decision(kind)` is cheap and non-suspending, so calling it from `onResume` /
`LifecycleResumeEffect` is fine.

## The decision table

`PermissionDecision.decide(kind, status, canAskAgain)` — `canAskAgain` is only read for `Denied`:

| status | canAskAgain | action |
|---|---|---|
| `NotDetermined` | any | `Request` |
| `Granted` | any | `DoNothing` |
| `Limited` | any | `DoNothing` (usable access) |
| `Denied` | `true` | `ShowRationaleThenRequest` |
| `Denied` | `false` | `OpenSettings` |
| `DeniedPermanently` | any | `OpenSettings` |
| `Restricted` | any | `DoNothing` |
| `Unsupported` | any | `DoNothing` |

`PermissionDecision.plan(kinds, statuses, canAskAgain)` — "requestable" = `Request` or
`ShowRationaleThenRequest`:

| kinds | action |
|---|---|
| empty | `DoNothing` |
| at least one requestable | the **first requestable kind's** decision, in list order |
| none requestable, at least one `OpenSettings` | `OpenSettings` |
| none requestable, none blocked | `DoNothing` |

A kind missing from `statuses` counts as `NotDetermined`; duplicate kinds are ignored; kinds you
pass first win — pass them in priority order.

## `ensure` semantics

| Call | Behaviour |
|---|---|
| `ensure(kind)` | decide → `DoNothing`: report the outcome for free. `OpenSettings`: open settings, return `OpenedSettings` (or the blocking outcome if Settings could not open). Ask: one request, outcome from the answer. |
| `ensure(kinds)` | Same, batch: aggregate when nothing can be asked, **one** dialog when something can (the kind `plan` picked). |
| duplicate/concurrent calls for one kind | Coalesced — the second caller awaits the first request's result instead of opening a second dialog. |
| `openSettings()` | Pass-through to the gateway. |
| `decision(kind)` | Non-suspending, safe from `onResume` / recomposition. |

`PermissionOutcome` is `PermissionStatus` minus `NotDetermined`, plus `OpenedSettings`:
`Granted`, `Limited`, `Denied`, `PermanentlyDenied`, `Restricted`, `Unsupported`, `OpenedSettings`.
`Limited` is never collapsed into `Granted`. A `Denied` that turns permanent while the dialog is
open comes back as `PermanentlyDenied`.

## Android specifics worth knowing

- **Notifications below API 33** — no runtime permission exists, so the gateway reports
  `Granted`/`Denied` from `NotificationManager.areNotificationsEnabled()` and `canAskAgain` is
  `false`: a "denied" notification switch correctly turns into `OpenSettings`, never a dead dialog.
  It is deliberately *not* `Unsupported` — notifications do work on Android 7–12, and the iOS mirror
  never reports `Unsupported` for this kind.
- **Photos on API 33/34** — `READ_MEDIA_IMAGES` from 33, `READ_EXTERNAL_STORAGE` below. On 34+ the
  request also includes `READ_MEDIA_VISUAL_USER_SELECTED`; "Select photos…" grants only that one and
  is reported as `Limited`. A granted `READ_MEDIA_IMAGES` always wins over the partial one.
- **Tracking** — `Unsupported` at every level; `decide` therefore answers `DoNothing`, and a host
  gating an ATT prompt on it is a no-op on Android.
- **`Restricted`** — the Android gateway never produces it today (no public API for "parental
  control blocked this"); the value exists because the decision table and the iOS mirror do produce
  it. Do not read its absence as "cannot happen at runtime".
- **The `Activity` matters.** With a non-Activity `Context`, `shouldShowRequestPermissionRationale`
  cannot be consulted, and a denial is read as permanent → `OpenSettings` instead of a re-ask. Pass
  the Activity.

## API at a glance

| Type | Purpose |
|---|---|
| `PermissionKind` | `Camera`, `Microphone`, `Photos`, `Notifications`, `Tracking` + `manifestPermission`, `minApiLevel`, `permissionsFor(sdkInt)`, `manifestPermissionFor(sdkInt)`, `partialAccessPermissionFor(sdkInt)` |
| `PermissionStatus` | `NotDetermined`, `Granted`, `Limited`, `Denied`, `DeniedPermanently`, `Restricted`, `Unsupported` |
| `PermissionAction` | `Request`, `ShowRationaleThenRequest`, `OpenSettings`, `DoNothing` |
| `PermissionOutcome` | the host-facing result (see above) |
| `PermissionDecision` | `decide(kind, status, canAskAgain)`, `plan(kinds, statuses, canAskAgain)` — pure, no Android |
| `PermissionGateway` | `status`, `request`, `openSettings`, `canAskAgain` — the seam a fake implements |
| `PermissionCoordinator` | `ensure(kind)`, `ensure(kinds)`, `decision(kind)`, `openSettings()` |
| `PermissionRequester` | `suspend request(permissions): Map<String, Boolean>` — the dialog launcher seam |
| `AndroidPermissionGateway` | the Android implementation of `PermissionGateway` |
| `LauncherPermissionRequester` | bridges a Compose `rememberLauncherForActivityResult` launcher into `PermissionRequester` |

iOS mirror (`AppKitPermissionKit`): same `PermissionKind` / `PermissionStatus` / `PermissionAction`
/ `PermissionOutcome` names and the same decision table, with `Tracking` backed by real App Tracking
Transparency instead of `Unsupported`.

## Maintenance

```bash
./gradlew :permissionkit:testDebugUnitTest     # the whole rule set, JVM only, no device
./gradlew :permissionkit:apiCheck              # public API froze against api/permissionkit.api
./gradlew :permissionkit:lintDebug
./gradlew verifyModuleGraph                    # Tier 0: zero internal module dependencies
```

After an intentional public-API addition: `./gradlew :permissionkit:apiDump` and commit
`api/permissionkit.api`. Any rule change must come with the matching table row in
`permissionkit/android/src/test/.../PermissionDecisionTest.kt` — the tests are the specification.

Module-specific gotchas live in `CLAUDE.md`.
