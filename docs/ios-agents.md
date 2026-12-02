# docs/ios-agents.md — 给未来 AI 会话的 iOS 模块级约定

> 仓库根 `AGENTS.md` 里的 JDK 17、Gradle 命令、spotless、`verifyModuleGraph`、发版 tag 之类**全部只适用于 Android 侧**，这里不重复。本文件只讲 **iOS 侧**自己的规矩——布局改造（2026-12）之后 iOS 不再是一个 `ios/` 子树，而是每个模块目录下的 `ios/`（`<module>/ios/`），加上 `Package.swift` 与 `tools/`。
> 人类向的说明（映射表、执行步骤、成功判据、差异清单）在 [ios-architecture.md](ios-architecture.md)，本文件只写"改 iOS 侧时必须知道、否则会悄悄搞坏"的部分。

## 先读哪份文档（顺序别调）

1. 本文件（铁律、命令、工具链陷阱）——你已经在这里了。
2. [`ios-index.md`](ios-index.md)：**任务路由表**（"我要改 X → 读哪几份模块文档"）。
3. `<module>/ios/README.md`：要动的那个 target 的契约（模块的 Android 约束在同一个模块根的 `<module>/README.md`，两边互相引用）。**没读就改 = 靠猜。**
4. 宿主视角/写示例时读 [`ios-usage.md`](ios-usage.md)。

模块文档是机检的：新增 library target 或工具却不写 `<module>/ios/README.md`（工具写 `<module>/ios/tools/<Target>.md`），`tools/check-module-graph.swift` 会红。

## 一句话定位

iOS 侧是 Android SDK 的**刻意镜像**：同一个 4 层模块图、同一批铁律，语言换成了 Swift/SwiftUI。同一个模块的两种实现并排住在 `<module>/android/` 与 `<module>/ios/` 里——这个布局就是为了让"两边形状对不上"变成一眼可见的事。任何"顺手改进"如果让 iOS 的模块形状偏离 Android，先停下——偏离要么写进 [ios-architecture.md](ios-architecture.md) 的差异清单并说明理由，要么不做。

## 三条命令 + 一条模拟器验证，别的都别用

```bash
./tools/build-test.sh                     # build + test + 模块图，一条命令全过（在仓库根跑）
swift test 2>&1 | grep -A2 "Test Suite 'AppKitLogKitTests'"   # 只想看一个模块：全量跑再 grep
# ⚠️ 不要用 --filter：本机工具链上它匹配不到任何 XCTest 用例，会打 "Executed 0 tests" 并以 0 退出——
#    看起来像通过，实际什么都没跑。
swift build --target AppKitLogKit          # 验证某个 target 真的零内部依赖
swift run logkit-decrypt --private-key <pem|hex> --in <file|dir> --verify-seq   # 离线解密 CLI
```

宿主跑不了的那半边（`#if canImport(UIKit)` / `MessageUI` / `MetricKit` 在 macOS 上**根本不参与编译**），
用模拟器验一次：

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild test -scheme "SanatoAppKit-Package" -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath /tmp/iosbuild
```

要**肉眼**看布局，跑 `./demo/ios/run-demo.sh`（独立 SPM 包，把 demo 装进模拟器并对每个 tab 截图）。
Demo 不属于 SDK：不要再把它加进 `Package.swift`，也不要在 `check-module-graph.swift` 里登记它——
它是**另一个包**在按路径消费本包，这正是"宿主视角"的验证。

改了任何 `#if os(iOS)` / UIKit / MetricKit / MessageUI 分支之后，**必须**跑这一条——`build-test.sh`
绿了只说明 macOS 那半边是好的。

**不要**跑 `./gradlew`，也**不要**改 Android 侧的东西（`<module>/android/`、根 `build.gradle.kts`、`settings.gradle.kts`、`gradle/`、`build-logic/`、根 `AGENTS.md`/`README.md`/`TEMPLATE.md` 都不归 iOS 侧管）。

## 工具链陷阱（第一次跑一定会撞）

