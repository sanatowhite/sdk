# iOS 端（Swift Package `SanatoAppKit`，包根在仓库根）

## 这是什么 / 不是什么

这是 [仓库根 README](../README.md) 里那套 Android SDK 的 **iOS 镜像**：同一个 4 层模块图、同一批规则（零三方依赖的 `*Kit`、`AppKitUI` 不碰网络/数据层、基础层永不依赖页面层、只增不改的公开 API），只是把 Kotlin/Compose/Hilt 换成了 Swift/SwiftUI/协议 + 组合根。

**不是**：不是 Android 代码的逐行翻译。公开 API 是按 Swift 习惯重新抽象过的（Kotlin 的 `Flow` → `AsyncStream`，`suspend fun` → `async`，`Set<Telemetry>` multibinding → 显式数组，注解 qualifier → 协议上的属性），行为契约才是刻意对齐的部分。

**不是**：不是可以直接丢进 App Store 的完整 app。这里没有 `@main`、没有 target、没有 Info.plist、没有签名配置——这些属于 fork 出来的宿主 app，跟 Android 侧 `:app` 与 SDK 的关系完全一样（见 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md)）。

**平台要求**：部署目标 **iOS 27.0**（`.iOS("27.0")` 字符串形式 + `swift-tools-version:6.0`；typed 的 `.iOS(.v27)` 要 tools 6.4，会让包在 Swift 6.3 的 CI runner 上无法解析，这也是 CI 抓到的那条 `package is using Swift tools version 6.4.0 but the installed version is 6.3.3`），和 Android 侧把 `targetSdk` 顶到最新 API level 的思路一致——这套脚手架只支持当前 iOS 大版本，不背兼容矩阵，因此可以直接用最新 API。整包编译在 **Swift 6 语言模式**（`swiftLanguageModes: [.v6]`）。这是真迁移：49 个 target 逐个做了 `Sendable`/`@MainActor` 审计之后才摘掉 `.v5` 覆盖，现在没有任何 target 带覆盖，新增 target 从一开始就要写并发干净的代码。
`macOS(.v13)` 只是为了让整包能在 macOS 宿主上 `swift build` / `swift test`（不需要模拟器），不是产品平台；所有 UIKit 相关代码都在 `#if canImport(UIKit)` 里并带非 UIKit 分支。

**当前状态**：24 个 library target + 24 个 XCTest target，全部 `swift build` / `swift test` 通过（macOS 宿主工具链）。**不发布**——iOS 侧没有任何 tag、没有 SwiftPM registry、没有 `.podspec`，作为源码包跟随本仓库走。

其中 2 个是 **Tier 3 桥 target**（`AppKitAuthNetBridge`、`AppKitNetTelemetryBridge`），对应 Android 的 `:auth-net-hilt` / `:net-telemetry-hilt`，见下面"Tier 3 桥"一节。

## 目录结构

布局改造（2026-12）之后 iOS 不再是仓库里的一个 `ios/` 子树：仓库是**功能模块优先**的，
包根就是仓库根，每个模块目录下有自己的平台分目录。

```
<repo root>/
├── Package.swift                     -- 唯一的 SPM 清单：24 library + 24 test + 1 可执行工具，每个 target 显式 path:
├── settings.gradle.kts               -- Android 侧的镜像（每个 project 显式 projectDir）
├── <module>/android/                 -- 该模块的 Android 实现（Kotlin）
├── <module>/ios/
│   ├── README.md                     -- 该 target 的契约（面向 AI，机检：没有它 check-module-graph 就红）
│   ├── Sources/<Target>/             -- 每个模块一个 target
│   └── Tests/<Target>Tests/          -- 每个模块至少一个 XCTest
├── logkit/ios/tools/LogKitDecrypt.md  -- 离线解密 CLI（可执行 target，不是 SDK 的一部分）
├── docs/
│   ├── ios-index.md                  -- 任务路由表（"我要改 X → 读哪几份"）
│   ├── ios-usage.md                  -- 宿主手册（怎么接进 app、常见需求怎么写）
│   ├── ios-architecture.md           -- 本文件（模块图、四层规则、与 Android 的差异）
│   ├── ios-agents.md                 -- 给未来 AI 会话的铁律 + 工具链陷阱
│   └── examples/ios/Composition.swift-- 组合根参考实现（**不在** target 列表里，见"组合根"）
├── tools/
│   ├── build-test.sh                 -- 一条命令跑全部三个 gate（仓库根跑）
│   ├── check-module-graph.swift      -- 4 层模块图机检（对应 Gradle 的 verifyModuleGraph）
│   └── logkit-keygen.swift           -- 生成 logkit 收件方密钥对（对应 tools/logkit-keygen.sh）
└── demo/ios/                         -- 跑在模拟器上的 demo app（**独立**的 SPM 包，按路径依赖 ../..）
```

`<module>` 有 24 个（`core-*` / `*kit` / `feature-*` / `auth-net-hilt` / `net-telemetry-hilt` …）——
`app/`、`benchmark/`、`baselineprofile/` 只有 `android/`，没有 iOS 对应物。

## Android ↔ iOS 模块映射

命名规则：Android 的 `:` 前缀与 `-` 连字符去掉，`core-common` → `AppKitCommon`，`feature-settings` → `FeatureSettings`。所有 Swift target 都用这个规则，不多造也不省略，这样 reviewer 一眼能对上。

