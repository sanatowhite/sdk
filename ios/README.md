# ios/ —— 本仓库的 iOS 端（Swift Package `SanatoAppKit`）

## 这是什么 / 不是什么

这是 [仓库根 README](../README.md) 里那套 Android SDK 的 **iOS 镜像**：同一个 4 层模块图、同一批规则（零三方依赖的 `*Kit`、`AppKitUI` 不碰网络/数据层、基础层永不依赖页面层、只增不改的公开 API），只是把 Kotlin/Compose/Hilt 换成了 Swift/SwiftUI/协议 + 组合根。

**不是**：不是 Android 代码的逐行翻译。公开 API 是按 Swift 习惯重新抽象过的（Kotlin 的 `Flow` → `AsyncStream`，`suspend fun` → `async`，`Set<Telemetry>` multibinding → 显式数组，注解 qualifier → 协议上的属性），行为契约才是刻意对齐的部分。

**不是**：不是可以直接丢进 App Store 的完整 app。这里没有 `@main`、没有 target、没有 Info.plist、没有签名配置——这些属于 fork 出来的宿主 app，跟 Android 侧 `:app` 与 SDK 的关系完全一样（见 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md)）。

**当前状态**：17 个 library target + 17 个 XCTest target，全部 `swift build` / `swift test` 通过（macOS 宿主工具链）。**不发布**——iOS 侧没有任何 tag、没有 SwiftPM registry、没有 `.podspec`，作为源码包跟随本仓库走。

## 目录结构

```
ios/
├── Package.swift                     -- 17 个 library target + 17 个 test target（唯一的依赖真相）
├── README.md                         -- 本文件
├── CLAUDE.md                         -- 给未来 AI 会话的模块级约定
├── .gitignore                        -- .build/ 等
├── Sources/<Target>/                 -- 每个模块一个 target
├── Tests/<Target>Tests/              -- 每个模块至少一个 XCTest
├── Examples/Composition/             -- 组合根参考实现（**不在** target 列表里，见"组合根"）
└── Tools/
    ├── build-test.sh                 -- 一条命令跑全部三个 gate
    ├── check-module-graph.swift      -- 4 层模块图机检（对应 Gradle 的 verifyModuleGraph）
    └── logkit-keygen.swift           -- 生成 logkit 收件方密钥对（对应 scripts/logkit-keygen.sh）
```

## Android ↔ iOS 模块映射

命名规则：Android 的 `:` 前缀与 `-` 连字符去掉，`core-common` → `AppKitCommon`，`feature-settings` → `FeatureSettings`。所有 Swift target 都用这个规则，不多造也不省略，这样 reviewer 一眼能对上。