- **`XCTest` 只随 Xcode 提供，不随 Command Line Tools 提供。** `xcode-select -p` 指向 CLT 时，`swift build` 能过、`swift test` 报 `unable to resolve module dependency: 'XCTest'`。`tools/build-test.sh` 会自动找到 `/Applications/Xcode*.app/Contents/Developer` 并只对本次运行设 `DEVELOPER_DIR`（不改机器全局设置）。手动跑就是 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。
- **`swift-testing`（`import Testing` / `@Test`）在这台机器上同样编不过**——它的 `TestingMacros` 插件也不在 CLT 里。所以测试**只用 XCTest**，不要"为了现代化"迁移到 swift-testing。
- **部署目标是 iOS 27.0**（`Package.swift` 里的 `.iOS("27.0")` 字符串形式）。所以新代码不需要犹豫
  该不该用最新 API——直接用。但两件事照旧：① `.macOS(.v13)` 只是宿主构建用，任何 UIKit/MetricKit 代码
  仍要 `#if canImport(...)` + 非 Apple 平台的分支，否则 `swift build` 在 macOS 上就挂；② 存量代码里那些
  `@available(iOS 14.0, *)` 现在是冗余的，**不要顺手批量删**——它们包着的往往是 `#if canImport(MetricKit)`
  那段（见 `MetricKitCollector` 的注释），删之前先确认那个 `#if` 的语义没被一起拆掉。
- **SwiftUI 的 `@State` 是宏**（`SwiftUIMacros`），CLT 工具链下不可用。因此**库里的 View 一律无状态**：值从参数进、意图从闭包出。`@State`/`@StateObject` 是宿主 app 的权利，不是这个包的。

## 四层规则（`tools/check-module-graph.swift` 会拦你）

改任何 target 依赖之前先读这段，改完必须跑脚本：

1. `AppKitUI` 不得依赖 `AppKitNet` / `AppKitData`（UI 层拉网络栈会拖慢每次 preview 和截图测试）。
2. `AppKitUpdateChecker` / `AppKitLogKit` / `AppKitBackupKit` / `AppKitSafeModeKit` **零内部依赖**。
3. `AppKitCommon` / `AppKitInit` **零内部依赖**。
4. 基础层（`AppKit*`）**永不**依赖页面层（`Feature*`）；`Feature*` 之间互不依赖。
5. 例外只有一个：`AppKitDownloadKit → AppKitNet`（ADR 0013 的镜像）。
6. 每个 library target 必须有同名 `…Tests` target 并依赖它。
7. **Tier 3 桥**（`AppKitAuthNetBridge` / `AppKitNetTelemetryBridge`）：依赖集合必须正好是自己那两个 Tier-1 侧；**包内任何 target 都不许依赖桥**（只有宿主的组合根可以）；`Feature*` 也不许。反向依赖是最容易犯的错：给 `AppKitNet` 加一条 `→ AppKitAuthNetBridge` 看着像"复用"，实际让 `AppKitNet` 传递依赖 `AppKitAuth`，"不用登录的网络栈"当场消失。

8. **可执行 target**（目前只有 `LogKitDecrypt`）不属于任何一层：它只能依赖表里给它的一两个 Tier-0/1 模块，不需要测试 target，且**任何库都不许依赖它**（否则一个运维工具变成 SDK 的链接期依赖）。三条都在 `check-module-graph.swift` 的 `executableTargets` 里。

新增一条边 = 同时改三处：`Package.swift`、`check-module-graph.swift` 的 `allowedDependencies`、`README.md` 的映射表。少改一处脚本会报 `missing edge` 或 `illegal edge`。**新增一个桥** = 再改第 4 处：`check-module-graph.swift` 的 `bridgeSides`（规格表；它和 `allowedDependencies` 不一致时脚本会报 `bridge table drift`）。

## 加一个新模块的检查清单

1. `Sources/<Name>/` + `Tests/<Name>Tests/`（**至少一个 XCTest**，覆盖这个模块最核心、最容易被改坏的一个行为——不是覆盖率，是"这条不变量有测试守着"）。
2. 在 `check-module-graph.swift` 的 `requiredLibraryTargets` 与 `allowedDependencies` 各加一行；如果它是桥，还要加进 `bridgeSides`。
3. 在 `README.md` 的映射表里加一行，并写清 Android 侧的对应模块名。
4. `<Name>/` 里的 `CLAUDE.md`？**不需要**。Android 侧有"每个模块一份 CLAUDE.md"的约定（因为它靠目录作用域自动加载），iOS 侧的等价物是本文件 + 每个模块顶部那段解释设计取舍的注释。真正的取舍写进类型的 doc comment 里，写在这里会离代码太远。
5. 如果它是 vendor-backed（Firebase/Drive/…）：先读 README 的"vendor 实现的唯一合法位置"，四条全过再动手；并且默认答案是"只写文档不写依赖"。
6. 如果它是"两个 Tier-1 模块的粘合逻辑"：**先确认它真的需要单独成 target**（判据见 README"Tier 3 桥"）。只有当你需要"两个 Tier-1 模块不许互相依赖，但有人要用到双方"时才建桥；单侧的装配语句（`OSLogTelemetry` 的构造、`UserDefaultsUserSettingsRepository()`）继续留在组合根。

