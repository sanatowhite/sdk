# app-template + SDK (Android **和** iOS)

> 仓库原名 `android-app-template`。Android 半边仍然叫这个名字（`bootstrap.sh`、tag 命名、JitPack 坐标都没变），
> 但从 iOS 镜像落地之后，这个仓库是**一条共享规则、两套语言实现**的 SDK。
>
> **布局：功能模块优先。** 每个能力一个顶层目录，模块自己的约束在模块根，平台在下面：
> `<module>/android/` 与 `<module>/ios/`（例如 `core-net/android/` + `core-net/ios/`）。
> Gradle 根和 Swift 包的根都是仓库根——`gradlew` 与 `Package.swift` 就在这一层。
> 44 个模块目录中 24 个同时有 `android/` 和 `ios/`；剩下 20 个（`app`、`benchmark`、`baselineprofile`、
> `*-hilt` 系列、`sdk-bom`、`debug-tools`、`telemetry-firebase`、`auth-firebase`、`backupkit-drive`，
> 以及 IM 的六个 `:core-im*`/`:im-transport-*`/`:im-hilt`）只有 Android。

**Android 半边**：A fork-able Android app template: Compose + Hilt + Navigation, in-app update checking, performance monitoring (startup/jank/crash/ANR/memory/network), and a standard set of pages (settings, about, consent, feedback) — with a CI release pipeline already wired up. Fork it, run one script, get a runnable app.

Every `core-*`/`feature-*` capability behind that app — plus `:updatechecker`, in-app update checking — is **also** published independently to JitPack as a real Maven coordinate under `com.github.sanatowhite.sdk:<module>:<version>`. `implementation(...)` one coordinate and get working functionality; never copy our source, never edit it in place. The app half and the SDK half share this one repo but publish on **different tag namespaces** (bare semver `*.*.*` for the SDK, `app-v*` for the app) and never depend on each other in either direction — see `docs/adr/0008-sdk-publishing-architecture.md` for the full reasoning.