| Swift target | Android 对应 | 职责 | 依赖（机检） |
|---|---|---|---|
| `AppKitCommon` | `:core-common` | `AppResult`/`UiState`/`AppBuildInfo`/`BuildEnvironment`（isDebug 判定） | 无 |
| `AppKitInit` | `:core-init` | `AppInitializer`协议 / `InitializerGroup` / `AppInitializers` / `FirstFrame` | 无 |
| `AppKitUI` | `:core-ui` | `AppSpacing`、`AppTheme`、Loading/Empty/Error/`StateContent`、`StatePresentation` | `AppKitCommon` |
| `AppKitNet` | `:core-net` | `HttpClient`/`HttpClientFactory`/`RetryInterceptor`/`AppError`/`NetworkMetricsSink`/`NetworkMonitor`/`WebSocketFactory`/`safeApiCall` | `AppKitCommon` |
| `AppKitData` | `:core-data` | `UserSettings`/`ThemeMode`/`UserSettingsRepository` + `UserDefaults` 实现 | `AppKitCommon` |
| `AppKitTelemetry` | `:core-telemetry` | `Telemetry`/`NoOpTelemetry`/`SamplingTelemetry`/`CompositeTelemetry`/`OSLogTelemetry`/`DiagnosticLogSink`/`StartupReportingInitializer` | `AppKitCommon`, `AppKitInit` |
| `AppKitAuth` | `:core-auth` | `AuthUser`/`AuthState`/`AuthError`/`AuthProvider`/`AuthRepository`/`AuthTokenProvider`/`SessionScopedStore`+`Registry`/`KeychainTokenStore` | `AppKitCommon` |
| `AppKitUpdateChecker` | `:updatechecker` | `UpdateInfo`/`UpdateResult`/`UpdateChecker`/`ConfigFetcher`/`CurrentVersionReader`/`VersionCompare`/`SkippedVersionStore` | 无 |
| `AppKitLogKit` | `:logkit` | `LogKit`/`LogKitConfig`/`LogLevel`/`LogKitStats`/`LogArchiveReader`（多线程有序、滚动、加密压缩管道） | 无 |
| `AppKitBackupKit` | `:backupkit` | `TransferPhase`/`BackupProgress`/`BackupLogger`/`ManifestHeader`/`BackupRecord`/`BackupRestoreTarget`/`PassphraseProvider`/`RemoteBackupStore`/`LocalFileBackupStore`/`BackupContainer`/`BackupOrchestrator` | 无 |
| `AppKitDownloadKit` | `:downloadkit` | `Downloader`(actor)/`DownloadRequest`/`DownloadState`/`DownloadError`/`DownloadNotifier`/`DownloadSummary`/`FileChecksum` | `AppKitCommon`, `AppKitNet` ← **唯一例外，见下** |
| `AppKitSafeModeKit` | `:safemodekit` | `SafeModeConfig`/`SafeMode`/`SafeModeLockState`/`HoldToUnlockDetector`/`SafeModeAuthenticator`/`SafeModeScenePresenter`(+ UIKit 伪装页) | 无 |
| `FeatureSettings` | `:feature-settings` | `SettingsScreen` + `SettingsCatalog` | `AppKitCommon`,`AppKitData`,`AppKitUI` |
| `FeatureFeedback` | `:feature-feedback` | `FeedbackScreen` + `FeedbackDraft` | `AppKitCommon`,`AppKitTelemetry`,`AppKitUI` |
| `FeatureLicenses` | `:feature-licenses` | `LicensesScreen` + `LicenseCatalog` | `AppKitUI` |
| `FeatureUpdate` | `:feature-update` | `UpdateDialog` + `UpdatePromptText` + `UpdateLauncher` | `AppKitUI`,`AppKitUpdateChecker` |
| `FeatureAuth` | `:feature-auth` | `SignInScreen` + `SignInForm` + `SignInResultMapper` | `AppKitAuth`,`AppKitCommon`,`AppKitUI` |

**没有 `-hilt` 伴生 target**：Android 那 6 个 `-hilt` 模块在 iOS 侧不存在，因为 iOS 没有 Hilt，也不需要 DI 框架。等价物是"protocol + 组合根（composition root）"——协议就是那些 `*Repository`/`*Provider`/`*Sink`，组合根是宿主 app 里一个 `AppComposition` 类，见下面"组合根"一节。

**没有 vendor leaf target**：`:telemetry-firebase`、`:auth-firebase`、`:backupkit-drive` 在 iOS 侧**只有文档没有代码**，见"vendor 实现的唯一合法位置"。

## 四层规则（`Tools/check-module-graph.swift` 机检）

规则照抄 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md) 的 Tier 0/1/2 + `verifyModuleGraph` 的语义，只是把 Gradle 的 `allowedProjectDeps` 换成了 SwiftPM 的 target 依赖表：

