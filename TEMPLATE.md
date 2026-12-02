# TEMPLATE.md

> **Layout note (2026-12).** The repo is **module-first**: one top-level directory per capability,
> with each module's Android body under `<module>/android/` and its iOS body under `<module>/ios/`
> (`app/` → `app/android/`, `logkit/` → `logkit/android/` + `logkit/ios/`, …). Gradle's root **and**
> the Swift package's root are the repository root (`gradlew`, `settings.gradle.kts`, `Package.swift`
> all live there), so every `./gradlew …` below runs from the repo root with no `cd`. Module-level
> rules live at `<module>/README.md` / `AGENTS.md` / `CLAUDE.md`.

This is a checklist and reference for people who forked `android-app-template` (or copied one of its modules). It answers three questions: what do I do right after forking, what do I delete if I don't need a capability, and what should I expect to break as Android tooling moves forward.

## Fork checklist

1. Run `./tools/bootstrap.sh com.yourcompany.yourapp "Your App Name"` on a clean working tree. It renames the `io.sanato.apptemplate` namespace everywhere (never touching `:updatechecker` or `:logkit` — see `CLAUDE.md`'s "three-segment token" note), updates `rootProject.name`, resets the repo-root `version.properties` to `1` / `0.1.0`, renders `README.md` from `docs/templates/README.app.md`, and self-deletes. Review the resulting branch's diff before merging — it runs a smoke test (`assembleDebug`, `:updatechecker:test`, `:logkit:test`, `verifyModuleGraph`) and refuses to commit if that fails.
2. Replace the launcher icon. `bootstrap.sh` deliberately does not touch binary image assets — open Android Studio, right-click `app/android/` → New → Image Asset, and replace `ic_launcher_*`.
3. Replace `app/android/src/main/res/raw/privacy_policy.md` and `terms_of_service.md` with your real legal text (they currently contain placeholder copy).
4. If you use the update-check feature, provide a `UpdateConfigOverride` Hilt binding (see `feature-update/README.md`) pointing at your own update JSON — without it, `:feature-update` stays on a placeholder URL and `checkForUpdate()` just returns `UpdateResult.Error` forever, it won't crash. JSON schema is documented in `updatechecker/README.md`; `sanatowhite/version_check` is a reference "static app store" repo you can fork alongside this one.
5. **The template ships a DEMO signing identity** (`app/android/signing/demo-release.keystore` + a committed `keystore.properties`), so a clone can cut an installable, upgrade-compatible release APK with no configuration. `tools/bootstrap.sh` deletes both when you fork — **keep it that way**: a fork that inherits the demo key shares a signing identity with every other copy of this template, so anyone holding it can sign an APK that installs over yours. The full reasoning is in `app/android/signing/README.md`.

   For a real release build, create `keystore.properties` at the repo root (never commit it — see `.gitignore`):
   ```properties
   store.file=/path/to/your.keystore
   store.password=...
   key.alias=...
   key.password=...
   ```
   Without it, a local `assembleRelease` falls back to the debug key with a build-time warning — fine for trying the template, not fine for a real release. The release workflow does **not** get that tolerance: it builds with `-PrequireReleaseSigning`, which turns a missing/unreadable keystore into a hard failure. That flag exists because the workflow used to point `store.file` one directory too high, silently fell back to a per-runner debug key, and `apksigner verify` passed anyway — every tagged APK was uninstallable as an update over the previous one. `keystore.properties`, `release.keystore`, `*.jks` and `*.keystore` are all gitignored now; `bootstrap.sh` refuses to stage an unignored `keystore.properties`.
6. Firebase telemetry and login are on by default, and both actually work out of the box — `:app` ships with a **real** `app/android/google-services.json` pointing at a shared demo project (`sanato-app-template`), not a non-functional placeholder, so `assembleDebug`/`assembleRelease` and every sign-in method (Email/Password, Google, Phone — Apple needs its own setup regardless, see item 9) work the moment you clone the repo. **Replace this file before shipping anything real**: it's a shared project meant for kicking the tires, not for your users' data — Auth accounts created by anyone trying this template land in the *same* Firebase project's user list, and you have no admin access to it. Swap in your own Firebase project's `google-services.json` (package name must match your new `applicationId`, or the Google Services plugin fails the build on purpose) — see `telemetry-firebase/README.md`. Don't want Firebase at all? Same README explains the two-line removal.
7. Configure CI secrets before your first tagged release: `RELEASE_KEYSTORE_BASE64` / `STORE_PASSWORD` / `KEY_ALIAS` / `KEY_PASSWORD` for `release.yml` (tag `app-v*`).
8. **If you use `:logkit`, run `./tools/logkit-keygen.sh` and replace the built-in public key** in `logkit/android/src/main/java/io/sanato/logkit/BuiltInRecipientKey.kt`, then delete `logkit/android/keys/`. This is not optional the way most of this checklist is: the repo ships a THROWAWAY debug keypair (`logkit/android/keys/debug-private-key.pem`) so a fresh fork can decrypt its own dev-build logs immediately — but shipping a *release* build that still encrypts to that public key means every user's log file is readable by anyone who has the template's committed private key, i.e. anyone who has this repo. See `logkit/android/keys/README.md`.

   This one is now mechanically enforced on the release path: `release.yml` builds with `-PrequireRecipientKeyRotation`, and `:app:verifyRecipientKeyRotation` fails when `BuiltInRecipientKey.kt` still holds the template's key (`keyId 0xa5eda67a`). Local `assembleRelease` is unaffected, so you can keep trying things out.
9. **Login (`:core-auth`/`:auth-firebase`/`:auth-net-hilt`/`:feature-auth`) needs its own real Firebase console setup once you swap in your own project (item 6)** — the shared demo project already has Email/Password, Google, and Phone enabled (Apple isn't, per-item below), so cloning the repo as-is gets you a working demo; none of that config carries over once you point `google-services.json` at your own project (see ADR 0012 for why this is Firebase-hosted rather than self-built):
   - In the Firebase console, enable each provider you want under Authentication → Sign-in method: **Email/Password**, **Google**, **Apple**, **Phone**.
   - **Google**: after re-downloading `google-services.json` with Google enabled, copy the `client_type == 3` `oauth_client_id` into `app/android/src/main/res/values/auth_config.xml`'s `default_google_web_client_id` — see that file's own comment for why code must never reference the plugin-generated `R.string.default_web_client_id` directly. Also register your release **and** debug keystores' SHA-1 **and** SHA-256 fingerprints in the Firebase console (Project settings → Your apps) — Google sign-in fails silently on a fingerprint mismatch, it won't tell you which one is wrong. (`firebase apps:android:sha:create <appId> <shaHash>` via the `firebase-tools` CLI works too, and is scriptable — no need to click through the console for this one specifically.)
   - **Apple**: register a Services ID + private key with Apple (Sign in with Apple), set your Team ID, Key ID, and the Services ID's return URL in the Firebase console's Apple provider config. This is the most fiddly of the four — budget real time for it, and expect to test against a real device, not an emulator.
   - **Phone**: enable Play Integrity API in the associated Google Cloud project (replaces the deprecated SafetyNet path) and add test phone numbers + fixed verification codes in the Firebase console for CI/manual testing without burning real SMS quota.
   - None of this is enforced by `verifyModuleGraph`/`apiCheckAll`/CI — a fork that skips it gets a compiling, installable app where every login button fails with `AuthError.ProviderNotEnabled` or similar; that degrade path is intentional (see `:core-auth`'s `availableProviders()`), not a bug.
   - ⚠️ Enabling Authentication for the **first time** on a brand-new Firebase project (i.e. nobody has ever clicked "Get started" under Authentication in that project's console) is a manual console action — the underlying Admin API method (`identityPlatform:initializeAuth`) requires the project to be on the Blaze (pay-as-you-go) billing plan even though the Console's own "Get started" flow for standard Firebase Auth does not. Don't script around this with a billing account you didn't mean to attach; just click the button once in the console.

10. **If you ship the iOS half (`ios/`), run `swift tools/logkit-keygen.swift --out-dir ~/.appkit-keys` and replace `AppKitLogKit`'s built-in public key** in `logkit/ios/Sources/AppKitLogKit/LogKitConfig.swift` (`BuiltInRecipientKey.publicKeyBase64`) — same rule as item 8, same reason: a fork that keeps the template's throwaway recipient key is encrypting its users' logs to a key the template author also holds. Unlike the Android side there is no committed debug private key in `ios/`, so a fresh fork's log archive is simply unreadable until you generate your own. Also note the iOS container formats (`LKFI`/`SBKI`) are **not** wire-compatible with Android's (`LKF1`/`SBK1`) yet — see `docs/ios-architecture.md`.

### iOS 半边（只有你要做 iOS app 时才需要）

iOS 侧是仓库根上那个独立的 SPM 包（target 分散在各模块的 `ios/` 里），Android 的 `bootstrap.sh` **不碰它**（两半零耦合，这是刻意的）。所以 fork 之后要单独做四件事：

1. **改部署目标**（如果你不跟 iOS 27）：`Package.swift` 的 `platforms: [.iOS(.v27)]`。`.iOS(.v27)` 这个 typed 写法
   要求 `swift-tools-version:6.4`（本仓库就是），所以降部署目标时记得把 tools-version 一起降，否则 manifest
   编不过。整包已经是 **Swift 6 语言模式**（`swiftLanguageModes: [.v6]`），别为了绕开并发错误再加 `.v5` 覆盖
   —— 真迁移已经做完了，覆盖加回去只会让下一个人以为还有一半没迁（ADR 0017 的 1b 条）。
2. **换 logkit 收件方密钥**：`swift tools/logkit-keygen.swift --out-dir ~/.your-keys`，把公钥贴进
   `logkit/ios/Sources/AppKitLogKit/LogKitConfig.swift` 的 `BuiltInRecipientKey`。不换 = 你的用户日志用模板作者的私钥也能解。
3. **配更新检查**：`UpdateChecker(configURL:)` 指向你自己的更新 JSON；`UpdateInfo.appStoreID` 填你的 App Store id
   （模板里没有真实 id，弹窗会打开一个不存在的 app 页）。
4. **改 demo 的 bundle id**（可选，只在你想装模拟器看效果时）：`demo/ios/run-demo.sh` 里的 `io.sanato.demo` 与
   `Info.plist` 段。

想确认没搞坏：`./tools/build-test.sh` 全绿（24 library + 24 test target + 1 工具，模块图无非法边）。
模块级文档在各模块的 `<module>/ios/README.md`（索引 `docs/ios-index.md`）；不打算做 iOS 就把每个 `<module>/ios/` 连同 `Package.swift`、`demo/ios/`、`docs/ios-*.md`、`tools/*.swift` 一起删掉（下面一节就说了这事）。

## Removing what you don't need

**The whole iOS side is the easiest thing in this repo to drop**: it is an independent Swift Package with no Gradle reference in either direction, so deleting every `<module>/ios/` plus `Package.swift`, `demo/ios/`, `docs/ios-*.md` and `tools/*.swift` leaves the Android build untouched (also drop the iOS lines from `README.md` and ADR 0017's index entry if you want a tidy diff). Keep it only if you actually ship an iOS app.

Every `core-*`/`feature-*` module is independently deletable/swappable — they're published SDK coordinates now (`com.github.sanatowhite.sdk:<module>:<version>`), not code you copied into `:app`, so "removing" one is usually just dropping the `implementation(...)` line, not surgery on shared files. `verifyModuleGraph` will tell you immediately if you've left a dangling reference between modules that do stay. General procedure for removing a **published** module `:module-x` from a fork that consumes it via `project(...)` (the default, since `:app` builds against the same repo checkout — see `docs/adr/`):

1. Remove `implementation(project(":module-x"))` (or the Maven coordinate, once you've switched `:app` to consume published artifacts instead of `project(...)`) from `app/android/build.gradle.kts` and any Hilt module under `app/android/src/main/kotlin/.../di/` that wires it up. Then delete the module's directory and its `include`/`projectDir` entries in `settings.gradle.kts` (plus `sdkModules` in the root `build.gradle.kts` if it was published).
2. If you're not keeping the module around at all (not even as an unused dependency), also remove it from `settings.gradle.kts`'s `include(...)` list and delete the module directory.
3. Run `./gradlew :app:assembleDebug)` — the compiler will point at every remaining reference.

Capability-specific notes:

| Remove | What goes with it | What to watch for |
|---|---|---|
| `:feature-update` (+ `:updatechecker`) | The update-check dialog, `UpdateCheckHost`/`UpdateViewModel`, and its Hilt module — all in `:feature-update`. `:updatechecker` itself has zero Compose/Hilt and zero internal dependents, so it's safe to drop on its own if you only want the raw checker API without the dialog wiring. | If you keep `:feature-settings`, its `settingsGraph(onCheckForUpdates = ...)` parameter just goes back to its default `null` — the "check for updates" row disappears from the settings page, no dead reference. |
| `:logkit` (+ `logkit/android/tools/logkit-decrypt`) | `app/android/src/main/kotlin/io/sanato/apptemplate/logging/` (`LogKitModule`/`LogKitDiagnosticSink`/`LogKitTelemetry`/`LogKitInstall`), the `LogKit.install`/`LogKit.i(...)` calls in `AppTemplateApp`/`MainActivity`/`AppNavHost`, `app/android/src/debug/.../LogKitDebugPanel.kt` (plugged into `:debug-tools`'s `DebugDrawer` via its `extraContent` slot — see `debug-tools/README.md`), `tools/logkit-keygen.sh`. | `:core-telemetry`'s `DiagnosticLogSink` interface lives in `:core-telemetry` itself, defaulted to `DiagnosticLogSink.NoOp` (zero dependency edge to `:logkit`, mirrors the `NetworkMetricsSink` note above) — deleting `:logkit` does not require touching `:core-telemetry`, `:debug-tools`, `CrashRecorder`, or `AnrExitInfoReaper` at all. |
| `:core-telemetry` (+ `:telemetry-firebase`, `:core-telemetry-hilt`, `:net-telemetry-hilt`) | All startup/jank/crash/ANR/memory/network-timing collection, `AppInitializers`' `@Eager`/`@Deferred` driving code, the settings-page telemetry toggle, `:feature-feedback`'s log-attachment (its `RingLogBuffer` dependency). | `:core-net`'s `NetworkMetricsSink` interface lives in `:core-net` itself (zero dependency edge to telemetry) — deleting telemetry does not require touching `:core-net`. Dropping telemetry without dropping `:feature-feedback` means removing the "include logs" checkbox yourself (fork `:feature-feedback` or file an issue — it's not currently a config toggle). |
| `:debug-tools` | The Debug Drawer overlay and its `debugImplementation` wiring in `:app`. | Remove the `app/android/src/{debug,release,staging}/.../debug/DebugOverlay.kt` facade files too — they exist only to give the drawer a swap point per build type. |
| `:core-data` (+ `:core-data-hilt`) | DataStore-backed `UserSettings` (theme/dynamic color/notifications/telemetry (opt-out)/consent version) and `:feature-settings`'s persistence. | `:feature-settings` depends on `:core-data`'s `UserSettingsRepository` interface as `api` — you'd need to fork or drop the settings screen entirely, or `exclude(module = "core-data-hilt")` and provide your own `@Binds ... : UserSettingsRepository` (see `core-data-hilt/README.md`). |
| `:core-net` | OkHttp/Retrofit setup, retry/timeout policy, `NetworkMonitor`, the remote feature-flag fetcher, WebSocket support (`io.sanato.appkit.core.net.ws`). | `:core-data` depends on it only for shared `AppResult`/`AppError` types, not for making requests — check that dependency is still meaningful before ripping both out together. `:auth-net-hilt` depends on it too (for the authenticated `OkHttpClient`/`WebSocketTokenProvider` bridge) — dropping `:core-net` means dropping `:auth-net-hilt` first. |
| `:core-auth` (+ `:auth-firebase`, `:auth-net-hilt`, `:feature-auth`) | Login UI (`authGraph()` + `AuthSessionHost` in `AppNavHost.kt`), the "账号"/"WebSocket demo"-adjacent account entry on `HomeScreen` and in `:feature-settings` (`onNavigateToAccount`/`accountSubtitle`), the authenticated HTTP/WebSocket bridge. Login is **not** a startup gate in this template — `MainActivity` only synthesizes consent → home, never touches `:feature-auth` at all; the account entry just branches between `AccountRoute` (signed in) and `AuthGraphRoute` (signed out) at click time. See ADR 0012 for why the capability exists and why it's four modules rather than one; see `feature-auth/README.md` for the (also-supported, opt-in) `AuthEntryViewModel.signInRequired`-based startup-gate pattern, if your fork actually needs one. | Removing these modules means deleting the `isSignedIn`/`accountSubtitle`/`onNavigateToAccount` wiring in `AppNavHost.kt` and the "账号"/"WebSocket demo" rows in `HomeScreen.kt` — leaving them without the modules present is a dead reference, not a silent no-op. If you keep `:feature-settings` but drop login, its `onNavigateToAccount`/`accountSubtitle` params just go back to their `null` defaults — the "账号" row disappears there, no dead reference on that side. |
| `:benchmark` / `:baselineprofile` | Macrobenchmark smoke tests and the baseline profile generator/consumer wiring in `:app` (the `baselineProfile {}` block, the `androidx.profileinstaller` dependency, `app/android/src/release/generated/baselineProfiles/`). | Purely additive to app performance — safe to delete with no functional impact, just lose the startup-time safety net. |
| `:feature-settings` | Settings/about/privacy-policy/terms-of-service/consent/What's New — `settingsGraph()` + `AppEntryViewModel` + `WhatsNewRoute` in `AppNavHost.kt`/`MainActivity.kt`. | Consent gating (`ConsentRoute` as conditional start destination) is wired through `AppEntryViewModel.consentRequired` in `MainActivity.kt` — removing the module without adjusting `MainActivity`'s start-destination logic leaves a dead reference, not a silent no-op. |
| `:feature-feedback` | The feedback page (`feedbackGraph()` in `AppNavHost.kt`) and `FeedbackScreenshotHost` wrapping `setContent`'s content in `MainActivity.kt`. | Its `${applicationId}.feedback.fileprovider` `<provider>`/`<queries>` declarations live in the module's own manifest (merged automatically) — nothing to clean up in `app/android/src/main/AndroidManifest.xml`. |
| `:feature-licenses` | The open-source-licenses page (`licensesGraph()` in `AppNavHost.kt`). | You can also drop the `com.mikepenz.aboutlibraries.plugin` application + `aboutLibraries {}` block from `app/android/build.gradle.kts` once nothing references `R.raw.aboutlibraries` anymore. |

## Adding Room (the module this template deliberately doesn't ship)

The template intentionally has no database — `:core-data` is DataStore Preferences only, sized for settings, not domain data. If you need real persistence:

1. Add a `room` version entry to `gradle/libs.versions.toml` (check the latest stable at the time — this template was built against a specific AGP/Kotlin combination, room's KSP integration moves independently).
2. Either extend `:core-data` (if the data genuinely is user settings/preferences) or create a new module (`:core-database` is a reasonable name) using the same `sanato.android.library` + `sanato.android.hilt` convention plugins `:core-data` already uses.
3. Room's Gradle plugin (`androidx.room`) needs to be applied alongside KSP for schema export — add `ksp(libs.room.compiler)` and set `room { schemaDirectory("$projectDir/schemas") }` so migrations are testable.
4. Follow `:core-data`'s existing pattern: repository interface + impl, `javax.inject` constructor injection (no Hilt annotations on the public API), a `testFixtures` in-memory fake for consumers to use in their own tests.
5. Wire the new module into `:app`'s Hilt graph the same way `:core-data`'s `DataModule` does.

This is a 15-minute addition once you've read `:core-data`'s existing code — the pattern is already there, Room just wasn't worth carrying as a default dependency for a template where a meaningful fraction of forks won't need a local database at all.

## What AGP 10 is expected to remove

Called out here because it's exactly the kind of thing that's invisible until a fork's Renovate PR fails: AGP 9's release notes already mark several things as deprecated-for-removal.

- **`com.android.legacy-kapt`** — kapt compatibility shim. This template already avoids it (Hilt runs on KSP), so nothing to do, but if you added a library that still requires kapt, expect it to stop working entirely on AGP 10, not just warn.
- **Old variant API remnants** (`applicationVariants`/`libraryVariants`/`variantFilter`) — already fully absent from this codebase (`androidComponents.onVariants()`/`beforeVariants()` are used instead in `build-logic`). If a Renovate-updated third-party plugin still calls the old API internally, that plugin — not this template — is what breaks.
- **`proguard-android.txt`** (non-optimize variant) — AGP 9 already disallows it via `android.r8.proguardAndroidTxt.disallowed=true`; this template only ever references `proguard-android-optimize.txt`. Don't add the non-optimize file back if you're debugging R8 issues — disable minification instead (`isMinifyEnabled = false` on a throwaway build type).
- **Non-KTS build scripts** — Groovy DSL support is expected to keep shrinking in convention-plugin-adjacent APIs (`CommonExtension` generics, `androidComponents`). This template is 100% Kotlin DSL already; if you add a module, keep it that way.

When in doubt: `./gradlew :app:dependencies --configuration releaseRuntimeClasspath` (wrapped as `tools/dep-graph.sh`) shows you exactly what's resolving where before you upgrade anything.
