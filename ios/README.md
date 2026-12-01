# ios/ —— 本仓库的 iOS 端（Swift Package `SanatoAppKit`）

## 这是什么 / 不是什么

这是 [仓库根 README](../README.md) 里那套 Android SDK 的 **iOS 镜像**：同一个 4 层模块图、同一批规则（零三方依赖的 `*Kit`、`AppKitUI` 不碰网络/数据层、基础层永不依赖页面层、只增不改的公开 API），只是把 Kotlin/Compose/Hilt 换成了 Swift/SwiftUI/协议 + 组合根。

**不是**：不是 Android 代码的逐行翻译。公开 API 是按 Swift 习惯重新抽象过的（Kotlin 的 `Flow` → `AsyncStream`，`suspend fun` → `async`，`Set<Telemetry>` multibinding → 显式数组，注解 qualifier → 协议上的属性），行为契约才是刻意对齐的部分。

**不是**：不是可以直接丢进 App Store 的完整 app。这里没有 `@main`、没有 target、没有 Info.plist、没有签名配置——这些属于 fork 出来的宿主 app，跟 Android 侧 `:app` 与 SDK 的关系完全一样（见 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md)）。

**平台要求**：部署目标 **iOS 27.0**（`.iOS("27.0")`），和 Android 侧把 `targetSdk` 顶到最新 API level 的思路一致——这套脚手架只支持当前 iOS 大版本，不背兼容矩阵，因此可以直接用最新 API。写法用字符串而不是 `.iOS(.v27)`：`.v27` 要求 `swift-tools-version >= 6.x`，而抬 tools-version 会顺带把整包切到 Swift 6 语言模式（严格并发），那是另一次迁移。
`macOS(.v13)` 只是为了让整包能在 macOS 宿主上 `swift build` / `swift test`（不需要模拟器），不是产品平台；所有 UIKit 相关代码都在 `#if canImport(UIKit)` 里并带非 UIKit 分支。

**当前状态**：19 个 library target + 19 个 XCTest target，全部 `swift build` / `swift test` 通过（macOS 宿主工具链）。**不发布**——iOS 侧没有任何 tag、没有 SwiftPM registry、没有 `.podspec`，作为源码包跟随本仓库走。

其中 2 个是 **Tier 3 桥 target**（`AppKitAuthNetBridge`、`AppKitNetTelemetryBridge`），对应 Android 的 `:auth-net-hilt` / `:net-telemetry-hilt`，见下面"Tier 3 桥"一节。

## 目录结构