1. **`AppKitUI` 不得依赖 `AppKitNet` / `AppKitData`**。一个能拉进网络栈的 UI 组件库会拖慢每一次 SwiftUI preview 和截图测试，并且让"谁负责装配"变得含糊（`core-ui` 在 Android 侧是同一条规则）。
2. **`AppKitUpdateChecker` / `AppKitLogKit` / `AppKitBackupKit` / `AppKitSafeModeKit` 零内部依赖**（Tier 0 的 `*Kit` 铁律）。
3. **`AppKitCommon` / `AppKitInit` 零内部依赖**。
4. **基础层（`AppKit*`）永远不依赖页面层（`Feature*`）**，且 `Feature*` 之间互不依赖。
5. **每个 library target 必须有同名 `…Tests` test target 并且依赖它**——"每个模块至少证明自己一个核心行为"。
6. **例外只有一个**：`AppKitDownloadKit → AppKitNet`。这是 [ADR 0013](../docs/adr/0013-downloadkit-depends-on-core-net.md) 那次评审过的例外在 iOS 侧的镜像（见"差异清单"第 3 条，iOS 其实并不严格需要它，保留是为了让映射表 1:1）。

脚本用 `swift package dump-package` 读 manifest——**不是**用正则去匹配 `Package.swift` 的文本。正则版会在别人重排文件之后静默通过，那正是这种检查最坏的失败方式。

## 可直接照抄的执行步骤

### 0. 前置

macOS + Swift 6.x 工具链。**注意 `XCTest` 只随 Xcode 提供，不随 Command Line Tools 提供**：如果 `xcode-select -p` 指向 `/Library/Developer/CommandLineTools`，`swift build` 能过，但 `swift test` 会报

```
error: unable to resolve module dependency: 'XCTest'
```

两种解法，任选其一（`Tools/build-test.sh` 会自动做第二种）：

```bash
# A. 全局切到 Xcode（会改机器配置，需要 sudo）
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer

# B. 只对当前 shell 生效（推荐，脚本里就是这么做的）
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

### 1. 三个 gate

```bash
cd ios

swift build                          # gate 1：全部 library target 编译
swift test                           # gate 2：全部 XCTest 通过
swift Tools/check-module-graph.swift # gate 3：模块图无违规边
```

或者一条命令（自动处理 `DEVELOPER_DIR`）：

```bash
cd ios && ./Tools/build-test.sh
```

### 成功判据

| Gate | 成功判据 | 当前实测 |
|---|---|---|
| `swift build` | 退出码 0，最后一行 `Build complete!` | ✅ `Build complete!` |
| `swift test` | 退出码 0，每个 bundle 的 `Executed N tests, with 0 failures` | ✅ 17 个 test bundle / 152 个 test case，0 failure |
| `check-module-graph` | 退出码 0，打印 `✓ module graph OK — 17 library targets, 17 test targets, no illegal edges` | ✅ 同左 |
| `./Tools/build-test.sh` | 退出码 0，最后一行 `==> all gates passed` | ✅ 同左 |

失败长什么样（违规时脚本打印违规边并以非零码退出，这是真的跑出来过的输出）：

```
✗ module graph violations (5):
  - illegal edge: AppKitUI → AppKitNet (allowed: AppKitCommon)
  - illegal edge: AppKitLogKit → AppKitCommon (allowed: none)
  - illegal edge: FeatureLicenses → FeatureSettings (allowed: AppKitUI)
  - forbidden edge: AppKitUI → AppKitNet — a UI component library that can pull in the
    network/data stack slows every SwiftUI preview and screenshot test and blurs where wiring happens
  - forbidden edge: AppKitLogKit → AppKitCommon — logkit is a zero-dependency pipeline;
    the telemetry bridge lives in the composition root
