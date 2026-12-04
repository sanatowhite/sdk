<!-- 由 CLAUDE.md 迁移生成（2026-11-04）。OpenCode v2 只加载 AGENTS.md，不读 CLAUDE.md。
     CLAUDE.md 原文件仍在，供 Claude Code 使用；后续修改请两处同步，或只改本文件并停止使用 Claude Code。 -->

# AGENTS.md
This file provides guidance to AI coding agents (OpenCode) when working with code in this repository.

## What this repo is

Two things live in one repo, on purpose, and must stay decoupled:

1. **The SDK: 39 published modules** — `:updatechecker` plus 38 `core-*`/`feature-*`/`im-*`/`-hilt` companion/vendor-backed/`:downloadkit`/`:safemodekit`/`:sdk-bom` modules, all published to JitPack under `com.github.sanatowhite.sdk:<module>:<version>` (see ADR 0008). Real, independently-versioned AARs a consumer `implementation(...)`s — never source they copy and edit. `:updatechecker` in particular keeps zero third-party deps beyond `core-ktx`/`coroutines-android`, zero internal module deps, additive-only public API.
2. **`:logkit`** — a second standalone Android library (multi-threaded, order-preserving, encrypted-and-compressed rolling log SDK; see "The five `:logkit` rules" below). Modeled on `:updatechecker`'s rules but **not currently published** — not part of the `sdkModules` set above (it's young enough that its crypto/format hasn't earned an additive-only-forever freeze yet). If it ever needs to publish, it just joins `sdkModules` like everything else — ADR 0008 retired the old subtree-mirror escape hatch along with the single-artifact coordinate it was protecting.
3. **`:app` + `:benchmark` + `:baselineprofile`** — a fork-able Android app template: Compose + Hilt + Navigation, performance monitoring, wired up entirely from the published SDK modules above (plus `:logkit`) via `project(...)` dependencies (see `docs/adr/` for why `project()` and not the Maven coordinates, even though `:app` lives in the same repo). Someone forks this repo, runs `tools/bootstrap.sh` (a thin forwarder at the repo root; the real script is `tools/bootstrap.sh`), and gets a runnable app.