```
ios/
├── Package.swift                     -- 19 个 library target + 19 个 test target（唯一的依赖真相）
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
| `AppKitNet` | `:core-net` | `HttpClient`/`HttpClientFactory`/`RetryInterceptor`/`AppError`/`NetworkMetricsSink`/`NetworkMonitor`/`WebSocketFactory`/`ManagedWebSocketConnection`/`WebSocketMetricsSink`/`safeApiCall` | `AppKitCommon` |
| `AppKitData` | `:core-data` | `UserSettings`/`ThemeMode`/`UserSettingsRepository` + `UserDefaults` 实现 | `AppKitCommon` |
| `AppKitTelemetry` | `:core-telemetry` | `Telemetry`/`NoOpTelemetry`/`SamplingTelemetry`/`CompositeTelemetry`/`OSLogTelemetry`/`DiagnosticLogSink`/`StartupReportingInitializer`/`JankSampler`+`JankMonitor`（卡顿）/`MetricKitCollector`+`MetricKitReporter`（崩溃与 hang） | `AppKitCommon`, `AppKitInit` |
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
| `AppKitAuthNetBridge` | `:auth-net-hilt` | `AuthRequestAuthorizer`（补 `Authorization` + 401 单飞刷新重试一次）+ `AuthWebSocketTokenProvider` + `AuthHeader` | `AppKitAuth`,`AppKitNet` ← **Tier 3 桥** |
| `AppKitNetTelemetryBridge` | `:net-telemetry-hilt` | `TelemetryNetworkMetricsSink`（`NetworkMetricsSink` → `Telemetry.networkRequest`）+ `TelemetryWebSocketMetricsSink`（`ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed`） | `AppKitNet`,`AppKitTelemetry` ← **Tier 3 桥** |

**没有 `-hilt` 伴生 target（2 个例外已实体化）**：Android 那 6 个 `-hilt` 模块在 iOS 侧基本不存在，因为 iOS 没有 Hilt，也不需要 DI 框架。等价物是"protocol + 组合根（composition root）"——协议就是那些 `*Repository`/`*Provider`/`*Sink`，组合根是宿主 app 里一个 `AppComposition` 类，见下面"组合根"一节。
例外是那两座**跨 Tier-1 的桥**：`auth-net-hilt` 与 `net-telemetry-hilt` 在 iOS 侧是**真正的 target**（Tier 3），不再是组合根里的一段 `final class`。理由见下面"Tier 3 桥"。其余 4 个 `-hilt` 模块（`core-common-hilt`/`core-init-hilt`/`core-data-hilt`/`core-telemetry-hilt`）仍然只是组合根里的装配语句——它们没有"跨模块"这件事需要封装。

**没有 vendor leaf target**：`:telemetry-firebase`、`:auth-firebase`、`:backupkit-drive` 在 iOS 侧**只有文档没有代码**，见"vendor 实现的唯一合法位置"。

## 四层规则（`Tools/check-module-graph.swift` 机检）

规则照抄 [ADR 0008](../docs/adr/0008-sdk-publishing-architecture.md) 的 Tier 0/1/2 + `verifyModuleGraph` 的语义（外加本仓库 Android 侧同样存在的两座 Tier 3 桥），只是把 Gradle 的 `allowedProjectDeps` 换成了 SwiftPM 的 target 依赖表：

1. **`AppKitUI` 不得依赖 `AppKitNet` / `AppKitData`**。一个能拉进网络栈的 UI 组件库会拖慢每一次 SwiftUI preview 和截图测试，并且让"谁负责装配"变得含糊（`core-ui` 在 Android 侧是同一条规则）。
2. **`AppKitUpdateChecker` / `AppKitLogKit` / `AppKitBackupKit` / `AppKitSafeModeKit` 零内部依赖**（Tier 0 的 `*Kit` 铁律）。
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
| `swift test` | 退出码 0，每个 bundle 的 `Executed N tests, with 0 failures` | ✅ 19 个 test bundle / 173 个 test case，0 failure |
| `check-module-graph` | 退出码 0，打印 `✓ module graph OK — 19 library targets, 19 test targets, no illegal edges` | ✅ 同左 |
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
12. **`DownloadSummary` 多了 `queuedCount`**：`activeCount` 仍是"正在传输"，另加"等槽位的"。
   Android 把 Queued 折进 `activeCount`，进度条分不出"在传"和"在等"；iOS 选择只增不改。
13. **`Downloader.run(id:)` 不再抛 `already running`**：同一个 id 的并发 `run` 现在共享同一个终态
   结果（签名没变，行为变了）。另外 `enqueue` 对 `canceled`/`completed` 的任务会**重建**新任务
   （Android 语义），以前是原样返回那个死任务。
14. **`Downloader.overallPercent` 仍是各任务进度的算术平均**，Android 是 running 的加权和，两边
   数值会不同（未对齐，已记在这里）。
9. **WS 的 `handshake_millis` 是下界**：`URLSessionWebSocketTask` 没有握手回调，能测到的只是
   `resume()` 返回为止，不含真实 RTT。照实上报并注释，不造假 RTT。
10. **对端正常关闭在网络路径上会被报成 `ws_failed`**：`receive` 的失败回调只给 `NSURLError`，
   拿不到对端的 RFC 6455 关闭码；`closed(clean:true)` 只有在本端 `close(1000)` 时产生。
11. **`WebSocketState` 没有 `.failed` case**（加 case 会破坏宿主的穷尽 `switch`），放弃重连时用
   `closed(code: 1006, ...)` 表达。
8. **`updatechecker` 不下载、不校验、不安装**。iOS 走 App Store 跳转（`https://apps.apple.com/app/id<appStoreID>`）；APK 下载 + SHA-256 + 安装这条链在 iOS 上既无必要也不合规。`UpdateInfo` 因此用 `appStoreID` 取代了 `apkUrl`+`sha256`。

### 同一件事，两边语义不同（照 Android 代码写 iOS 时最容易错的地方）

两座 Tier 3 桥是"行为对齐"而不是"逐行翻译"的典型，逐条列清楚：