```

### 只想跑一个模块

```bash
swift test --filter LogKitTests         # 注意：--filter 匹配的是**测试类名**，不是 target 名
swift build --target AppKitLogKit        # 单独编译某个 target，验证它真的零依赖
```

第二条是检验"零内部依赖"最直接的办法：能单独编过，就说明它没有偷偷摸 `AppKitCommon`。

### 换掉 logkit 的收件方密钥（上线前必须做）

```bash
swift Tools/logkit-keygen.swift --out-dir ~/.logkit-keys
# 把它打印出来的 keyID / publicKeyBase64 贴进
#   Sources/AppKitLogKit/LogKitConfig.swift → BuiltInRecipientKey
swift build && swift test --filter LogKitTests
```

`BuiltInRecipientKey` 里那份是**模板公钥**，私钥从未入库（生成一次后丢弃）。不换掉它，你写的日志只有模板作者能解——和 Android 侧 `scripts/logkit-keygen.sh` 的警告是同一句话。

## 组合根（Hilt 的对应物）

Android 侧 `-hilt` 模块的作用是"别人 apply 一下插件就自动拿到一套可用绑定"。iOS 侧没有这条路径，也不该有：让每个模块依赖某个 DI 框架，就等于给每个模块加一条指向框架的边，而框架既不是 Tier 1 也不是 Tier 0，四层规则会立刻失效。

所以 iOS 的装配是**显式的、编译期检查的一个文件**：[`Examples/Composition/Composition.swift`](Examples/Composition/Composition.swift)（不在 target 列表里，是给宿主抄的参考；已用同一份源码编过，见"验证方式"）。

它干的事和六个 `-hilt` 模块一一对应：

| Android `-hilt` 模块 | iOS 组合根里对应的那段 |
|---|---|
| `core-common-hilt` | `AppBuildInfo.current()`、`BuildEnvironment` |
| `core-init-hilt` | `AppInitializers(eager:deferred:)` + `FirstFrame.shared` |
| `core-data-hilt` | `UserDefaultsUserSettingsRepository()` |
| `core-telemetry-hilt` | `OSLogTelemetry` → `SamplingTelemetry` → `CompositeTelemetry` |
| `net-telemetry-hilt` | `TelemetryNetworkMetricsSink`（`NetworkMetricsSink` → `Telemetry` 的桥） |
| `auth-net-hilt` | `AuthWebSocketTokenProvider`（`AuthTokenProvider` → `WebSocketTokenProvider` 的桥） |
| `telemetry-firebase` | 留白，见下一节 |

两条桥**只能住在这里**。它们是这个仓库里仅有的两处"跨 Tier 1 边界"的连接，Android 侧同样把它们关在 `-hilt` 模块和 `:app` 里，而不是让 `:core-net` 认识 `:core-telemetry`。

核心片段（完整版见示例文件）：

```swift
// 1) 日志最先装：后面任何一步崩了，磁盘上都得有条日志（Android 侧在 attachBaseContext 里做同一件事）
let buildInfo = AppBuildInfo.current(bundle: bundle)
logKit.install(config: LogKitConfig(mirrorToOSLog: buildInfo.isDebugBuild))

// 2) 遥测：debug 用 os.Logger 后端，外面套会话级采样
let sampled = SamplingTelemetry(
    delegate: CompositeTelemetry([OSLogTelemetry(subsystem: buildInfo.bundleIdentifier,
                                                enabled: buildInfo.isDebugBuild)]),
    sampleRate: 0.1,
    randomValue: Double.random(in: 0..<1)   // 一次会话抽一次，否则漏斗会被采样打碎
)
telemetry = sampled

// 3) 网络：把遥测接到 metrics sink 上（这条桥只在这里存在）
let metricsSink = TelemetryNetworkMetricsSink(telemetry: sampled)
let httpClientFactory = HttpClientFactory(retryPolicy: RetryPolicy(), metricsSink: metricsSink)
webSocketFactory = WebSocketFactory(session: httpClientFactory.longLivedURLSession,
                                    tokenProvider: authTokenProvider.map(AuthWebSocketTokenProvider.init))

// 4) 启动编排：eager 只放一行，重的全部 deferred
initializers = AppInitializers(eager: [StartupReportingInitializer(telemetry: sampled)], deferred: [])

// 5) 安全模式最后装：它可能立刻弹伪装页，不能被任何"正在建真实 UI"的东西抢跑
```

宿主侧入口（`@main` 是宿主的事，这里只贴接缝）：

```swift
@main
struct HostApp: App {
    let composition = AppComposition(updateConfigURL: URL(string: "https://example.com/update.json")!)
    init() { composition.runEagerInitialization() }