These two halves are published on **different tag namespaces** (bare semver `*.*.*` for the SDK, `app-v*` for the app) and must never develop a dependency in either direction — an SDK module depending on `:app` would be a `verifyModuleGraph` failure by construction (`:app` isn't in the publishable set).

## Repository layout

**Module-first**: one top-level directory per capability, with that module's own rules at its root
and its two platform halves underneath it. Gradle's root **and** the Swift package's root are the
repository root, so there is no "the Android tree" / "the iOS tree" any more — only
`<module>/android/` and `<module>/ios/`.

```
<repo root>
├── Package.swift            the one SPM package — every target carries an explicit `path:`
│                            (<module>/ios/Sources/<Target>); read docs/ios-architecture.md
├── settings.gradle.kts      every Gradle project carries an explicit `projectDir`
│                            (`:core-net` -> core-net/android); read ADR 0008
├── build.gradle.kts, gradlew(.bat), gradle/, build-logic/, config/, gradle.properties
├── version.properties       the single source of truth for BOTH version axes (app versionCode/
│                            versionName and sdkGroup/sdkVersion) — shared by both halves
├── <module>/                one directory per capability (37 of them):
│   ├── android/             that module's Gradle project (build.gradle.kts, src/, api/, …)
│   ├── ios/
│   │   ├── README.md        the target's contract, machine-checked by tools/check-module-graph.swift
│   │   ├── Sources/<Target>/  and Tests/<Target>Tests/
│   │   └── tools/<Tool>.md  only for executable tool targets
│   ├── README.md            module-level constraints (platform-independent first, then Android)
│   ├── AGENTS.md            directory-scoped rules for agents
│   └── CLAUDE.md
├── app/, benchmark/, baselineprofile/   android/ only — no iOS counterpart
├── checks/consumer-smoke/   a genuinely separate Gradle build (consumer-side verification)
├── demo/ios/                the demo app — a separate SPM package consuming `../..` by path
├── docs/                   cross-module docs: adr/, ios-index.md, ios-usage.md,
│                           ios-architecture.md, ios-agents.md, demo-parity.md,
│                           examples/ios/, templates/
├── tools/                  cross-platform scripts: bootstrap.sh, check-module-graph.swift,
│                           build-test.sh, logkit-keygen.{sh,swift}, run-android-demo.sh,
│                           compare-demo-matrix.sh, dep-graph.sh, new-module.sh
└── .github/, jitpack.yml, lefthook.yml, .gitignore, .gitleaks.toml, renovate.json
```

Nothing under `<module>/android/` may depend on `<module>/ios/` or vice versa, and no SDK module may
depend on `app/`/`demo/`. The only things both halves share are `version.properties`, `docs/`, the
cross-platform `logkit/fixtures/` (the `LKF1` golden vectors — Android and iOS tests read the same
two files), and `tools/`.

Consequences worth knowing before you touch a path:

- **Gradle project names did not change** (`:core-net`, `:app`, …), only `projectDir`. Published
  coordinates, task paths and every documented command keep working.
- **`/ios/` is no longer a package root.** `swift build`, `swift test` and `Package.swift`-relative
  tooling all run from the repository root.
- Adding a module means touching three hand-written lists: `settings.gradle.kts`'s
  `publishableModules`, `build.gradle.kts`'s `sdkModules`, and `tools/bootstrap.sh`'s
  `PUBLISHED_MODULES`. `verifySdkModuleList` compares them; don't let them drift.
- **IM 是自成一棵子树**：`core-im*` / `im-transport-*` / `im-hilt` 只互相依赖，对外只用到
  `AppResult`/`map`/`AppError`/`HttpClientFactory` 四个符号；隔离边界、拆分独立仓库的步骤见
  `docs/im-extraction.md`，面向宿主的接入文档见 `docs/im-usage-android.md` /
  `docs/im-usage-server.md` / `docs/im-usage-ios.md`。

## Commands

**All commands below run from the repository root** — that is where `gradlew`, `settings.gradle.kts`
and `Package.swift` live.

```bash
# SDK-only build (mirrors what JitPack actually runs)
JITPACK=true ./gradlew publishSdkToMavenLocal -Pversion=probe
find ~/.m2/repository/com/github/sanatowhite/sdk -type f | sort   # eyeball the actual published artifact set

# :logkit — not published, but run in isolation the same way (`logkit-guard` CI job)
./gradlew :logkit:test :logkit:apiCheck :logkit-decrypt:test   # decrypt-tool test is the encrypt→decrypt round trip
./gradlew :logkit-decrypt:installDist                          # build the offline decrypt CLI (build/install/logkit-decrypt/bin/logkit-decrypt)
./tools/logkit-keygen.sh --out-dir ~/.logkit-keys            # generate a real keypair (never inside the repo)

# Full template build
./gradlew :app:assembleDebug :app:assembleRelease
./gradlew testDebugUnitTest                          # all modules
./gradlew :updatechecker:test                        # SDK module, run in isolation too
./gradlew lintDebug spotlessCheck verifyModuleGraph  # required PR-check gates
./gradlew verifyRoborazziDebug                        # screenshot baselines (fails if UI drifted)
./gradlew recordRoborazziDebug                        # re-record baselines after an intentional UI change
./gradlew detekt koverHtmlReport                      # advisory only, not gating
./gradlew apiCheckAll                                 # binary-compatibility gate across every SDK module that has one (core-ui + Compose-heavy feature-* + :sdk-bom excluded — see "Compatibility guarantees" below for what that exclusion costs)
./gradlew :updatechecker:apiDump                      # regenerate one module's API snapshot after an intentional (additive) change; :<module>:apiCheck/apiDump works for any module with sanato.api.check applied

# Single test class
./gradlew :core-net:testDebugUnitTest --tests "*.RetryInterceptorTest"

# Baseline profile / benchmark (needs a physical device or API 28+ emulator; NOT reliable on shared CI for numbers)
./gradlew :app:generateReleaseBaselineProfile          # regenerates app/android/src/release/generated/baselineProfiles/*.txt — commit the result, it's a build input
./gradlew :benchmark:connectedBenchmarkAndroidTest      # macrobenchmark smoke test, not a perf gate

# Dependency graph / module boundaries / publish-set consistency
./gradlew verifyModuleGraph                           # fails the build if a module violates the allowed dependency graph below
./gradlew verifySdkModuleList                         # fails if sdkModules (below) drifts from settings.gradle.kts's include list
./gradlew verifySdkBomConstraints                     # fails if sdk-bom's constraint list drifts from sdkModules
./tools/dep-graph.sh :app                            # human-readable dependency tree for one module

# Consumer-side verification — a genuinely separate Gradle build, see checks/consumer-smoke/README.md
(cd checks/consumer-smoke && ./gradlew :app:assembleDebug -PsmokeVersion=probe)   # after publishSdkToMavenLocal -Pversion=probe above
```

JDK must be **17** (not 21, not the system default). If `./gradlew` can't find it locally, `gradle/gradle-daemon-jvm.properties` pins the daemon toolchain; for ad-hoc shell use, `export JAVA_HOME=".../Android Studio.app/Contents/jbr/Contents/Home"` (do not commit this).

SDK levels live in `gradle/libs.versions.toml` only: `compileSdk = 37` plus **two** minor-version keys — `compileSdkMinor = 0` (the default, applies to every module) and `composeCompileSdkMinor = 1` (Android 17 moved to minor SDK versions 37.0/37.1/37.2; compose 1.13's own AAR metadata demands 37.1). This split is not cosmetic: AGP copies a library's `compileSdkMinor` verbatim into its AAR's `minCompileMinorSdk`, which is a **hard floor for whoever consumes the AAR** — a global 1 would make `:updatechecker`/`:logkit`/`:backupkit` consumers upgrade Android SDK just because of a UI component library. The floor is raised only by `sanato.android.library.compose` and `sanato.android.application` (`buildlogic/AndroidCommon.kt`'s `applyComposeCompileSdkFloor`), i.e. structurally, never by a hand-written list. `checks/consumer-smoke/kits` pins the 37.0 boundary with a real build. `targetSdk = 37` is app-side only (`:app`/`:benchmark`/`:baselineprofile`/consumer-smoke); library modules deliberately don't set it (AGP 9 deprecates it there and it follows compileSdk). Rationale and the full API 37 behavior-change audit: `docs/adr/0016-android-17-api-37-upgrade.md`.

## Architecture

### Module graph (enforced by `verifyModuleGraph`, not just convention)

Four tiers, 39 modules (see ADR 0008 for why the shape is what it is; ADR 0012 for the
`:core-auth`/`:auth-firebase`/`:auth-net-hilt`/`:feature-auth` addition; ADR 0013 for
the `:downloadkit`/`:downloadkit-hilt` addition; ADR 0015 for `:safemodekit`; `:core-files` and
`:core-flags` are the assembly-layer pair — a local file repository and a feature-flag/remote-config
facade — added because every forked app was writing both by hand):

```
Tier 1 (capability, zero Hilt, zero glue between each other):
  :core-common    → (nothing)
  :core-init      → (nothing)
  :core-ui        → :core-common
  :core-net       → :core-common   (includes WebSocket support, io.sanato.appkit.core.net.ws)
  :core-data      → :core-common
  :core-telemetry → :core-common, :core-init
  :core-auth      → :core-common   (provider-agnostic; its one implementation is :auth-firebase, a leaf — no :core-auth-hilt, see core-auth/README.md)
  :core-files     → :core-common   (atomic local blob store + versioned ObjectStore + directory migrations)
  :core-flags     → :core-common   (feature flags; the host supplies the remote source AND the cache, so flags never depend on :core-files)
  :core-i18n      → :core-common   (BCP-47 resolution, fallback chain, RTL, explicitly-localized formatting; the applier is the host's)
  :core-im-crypto → (nothing)      (Tier 0: IME1 container, HKDF, AES-GCM, P-256 sign/verify/ECDH; JDK crypto only, committed golden vectors)
  :core-im        → :core-common, :core-im-crypto   (transport-agnostic contracts + engine: models, outbox, dedupe, contiguous syncSeq watermark)

Tier 3 (Hilt assembly — the only tier allowed to glue across Tier-1 boundaries):
  :core-common-hilt    → :core-common
  :core-init-hilt      → :core-init
  :core-data-hilt      → :core-data
  :core-telemetry-hilt → :core-telemetry, :core-init-hilt, :core-common
  :net-telemetry-hilt  → :core-net, :core-telemetry   (the first cross-Tier-1 bridge)
  :telemetry-firebase  → :core-telemetry
  :auth-net-hilt       → :core-auth, :core-net, :core-common   (the second cross-Tier-1 bridge — HTTP Authenticator/Interceptor + WebSocket token provider, one module for both)
  :auth-firebase       → :core-auth   (vendor-backed per ADR 0011 — the only AuthRepository/AuthTokenProvider implementation)
  :im-transport-slack  → :core-im, :core-net   (Slack as a plaintext-free pipe: chat.postMessage + conversations.history polling + control channel)
  :im-transport-feishu → :core-im, :core-net   (Feishu self-built app bot: im/v1/messages send + history polling with second-granularity start_time + uuid idempotency)
  :im-transport-firebase → :core-im, :core-net (RTDB over REST + SSE — zero Firebase SDK; c2s/s2c/cursors + handshake_req/res)
  :im-hilt             → :core-im, :core-im-crypto, :core-net, :core-common   (default bindings; deliberately knows no transport and no :core-auth)

Tier 2 (standard pages — apply Hilt directly themselves, unlike Tier 1):
  :feature-settings → :core-common, :core-ui, :core-data, :core-data-hilt, :core-common-hilt
  :feature-feedback → :core-common, :core-telemetry, :core-ui, :core-common-hilt
  :feature-licenses → :core-ui
  :feature-update   → :updatechecker, :core-ui
  :feature-auth     → :core-common, :core-ui, :core-auth

Tier 0 / other:
  :updatechecker    → (nothing — hard rule, see below)
  :backupkit        → (nothing — format/orchestration/SAF storage all self-contained)
  :backupkit-drive  → :backupkit   (vendor-backed per ADR 0011 — the only RemoteBackupStore implementation)
  :debug-tools      → :core-telemetry
  :downloadkit      → :core-net   (the only *kit module that isn't zero-dependency — see ADR 0013)
  :downloadkit-hilt → :downloadkit, :core-net, :core-common
  :safemodekit      → (nothing — app disguise/safe mode, AndroidX only, see ADR 0015)
  :permissionkit    → (nothing — permission decision state machine + gateways, AndroidX only; the decision logic is pure Kotlin so it is unit-testable without a device)
  :integritykit     → (nothing — runtime self-check: is this binary still signed by us, does the device look rooted. AndroidX-free; the judgement is pure Kotlin behind a SystemProber seam. Report-only — see docs/adr/0018 and its README)
  :sdk-bom          → (pure version constraints, no project() deps at all)

Not part of the published sdkModules set (see "The five :logkit rules" below):
  :logkit         → (nothing — hard rule, same reasoning as :updatechecker)
  :logkit-decrypt → (nothing — pure JVM tool, shares :logkit's format/ source via a Gradle srcDir, not a project() dependency)

:app → all of the above via project(...), plus :logkit directly (:debug-tools does NOT depend on :logkit — see its README's extraContent slot)
:benchmark / :baselineprofile → only via targetProjectPath to :app
```

`:core-ui` never depends on `:core-net`/`:core-data` — a UI component library that can pull in the network stack would slow down every screenshot test and blur where wiring happens. `verifyModuleGraph` also enforces a publish-correctness rule: **a publishable module must not depend on a non-publishable one** (would put an unresolvable coordinate in a published POM). Run `./gradlew verifyModuleGraph` after changing any module's dependencies; it inspects the actual `implementation`/`api` configurations, not just this diagram — and this diagram has to be kept in sync with the map in `build.gradle.kts` by hand (see ADR 0003).

Two sibling drift-checks guard the other hand-written lists this graph depends on: `verifySdkModuleList` (the `sdkModules` array in `build.gradle.kts` vs. which subprojects actually apply `maven-publish`) and `verifySdkBomConstraints` (`sdk-bom`'s constraint list vs. `sdkModules`).

### The iOS half (`<module>/ios/`, one package at the repo root) mirrors the same graph in Swift

The root `Package.swift` is a second, **independent** Swift Package (`SanatoAppKit`, `swift-tools-version:6.0`, **iOS 27.0** deployment target via the `.iOS("27.0")` string form — the typed `.iOS(.v27)` needs tools 6.4, which no CI runner ships yet) whose targets live in each module's own `ios/` directory — every target declares an explicit `path:` (`<module>/ios/Sources/<Target>`), mirroring `settings.gradle.kts`'s explicit `projectDir`. It repeats this module graph 1:1 — `core-common` → `AppKitCommon`, `feature-settings` → `FeatureSettings`, and so on, 24 library targets + 24 XCTest targets (22 module mirrors + the two Tier-3 bridges `AppKitAuthNetBridge` / `AppKitNetTelemetryBridge`, mirroring `:auth-net-hilt` / `:net-telemetry-hilt`), plus one executable tool target `LogKitDecrypt` (`swift run logkit-decrypt`, the counterpart of the Android `logkit/android/tools/logkit-decrypt` CLI — flags, output and exit codes are identical, and no library may depend on it). It shares *rules*, not code: `:core-ui`'s "never depends on net/data", the zero-internal-dependency `*kit` set, "base layers never depend on `Feature*`", and "only additive public API" all carry over; Kotlin/Compose/Hilt become Swift/SwiftUI/protocol-plus-composition-root. Nothing on the iOS side is published (no tag, no registry, no `.podspec`) and it has no dependency edge in either direction with the Gradle build — the two halves only share `docs/`, `version.properties`, `tools/`, and `logkit/fixtures/`.

- **AI entry point for the iOS half: `docs/ios-index.md`.** It is the routing index (one line per target, plus a task table: "I want to change X → read these"); `docs/ios-usage.md` is the host-facing recipe book (network / logging / update / settings / auth / backup / download / safe mode, every snippet runnable), `docs/ios-architecture.md` is the human-facing design doc, and `docs/ios-agents.md` holds the iOS-side rules an agent must know. The per-target contract itself lives at `<module>/ios/README.md` — keep it in sync, because `tools/check-module-graph.swift` fails when a library target has no `<module>/ios/README.md` (or an executable tool has no `<module>/ios/tools/<Target>.md`).
- **`tools/check-module-graph.swift` is the iOS `verifyModuleGraph`.** It reads `Package.swift` through `swift package dump-package` (not regex over the text — the regex version silently passes after someone reorders the file) and fails on illegal edges. Run it after touching `Package.swift`.
- **Cross-platform on-disk formats are locked by committed fixtures, not by good intentions.** `AppKitLogKit` writes/reads Android's published `LKF1` byte for byte; `logkit/fixtures/` holds both directions (Android-written read by Swift, Swift-written read by a Kotlin test), and each side asserts its writer still reproduces the fixture. Change one side's format without regenerating both fixtures and the other side's test fails — that is the mechanism. `AppKitBackupKit`'s container is **not** aligned yet (`SBKI` vs `SBK1`) and the ADR explains why it is a >900-line job.
- **`tools/build-test.sh` runs all three iOS gates** (`swift build`, `swift test`, graph check). `swift test` alone fails on a machine whose `xcode-select -p` points at Command Line Tools (XCTest ships with Xcode only); the script borrows an installed Xcode for that run without changing the machine's selection.
- **Two documented deviations from the Android shape, don't "fix" them**: there are no `-hilt` companions (no DI framework — protocols + a composition root in `docs/examples/ios/`), and `AppKitDownloadKit → AppKitNet` is kept even though iOS's `URLSession` does not need it (kept so the Android↔iOS mapping stays 1:1). See `docs/adr/0017-ios-scaffold-mirroring-the-android-module-graph.md`.
- **iOS work does not need any of the Gradle gates, and Gradle work does not need the Swift gates** — but a change that touches both halves (e.g. a new capability module) needs both, and the ADR plus `docs/ios-architecture.md`'s mapping table updated.

### Every new module ships with its own `CLAUDE.md` + an AI-executable README

This repo defaults to being built for AI consumption first, not just human developers — a convention that predates this rule as informal practice (`:updatechecker/README.md`'s "完整发布步骤(AI 可以直接照抄执行)" section, replicated for `:logkit`) and is now a hard requirement for every new module, published or not:

1. **A per-module `<module>/CLAUDE.md`.** Claude Code auto-loads directory-scoped `CLAUDE.md` files when working inside that directory, so this is the mechanism that gets a future AI session the module's specific gotchas (its convention-plugin choice, its dependency-direction rules, its testing quirks) without that AI having to first rediscover them by reading source or by this root file growing an ever-longer per-module digression. Keep it scoped to what's specific to that module — anything already true repo-wide (JDK version, spotless, the four gate commands) belongs here in the root file, not duplicated in every module's copy.
2. **An AI-executable section in `<module>/README.md`.** Not just a human-oriented description — concrete copy-pasteable commands/steps, explicit exit-code/success criteria, and callouts for "don't do X" design decisions so a future AI doesn't silently "optimize" them away. `:updatechecker/README.md`'s "完整发布步骤" and `:auth-firebase/README.md`'s "为什么这个模块可以带三方依赖" (walking through ADR 0011's four conditions against this module's actual code) are the two shapes to imitate — a runnable recipe, and a reasoning trail for a non-obvious constraint.

Both are checked by hand at PR review time, not mechanically — there is no `verifyModuleDocs` task. When scaffolding a new `core-*` module via `tools/new-module.sh`, fill in both files it generates before considering the module done; for module shapes that script doesn't cover (`feature-*`, `-hilt` companions, vendor-backed leaves), copy the nearest existing module's `CLAUDE.md`/README structure as the starting point rather than writing from a blank page.

### The four `:updatechecker` rules

`:updatechecker` predates the app template, and unlike every other SDK module, has never applied any `build-logic` convention plugin. It now shares the same publish set, tag, and version as the other 24 modules (ADR 0008) rather than being mirrored out separately, but its own four rules are unchanged in spirit:

1. **Zero internal module dependencies** — the general "publishable module must not depend on a non-publishable one" rule from `verifyModuleGraph` applies to every SDK module, but `:updatechecker` is the strictest case: it must have **zero** project dependencies at all, publishable or not.
2. **Zero third-party dependencies beyond `androidx.core:core-ktx` (kept `implementation` — see ADR 0009 on why the `FileProvider` superclass doesn't leak) and `kotlinx-coroutines-android` (kept `api` — a genuine leak via `UpdateDownloader.download(): Flow<...>`).** Don't "helpfully" swap in OkHttp; that forces OkHttp onto every consumer.
3. **Applies only the two purely-additive publishing mix-ins** (`sanato.android.library.published`, `sanato.api.check`), never `sanato.android.library` itself or any other convention plugin. Those two are structurally incapable of injecting a dependency or changing `consumerProguardFiles`/`namespace` — see `SanatoPublishedLibraryConventionPlugin.kt`'s own doc comment for why that's true by construction, not by care. Anything else risks silently changing the published artifact.
4. **Only additions, never removals or signature changes**, to its public API — same `apiCheck` gate every other non-Compose-heavy SDK module now has (`sanato.api.check`, ADR 0009), just applied here first. Java bytecode target stays 11 for **every** published module now (not just `:updatechecker` — see the Java version note below), since consumers may still be on older AGP.

If you touch anything under `updatechecker/android/`, run `./gradlew :updatechecker:test :updatechecker:apiCheck` before anything else.

### The five `:logkit` rules

`:logkit` is the second standalone module, modeled on `:updatechecker`'s four rules plus one specific to what this SDK is:

1. **Zero internal module dependencies.** Same enforcement as `:updatechecker` (`verifyModuleGraph`'s `allowedProjectDeps` maps it to `emptySet()`), for a different reason: it's not protecting a publish pipeline (this module isn't published yet) — it's a candidate for the ADR-0008 subtree-mirror path, and the mirrored single-module repo has no `:core-common` to depend on.
2. **Zero third-party dependencies** — JDK + `android.*` framework only (`javax.crypto`, `java.security`, `java.util.zip`, `android.util.Log`). No Tink, no BouncyCastle, no OkHttp. The HKDF implementation is hand-rolled specifically because of this rule — see `logkit/android/src/main/java/io/sanato/logkit/format/Hkdf.kt` and the risk notes in `logkit/android/README.md`.
3. **No convention plugin.** Same reasoning as `:updatechecker` — a `sanato.android.library` convention plugin would silently add Compose/testFixtures/packaging excludes that change the module's shape.
4. **Additive-only public API**, mechanically enforced by its own copy of the `apiDump`/`apiCheck` javap-based tasks (deliberately duplicated from `updatechecker/android/build.gradle.kts` rather than shared via `build-logic` — sharing would violate rule 3 and the subtree-mirror path).
5. **It is a pipeline, not a detector.** `:logkit` never installs a `Thread.UncaughtExceptionHandler`, never runs an ANR watchdog, never registers a `ContentProvider`, never reads `UserSettings`/DataStore. Crash/ANR/jank *detection* is `:core-telemetry`'s job; `:core-telemetry` writes into `:logkit` through the app-level bridge described below, not the other way around. This is what keeps its public API frozen-small and keeps `CrashRecorder` as the repo's only crash handler.

If you touch anything under `logkit/android/` or `logkit/android/tools/logkit-decrypt/`, run `./gradlew :logkit:test :logkit:apiCheck :logkit-decrypt:test` before anything else — the last one is the real encrypt-in-`:logkit` → decrypt-in-tool round trip and is the only thing that catches format drift.

**Two-channel bridge to `:core-telemetry`** (`app/android/src/main/kotlin/io/sanato/apptemplate/logging/`): `LogKitTelemetry` is bound `@IntoSet Telemetry` and gets every `startup`/`frame`/`networkRequest`/`crash`/`anr`/`screenView`/`event` signal for free — zero `:core-telemetry` changes needed. The only signals `Telemetry` structurally can't carry are handled by `:core-telemetry`'s own `DiagnosticLogSink` interface (mirrors `:core-net`'s `NetworkMetricsSink` pattern so `:core-telemetry` still doesn't depend on `:logkit`): the crash handler (`CrashRecorder.install(context, logSink)` — a defaulted constructor param, not a mutable static, because the call site in `AppTemplateApp.attachBaseContext` is already hand-written and Hilt doesn't exist yet) and the ANR trace bytes (`AnrExitInfoReaper.readAnrTrace()` — a separate, non-consuming method; `reapNewAnrExits()` itself is destructively consuming and must have exactly one caller per launch, see its KDoc).

### DI boundary

`core-*` (Tier 1) modules only use `javax.inject` annotations — no Hilt, no `@Module`/`@Component` anywhere. Default Hilt wiring for each one lives in a separate published `-hilt` companion module (`core-common-hilt`, `core-init-hilt`, `core-data-hilt`, `core-telemetry-hilt`, `net-telemetry-hilt`, plus `telemetry-firebase`) — this split exists because Hilt's `@Module @InstallIn(...)` installs unconditionally the moment its declaring module is on the classpath **and has itself run `hilt-compiler`**; see `docs/adr/spike-0000-hilt-library-module-aggregation.md` for the empirical spike behind that claim, and ADR 0008/0004 for the full reasoning. `:core-auth` is the one Tier-1 module that deliberately breaks this pattern — it has no `:core-auth-hilt` companion, because it has only one real implementation (`:auth-firebase`) and the Hilt bindings live directly there instead of in a separate near-empty shim (see `core-auth/README.md`). Tier-2 `feature-*` modules apply Hilt directly themselves (their Route composables require it). `:app/di/` still exists, but now only for genuinely app-specific bindings (the `@Binds @IntoSet` initializer entries in `InitializerModule.kt`) — everything reusable moved into a `-hilt` module. This split means a consumer can take a capability module's Hilt wiring or `exclude()` it and provide their own binding (documented per-module in each `-hilt` module's README), without dragging Hilt onto the capability module itself.

### `Telemetry` abstraction (`:core-telemetry`)

- Collectors never self-register (`AppInitializers` in `:app` drives startup order explicitly, split into `@Eager`/`@Deferred`), except the crash handler and cold-start timer, which must run in `attachBaseContext`, before DI exists.
- Never call a `Telemetry` backend from inside the crash handler itself — that double-reports (fatal + non-fatal). The handler only writes a small file synchronously; the actual report happens on next launch.
- `Set<Telemetry>` must have an explicit `@Multibinds` binding (`core-telemetry-hilt`) — Hilt treats an empty set as a compile error otherwise. Firebase is `:app`'s default backend now (unconditional `implementation(project(":telemetry-firebase"))`, no feature flag — see ADR 0006/0008), but the `@Multibinds` requirement is what still makes "zero *other* backends registered" a valid, compiling empty-set-minus-one rather than a Hilt error. Same pattern for `Set<AppInitializer>` in `:core-init-hilt`'s `AppInitializerModule`.
- Do not initialize anything via `androidx.startup` — it registers its own `ContentProvider`, which pollutes the exact cold-start window this module measures. Same reasoning is why `AnrCheckInitializer` reads the ANR trace bytes (`readAnrTrace`, up to 64 KiB) on a background thread, never inline on the `@Eager` main-thread path.
- ⚠️ Dagger multibinding `Set`s have **no contractual iteration order** — in practice a `LinkedHashSet` built in `@Binds` declaration order, but that's an implementation detail. `AppInitializers.runEager`/`runDeferred` do not, and must not, come to depend on intra-group order; if you ever need that, switch to `@IntoList` + an explicit index qualifier rather than assuming the `Set` will keep behaving.
- `Debug.MemoryInfo` sampling happens only at specific lifecycle moments, never on a timer — it's expensive and rate-limited by the OS on API 29+.

### The two demos are gates, not showcases

`docs/demo-parity.md` is the shared spec: four tabs (`Capabilities` / `Components` / `Screens` / `Diagnostics`), one matrix row per module, three status words, and a `capability-matrix.json` both platforms write. The iOS demo is a **separate SPM package** (`demo/ios`, consumed by path) and must never be added to `Package.swift` or the graph script; the Android demo is `:app`.

Both scripts exit non-zero when any row is `FAIL`:

```bash
./demo/ios/run-demo.sh                  # build → install → 4 tabs → screenshots → matrix table
./tools/run-android-demo.sh                # same, on an emulator/device
./tools/compare-demo-matrix.sh ios.json android.json   # rows only on one side / status differs
```

The matrix is why the demos exist: it is the only place where all 30+ modules are exercised against a real host, which is how a `Downloader` that reported a truncated transfer as `.completed` was found. A `SKIPPED` row must state its reason (`needs live firebase project`), never disappear silently.

### Feature flags

`:core-flags` owns this. `sealed class Flag<T>` values (`BoolFlag`/`IntFlag`/`StringFlag`/`EnumFlag`) declared by the host, plus a `Flags` facade. Priority: **`LocalOverride (debug only) > Remote > Cache > Default`**. Two rules worth knowing before changing it: the host supplies both the remote `FlagSource` **and** the `FlagCache` (a `:core-files` `ObjectStore` adapter is the intended one) — `:core-flags` deliberately does not depend on `:core-files`, so reading one flag never drags in the file repository; and a value whose type does not match the flag (a String for a `BoolFlag`) falls through to the next layer and is recorded as a diagnostic, never coerced and never thrown. The registry is **not** an enum and **not** a global mutable map.

A release build must be structurally incapable of honouring a local override: `FlagsConfig(debugOverridesEnabled = false)` makes `setLocalOverride` fail loudly, and the recommended wiring binds a debug-only `FlagCache` with the overrides in it.

### Build-logic

`build-logic/convention` is a composite build of Gradle precompiled script plugins (mostly `.gradle.kts`, with `:app`'s specific one written as a class-based plugin — see `SanatoAndroidApplicationConventionPlugin.kt` — since it needs to parameterize signing/build types/applicationId in one place). AGP 9's built-in-Kotlin model means **no module applies `org.jetbrains.kotlin.android`** — Kotlin is a runtime dependency of AGP, not a plugin you apply. Compose still needs its own compiler plugin applied explicitly (`org.jetbrains.kotlin.plugin.compose`); built-in Kotlin does not replace it.

Two of these plugins are pure additive mix-ins for publishing, not full library-module conventions: `sanato.android.library.published` (`maven-publish` + release single-variant + sources jar + POM metadata + group/version from the repo-root `version.properties`) and `sanato.api.check` (`apiDump`/`apiCheck` tasks backed by `ApiSnapshotTask.kt`, a real incremental `DefaultTask`). Both are structurally incapable of adding a dependency or touching `defaultConfig`/`consumerProguardFiles` — that's the whole reason `:updatechecker` can apply them without violating its "no convention plugin" rule (see above). `:logkit` deliberately does **not** apply either — it isn't part of the published set (see "The five `:logkit` rules"), `sanato.android.library.published` wiring publishing it doesn't need doesn't make sense to apply, and its own hand-rolled `apiDump`/`apiCheck` tasks (`logkit/android/build.gradle.kts`) are a duplicate of the pre-`sanato.api.check` javap approach, kept independent on purpose per rule 3 below.

### Compatibility guarantees, and where they stop

`apiCheckAll` covers **32 of the 39** published/relevant modules. The gap is deliberate and
documented, not an oversight, but it is a real risk that should be named rather than implied:

| Module | Snapshot | Why / what it costs |
|---|---|---|
| 32 modules | yes | `:<module>:apiCheck` fails on any removal or signature change. |
| `:core-ui`, `:feature-settings`, `:feature-feedback`, `:feature-licenses`, `:feature-update`, `:feature-auth` | **no** | javap cannot see Compose stability/recomposition contracts, so a javap snapshot would be a half-truth that also breaks on every Compose bump. Cost: **these six published AARs can lose or change a public symbol without any gate firing.** If that becomes unacceptable, the answer is a Compose-aware checker (metalava), not a javap snapshot bolted onto them. |
| `:logkit` | yes (hand-rolled) | Duplicated from `:updatechecker`'s javap approach on purpose — applying `sanato.api.check` would violate its "no convention plugin" rule. Caveat: **javap cannot see Kotlin `internal`**, so a public→internal narrowing is invisible to the snapshot. `safemodekit`'s visibility is guarded by a `kotlin-reflect` test for the same reason; `:logkit` has no equivalent guard. |
| `:sdk-bom` | n/a | Constraint-only, no code. |

⚠️ **A snapshot deletion is not automatically a public API break.** The snapshots are javap
output, and javap cannot see Kotlin `internal` — those types are bytecode-`public` and are
listed. So `downloadkit`'s `TaskMetadata` / `TaskStore(File)` deleting lines from
`downloadkit.api` when an internal data class gains a field is expected, not a break. Check
the Kotlin visibility before panicking. The same blindness has a worse direction: narrowing a
public declaration to `internal` changes nothing in the snapshot at all, which is why
`safemodekit` guards its two deliberately-public classes with a `kotlin-reflect` test.

Consequence for CI: `api-snapshot-guard` cannot tell the two apart either, so a PR that
legitimately churns an `internal` data class will need the `api-change` label even though no
public symbol moved. That is the fail-closed direction — one human click, not a silent break.

Two gates keep the "additive only" promise honest:

- **`api-snapshot-guard`** (CI, `pr-check.yml`) diffs `*/api/*.api` against the **base branch**
  and rejects removed lines unless the PR carries the `api-change` label. Without it,
  `:<module>:apiCheck` is vacuous for the one case it exists to prevent: a PR may edit the
  public signature *and* regenerate the snapshot, and `apiCheck` compares against the tree
  it just changed.
- **`verifyModuleGraph`** (in the Gradle build) also enforces that a publishable module never depends on
  a non-publishable one, which is the other way a published POM can become unresolvable.

### Spotless and Kover treat `:logkit` differently from `:updatechecker`

Root `build.gradle.kts` excludes `updatechecker/**` from spotless (avoiding a one-time reformat diff on already-published source) but does **not** exclude `logkit/**`/`tools/**` — `:logkit` is new code, so there's no churn to avoid, and it should be ktlint-clean from the first line. Both modules are excluded from the Kover aggregation for the same reason: aggregation requires applying the Kover plugin to the module, which would violate "no plugins beyond `com.android.library`."

### Debug-only code, zero release residue

`:debug-tools` is `debugImplementation` only, with `app/android/src/{debug,release,staging}` facade files providing the same `@Composable` entry point (`DebugOverlay`) — release/staging's version is an inline no-op. CI's `release-smoke` job asserts via `apkanalyzer dex packages` that no debug-only symbols leak into the release APK; don't rely on `debugImplementation` alone without that check.

### Signing

`android.enableR8.fullMode` stays default (full mode). Debug/staging/release use different `applicationId` suffixes (`.debug`, `.staging`, none) so all three can be installed side by side on one device — this is what makes the update-check flow testable locally. Missing `keystore.properties` degrades to debug signing with a build-time warning rather than failing — don't make that a hard error, forks need `assembleRelease` to work out of the box.

That tolerance is **opt-out for releases only**, via two Gradle properties that `.github/workflows/release.yml` sets and local builds don't:

| Property | What it turns from silent-warning into hard-failure | Why it exists |
|---|---|---|
| `-PrequireReleaseSigning` | Release signing material missing/unreadable. | `store.file` used to be `../release.keystore` while the keystore was written to the repo root, so `rootProject.file()` resolved one directory too high, `Signing.kt` warned, and **every tagged release shipped signed with a fresh ephemeral debug key** — uninstallable as an update, while `apksigner verify` happily passed. The workflow additionally asserts the signer certificate is not `CN=Android Debug`. |
| `-PrequireRecipientKeyRotation` | `:logkit` still using the template's throwaway recipient public key. | Its private half is committed at `logkit/android/keys/debug-private-key.pem`, so a fork that forgets `tools/logkit-keygen.sh` encrypts every user's logs to a key anyone with this repo can decrypt. Gate: `:app:verifyRecipientKeyRotation`. |

Both are also enforced in `tools/bootstrap.sh` (as loud warnings plus a hard stop if it is
about to stage an unignored `keystore.properties`) so a fork meets them before its first tag.

Secret scanning is a required CI job (`secret-scan`, `gitleaks detect` over **full history**).
`.gitleaks.toml` disables the `generic-api-key` rule on purpose — it matched parameter names,
`Sec-WebSocket-Key:` headers and markdown table rows, and keeping it green would have forced
exactly the mistake the previous config made: broad **path** allowlists (`app/android/proguard-rules.pro`
and whole-file entries for two paths holding real key material). Every allowlist entry is now
`^…$`-anchored to one exact firmware file. Real PEM keys are still caught by the `private-key`
rule — that is what flagged `logkit/fixtures/golden-p256-private-key.pem`.

### Testing

- Robolectric is pinned to API 35 in `robolectric.properties` (API 36 needs JDK 21; this repo standardizes on JDK 17). Existing `@Config(sdk = [34])` annotations on specific test classes take priority and should not be "cleaned up" to match the default.

- **Every defect fix is TDD: RED → GREEN → prove it.** Write the test first, watch it fail against the unfixed code, then fix. When the fix is in, mutate it back (revert the one line) and confirm the test goes red again — a regression test that passes against the broken code is worse than no test, because it claims coverage it does not have. Two concrete cases from this repo's own history: a `Retry-After: 3600` test that was renamed away from "is not capped" because it had encoded the bug as a spec, and a download test that declared `bytesDownloaded = 19` for an 18-byte file, which skipped the very branch it was meant to exercise.
- **A new invariant needs a test, or it is a wish.** When a module's rule cannot be tested (no seam, needs a real device, needs a platform that will not compile on macOS/CI), say so explicitly in the module doc under "coverage gaps" rather than writing a test that does not actually exercise it.
- **Do not add a test-only production seam without a reason**; prefer injecting an existing seam. Test-only dependencies are fine when the platform's own test doubles cannot express the case (e.g. `io.mockk` in `:updatechecker`, because Robolectric's `ShadowDownloadManager` always returns the row it recorded on enqueue and therefore cannot express "the row disappeared") — but the dependency is `testImplementation` only, never in the AAR/POM, and the reason goes in the module's build file next to it.
- Roborazzi screenshot baselines are recorded in CI only (`screenshot-record.yml`, manual trigger), never locally — local machine's font rendering differs from the CI container's.
- `release-smoke` (assembleRelease) is a **required** PR check, not optional — the R8 + `kotlinx.serialization` keep rules for Retrofit and the type-safe Navigation routes only break in a minified build; debug builds hide this class of bug completely.

### Bootstrap script (`tools/bootstrap.sh`)

Renames `io.sanato.apptemplate` → the fork's own applicationId everywhere (packages, `namespace`/`applicationId` — including the one hardcoded in `SanatoAndroidApplicationConventionPlugin.kt`, which is why `build-logic/` is **not** excluded from the Step 2 text sweep, only from Step 1's directory move, which has nothing to rename there anyway — manifest, proguard, `google-services.json`, baseline profile JVM descriptors, docs). It is designed so that `io.sanato.apptemplate` diverges from every published module's namespace at the third path segment — `io.sanato.updatechecker` (the standalone SDK), `io.sanato.appkit.*` (all 18 other SDK modules — see ADR 0008), and `io.sanato.logkit` (not published, protected the same way — see `UNPUBLISHED_PROTECTED_MODULES` in the script). The replacement token is always three segments, so even if a path-exclude glob were wrong, no protected module could be accidentally rewritten; `PUBLISHED_MODULES` (must match the root `build.gradle.kts` `sdkModules` list) plus `UNPUBLISHED_PROTECTED_MODULES` (currently just `logkit`) also carry an explicit per-module `git status --porcelain` assertion as defense in depth, not reliance on the token happening to be absent. `version.properties` (repo root, read through `../version.properties` from the Android build) is updated line-by-line (`versionCode=`/`versionName=` only via `perl -pi`), never overwritten wholesale — that file also carries `sdkGroup=`/`sdkVersion=` (ADR 0008), which a full-file overwrite would silently delete and break every module applying `sanato.android.library.published`. Any assertion failure inside the script rolls back via `git reset --hard HEAD && git clean -fd` on the branch being abandoned, then switches back to `main` and deletes the branch — `git switch` alone does not discard staged changes made on the branch you're leaving.

`:logkit` adds one more fork-checklist step that isn't mechanical: `tools/logkit-keygen.sh` generates a fresh keypair and the new public key has to be pasted into `BuiltInRecipientKey.kt` by hand, then `logkit/android/keys/debug-private-key.pem` deleted. A fork that ships the template's committed debug key is encrypting its users' logs to a key the template author can also decrypt — `tools/bootstrap.sh` cannot detect or enforce this, so it's called out loudly in `TEMPLATE.md`'s fork checklist and in `logkit/android/keys/README.md` instead.

Test changes to this script only inside an isolated clone/copy in a scratch directory, never against this working tree — and test against the repo's actual **current** state (including uncommitted changes, if any), not just the last commit, since a plain `git clone` from local `HEAD` silently skips whatever hasn't been committed yet.