| Swift target | Android 对应 | 职责 | 依赖（机检） |
|---|---|---|---|
| `AppKitCommon` | `:core-common` | `AppResult`/`UiState`/`AppBuildInfo`/`BuildEnvironment`（isDebug 判定） | 无 |
| `AppKitInit` | `:core-init` | `AppInitializer`协议 / `InitializerGroup` / `AppInitializers` / `FirstFrame` | 无 |
| `AppKitUI` | `:core-ui` | `AppSpacing`、`AppTheme`、Loading/Empty/Error/`StateContent`、`StatePresentation` | `AppKitCommon` |
| `AppKitNet` | `:core-net` | `HttpClient`/`HttpClientFactory`/`RetryInterceptor`/`AppError`/`NetworkMetricsSink`/`NetworkMonitor`/`WebSocketFactory`/`ManagedWebSocketConnection`/`WebSocketMetricsSink`/`safeApiCall` | `AppKitCommon` |
| `AppKitData` | `:core-data` | `UserSettings`/`ThemeMode`/`UserSettingsRepository` + `UserDefaults` 实现 | `AppKitCommon` |
| `AppKitTelemetry` | `:core-telemetry` | `Telemetry`/`NoOpTelemetry`/`SamplingTelemetry`/`CompositeTelemetry`/`OSLogTelemetry`/`DiagnosticLogSink`/`StartupReportingInitializer`/`JankSampler`+`JankMonitor`（卡顿）/`MetricKitCollector`+`MetricKitReporter`（崩溃与 hang） | `AppKitCommon`, `AppKitInit` |
| `AppKitFiles` | `:core-files` | `FileStore`（原子写 + 路径安全）/`ObjectStore<T>`（版本信封 + 迁移）/`DirectoryMigrator` | `AppKitCommon` |
| `AppKitFlags` | `:core-flags` | `Flag<T>` + `Flags`（`LocalOverride(debug) > Remote > Cache > Default`，类型不符降级并记诊断） | `AppKitCommon` |
| `AppKitI18n` | `:core-i18n` | `LanguageTag`/`LanguageResolver`（覆盖>系统>默认，永不返回不支持的语言）/`RightToLeft`/`LocaleFormatter`/`LanguagePreference` | `AppKitCommon` |
| `AppKitPermissionKit` | `:permissionkit` | `PermissionDecision` 状态机 + `PermissionCoordinator` + 系统 gateway（相机/麦克风/相册/通知/ATT） | （无）← **Tier 0** |
| `AppKitIntegrity` | `:integritykit` | `Integrity.check`（签名身份比对 + 越狱证据分级）+ `IntegrityProbing` 系统接缝 + `SystemIntegrityProber` | （无）← **Tier 0** |
| `AppKitAuth` | `:core-auth` | `AuthUser`/`AuthState`/`AuthError`/`AuthProvider`/`AuthRepository`/`AuthTokenProvider`/`SessionScopedStore`+`Registry`/`KeychainTokenStore` | `AppKitCommon` |
| `AppKitUpdateChecker` | `:updatechecker` | `UpdateInfo`/`UpdateResult`/`UpdateChecker`/`ConfigFetcher`/`CurrentVersionReader`/`VersionCompare`/`SkippedVersionStore` | 无 |
| `AppKitLogKit` | `:logkit` | `LogKit`/`LogKitConfig`/`LogLevel`/`LogKitStats`/`LogArchiveReader`/`LogExportArchive`（多线程有序、滚动、加密压缩管道；磁盘格式 `LKF1` **与 Android 双向兼容**） | 无 |
| `AppKitBackupKit` | `:backupkit` | `TransferPhase`/`BackupProgress`/`BackupLogger`/`ManifestHeader`/`BackupRecord`/`BackupRestoreTarget`/`PassphraseProvider`/`RemoteBackupStore`/`LocalFileBackupStore`/`BackupContainer`/`BackupOrchestrator` | 无 |
| `AppKitDownloadKit` | `:downloadkit` | `Downloader`(actor)/`DownloadRequest`/`DownloadState`/`DownloadError`/`DownloadNotifier`/`DownloadSummary`/`FileChecksum` | `AppKitCommon`, `AppKitNet` ← **唯一例外，见下** |
| `AppKitSafeModeKit` | `:safemodekit` | `SafeModeConfig`/`SafeMode`/`SafeModeLockState`/`HoldToUnlockDetector`/`SafeModeAuthenticator`/`SafeModeScenePresenter`(+ UIKit 伪装页) | 无 |
| `FeatureSettings` | `:feature-settings` | `SettingsScreen` + `SettingsCatalog` | `AppKitCommon`,`AppKitData`,`AppKitUI` |
| `FeatureFeedback` | `:feature-feedback` | `FeedbackScreen` + `FeedbackDraft` | `AppKitCommon`,`AppKitTelemetry`,`AppKitUI` |
| `FeatureLicenses` | `:feature-licenses` | `LicensesScreen` + `LicenseCatalog` | `AppKitUI` |
| `FeatureUpdate` | `:feature-update` | `UpdateDialog` + `UpdatePromptText` + `UpdateLauncher` | `AppKitUI`,`AppKitUpdateChecker` |
| `FeatureAuth` | `:feature-auth` | `SignInScreen` + `SignInForm` + `SignInResultMapper` | `AppKitAuth`,`AppKitCommon`,`AppKitUI` |
| `AppKitAuthNetBridge` | `:auth-net-hilt` | `AuthRequestAuthorizer`（补 `Authorization` + 401 单飞刷新重试一次）+ `AuthWebSocketTokenProvider` + `AuthHeader` | `AppKitAuth`,`AppKitNet` ← **Tier 3 桥** |
| `AppKitNetTelemetryBridge` | `:net-telemetry-hilt` | `TelemetryNetworkMetricsSink`（`NetworkMetricsSink` → `Telemetry.networkRequest`）+ `TelemetryWebSocketMetricsSink`（`ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed`） | `AppKitNet`,`AppKitTelemetry` ← **Tier 3 桥** |

**没有 `-hilt` 伴生 target（2 个例外已实体化）**：Android 那 6 个 `-hilt` 模块在 iOS 侧基本不存在，因为 iOS 没有 Hilt，也不需要 DI 框架。等价物是"protocol + 组合根（composition root）"——协议就是那些 `*Repository`/`*Provider`/`*Sink`，组合根是宿主 app 里一个 `AppComposition` 类，见下面"组合根"一节。
例外是那两座**跨 Tier-1 的桥**：`auth-net-hilt` 与 `net-telemetry-hilt` 在 iOS 侧是**真正的 target**（Tier 3），不再是组合根里的一段 `final class`。理由见下面"Tier 3 桥"。其余 4 个 `-hilt` 模块（`core-common-hilt`/`core-init-hilt`/`core-data-hilt`/`core-telemetry-hilt`）仍然只是组合根里的装配语句——它们没有"跨模块"这件事需要封装。

**没有 vendor leaf target**：`:telemetry-firebase`、`:auth-firebase`、`:backupkit-drive` 在 iOS 侧**只有文档没有代码**，见"vendor 实现的唯一合法位置"。

## 可执行工具：`logkit-decrypt`

不是模块镜像，是**运维工具**：Android 侧有 `tools/logkit-decrypt`，iOS 侧对应 `Sources/LogKitDecrypt/`
（product 名同为 `logkit-decrypt`）。参数、输出格式、退出码**逐字对齐** Android 那张表，所以同一份
runbook 两个平台通用：

```bash
swift run logkit-decrypt --private-key ~/.appkit-keys/recipient-private.pem --in ~/Downloads --verify-seq
swift run logkit-decrypt --private-key k.hex --in a.logkit --json > records.jsonl
```

退出码：`0` 正常 / `1` 用法错误 / `2` 密钥不匹配 / `3` 格式版本不支持 / `4` `--verify-seq` 失败。
私钥支持 PKCS#8 PEM 和 64 位十六进制标量两种（都刻意只从**文件**读，不接 `--private-key-inline`——
私钥不该进 shell history）。