    var body: some Scene {
        WindowGroup {
            AppRootView(composition: composition, settings: composition.settings.current)
                .onAppear { composition.handleFirstFrame() }
        }
        .onChange(of: scenePhase) { _, phase in
            composition.handleScenePhase(phase == .background)
        }
    }
}
```

示例文件是怎么验证的：把它单独加成一个 target 编一遍（`swift build --target CompositionExample`），确认无 error，然后从 `Package.swift` 里移除——它不该成为包的公开接口，但也不允许变成"README 里那段编译不过的代码"。

## vendor 实现的唯一合法位置（Firebase / Google Drive / 任何云盘）

iOS 侧**现在没有**任何 vendor-backed target，也**没有**在 `Package.swift` 里加任何外部依赖（`dependencies: []`）。这是刻意的：加一个 Firebase 包就等于给一个 Tier 0 模块拉进几十个传递依赖，而 CLI 环境下也编不过。

将来真要加，**唯一合法形态**是新建一个独立 target（命名建议 `AppKitTelemetryFirebase` / `AppKitAuthFirebase` / `AppKitBackupDrive`），并且必须同时满足 [ADR 0011](../docs/adr/0011-vendor-backed-backend-modules.md) 的四条，逐条对照：

1. **这个 target 存在的唯一理由就是这一个 vendor 集成。** 它只实现一个 vendor-neutral 模块里已经定义好的协议（`Telemetry` / `AuthRepository` / `RemoteBackupStore`），不干别的。顺带干别的事的模块不合格——先拆。
2. **vendor 的类型绝不出现在它自己的公开签名里。** 构造参数、返回值、公开属性都不许出现 `FirebaseAnalytics.Analytics`、`GIDSignIn`、`GTMSessionFetcher` 之类。用方即使调遍所有公开方法，也不需要写出 vendor 的类名。
3. **vendor 依赖只能是 target 内部实现细节，不能传递出去。** SwiftPM 里等于：不要通过 `@_exported import` 重导出，不要让 vendor 类型出现在 `public` API 中（SwiftPM 没有 `api`/`implementation` 之分，所以第 2 条在这里承担了全部责任）。
4. **不想要这个 vendor 的人一分钱都不付。** 不依赖这个 target，vendor-neutral 协议必须完全可用——具体验证：删掉该 target 后 `swift build` 仍然通过，并且 `NoOpTelemetry` / `InMemoryTokenStore` / `LocalFileBackupStore` 三个默认实现都能跑通。

外加一条 iOS 特有的：**新 target 还要过 `check-module-graph.swift`**，也就是说要么把它登记进 `requiredLibraryTargets` + `allowedDependencies`（并在本文件映射表里加一行），要么它根本不该进这个包。

## 与 Android 侧的差异清单（刻意没做的）

按"故意" vs "待办"分开写，免得下一个人以为漏了。

### 故意不做（平台决定的，不是没做完）

1. **Hilt / 任何 DI 框架**。理由见上：DI 框架会成为每个模块的一条外部边，四层规则会立即失效。代价是宿主要自己写一个组合根类（约 150 行，示例已给）。
2. **没有 `@State` 的屏幕**。SwiftUI 在只用 Command Line Tools 的工具链下，`@State` 宏（`SwiftUIMacros`）不可用，`swift test` 编不过。所有 `Feature*` 屏幕因此做成**无状态**（宿主持有状态），这恰好和 Android 的 Screen(无状态)/Route(Hilt) 拆分对齐。宿主自己用 `@State`/`@StateObject` 没有任何问题——它编的是自己的 target。
3. **`AppKitDownloadKit` 仍然依赖 `AppKitNet`**。ADR 0013 破例的理由（流式 body、连接池、TLS 会话复用）在 iOS 上是 `URLSession` 免费给的，所以这条边在 iOS 上**不是必需的**；保留它是因为映射表要 1:1，且能复用 `NetworkMetricsSink` 上报传输耗时。**如果哪天你只想拿 downloadkit 单独用，删掉这条边是安全的**——但要同时改 `Package.swift`、`check-module-graph.swift` 和本文件。
4. **没有 `:app` / `:benchmark` / `:baselineprofile` 的对应物**。它们是 fork 目标，不是 SDK；iOS 侧不提供模板 app。
5. **没有 Xcode 工程文件、没有 `.xcodeproj`**。SPM 包就够了；宿主用 Xcode 打开这个包或在自己的工程里加 local package 引用即可。手写 `.xcodeproj` 只会制造合并冲突。
6. **`safemodekit` 的图标伪装做不到**。iOS 无法在运行时换 app 图标（没有 `activity-alias` 的等价物）。所以 iOS 侧的"伪装"是**场景级**：app 图标不变，进 app 先看到一张网页伪装页，需要"下拉长按 + 设备凭据验证"才进真实界面。这是能力上真实弱于 Android 的，README 和代码注释里都写死了，别当成 feature parity 去宣传。
7. **`telemetry-firebase` / `auth-firebase` / `backupkit-drive` 只写文档**，见上一节。
8. **`updatechecker` 不下载、不校验、不安装**。iOS 走 App Store 跳转（`https://apps.apple.com/app/id<appStoreID>`）；APK 下载 + SHA-256 + 安装这条链在 iOS 上既无必要也不合规。`UpdateInfo` 因此用 `appStoreID` 取代了 `apkUrl`+`sha256`。