## 每个模块的核心不变量（改代码前先看一眼）

- **`AppKitCommon`**：`AppResult.Failure` 只带 `any Error`，**不分类**；分类是各能力模块自己的事（`AppError`/`AuthError`/`DownloadError`/`UserSettingsError`）。`UiState` 是 struct + 可空字段，**不要**改成 enum——"加载中但已有旧数据"是合法组合。
- **`AppKitInit`**：组内顺序**没有契约**，测试只能断言"都跑了"，不能断言顺序。`FirstFrame` 必须在首帧真的画完后触发，不许用 `Task.sleep` 猜。
- **`AppKitNet`**：`safeApiCall` 是 `throws` 的，**只**为了把 `CancellationError` 原样抛出去——绝不把取消变成 `.failure`。`RetryInterceptor` 只重试幂等方法、只对 5xx/429 生效、429 优先读 `Retry-After`。超时/取消策略住在 `HttpClientFactory`，**派生新 client 而不是改共享 client 的 timeout**（ADR 0013/0012 的同一条推理）。`HTTPRequestInterceptor` 是**唯一**的凭证/追踪接缝：`decorate` 只跑一次（不随重试重跑），`authorizeRetry` 每个 `send` **最多一次**，它的重试预算与 `RetryPolicy.maxRetries` **互不相干**（凭证刷新不是传输重试，`POST` 也要能被重放一次），拦截器抛出的错误**不** 过 `AppError.classify`（凭证失败不是传输失败）。`nil` interceptor 必须保持"零装饰、401 不重试"的原行为。 `WebSocketMetricsSink` 是**唯一**的长连接埋点出口，上报点只在 `ManagedWebSocketConnection` 里——
  一次连接尝试**恰好**一个终态事件（`ws_closed` 或 `ws_failed`，绝不同时），`close()` 同步抢下终态并让
  重连循环沉默（同一 session 只上报一次）；`endpoint` 永不包含 query（可能带 token）。`makeConnection`
  的旧行为必须保持不变：不传 sink 时零埋点、不自动重连，要重连的宿主显式用 `makeManagedConnection`。
- **`AppKitAuthNetBridge`**：`Authorization` 的拼法只在 `AuthHeader` 里；调用点自己设了 header 就**不覆盖**；未登录（`currentToken()` 抛 `AuthError`）时**发裸请求**而不是本地失败（公开端点要能用，受保护端点用 401 回答才是诚实的）；刷新给出**同一个** token 时放弃（否则下一跳还是 401）；**并发 401 只刷一次**（`SingleFlightTokenRefresh`，actor + 共享 in-flight `Task`），但刷新结束后新出现的 401 仍然要能再刷一次。刷新失败抛 `AuthError`（这是与 Android 的刻意差异，见 README）。
- **`AppKitNetTelemetryBridge`**：`NetworkRequestMetrics` → `NetworkRequestReport` 逐字段映射，`httpStatus == nil` 表示传输失败，**不许**折算成 `0`/`-1`；桥里**不判** `isEnabled`（门控是后端的责任，`NoOpTelemetry` 已经让"关闭"免费）。 WS 侧只做字段映射，事件名只有一个来源（`WebSocketMetricEvent.name`），字段名与 Android `:net-telemetry-hilt` 逐项一致；数字渲染成十进制字符串、`clean` 用 `"1"/"0"`（`Telemetry.event` 的参数是 `[String: String]`）。
- **`AppKitData`**：写内存先于写盘，`observe()` 必须先吐当前值。存储是**一个 JSON blob**，不是一字段一键——加字段才不需要迁移。
- **`AppKitTelemetry`**：**崩溃永不采样**，`SamplingTelemetry`/`CompositeTelemetry` 两处都必须无条件转发。后端永不自己注册，注册是组合根的事。 `JankSampler.flush()` 按**首见顺序**输出 `FrameReport`（内部 `screenOrder` 数组），**不是**字典顺序——
  字典序在两次运行之间会变，任何按位置消费上报列表的东西都会被它坑（这条曾经让 `JankSamplerTests`
  50% 概率红，别把 `screenOrder` 优化掉）。卡顿与 MetricKit 采集**默认关闭**（`JankMonitor.isEnabled` 初始 `false`、`MetricKitCollector(enabled:)` 默认 `false`），宿主没订阅就不装——这就是 Android "collectors never self-register" 的 iOS 形态。可测的判断必须留在纯逻辑层（`JankSampler` 的阈值/窗口/冷却、`MetricKitReporter` 的映射），UIKit/MetricKit 的接入只做"喂数据"；测试在 macOS 上跑，所以那两层**不许** import UIKit/MetricKit。崩溃诊断**不发伴生事件**（`SamplingTelemetry` 不采样 `crash`，伴生事件恰好会在最需要它的会话里消失）。