它读的是完整的 `LKF1`（与 Android 写出来的同一格式），所以支持工程师现在不需要为了读一份用户日志
去写个小 app。图检查里它是**可执行 target**：只许依赖 `AppKitLogKit`、不需要测试 target、**任何库
都不许依赖它**（三条都由脚本机检，反证过）。

## 四层规则（`tools/check-module-graph.swift` 机检）

规则照抄 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md) 的 Tier 0/1/2 + `verifyModuleGraph` 的语义（外加本仓库 Android 侧同样存在的两座 Tier 3 桥），只是把 Gradle 的 `allowedProjectDeps` 换成了 SwiftPM 的 target 依赖表：

1. **`AppKitUI` 不得依赖 `AppKitNet` / `AppKitData`**。一个能拉进网络栈的 UI 组件库会拖慢每一次 SwiftUI preview 和截图测试，并且让"谁负责装配"变得含糊（`core-ui` 在 Android 侧是同一条规则）。
2. **`AppKitUpdateChecker` / `AppKitLogKit` / `AppKitBackupKit` / `AppKitSafeModeKit` / `AppKitIntegrity` 零内部依赖**（Tier 0 的 `*Kit` 铁律）。
3. **`AppKitCommon` / `AppKitInit` 零内部依赖**。
4. **基础层（`AppKit*`）永远不依赖页面层（`Feature*`）**，且 `Feature*` 之间互不依赖。
5. **每个 library target 必须有同名 `…Tests` test target 并且依赖它**——"每个模块至少证明自己一个核心行为"。
6. **Tier 3 桥的三条规则**（`bridgeSides` 表 + 三条检查）：
   - 桥的依赖集合**必须正好等于它自己的两个 Tier-1 侧**：少一条 = 它其实没在桥接（那个依赖应该直接使用），多一条 = 一次伪装成"桥"的跨层依赖。
   - **包内任何 target 都不得依赖桥**（反向依赖直接报错）。这条是四层规则的守门条款：一旦 `AppKitNet` 依赖 `AppKitAuthNetBridge`，`AppKitNet` 就传递地依赖了 `AppKitAuth`，"不用登录的网络栈"这件事立刻不存在。
   - **`Feature*` 不得依赖桥**：页面拿到的是协议，填哪个协议是组合根的决定。
7. **例外只有一个**：`AppKitDownloadKit → AppKitNet`。这是 [ADR 0013](../docs/adr/0013-downloadkit-depends-on-core-net.md) 那次评审过的例外在 iOS 侧的镜像（见"差异清单"第 3 条，iOS 其实并不严格需要它，保留是为了让映射表 1:1）。

脚本用 `swift package dump-package` 读 manifest——**不是**用正则去匹配 `Package.swift` 的文本。正则版会在别人重排文件之后静默通过，那正是这种检查最坏的失败方式。

## Tier 3 桥（`AppKitAuthNetBridge` / `AppKitNetTelemetryBridge`）

这两座桥在 Android 侧是 `:auth-net-hilt` 与 `:net-telemetry-hilt`：一对 Tier-1 模块彼此不能依赖，粘合逻辑单独成模块。iOS 侧以前只活在组合根里（两段没有测试的 `final class`，而且 HTTP 侧的 token 注入点根本不存在——"待办"第 7 条），现在实体化成 target，结构跟 Android 一致。

### `AppKitNet` 的新接缝：`HTTPRequestInterceptor`

桥要能工作，`AppKitNet` 必须先有一个"让别人装饰我的请求"的口子。原来没有——`URLSessionHttpClient` 直接把 `HttpRequest` 拼成 `URLRequest` 发出去，调用点自己拼 header（"待办"第 7 条说的就是这件事）。

新接缝是一个 **`AppKitNet` 自己拥有的协议**（`Sources/AppKitNet/HTTPRequestInterceptor.swift`），两个钩子：

```swift
public protocol HTTPRequestInterceptor: AnyObject {
    func decorate(_ request: HttpRequest) async throws -> HttpRequest
    func authorizeRetry(for request: HttpRequest, response: HttpResponse) async throws -> HttpRequest?
}
```

- 对应 OkHttp 在 Android 上逼出来的两个对象：`Interceptor`（补 token）+ `Authenticator`（token 被拒了就去换一个）。iOS 侧两者永远是同一个实现，所以一个协议 + 两个默认方法，而不是第二个协议 + 第二个 init 参数。
- 两个钩子都是 `async`：取 token 是异步的，Swift 没有 Android 那种"这里 `runBlocking` 是官方允许的"的等价物。
- **为什么它是 additive 的**：`URLSessionHttpClient.init` / `HttpClientFactory.init` 只是各多了一个**带默认值 `nil`** 的参数，`decorate`/`authorizeRetry` 都给了协议扩展默认实现。不传 interceptor 的调用点编译、行为、请求次数全部不变（`testWithoutAnInterceptorNothingIsRetriedOn401` 就是守着这一点）。**没有**改任何既有签名、没有把 `URLRequest` 暴露成公开货币、`AppKitNet` 仍然不认识 `AppKitAuth`。
- 401 的重试预算是**独立**的：不吃 `RetryPolicy.maxRetries`，也不受幂等性限制——凭证刷新不是"传输错误重试"，而且 `POST` 也必须能带新 token 重放一次。
- 拦截器抛出的错误**不做 `AppError.classify`**：凭证失败不是传输失败，把它包成 `AppError.unknown` 会让"会话过期"和"网络断了"不可区分。

### `AppKitAuthNetBridge`

- `AuthRequestAuthorizer` — 上面那个协议的实现：补 `Authorization: Bearer <token>`（调用点自己设了就不覆盖）、401 时强制刷新一次并只重放一次、刷新给出同一个 token 时放弃（否则下次还是 401）。
- `AuthWebSocketTokenProvider` — `AuthTokenProvider` → `WebSocketTokenProvider` 适配器。用 `currentToken()` 而不是 `refreshToken()`：握手没有 401 可以反应，每次重连都强制刷新会把"网络抖一下"放大成 token 端点风暴。
- `AuthHeader` — `Authorization` 的名字和 `Bearer ` 前缀只在这里拼一次。

**401 单飞刷新**（`SingleFlightTokenRefresh`，`actor`）：并发 10 个 401 只应打 1 次刷新。不只是省流量——refresh token 轮换的后端上，N 个并发刷新会互相作废，最后把用户踢下线。实现要点：