1. **401 之后刷新失败怎么办**。Android `AuthTokenAuthenticator` 返回 `null`，让原来的 401 继续往上冒（"服务器说不通，那就让调用方看 401"）。iOS 的 `AuthRequestAuthorizer` **抛 `AuthError`**：refresh token 死了才是可行动的事实，把它压成 `HTTP 401` 反而丢信息。所以同一个后端故障，两端给调用方的错误类型不同，宿主的错误处理分支不能照抄。
2. **"读 token"是异步的**。Android 的 `AuthInterceptor` 读 `cachedIdToken()`（纯内存，非挂起）所以能写在同步拦截器里；`Authenticator` 里那一次 `runBlocking` 是刻意的。iOS 的 `HTTPRequestInterceptor` 两个钩子都是 `async`，`AuthTokenProvider.currentToken()` 也可能真的走一次 IO——每个请求因此多一个 await 点（不阻塞线程，但与 Android 的"零成本读缓存"不同）。
3. **刷新是单飞的**。Android 侧 OkHttp 只保证"同一次 call 内 `Authenticator` 只调一次"，**不同 call 之间不合并**：10 个并发 401 在 Android 上可能打 10 次刷新。iOS 的 `SingleFlightTokenRefresh` 把它们合并成 1 次。这是 iOS 更强的地方，不是 bug；如果哪天给 Android 补同样的逻辑，要对齐的是这个语义。
4. **WebSocket token 没有 `forceRefresh` 参数**。Android 的 `AuthWebSocketTokenProvider.token(forceRefresh)` 可以强制刷新；iOS 的 `WebSocketTokenProvider.token()` 没有这个参数（`AppKitNet` 的协议就长这样），桥只传 `currentToken()`。要给 iOS 也开这个能力，得先给 `AppKitNet` 的协议加参数——那是改协议，不是改桥。
5. **桥只有 HTTP 一半**。Android 的 `net-telemetry-hilt` 还提供 `WebSocketMetricsSink`（`ws_opened`/`ws_reconnecting`/`ws_closed`/`ws_failed` 四个事件）。iOS 的 `AppKitNet` 没有 WS metrics 出口，所以 `AppKitNetTelemetryBridge` 只有 `NetworkMetricsSink` 一条映射。这条记在"待办"里。
6. **接缝的货币是 `HttpRequest`，不是 `URLRequest`**。`AppKitNet` 刻意不把 Foundation 的 `URLRequest` 变成公开契约（它的 API 面跨 OS 版本漂移过），所以拦截器拿到/返回的是本模块自己的 `HttpRequest`。想改 `URLRequest` 特有的东西（比如 `cachePolicy`）目前做不到——这是刻意的边界，不是遗漏。
7. **"没有包内消费者"这条在 iOS 侧是机检的**。Android 靠"只有 `:app` 依赖 `-hilt` 模块"的约定（`allowedProjectDeps` 只表达"允许谁依赖谁"，没表达"包内谁都不许"）；iOS 的 `check-module-graph.swift` 直接扫描所有 library target，谁依赖桥就报错（含自然语言理由）。

### 待办（真没做，别以为是做过了）

1. **`AppKitLogKit` 与 Android `:logkit` 的格式不兼容**。iOS 用 `LKFI` magic + CryptoKit AES-GCM + zlib/帧，Android 用 `LKF1` + 手写 HKDF + raw deflate/帧。两个 magic 刻意不同，混喂会立刻 `.badMagic` 失败而不是解出垃圾。要打通需要一份跨工具链的 golden vector 测试集。**代码注释里同样写明了这一点。**
2. **`AppKitBackupKit` 与 Android `:backupkit`（SBK1）的容器不兼容**，同理用 `SBKI` 区分。legacy 只读解码器（`LegacySdbCodec` 认识的三种旧格式）在 iOS 侧完全没实现。
3. **没有 iOS 版的离线解密 CLI**（Android 有 `tools/logkit-decrypt`）。目前只能通过 `LogArchiveReader` 在代码里解。
4. **`LogKit.export(destination:)` 没实现**：Android 会打一个 zip，iOS 侧只给 `archiveURLs()`，由宿主自己的分享面板去打包。
5. **`backupkit` 的增量条目、多口令回退、媒体上传**都没做：iOS 版只有"整包快照 + 恢复"，媒体只做"本地已有就带上"。
6. **`feature-auth` 只有 1 个屏幕**（Android 有 6 个 + `authGraph()` 导航图）；**`feature-settings` 没有 What's New / 同意书 / 隐私政策正文**；**`feature-feedback` 不挂邮件**；**`feature-licenses` 没有 AboutLibraries 那样的离线数据源**（需要宿主自己给 `LicenseEntry` 列表）。

### 已完成（原本在这个列表里）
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