- **`AppKitAuth`**：冷启动的初始状态必须是 `.unknown`，不是 `.signedOut`（否则会闪一帧登录页）。`.unknown` **不算**已登出。`SessionScopedStore` 的实现必须幂等且**不许抛**。`.invalidCredentials` 的文案必须中立（枚举保护开启时"密码错"和"没这个号"无法区分）。
- **`AppKitUpdateChecker`**：先比 `versionCode`（数字），退化时比点分版本（数字逐段比，不是字符串比——`"1.10" > "1.9"` 是这条测试存在的原因）。跳过某版本 = 跳过"该版本及更旧"，更新的版本仍要提示。`check()` **永不抛**。 `AutoCheckPolicy` 的节流键是**本地日历日的 `yyyy-MM-dd` 字符串**而不是时间差：跨午夜各能查一次，设备时钟回拨也不会永久锁死。它只约束**自动**检查——用户手动点的 `check()` 不受影响；自动检查失败也照样 `markAutoChecked()`（否则失败会在每次启动重试）。
- **`AppKitLogKit`**：`install()` 永不抛、重复安装返回 `false`；装之前所有写调用是静默 no-op；`flushBlocking` 返回 `true` 当且仅当调用前被接受的记录全部 `fsync` 落盘；**没有 `shutdown()`**（进程随时会被杀，而公开 API 只增不减）；队列满了丢**最旧**的。**磁盘格式与 Android `:logkit` 是同一个 `LKF1`**：magic/头/帧/nonce/AAD/HKDF 常量/ECIES 布局/记录布局/文件命名/`k=v\n` metadata 全部逐字节对齐，`logkit/fixtures/` 里是两侧共享的双向 golden vector。**改任何一侧的格式都必须同时重生成两份 fixture**（步骤见 `logkit/fixtures/README.md`，`LOGKIT_GOLDEN_WRITE=1` 才改写），否则另一侧的 fixture 断言会立刻红——这是唯一能防住"两边各自漂移"的机制。`Fixtures/` 刻意放在 `logkit/ios/Tests/AppKitLogKitTests/` **外面**（放进 target 目录会被 SPM 报 unhandled files，声明成 resources 又要改 `Package.swift`），**别挪**。写入侧还有一个真实坑：新建文件必须是 `O_CREAT|O_EXCL` 语义，否则"文件已存在 → 从头覆写"会复用 content key/nonce salt，等于 GCM nonce 重用。

- **`AppKitBackupKit`**：`body` 对 SDK 完全不透明；容器 magic `SBKI` ≠ Android 的 `SBK1`（**尚未兼容**，见 README 待办 1）；恢复时 `payloadSchema` 不匹配必须**直接失败**，不许把别人的备份写进宿主库；`accept()` 抛异常不回滚已接受的记录（靠幂等收敛，不靠事务）。增量：记录指纹退化成 `modifiedAtMillis`（不读 body）、媒体用 `size+mtime`（可选 SHA-256），**孤儿 entry 永不 prune**（可能是唯一副本），没有墓碑、删除不传播——照 Android，别自己发明第二套。口令回退：只对 `wrongPassphrase` 试下一个，`badMagic`/损坏**立刻中止**，上限 4（GCM 下损坏档与错口令不可区分，上限是防 KDF 打爆）。媒体：**不进 manifest**、分块续传点向下对齐到块边界、**没有 sealer 时通道直接关闭**（宁可少传也不明文上传）、上传失败则快照不写。