- 只保留**一个 in-flight `Task`**，后来的调用者 `await` 同一个 task，因此同时拿到**第一个调用者的结果或错误**（不会各打一次、也不会出现"有的人成功有的人失败"）。
- 任务结束时清空 in-flight 槽：**之后**新出现的 401（真的又过期了）仍然能再刷一次——单飞的是"同一时刻"，不是"一辈子只刷一次"。
- 刷新失败按 `AuthError` 抛出去（`AuthError` 原样透传；`URLError` 归到 `.network`，其余归 `.unknown`），不再是"刷新失败就当 401 放行"。这条与 Android 的差异写在"差异清单"里。

### `AppKitNetTelemetryBridge`

- `TelemetryNetworkMetricsSink` — `NetworkRequestMetrics` → `NetworkRequestReport` 逐字段映射（`httpStatus` 为 `nil` 表示传输失败，不许折算成 `0`/`-1`，否则仪表盘上会出现一个从未存在过的状态码）。
- **不在桥里判 `isEnabled`**：门控是后端的责任（`SamplingTelemetry` / 同意书后端），桥上再判一次会静默丢掉采样决策住在别处的宿主的耗时数据。
- Android 的同一个模块里还有 `WebSocketMetricsSink`；iOS 的 `AppKitNet` 没有 WS metrics 出口，所以这里只有一半（见"差异清单"）。

## 可直接照抄的执行步骤

### 0. 前置

macOS + Swift 6.x 工具链。**注意 `XCTest` 只随 Xcode 提供，不随 Command Line Tools 提供**：如果 `xcode-select -p` 指向 `/Library/Developer/CommandLineTools`，`swift build` 能过，但 `swift test` 会报

```
error: unable to resolve module dependency: 'XCTest'
```

两种解法，任选其一（`tools/build-test.sh` 会自动做第二种）：

```bash
# A. 全局切到 Xcode（会改机器配置，需要 sudo）
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer

# B. 只对当前 shell 生效（推荐，脚本里就是这么做的）
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

### 1. 三个 gate

```bash
# 从仓库根跑（包根 = 仓库根）
swift build                          # gate 1：全部 library target 编译
swift test                           # gate 2：全部 XCTest 通过
swift tools/check-module-graph.swift # gate 3：模块图无违规边
```

或者一条命令（自动处理 `DEVELOPER_DIR`）：

```bash
./tools/build-test.sh
```

### 成功判据

| Gate | 成功判据 | 当前实测 |
|---|---|---|
| `swift build` | 退出码 0，最后一行 `Build complete!` | ✅ `Build complete!` |
| `swift test` | 退出码 0，每个 bundle 的 `Executed N tests, with 0 failures` | ✅ 24 个 test bundle，全部用例 0 failure |
| `check-module-graph` | 退出码 0，打印 `✓ module graph OK — 24 library targets, 24 test targets, no illegal edges` | ✅ 同左 |
| `./tools/build-test.sh` | 退出码 0，最后一行 `==> all gates passed` | ✅ 同左 |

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

Tier 3 桥违规长什么样（同样是真的跑出来过的输出——临时给 `AppKitNet` 和 `FeatureLicenses` 各加一条桥依赖）：

```
✗ module graph violations (4):
  - illegal edge: AppKitNet → AppKitAuthNetBridge (allowed: AppKitCommon)
  - illegal edge: FeatureLicenses → AppKitNetTelemetryBridge (allowed: AppKitUI)
  - forbidden edge: AppKitNet → AppKitAuthNetBridge — only the host's composition root may use
    a Tier-3 bridge. A package-internal consumer would give AppKitNet a transitive dependency on
    AppKitAuth + AppKitNet, which is exactly the cross-Tier-1 edge the bridge exists to avoid.
    Move the wiring to the composition root instead.
  - forbidden edge: FeatureLicenses → AppKitNetTelemetryBridge — …（同上）
```

桥多出一条边（临时给 `AppKitAuthNetBridge` 加 `AppKitCommon`）：

```
✗ module graph violations (2):
  - illegal edge: AppKitAuthNetBridge → AppKitCommon (allowed: AppKitAuth, AppKitNet)
  - illegal bridge edge: AppKitAuthNetBridge → AppKitCommon — a bridge may only span its own two
    Tier-1 sides (AppKitAuth, AppKitNet); a third edge is a cross-tier dependency smuggled in
    under the name "bridge"