### 待办（真没做，别以为是做过了）

1. **`AppKitLogKit` 与 Android `:logkit` 的格式不兼容**。iOS 用 `LKFI` magic + CryptoKit AES-GCM + zlib/帧，Android 用 `LKF1` + 手写 HKDF + raw deflate/帧。两个 magic 刻意不同，混喂会立刻 `.badMagic` 失败而不是解出垃圾。要打通需要一份跨工具链的 golden vector 测试集。**代码注释里同样写明了这一点。**
2. **`AppKitBackupKit` 与 Android `:backupkit`（SBK1）的容器不兼容**，同理用 `SBKI` 区分。legacy 只读解码器（`LegacySdbCodec` 认识的三种旧格式）在 iOS 侧完全没实现。
3. **没有 iOS 版的离线解密 CLI**（Android 有 `tools/logkit-decrypt`）。目前只能通过 `LogArchiveReader` 在代码里解。
4. **`LogKit.export(destination:)` 没实现**：Android 会打一个 zip，iOS 侧只给 `archiveURLs()`，由宿主自己的分享面板去打包。
5. **`backupkit` 的增量条目、多口令回退、媒体上传**都没做：iOS 版只有"整包快照 + 恢复"，媒体只做"本地已有就带上"。
6. **`feature-auth` 只有 1 个屏幕**（Android 有 6 个 + `authGraph()` 导航图）；**`feature-settings` 没有 What's New / 同意书 / 隐私政策正文**；**`feature-feedback` 不挂邮件**；**`feature-licenses` 没有 AboutLibraries 那样的离线数据源**（需要宿主自己给 `LicenseEntry` 列表）。
7. **`AppKitNet` 没有认证拦截器**（Android 的 `auth-net-hilt` 会自动给每个请求加 `Authorization`）。iOS 侧留了 `WebSocketTokenProvider` 和 `NetworkMetricsSink` 两个缝，HTTP 侧的 token 注入点还没抽出来（目前各调用点自己拼 header）。
8. **`AppKitTelemetry` 没有 ANR/卡顿检测**：`AnrReport`/`FrameReport` 类型在，但没有 `MetricKit`/`CADisplayLink` 采集器。Android 侧的 `CrashRecorder`/`JankStats`/`AnrExitInfoReaper` 在 iOS 都要换一套 API，没做。
9. **`AppKitDownloadKit` 的并发上限（`maxConcurrent`）没有真正执行**：`Downloader` 逐任务 `run(id:)`，队列排队逻辑留白。
10. **`feature-update` 没有自动检查节流**（Android `UpdateCheckPrefs.shouldAutoCheck` 那套）。