- **`AppKitDownloadKit`**：`taskID` 必须由 `url|fileName` 纯函数推出（否则重启后重复下载）；`.part` 文件存在就是可续传；续传要求 206，收到 200 必须报 `unexpectedResponse` 而不是静默重启；校验失败**不重试**。 `maxConcurrent` 由**一个 actor 里的 `workers.count`** 决定，不要在旁边再放 Semaphore/Mutex（"谁启动下一个"只能有一个地方决定）；出队是"优先级降序、同优先级提交序"，FIFO 是它的子集，别把它简化成纯 FIFO 而丢掉 priority。`pause` 必须**真的取消在飞传输并等 worker 退出**（`stopWorker` 里那个 await 不是多余——不等就会两条传输同时往一个 `.part` 追加），`cancel` 同理：先停 worker 再删文件。可重试失败**保持 `.running` 占着槽位**，不回队尾。`run(id:)` 的并发调用共享同一个终态（不再抛 already-running）。`enqueue` 对 terminal 任务会重建新任务。
- **`AppKitSafeModeKit`**：初始状态是**锁死**；宽限期为 0 时退后台立即锁；外跳放行一次且限时；验证中退后台不算退后台；keep-alive 只推迟判断不取消判断。`SafeModeLockState` 是纯逻辑 + 注入时钟，**不许**在它里面读全局时间。
- **`Feature*`**：屏幕无状态；跨 feature 跳转是可选的（`onNavigate` 可选、`SettingsCatalog.rows(showsLicenses:showsFeedback:...)` 可裁剪），保证单独取任何一个都不缺依赖。`FeatureAuth` 的导航是**值**不是 `NavHost`：`AuthFlow.apply` 对非法边是 no-op（不净化、不崩栈），`.signedIn` 清栈、`.signedOut` 重置为 `[.signIn]`、`.account` 在 auth 图**外**且只能从空栈打开。`FeatureFeedback` 未勾选诊断时**两层**都丢附件（builder 构造期 + sender 读取时），别只守一层。`FeatureSettings` 的法务正文默认 `nil` + "Document not provided" 空态：**不许**往 SDK 里塞一段看起来像真的假条款。


## 测试原则

- 只用 XCTest；`tests` 目录每个文件对应一个模块的一个关注点，不按"一个类一个文件"机械拆分。
- **不碰真网络、真钥匙串、真时钟**：`ConfigFetcher`/`KeychainBackend`/`NetworkMetricsSink`/`DownloadNotifier`/`SafetyAuthenticator` 全部有注入点就是为了这个。`KeychainTokenStore` 的测试用假 backend，绝不让 CLI 进程去弹钥匙串授权框。
- 时间相关的测试传 `now:` 闭包；随机相关的测试传 `randomValue:`。生产代码里出现 `Date()`/`Double.random` 的地方都要有这层缝。
- 涉及文件系统的测试自己建临时目录并在 `tearDown` 删掉，不复用 `/tmp` 固定路径。

## 已知会坑到你的地方

- `Package.swift` 里 target 顺序、`products` 列表、`requiredLibraryTargets` 三份手写清单必须同步——这和 Android 侧 `settings.gradle.kts`/`sdkModules`/`sdk-bom` 三处漂移是同一种病，脚本只能检查其中一部分（target 存在性 + 边），**products 是否齐全靠人**。两个桥是 products（宿主必须 `import` 它们），但它们**不得**成为任何包内 target 的依赖。
- `SingleFlightTokenRefresh.token()` 在 **actor 内部** `await` 自己的 `Task`，`defer` 的清理要等 `await` 返回后才生效——不要"优化"成 `withCheckedContinuation` + 手写等待队列，也不要把它改成 `class + NSLock`（`NSLock` 跨 `await` 持有是死锁，编译器也会拦）。
- 桥的测试用 `URLProtocol` 桩（`StubURLProtocol` / `InterceptorStubURLProtocol`）而不是 mock 掉 `URLSessionHttpClient`：断言的是"第二次真的发了什么 header"，只有真 `URLSession` 才证明这件事。桩是**静态可变状态**，每个测试的 `setUp` 必须 `reset`，否则用例之间会互相污染。
- `LogKit` 的 `stats()` / `flushBlocking()` 现在**在 writer 队列上原地执行**（不再 sync 到自己、不再死锁，2026-12 修的）；仍然 `sync` 的是 `export(to:)` / `purge()`。`flushBlocking` 也不要在 UI 线程上调用——它存在的意义就是给"马上要崩/马上要退出"的场景用。
- **`logkit/fixtures/` 故意放在每个 target 目录之外（在模块根，`logkit/ios/Sources/AppKitLogKit` 的上一级之外）。** 它是 golden vector 的共享 fixture（Swift 与 Kotlin 两边都读），不是 target 资源；放进 `logkit/ios/Tests/AppKitLogKitTests/` 会被 SPM 当成"unhandled files"报警告，而声明成 `resources` 又要改 `Package.swift`（这份仓库不允许为测试夹具动它）。测试从 `#filePath` 往上找到 `logkit/fixtures/` 为止。**别把它挪进 target 目录。**
- `Downloader` 是 `actor`；它的 `run(id:)` 失败时会把原因写进 `state` 并且仍然 `throw`，两条路都要看。
- 改了 `BuiltInRecipientKey` 之后，**旧私钥仍能解旧档**，别把旧私钥丢了。