```

### 跑一下 demo（真机级肉眼验证）

`Demo/` 是一个**独立的** SPM 包（`demo/Package.swift`，按路径依赖本包，因此消费的是真实的
已发布 product，不是副本）。它现在是**能力矩阵**，而不是"四个示例页"：一个库 target 一行，共 24 行
（24 个 library target + 1 个工具），每行做一次真实往返并显示它产出的值。

四个 tab（Android demo 是同一套 id / 顺序 / 文案，见 `Demo/README.md` 的契约）：

| tab | 内容 |
|---|---|
| `capabilities` | 模块矩阵：`PASS` / `FAIL` / `SKIPPED` + 一行 detail，点开看全部实际值 |
| `components` | `AppKitUI`：主题切换、间距刻度、排版、四态视图 |
| `screens` | 五个真正的 `Feature*` 屏幕（settings / feedback / licenses / update / auth） |
| `diagnostics` | 需要按钮的操作：日志管线、遥测、网络探针、备份恢复、下载暂停/续传、安全模式状态机 |

矩阵结果同时写进 app 容器的 `Documents/capability-matrix.json`（与 Android 同一 schema），
`run-demo.sh` 把它打成表格并**以它的结果作为退出码**：

```bash
./demo/ios/run-demo.sh                                  # 四个 tab 各截一张图 + 打印矩阵 + 门禁
./demo/ios/run-demo.sh --tab diagnostics --out ~/shots  # 只跑一个 tab
tools/compare-demo-matrix.sh ios.json android.json      # iOS 与 Android demo 差多少
```

实测（iPhone 17 / iOS 27.0 模拟器）：`PASS 22 · FAIL 1 · SKIPPED 1`，退出码 1。

那一条 `FAIL` 是 demo 的**产出**而不是故障：`download` 行暂停一个在飞的 1 MiB 传输后，
`Downloader` 上报 `.completed`，而落盘文件只有 12288 B（服务器声明 1048576 B）——
`finishCompleted` 从不比较 `result.bytesOnDisk` 与 `result.totalBytes`，于是**被截断的传输被当成成功**。
`SKIPPED` 的那条是 `logkit-decrypt`：可执行 target 不能在 app 内运行，`run-demo.sh` 改为在宿主上
用它解 shared golden fixture，把二进制和转录一起放进 app 的 Documents，行里展示真实证据。

### 在 iOS 模拟器上跑一遍（macOS 宿主测不到的那半边）

`swift test` 跑的是 macOS 宿主，`#if canImport(UIKit)` / `MessageUI` / `MetricKit` 里的代码在那边**根本
不参与编译**。要覆盖它们：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild test -scheme "SanatoAppKit-Package" \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath /tmp/iosbuild
```

实测：iPhone 17 / iOS 27.0 模拟器上全套 370 个用例通过（70 个 test suite），`** TEST SUCCEEDED **`。
另外每个 library target 也都能单独 `xcodebuild -scheme <Target> -destination 'generic/platform=iOS Simulator' build`。

### 只想跑一个模块

```bash
# 注意：--filter 在本机工具链上匹配不到任何用例（打 0 tests 且退出 0），只能全量跑再 grep suite 名
swift build --target AppKitLogKit        # 单独编译某个 target，验证它真的零依赖
```

第二条是检验"零内部依赖"最直接的办法：能单独编过，就说明它没有偷偷摸 `AppKitCommon`。

### 换掉 logkit 的收件方密钥（上线前必须做）

```bash
swift tools/logkit-keygen.swift --out-dir ~/.logkit-keys
# 把它打印出来的 keyID / publicKeyBase64 贴进
#   Sources/AppKitLogKit/LogKitConfig.swift → BuiltInRecipientKey
swift build && swift test 2>&1 | grep -A2 "Test Suite 'AppKitLogKitTests'"
```

`BuiltInRecipientKey` 里那份是**模板公钥**，私钥从未入库（生成一次后丢弃）。不换掉它，你写的日志只有模板作者能解——和 Android 侧 `tools/logkit-keygen.sh` 的警告是同一句话。

## 组合根（Hilt 的对应物）

Android 侧 `-hilt` 模块的作用是"别人 apply 一下插件就自动拿到一套可用绑定"。iOS 侧没有这条路径，也不该有：让每个模块依赖某个 DI 框架，就等于给每个模块加一条指向框架的边，而框架既不是 Tier 1 也不是 Tier 0，四层规则会立刻失效。

所以 iOS 的装配是**显式的、编译期检查的一个文件**：[`Examples/Composition/Composition.swift`](Examples/Composition/Composition.swift)（不在 target 列表里，是给宿主抄的参考；已用同一份源码编过，见"验证方式"）。

它干的事和六个 `-hilt` 模块一一对应：

| Android `-hilt` 模块 | iOS 侧对应的东西 |
|---|---|
| `core-common-hilt` | 组合根：`AppBuildInfo.current()`、`BuildEnvironment` |
| `core-init-hilt` | 组合根：`AppInitializers(eager:deferred:)` + `FirstFrame.shared` |
| `core-data-hilt` | 组合根：`UserDefaultsUserSettingsRepository()` |
| `core-telemetry-hilt` | 组合根：`OSLogTelemetry` → `SamplingTelemetry` → `CompositeTelemetry` |
| `net-telemetry-hilt` | **target** `AppKitNetTelemetryBridge`：`TelemetryNetworkMetricsSink` |
| `auth-net-hilt` | **target** `AppKitAuthNetBridge`：`AuthRequestAuthorizer`（HTTP）+ `AuthWebSocketTokenProvider`（WS） |
| `telemetry-firebase` | 留白，见下一节 |

后两个不是"组合根里的一段"了，它们是 Tier 3 target；组合根只负责 `new` 出来并塞进 `HttpClientFactory(requestInterceptor:)` / `WebSocketFactory(tokenProvider:)`。剩下 4 个仍然是装配语句——它们没有跨模块粘合可封装，包成 target 只会多一个空壳。

组合根里**仍然**住着一座桥：`LogKitDiagnosticLogSink`（`AppKitTelemetry` → `AppKitLogKit`）。它跟 Android 一样留在 app 层（`LogKitTelemetry` + `CrashRecorder.install`），因为 `AppKitLogKit` 是 Tier-0 零依赖管道，为它开一个 target 等于给它加一条指向遥测的边——方向恰好是反的。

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

// 3) 网络：metrics sink 来自 Tier 3 桥 target，凭证接缝也来自桥 target
let metricsSink = TelemetryNetworkMetricsSink(telemetry: sampled)
let authorizer = authTokenProvider.map(AuthRequestAuthorizer.init(tokenProvider:))
let httpClientFactory = HttpClientFactory(retryPolicy: RetryPolicy(),
                                         metricsSink: metricsSink,
                                         requestInterceptor: authorizer)
webSocketFactory = WebSocketFactory(
    session: httpClientFactory.longLivedURLSession,
    tokenProvider: authTokenProvider.map { AuthWebSocketTokenProvider(tokenProvider: $0) }
)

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

按"故意"、"语义不同"、"待办"分开写，免得下一个人以为漏了。

### 故意不做（平台决定的，不是没做完）

1. **Hilt / 任何 DI 框架**。理由见上：DI 框架会成为每个模块的一条外部边，四层规则会立即失效。代价是宿主要自己写一个组合根类（约 150 行，示例已给）。
2. **没有 `@State` 的屏幕**。SwiftUI 在只用 Command Line Tools 的工具链下，`@State` 宏（`SwiftUIMacros`）不可用，`swift test` 编不过。所有 `Feature*` 屏幕因此做成**无状态**（宿主持有状态），这恰好和 Android 的 Screen(无状态)/Route(Hilt) 拆分对齐。宿主自己用 `@State`/`@StateObject` 没有任何问题——它编的是自己的 target。
3. **`AppKitDownloadKit` 仍然依赖 `AppKitNet`**。ADR 0013 破例的理由（流式 body、连接池、TLS 会话复用）在 iOS 上是 `URLSession` 免费给的，所以这条边在 iOS 上**不是必需的**；保留它是因为映射表要 1:1，且能复用 `NetworkMetricsSink` 上报传输耗时。**如果哪天你只想拿 downloadkit 单独用，删掉这条边是安全的**——但要同时改 `Package.swift`、`check-module-graph.swift` 和本文件。
4. **没有 `:app` / `:benchmark` / `:baselineprofile` 的对应物**。它们是 fork 目标，不是 SDK；iOS 侧不提供模板 app。
5. **没有 Xcode 工程文件、没有 `.xcodeproj`**。SPM 包就够了；宿主用 Xcode 打开这个包或在自己的工程里加 local package 引用即可。手写 `.xcodeproj` 只会制造合并冲突。
6. **`safemodekit` 的图标伪装做不到**。iOS 无法在运行时换 app 图标（没有 `activity-alias` 的等价物）。所以 iOS 侧的"伪装"是**场景级**：app 图标不变，进 app 先看到一张网页伪装页，需要"下拉长按 + 设备凭据验证"才进真实界面。这是能力上真实弱于 Android 的，README 和代码注释里都写死了，别当成 feature parity 去宣传。
7. **`telemetry-firebase` / `auth-firebase` / `backupkit-drive` 只写文档**，见上一节。
15. **`NetworkMonitor.currentIsOnline` 在拿到第一次 path 更新前是 `false`**（Android 的
    `registerDefaultNetworkCallback` 会同步种初值）。要"未知不算离线"的语义就订阅 `isOnline()`
    取第一个值，别把它当同步真相。

12. **`DownloadSummary` 多了 `queuedCount`**：`activeCount` 仍是"正在传输"，另加"等槽位的"。
   Android 把 Queued 折进 `activeCount`，进度条分不出"在传"和"在等"；iOS 选择只增不改。
13. **`Downloader.run(id:)` 不再抛 `already running`**：同一个 id 的并发 `run` 现在共享同一个终态
   结果（签名没变，行为变了）。另外 `enqueue` 对 `canceled`/`completed` 的任务会**重建**新任务
   （Android 语义），以前是原样返回那个死任务。
14. **`Downloader.overallPercent` 已对齐**（不再是差异）：只算 running、任一 running 总大小未知即 `-1`、
    其余按**字节加权** `sum(done)/sum(total)` 并整数截断——逐字照 `DownloadService.summarize`。

### 同一件事，两边语义不同（照 Android 代码写 iOS 时最容易错的地方）

两座 Tier 3 桥是"行为对齐"而不是"逐行翻译"的典型，逐条列清楚：

1. **401 之后刷新失败怎么办**。Android `AuthTokenAuthenticator` 返回 `null`，让原来的 401 继续往上冒（"服务器说不通，那就让调用方看 401"）。iOS 的 `AuthRequestAuthorizer` **抛 `AuthError`**：refresh token 死了才是可行动的事实，把它压成 `HTTP 401` 反而丢信息。所以同一个后端故障，两端给调用方的错误类型不同，宿主的错误处理分支不能照抄。
2. **"读 token"是异步的**。Android 的 `AuthInterceptor` 读 `cachedIdToken()`（纯内存，非挂起）所以能写在同步拦截器里；`Authenticator` 里那一次 `runBlocking` 是刻意的。iOS 的 `HTTPRequestInterceptor` 两个钩子都是 `async`，`AuthTokenProvider.currentToken()` 也可能真的走一次 IO——每个请求因此多一个 await 点（不阻塞线程，但与 Android 的"零成本读缓存"不同）。
3. **刷新是单飞的**。Android 侧 OkHttp 只保证"同一次 call 内 `Authenticator` 只调一次"，**不同 call 之间不合并**：10 个并发 401 在 Android 上可能打 10 次刷新。iOS 的 `SingleFlightTokenRefresh` 把它们合并成 1 次。这是 iOS 更强的地方，不是 bug；如果哪天给 Android 补同样的逻辑，要对齐的是这个语义。
4. **WebSocket token 没有 `forceRefresh` 参数**。Android 的 `AuthWebSocketTokenProvider.token(forceRefresh)` 可以强制刷新；iOS 的 `WebSocketTokenProvider.token()` 没有这个参数（`AppKitNet` 的协议就长这样），桥只传 `currentToken()`。要给 iOS 也开这个能力，得先给 `AppKitNet` 的协议加参数——那是改协议，不是改桥。
5. **桥只有 HTTP 一半**。Android 的 `net-telemetry-hilt` 还提供 `WebSocketMetricsSink`（`ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed` 四个事件）。iOS 的 `AppKitNet` 没有 WS metrics 出口，所以 `AppKitNetTelemetryBridge` 只有 `NetworkMetricsSink` 一条映射。这条记在"待办"里。
6. **接缝的货币是 `HttpRequest`，不是 `URLRequest`**。`AppKitNet` 刻意不把 Foundation 的 `URLRequest` 变成公开契约（它的 API 面跨 OS 版本漂移过），所以拦截器拿到/返回的是本模块自己的 `HttpRequest`。想改 `URLRequest` 特有的东西（比如 `cachePolicy`）目前做不到——这是刻意的边界，不是遗漏。
7. **"没有包内消费者"这条在 iOS 侧是机检的**。Android 靠"只有 `:app` 依赖 `-hilt` 模块"的约定（`allowedProjectDeps` 只表达"允许谁依赖谁"，没表达"包内谁都不许"）；iOS 的 `check-module-graph.swift` 直接扫描所有 library target，谁依赖桥就报错（含自然语言理由）。
8. **`logkit` 的帧边界是"每个 drain 批次"，不是"每 200ms linger"**。Android 有 `frameLingerMillis`
   （默认 200ms）+ `maxFrameBytes`（32KB）两个参数，由写线程的 poll 超时触发封帧；iOS 的
   `LogKit` 没有常驻写线程，一次 drain 的批次就是一个（或按 `maxFrameBytes` 切开的几个）帧。
   **磁盘格式不受影响**（帧本来就允许任意 `recordCount`），受影响的只是"一帧里多少条记录"。
   `maxFrameBytes` 这一侧有；`frameLingerMillis` 没有，因为 iOS 的调度模型里没有它对应的东西。
9. **`processTag` 的来源不同**。Android 取进程名（多进程宿主靠它互不覆盖），iOS 取
   `ProcessInfo.processName` 并做同样的 `[A-Za-z0-9_]`/23 字节清洗（空则 `ios`）。iOS 没有
   `android:process` 这种东西，所以这个字段在 iOS 上基本恒为一个值——但**格式里的位置和规则完全
   一致**，Android 读 iOS 的文件不需要任何特判。
10. **`metadata` 的字节序不同**。Android 按 `LinkedHashMap` 的插入序写 `k=v\n`，iOS 按 key 排序后写。
    解码端（两侧都是）逐行解析进 map，与顺序无关；排序只是让 iOS 侧的输出可复现（golden vector
    要求字节确定）。
11. **`export` 的 zip entry 压缩方法不同**：Android 是 deflate level 0，iOS 是 STORED。见"已完成"里
    那条说明——内容一致，字节不同，两个平台都不解析这个 zip。

### 待办（真没做，别以为是做过了）

1. **`AppKitBackupKit` 的容器仍与 Android `:backupkit`（`SBK1`）不兼容**（iOS 用 `SBKI`，混喂立刻
   `.badMagic`）。这不是"顺手对齐"：Android 是 48B 固定头 + AES-256-**CTR** 流式 + HMAC-SHA256 +
   **PBKDF2**，载荷是 `zip(manifest.json + media/)`；iOS 是 `magic + salt + GCM nonce + JSON(AES-GCM)`。
   移植量 ≈ `ContainerHeaderCodec`(200) + `KeySchedule`(56) + `StreamCipherPipeline`(143) +
   `ArchiveBuilder/ArchiveReader/ManifestCodec`(371)，且 CryptoKit 没有 AES-CTR（要走
   `#if canImport(CommonCrypto)` 的 `CCCrypt(kCCModeCTR)`），再加两侧 golden vector，**保守 > 900 行**。
   建议顺序：头 → 流式 CTR+HMAC 管线 → zip 载荷，每一步用一份两侧共享 fixture 收口（照 logkit 那一轮）。