> **Old coordinate deprecated.** `com.github.sanatowhite:version-check-sdk` (this repo's former name and `:updatechecker`'s former standalone coordinate) is frozen — the `v1.0.0`/`v1.0.1`/`v1.0.2` tags backing it have been deleted (a deliberate later call, made after weighing JitPack's permanent build cache against not wanting a stale coordinate hanging around indefinitely), so it no longer resolves for anyone not already using a cached copy. There is no migration bridge to the new coordinate; consumers on the old one need to switch explicitly.

A second standalone module, `:logkit`, adds encrypted, compressed, order-consistent rolling log capture (with crash/ANR stack traces written in by `:core-telemetry`) — see `docs/adr/0010-logkit-pipeline-vs-apm-detection.md` for why detection and logging are split across two modules. It is **not** part of the published `sdkModules` set yet (see CLAUDE.md's "five `:logkit` rules") — copy the module directory to use it standalone.

## iOS 半边（`<module>/ios/`）

iOS 侧是同一套模块图的 Swift 镜像（24 个 library target + 24 个 XCTest target + 1 个 `logkit-decrypt` 可执行工具），
**不发布**：宿主按路径/源码引用（`Package.swift` 示例见 [`docs/ios-usage.md`](docs/ios-usage.md)）。它和 Gradle 构建
零耦合——删掉任何一个 `<module>/ios/` 都不影响 Android 的任何一行，反之亦然；两半只共享 `docs/`、
`version.properties`、`tools/` 和跨平台的 `logkit/fixtures/`。

三条入口，按你是谁挑：

- **接进 app、写业务代码** → [`docs/ios-usage.md`](docs/ios-usage.md)（网络/日志/更新/设置/登录/备份/下载/安全模式，逐条可抄）
- **改这个包本身（AI 会话首选）** → [`docs/ios-index.md`](docs/ios-index.md)（20 份模块文档的索引 + 任务路由表）和 [`docs/ios-agents.md`](docs/ios-agents.md)（铁律与工具链陷阱）
- **想跑起来看一眼** → `./demo/ios/run-demo.sh`（装进模拟器、四个 tab 各截一张图）

```bash
./tools/build-test.sh                    # build + test + 模块图，一条命令（在仓库根跑）
```

`swift test` 需要 Xcode 提供的 XCTest（Command Line Tools 没有），脚本会自己借；iOS 27.0 是部署目标。

## I want the whole template

```bash
git clone <your-fork-url>
cd android-app-template
./tools/bootstrap.sh com.yourcompany.yourapp "Your App Name"
```

This renames the `io.sanato.apptemplate` namespace to your own applicationId everywhere (packages, `namespace`/`applicationId`, manifest, proguard rules, `google-services.json`, baseline profile descriptors, docs), resets the version to `0.1.0`, renders your own `README.md`, runs a smoke test, and self-deletes. Review the resulting branch's diff before merging to `main`.

Then see:

- **`CLAUDE.md`** — commands, module graph, and the constraints future changes need to respect.
- **`TEMPLATE.md`** — post-fork checklist, a per-capability removal guide, a 15-minute recipe for adding Room, and what to expect from AGP 10.
- **`docs/adr/`** — why the build is shaped the way it is (AGP 9 built-in Kotlin, the SDK-publishing architecture, the module topology, the `api()`/`implementation` judgment rule). iOS 侧另见 ADR 0016/0017。
- **`docs/ios-index.md`** — iOS 的模块文档索引（每个 target 的契约在 `<module>/ios/README.md`，机检齐全）；宿主手册是 `docs/ios-usage.md`，架构与差异清单是 `docs/ios-architecture.md`。
- **IM 接入** — [`docs/im-usage-android.md`](docs/im-usage-android.md)（Android 宿主，逐条可抄）、
  [`docs/im-usage-server.md`](docs/im-usage-server.md)（服务端契约与实施清单）、
  [`docs/im-usage-ios.md`](docs/im-usage-ios.md)（iOS 现状：未实现，契约与移植清单）、
  [`docs/im-extraction.md`](docs/im-extraction.md)（模块隔离边界与拆分独立仓库的步骤）。

## I just want one (or a few) capabilities

Every module below is an independently versioned Maven coordinate — `implementation(...)` any subset you want, mix and match freely. Add the BOM to stop writing per-module version numbers:

```kotlin
dependencies {
    implementation(platform("com.github.sanatowhite.sdk:sdk-bom:1.0.0"))

    implementation("com.github.sanatowhite.sdk:core-ui")
    implementation("com.github.sanatowhite.sdk:core-data")
    implementation("com.github.sanatowhite.sdk:feature-settings")
    // ... any other module, no version number needed once the BOM is applied
}
```

| Module | What it is | Notes |
|---|---|---|
| [`:updatechecker`](updatechecker/android/README.md) | In-app update check → download → SHA-256 verify → install. Zero third-party dependencies beyond `core-ktx`/`coroutines-android`. | Zero internal dependencies — usable completely on its own. |
| [`:backupkit`](backupkit/android/README.md) | Self-describing encrypted backup container format (SBK1) + zip packaging + upload/snapshot/restore orchestration + a GMS-free SAF `RemoteBackupStore`. Read-only legacy decoder for three prior formats. Zero third-party dependencies beyond `coroutines-android`. | Zero internal dependencies. Passphrase is fully host-injected — the SDK never manages key material sourcing. |
| [`:backupkit-drive`](backupkit-drive/android/README.md) | Google Drive REST v3 `RemoteBackupStore` implementation + GMS Authorization API wrapper. | Depends on `:backupkit`. Vendor-backed module (see its README's "为什么这个模块可以带三方依赖" and ADR 0011) — no GMS type ever appears in its public signatures. |
| [`:logkit`](logkit/android/README.md) | Multi-threaded, order-consistent, compressed-and-encrypted rolling log SDK (5MB budget, oldest-first eviction) + an offline decrypt CLI (`logkit/android/tools/logkit-decrypt`). Zero third-party dependencies. | **Not** in the published `sdkModules` set (see CLAUDE.md's "five `:logkit` rules") — copy the module directory; run `tools/logkit-keygen.sh` and swap the built-in public key before shipping anything real. |
| [`:core-common`](core-common/android/README.md) | Shared result/UI-state types, coroutine dispatcher qualifiers, `AppBuildInfo`. | Depended on by almost everything else; depends on nothing. |
| [`:core-init`](core-init/android/README.md) | `AppInitializer`/`AppInitializers`/`FirstFrame` startup orchestration, framework-agnostic. | Pairs with `:core-init-hilt` for a ready-to-use `Application` base class. |
| [`:core-ui`](core-ui/android/README.md) | M3 theme (dynamic color), spacing tokens, loading/empty/error state components, page scaffolding. | Only depends on `:core-common`. No `apiCheck` (Compose compiler version drift is noise — see ADR 0009). |
| [`:core-net`](core-net/android/README.md) | OkHttp/Retrofit setup, retry policy, `NetworkMonitor`, `safeApiCall` error wrapping. | Only depends on `:core-common`. |
| [`:core-data`](core-data/android/README.md) | DataStore Preferences-backed user settings (theme, notifications, telemetry (opt-out), consent version). | Interface-only (`UserSettingsRepository`); pair with `:core-data-hilt` for the default DataStore implementation. |
| [`:core-telemetry`](core-telemetry/android/README.md) | Startup timing, jank (JankStats), crash/ANR capture, memory sampling, behind a pluggable `Telemetry` abstraction. | Only depends on `:core-common`/`:core-init`. Firebase backend is a separate, optional module. |
| [`:core-auth`](core-auth/android/README.md) | Provider-agnostic login interfaces — `AuthRepository`/`AuthUser`/`AuthState`/`AuthError`/`AuthTokenProvider` for email+password, Google, Apple, and phone-SMS-code sign-in. | Only depends on `:core-common`. No `:core-auth-hilt` companion — its one implementation (`:auth-firebase`) provides the Hilt bindings directly (see ADR 0012). |
| [`:core-files`](core-files/android/README.md) | Atomic local file repository — `FileStore` (temp+rename writes, path-traversal-proof keys, size caps), a versioned `ObjectStore<T>` JSON envelope that refuses a *newer* schema, and `DirectoryMigrator` for ordered, retry-on-next-launch storage migrations. | Only depends on `:core-common`. No encryption (that's `:logkit`) and no caching layer — it is the "where do my bytes live" module every forked app was writing by hand. |
| [`:permissionkit`](permissionkit/android/README.md) | Permission facade — a pure decision state machine (`NotDetermined/Denied/DeniedPermanently/Restricted/Limited/Unsupported` → `Request/ShowRationaleThenRequest/OpenSettings/DoNothing`) plus a coordinator that **never calls `request()` when the decision is `OpenSettings`**, and AndroidX gateways for camera/microphone/photos/notifications. | Zero internal dependencies (Tier 0), AndroidX only. The decision logic is pure Kotlin, so it is unit-tested without a device — that is the point, because "permanently denied treated as askable again" is the bug this module exists to prevent. |
| [`:core-i18n`](core-i18n/android/README.md) | In-app language: BCP-47 parsing + fallback chain (override > system > default, never returning an unsupported tag), RTL detection, and formatting that takes an explicit locale instead of the process default. | Only depends on `:core-common`. The host supplies the persistence (`LanguageStore`) and the applier; the module knows nothing about Activities or Compose. |
| [`:core-im-crypto`](core-im-crypto/android/README.md) | IM 的加密带：`IME1` 信封容器（AES-256-GCM 正文 + 双向 `DSK` 包裹 `CEK`）、HKDF-SHA256、P-256 签名/验签/ECDH、握手 transcript 规范化、`ImDeviceKeyStore` 接缝 + committed golden vectors。 | 零内部依赖、零三方运行时依赖（只用 JDK `javax.crypto`/`java.security`）——所以它能在纯 JVM 网关里复用，也能被 iOS 按 fixtures 逐字节对齐。不含 `IMA1` 附件帧（Phase 3）。 |
| [`:core-im`](core-im/android/README.md) | 与承载无关的客户端契约 + 引擎：Builder 模型、`ImError`、四个接缝（`ImTransport`/`ImStore`/`ImSealer`/`ImSessionProvider`）、wire envelope codec、`ImHandshake`（DIK + enrollment code，无 App Auth）、`ImSessionCoordinator`、`DefaultImClient`（串行 outbox + `clientMessageId` 幂等 + 去重 + 只 ack 连续 `syncSeq`）。 | depends on `:core-common` + `:core-im-crypto`。不认识任何 transport、不做网络 I/O；`events` 只发瞬态信号，正文走 store。默认 `InMemoryImStore` 不持久化（重启重拉）。 |
| [`:im-transport-slack`](im-transport-slack/android/README.md) | Slack 当纯管道：`chat.postMessage` 上行 + `conversations.history` 轮询下行 + 专用控制频道做 enrollment/握手；metadata 幂等（Slack 忽略 `client_msg_id`）。 | depends on `:core-im`（`api`）/`:core-net`（`implementation`）。`xoxb-` 进 APK 只允许单人私有 workspace 自用，**严禁对外分发**；轮询 ≥5s，编辑检测是已知缺口。 |
| [`:im-transport-feishu`](im-transport-feishu/android/README.md) | 飞书（Lark）自建应用 bot 当纯管道：`POST /im/v1/messages` 上行 + `GET /im/v1/messages`（`start_time` 秒级 + `message_id` 去重）轮询下行 + 专用会话做 enrollment/握手；`uuid` 幂等、`tenant_access_token` 2h 缓存提前 5 分钟刷新。 | depends on `:core-im`（`api`）/`:core-net`（`implementation`）。`app_secret` 进 APK 只允许单人私有租户自用，**严禁对外分发**；轮询 ≥1s（生产 5s+），编辑检测是已知缺口。国内可直连，但 `.feishu.cn` 与海外 `open.larksuite.com` 的 base URL 不同（v1 固定前者）。 |
| [`:im-transport-firebase`](im-transport-firebase/android/README.md) | Firebase RTDB 当无域名中转：`c2s`/`s2c`/`cursors` 路径 + `handshake_req/res` 控制节点 + 可部署的 Security Rules。用 **纯 REST + SSE**，零 Firebase SDK。 | depends on `:core-im`（`api`）/`:core-net`（`implementation`）。每个设备只持自己的 Firebase ID Token，Service Account 只在服务端；**Firebase 官方不支持中国大陆**，只用于海外。 |
| [`:im-hilt`](im-hilt/android/README.md) | IM 引擎的 Hilt 装配：`ImStore`/`ImSealer`/`ImLogger`/`ImClient`/`ImSessionCoordinator` 默认绑定、`@ImScope`、`ImError.toAppError()`。 | 刻意不认识任何 transport、不依赖 `:core-auth`——宿主一行 `@Binds` 选承载，`SessionScopedStore` 的绑定留在 `:app`。默认 `InMemoryImStore`。 |
| [`:core-flags`](core-flags/android/README.md) | Feature flags / remote config — `Flag<T>` declarations + a `Flags` facade with `LocalOverride (debug) > Remote > Cache > Default`, type-mismatch fall-through with diagnostics, and a failed refresh that never blanks the current values. | Only depends on `:core-common`. The host supplies both the remote `FlagSource` and the `FlagCache` (an `ObjectStore` adapter), so it never depends on `:core-files` and a vendor SDK (Remote Config, GrowthBook) never enters the SDK. |
| **`-hilt` companion modules** | [`core-common-hilt`](core-common-hilt/android/README.md), [`core-init-hilt`](core-init-hilt/android/README.md), [`core-data-hilt`](core-data-hilt/android/README.md), [`core-telemetry-hilt`](core-telemetry-hilt/android/README.md), [`net-telemetry-hilt`](net-telemetry-hilt/android/README.md), [`auth-net-hilt`](auth-net-hilt/android/README.md) | Default Hilt wiring for the capability modules above, as **separate artifacts** — take a capability module without any DI framework lock-in, or add its `-hilt` companion for working Hilt bindings out of the box. `auth-net-hilt` is the second cross-Tier-1 bridge (after `net-telemetry-hilt`): authenticated `OkHttpClient` + WebSocket token provider, bridging `:core-auth` and `:core-net`. See "DI boundary" in `CLAUDE.md` for why this split exists. |
| [`:telemetry-firebase`](telemetry-firebase/android/README.md) | Firebase Analytics/Crashlytics implementation of `Telemetry`. `:app`'s default backend. | `:app` ships with a real, working `google-services.json` for a shared demo project by default (see `TEMPLATE.md`) — swap in your own before shipping anything real. |
| [`:auth-firebase`](auth-firebase/android/README.md) | Firebase Auth implementation of `:core-auth`'s interfaces — email+password, Google (Credential Manager), Apple (`OAuthProvider`), phone SMS code. | Depends on `:core-auth`. Vendor-backed module (see its README's "为什么这个模块可以带三方依赖" and ADR 0011) — no Firebase/Credential-Manager type ever appears in its public signatures. |
| [`:debug-tools`](debug-tools/android/README.md) | In-app Debug Drawer (feature flag overrides, crash/ANR/OOM triggers, log viewer). `debugImplementation` only. | Depends on `:core-telemetry`. |
| [`:downloadkit`](downloadkit/android/README.md) | Resumable downloads — HTTP Range resume, bounded-concurrency queue, on-disk checkpointing, optional foreground-service + notification progress. `Downloader.getInstance(context)` entry point. | Depends on `:core-net` — the only `*kit` module that isn't zero-dependency (see ADR 0013). |
| [`:downloadkit-hilt`](downloadkit-hilt/android/README.md) | Default Hilt wiring for `Downloader` (`@Singleton`, `@BindsOptionalOf` config/notifier overrides). | Depends on `:downloadkit`/`:core-net`/`:core-common`. |
| [`:safemodekit`](safemodekit/android/README.md) | App disguise ("safe mode"): the launcher icon switches to a decoy that opens a web page; the real UI needs a pull-down-and-hold gesture (configurable duration) plus fingerprint/screen-lock verification, and relocks on background/screen-off. `SafeMode.install(app, SafeModeConfig(...))` entry point. | Zero internal dependencies, AndroidX only, pure View (see ADR 0015). Host declares the two launcher `activity-alias`es and draws its own settings UI. |
| [`:integritykit`](integritykit/android/README.md) | Runtime self-check — `Integrity.check(context, expected)` answers "is this binary still signed by us" (`Match`/`Mismatch`/`Unknown`, with v3-rotation and multi-signer handling) and "does this device look rooted" (`None`/`Suspicious`/`Strong` over 15 stable signal ids), and returns one `IntegrityReport`. | Zero internal dependencies, AndroidX-free (Tier 0); the judgement is pure Kotlin behind a `SystemProber` seam, so the whole rule set is unit-tested off-device. **Report-only by design** — it raises cost and produces a signal, it is not a security boundary (see its README). |
| [`:feature-im`](feature-im/android/README.md) | `:core-im` 引擎的参考 Compose UI：会话列表（未读数 / 最后一条 preview）、消息流（`Sending/Sent/Failed` 状态 + 失败重试）、输入框；无状态 Screen + Hilt Route + `ImViewModel`，按 `ImCapabilities` 做能力门控。 | depends on `:core-im`/`:core-common`/`:core-ui`（api）+ `:im-hilt`（implementation）。不认任何 transport、不依赖 `:core-auth`；没有群聊/线程/附件/反应/已读。 |
| [`:feature-settings`](feature-settings/android/README.md) | Settings/about/privacy-policy/terms-of-service/consent/What's New pages. Screen (stateless)/Route (Hilt) split. | Standalone import; cross-feature callbacks to `:feature-feedback`/`:feature-licenses`/`:feature-update`/`:feature-auth` are all optional. |
| [`:feature-feedback`](feature-feedback/android/README.md) | Feedback page — local email compose with optional screenshot + log attachment. | Own `FileProvider` authority (`${applicationId}.feedback.fileprovider`), self-contained manifest entries. |
| [`:feature-licenses`](feature-licenses/android/README.md) | Open-source licenses page, backed by the AboutLibraries Gradle plugin's offline-generated data. | You apply the AboutLibraries plugin yourself; this module only renders. |
| [`:feature-update`](feature-update/android/README.md) | Update-check dialog + `UpdateCheckHost` one-line state holder, wired to `:updatechecker`. | Ships with a placeholder update-config URL; override via an optional Hilt binding. |
| [`:feature-auth`](feature-auth/android/README.md) | Login UI — sign-in/sign-up/forgot-password/phone-number/phone-code/account screens, `authGraph()` nav entry, `AuthSessionHost` sign-out handling. | Depends on `:core-auth`/`:core-ui`; needs an `AuthRepository` implementation (e.g. `:auth-firebase`) wired in to actually authenticate. |
| [`:sdk-bom`](sdk-bom/android/README.md) | `java-platform` — version alignment for every module above. | No code, purely a version constraint list. |
| [`:benchmark`](benchmark/android/README.md) / [`:baselineprofile`](baselineprofile/android/README.md) | Macrobenchmark smoke tests + Baseline Profile generation for `:app`. | Not independently useful, not published — these target `:app` specifically via `targetProjectPath`. |

`checks/consumer-smoke/` (see its own README) is a separate, non-published Gradle project that exercises every module above against real published coordinates — read it if you want to see a complete, minimal example of consuming this SDK from outside the repo.

## Repository layout

```
<repo root>                        -- Gradle 根 + Swift 包的根都在这一层
├── settings.gradle.kts           -- 每个 project 显式 projectDir（:core-net -> core-net/android）
├── Package.swift                 -- 唯一的 SPM 清单，每个 target 显式 path（<module>/ios/Sources/<Target>）
├── gradlew, gradle/, build.gradle.kts, build-logic/convention/, config/detekt/, gradle.properties
├── core-common/                  -- 模块目录（37 个）。模块自己的约束在 README.md / AGENTS.md / CLAUDE.md
│   ├── android/                  -- 该模块的 Gradle project（src/、api/、build.gradle.kts）
│   └── ios/                      -- 该模块的 Swift target（README.md 是它的契约、Sources/、Tests/）
├── core-init/ core-ui/ core-net/ core-data/ core-telemetry/ core-auth/ core-files/ core-flags/ core-i18n/
├── core-common-hilt/ core-init-hilt/ core-data-hilt/ core-telemetry-hilt/ net-telemetry-hilt/ auth-net-hilt/
├── updatechecker/                -- 独立更新检查 SDK，零内部依赖
├── backupkit/ backupkit-drive/   -- 独立备份/恢复 SDK（SBK1 格式 + 编排 + SAF）+ Google Drive 后端
├── downloadkit/ downloadkit-hilt/-- 可续传下载 SDK（依赖 :core-net，见 ADR 0013）+ Hilt 接线
├── core-im-crypto/ core-im/     -- IM 加密带（Tier 0，零依赖）+ 契约/引擎（Tier 1）
├── im-transport-slack/ im-transport-feishu/ im-transport-firebase/ -- 三条无域名承载（Tier 3，见 im-sdk-architecture.md §7.3/§7.5/§7.6）
├── im-hilt/                     -- IM 的 Hilt 装配（Tier 3；不认识 transport）
├── safemodekit/ permissionkit/ integritykit/   -- 三个零内部依赖的 Tier 0 SDK
├── logkit/                       -- 第二个独立 SDK（加密滚动日志）+ android/tools/logkit-decrypt/ + fixtures/
├── telemetry-firebase/ auth-firebase/ debug-tools/
├── feature-settings/ feature-feedback/ feature-licenses/ feature-update/ feature-auth/ feature-im/
├── sdk-bom/                      -- java-platform 版本对齐
├── app/ benchmark/ baselineprofile/  -- 只有 android/（没有 iOS 对应物）
├── checks/consumer-smoke/        -- 独立 Gradle build，验证发布坐标真的能被消费
├── demo/ios/                     -- demo app（独立 SPM 包，按路径依赖 ../..）
├── docs/                         -- 跨模块文档：adr/、ios-index.md、ios-usage.md、ios-architecture.md、
│                                    ios-agents.md、demo-parity.md、examples/ios/、templates/
├── tools/                        -- bootstrap.sh、check-module-graph.swift、build-test.sh、logkit-keygen.{sh,swift}、
│                                    run-android-demo.sh、compare-demo-matrix.sh、dep-graph.sh、new-module.sh
├── version.properties            -- 两条版本轴的唯一真源（app versionCode/versionName + sdkGroup/sdkVersion）
├── .github/workflows/            -- CI（Gradle 与 Swift 都在仓库根跑）
├── CLAUDE.md / AGENTS.md         -- 给 AI 编码助手的指引（同一内容，两个入口文件名）
└── TEMPLATE.md                   -- fork 清单与能力移除指南
```

## Building

Everything Gradle runs from the repository root (the iOS half is the Swift package at the same root, see below):

```bash
./gradlew :app:assembleDebug                          # the template app
./gradlew :updatechecker:test                         # the standalone SDK module, runs in isolation from everything else
./gradlew :backupkit:test :backupkit-drive:test       # backup/restore SDK + its Google Drive companion
./gradlew :logkit:test :logkit-decrypt:test           # the second standalone SDK module + its offline decrypt tool's round-trip test
./gradlew lintDebug spotlessCheck verifyModuleGraph   # required PR-check gates
JITPACK=true ./gradlew publishSdkToMavenLocal -Pversion=probe   # SDK-only build, mirrors what JitPack actually runs
```

JDK 17 required. See `CLAUDE.md` for the full command reference and `gradle/gradle-daemon-jvm.properties` if your local daemon can't find it.

iOS side (source-only SPM package at the repo root — nothing is published; docs start at [`docs/ios-index.md`](docs/ios-index.md)):

```bash
./tools/build-test.sh                    # swift build + swift test + module-graph check, one command
swift tools/check-module-graph.swift     # the 4-tier rule check on its own (mirrors verifyModuleGraph)
```

`swift test` needs XCTest, which ships with Xcode and not with Command Line Tools; `tools/build-test.sh` picks an installed Xcode for that run. See `docs/ios-architecture.md` for the Android↔iOS module mapping.

## License

See individual module READMEs for any bundled third-party notices (e.g. AboutLibraries-generated attribution in `:app`).