2. **媒体字节的加密上传依赖第 1 条**：`BackupMediaChannel` 需要一个容器级的 opaque-blob API
   （`sealBlob/openBlob`，AAD 绑定 `name + offset + isLast`）。现在**故意不启动**加密通道——
   `mediaTransport != nil && mediaSealer == nil` 时通道关闭（只记媒体名，不传字节）：宁可少传，
   也不能把用户照片明文写进云。要跑通媒体上传得先有第 1 条，或由宿主自己实现 `BackupMediaBytesSealer`。
3. **手机号登录只有 UI，没有能力层 API**：`AppKitAuth.AuthRepository` 没有
   `signInWithPhoneNumber` / `confirmPhoneVerificationCode`（Android `:core-auth` 有
   `PhoneAuthEvent`/`PhoneVerificationId`）。所以 `PhoneNumberScreen`/`PhoneCodeScreen` 只做表单 +
   导航值，提交走宿主闭包。补它需要动 capability 层的公开 API（additive，但要两侧同步）。
4. **`FeatureSettings` 的"检查更新"行没有 `→ AppKitUpdateChecker` 的边**：现在这一行接受宿主喂进来的
   `UpdateCheckState` + `onCheckForUpdates`（三行映射，doc comment 里有）。在模块内直接调 `UpdateChecker`
   需要加这条边（`Package.swift` + 图脚本 + 映射表三处），本轮刻意没加：一条纯 UI 依赖不值得让
   `FeatureSettings` 多一个能力层依赖。
5. **`FeatureFeedback` 的日志附件没有默认实现**：走 `FeedbackLogAttachmentProvider` 协议，包内给默认实现
   需要 `FeatureFeedback → AppKitLogKit` 的边（违反"页面只拿给它的能力"）或新开一个 target。宿主三行可接。
6. **`MetricKit` 仍在用 `MX*`，没迁到 iOS 27 的 `MetricReport`**：SDK 已把 `MX*` 标成
   `API_TO_BE_DEPRECATED`（未强制），而 `MetricReport` 是 async 报告流、投递模型不同，属于另一份设计。

### 已完成（原本在这个列表里）
- **离线解密 CLI（原"待办"第 2 条）**：`Sources/LogKitDecrypt`（product `logkit-decrypt`）参数/输出/
  退出码逐字对齐 `tools/logkit-decrypt`；PKCS#8 PEM 用一个 40 行的 RFC 5958 DER 走查器解（CryptoKit 没有
  PEM 导入），另支持 64 位 hex 标量。导出用 `LogArchiveReader.scan(url:privateKey:)`（本轮新增的
  additive 公开 API，给工具用的全字段视图）。实测：解 Android 写的 fixture 三条记录全对、错误密钥
  → 退出码 2、缺参数 → 1、`--verify-seq` 单档 → 0。
- **`AppKitBackupKit` 的增量条目 / 多口令回退 / 媒体上传（原"待办"第 5 条）**：`BackupIncrement.plan`
  按指纹（记录用 `modifiedAtMillis`，媒体用 `size+mtime` 或可选 SHA-256）算 `toUpload/unchanged/
  orphanEntryKeys/prunableEntryKeys`，对齐 Android 的 `backupEntryDelta` + 快照后 prune 语义，且
  **孤儿 entry 永不删**（可能是唯一副本）；`BackupPassphraseFallback` 只对 `wrongPassphrase` 继续试下一个
  （`badMagic`/损坏立刻中止），上限 4 次；`BackupMediaChannel` 分块续传（续传点向下对齐到块边界）、
  媒体**不进 manifest**、上传失败则快照根本不写。
- **`Feature*` 补齐到与 Android 同构（原"待办"第 6 条）**：`FeatureAuth` 6 个屏幕 + 无状态导航值
  （`AuthScene`/`AuthAction`/`AuthGraph`/`AuthFlow`，非法边是 no-op、`signedIn` 清栈、`.account` 在图外）；
  `FeatureSettings` 的 What's New / 同意书 / 法务正文（正文默认 `nil`，宁可空态也不放假条款）+ 检查更新行；
  `FeatureFeedback` 的邮件外壳（`mailto:` 默认实现 + `#if canImport(MessageUI)` 的系统撰写器）、
  **未勾选诊断时一次都不读日志**；`FeatureLicenses` 的可注入离线数据源（`LicensesScreen()` 零接线可编）。
  101 个新用例。

- **`AppKitLogKit` 的磁盘格式与 Android `:logkit` 双向兼容（原"待办"第 1 条）**：iOS 现在写/读 Android
  已发布的 `LKF1`，不再有 `LKFI`。对齐的东西逐项列在 `LogFormat` 里（magic、64B 固定头 + 变长尾、
  头 CRC 的覆盖区间 `[0,56)∪[64,headerLength)`、40B 帧头 + `LKFR`、`nonce = nonceSalt‖frameIndex`、
  `aad = 帧头[0,36)`、每帧独立 raw deflate + 独立 GCM、HKDF-SHA256 的 salt/info 常量、ECIES-P256
  的 125B `wrappedKey` 布局与 AAD、`recordLen` 前缀的记录布局、`logkit-<seq:012d>-<millis:013d>-<tag>.logkit`
  命名、`k=v\n` 明文 metadata）。验证方式不是"看着一样"，而是两侧各交一份 fixture:
  `logkit/fixtures/android-written-lkf1.logkit`（Kotlin 生成，Swift 逐字段断言）与
  `logkit/fixtures/ios-written-lkf1.logkit`（Swift 生成，Kotlin 用独立解码器逐字段断言；
  `tools/logkit-decrypt` 也能直接解）。两侧都有可注入的随机源/时钟/pid/进程标签，所以"提交的
  fixture 仍然等于当前 writer 的输出"是可断言的（`GoldenVectors.kt` /
  `LogFormatGoldenVectorTests`）。**改任何一侧的格式都必须同时重生成两份 fixture**，步骤见
  `logkit/fixtures/README.md`。
- **`LogKit.export(to:)`（原"待办"第 4 条）**：做成和 Android 一样的 zip（每个 `.logkit` 一个 entry +
  `manifest.txt`）。entry 用 STORED（payload 已是密文，deflate 只是浪费 CPU；Android 用的是
  deflate level 0，两者都被任何 unzip 读得懂，而且两个平台都不程序化解析这个 zip，所以字节不必
  相同、内容必须相同）。导出前会先关闭当前文件，保证 zip 里没有还在增长的文件——对应 Android 的
  `RotateBarrier`。
- **`AppKitDownloadKit` 的并发上限与队列**（原"待办"第 7 条）：`Downloader` 现在是单 actor
  状态机 + FIFO 等待队列（出队按优先级降序、同优先级按提交序）+ 每槽一个 worker Task，
  `maxConcurrent` 真正生效。pause 会**真的取消在飞传输**并让出槽位，resume 从 `.part` 实际大小
  重算 `Range` 续传；`cancel` 先等 worker 退出再删文件（否则刚删的文件会被正在写的那次传输重建）；
  可重试失败**占着槽位**退避重试，不插队也不多开传输。传输层从 `downloadTask` 换成
  `dataTask` + delegate **流式写盘**——这是 pause/resume 能保住字节的前提（`downloadTask` 只在整体
  完成时才交出字节，一取消全丢）。10 个用例全部用可控 gate 驱动，没有 sleep 赌时序。
- **`AppKitNet` 的 WebSocket metrics 出口 + 重连循环**（原"待办"第 8 条）：`AppKitNet` 新增
  additive 的 `WebSocketMetricsSink`（4 个生命周期 case）与 `ManagedWebSocketConnection`
  （自有指数退避/抖动/稳定期清零；一次尝试**恰好**一个终态事件，`close()` 会同步抢下终态并
  让重连循环沉默）。桥里映射成 `ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed`，字段名与
  Android `:net-telemetry-hilt` 逐项一致（`endpoint` 永不含 query）。
- **`AppKitTelemetry` 的卡顿与崩溃/hang 采集**（原"待办"第 7 条）：`JankSampler`（纯逻辑:
  阈值、每屏窗口、`dropped_frames`、上报冷却，时钟注入）+ `JankMonitor`（`JankFrameDriver` 接缝;\
  UIKit 分支只做 `CADisplayLink` 时间戳差分）；`MetricKitCollector`/`MetricKitReporter`（TTFD→
  `startup(.cold)`、resume→`startup(.warm)`、hang→`anr(AnrReport(source:.watchdog))`、崩溃→
  只发 `crash(..., fatal:true)`——因为 `SamplingTelemetry` 永不采样 `crash`，伴生事件恰好会在
  最需要它的会话里消失）。两者都**默认关闭**，宿主没订阅就不装（对应 Android "collectors never
  self-register"）。
- **自动检查的一天一次节流**（原"待办"第 10 条）：`AppKitUpdateChecker` 的 `AutoCheckPolicy` +
  `UpdateChecker.shouldAutoCheck(now:)` / `markAutoChecked(now:)`，语义照抄 Android
  `UpdateCheckPrefs.shouldAutoCheck`（本地日历日的 `yyyy-MM-dd` 键比较，而不是时间差——
  23:59 和 00:01 各能查一次，设备时钟回拨也不会永久锁死）。存储走 `AutoCheckStore` 协议
  （`UserDefaults` / 内存两种实现）。注意它节流的是**自动**检查，用户手动点的 `check()`
  不受影响。

- **`AppKitNet` 的认证拦截器 / HTTP 侧 token 注入点**：现在是 `HTTPRequestInterceptor` 接缝 + Tier 3 桥 `AppKitAuthNetBridge`，401 单飞刷新 + 只重放一次。测试分布：`AppKitAuthNetBridgeTests` 10 个（401→刷新→重放成功、刷新失败透出、非 `AuthError` 刷新失败归一化、10 并发只刷 1 次、同 token 不重放、调用点 header 不被覆盖、未登录发裸请求、`AuthHeader` 解析 2 个、WS 适配器 1 个）、`AppKitNetTests/HTTPRequestInterceptorTests` 7 个（装饰生效、401 只重放一次、拦截器错误不分类、无拦截器不重试、两套预算独立、factory 下发给两个 client）、`AppKitNetTelemetryBridgeTests` 4 个（字段逐个映射、`nil` 状态保留、不判 `isEnabled`、可顶 `NoOpTelemetry`）。语义差异见上面第 1–4、7 条。

## IM 模块（Android 已落地，iOS 是明确的覆盖缺口）

Android 侧的 `:core-im-crypto` / `:core-im` / `:im-transport-slack` / `:im-transport-firebase` / `:im-hilt`
已经落地（见 `docs/im-sdk-architecture.md` §0.4 的实现状态表）。iOS 侧**当前没有对应 target**，这是刻意的：

| Android | iOS | 状态 |
|---|---|---|
| `:core-im-crypto`（`IME1`/HKDF/DSK） | 未来 `AppKitIMCrypto` | ❌ 未实现 |
| `:core-im`（引擎/outbox/dedupe） | 未来 `AppKitIM` | ❌ 未实现 |
| `:im-transport-slack` | 未来 `AppKitIMTransportSlack` | ❌ 未实现 |
| `:im-transport-firebase` | 未来 `AppKitIMTransportFirebase` | ❌ 未实现（**只能走 REST+SSE 的 RTDB**，Firestore 的 gRPC `Listen` 在无 SDK 前提下做不到） |
| `:im-hilt` | 不需要 | iOS 没有 DI 框架，组合根在 `docs/examples/ios/` |

**为什么现在不补**：

1. `Package.swift` 目前 `dependencies: []`（ADR 0017 的零三方依赖取向）。Firebase iOS SDK 会破坏它，
   而 RTDB 的 REST+SSE 路径**不需要任何依赖**——所以 `AppKitIMTransportFirebase` 是可以做的，只是还没做。
2. `IME1` 是跨端字节契约，不是"另一边也要实现才有意义"的装饰：fixtures 已经在 `core-im-crypto/fixtures/`，
   任何一端的 writer 改动都会让 Android 测试变红。iOS 落地时必须读同一份 fixtures
   （`tools/check-module-graph.swift` 的规则不变：新增库 target 必须带 `<module>/ios/README.md`）。
3. 把 iOS 加进本期的成本是"重写一遍 outbox/握手 + 全套 fixtures 测试"，不是"加几个文件"。在 Android 侧
   的真实端到端闭环（需要服务端）验证之前补 iOS，等于把两个未验证的实现同时铺开。

**接缝已经为 iOS 留好**：`:core-im` 的公开 API 只出现 `ByteArray` 与自有类型，`ImTransport`/`ImStore`/
`ImSealer`/`ImSessionProvider` 四个接缝在 Swift 侧都能一对一映射成 protocol；`ImError` 是独立层级，
不往 `AppError` 里塞子类——这与 `AppKitAuthNetBridge` 的形状一致。
