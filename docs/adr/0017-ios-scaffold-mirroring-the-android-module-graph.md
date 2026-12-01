# 0017 — iOS 侧镜像：`ios/` 里的 Swift Package 复刻同一套模块图

## Context

本仓库此前只有 Android 实现。需求是"以 Android 为基准，把 iOS 那套基础框架脚手架也补上"。

两个陷阱决定了这件事的做法：

1. **逐行翻译是错的。** Kotlin 的 `Flow`/`suspend`/`Set<T>` multibinding、Compose 的组合、
   Hilt 的注解在 Swift 里没有一一对应物。硬翻译会得到一堆"能编但不像 Swift"的代码。
2. **全部塞进一个 target 也是错的。** 这个 Android 仓库的全部价值在于**模块图和它的规则**
   （`verifyModuleGraph` 机检的四层、零依赖 `*kit`、UI 不碰网络/数据、只增不改的 API）。
   一个巨型 Swift target 会把这些约束全部丢掉。

所以目标是：**共享规则，不共享代码**。

## Decision

### 1. `ios/` 是一个独立的 SPM 包，21 个 library target 与 Android 一一对应

命名规则机械可推导：`core-common` → `AppKitCommon`，`feature-settings` → `FeatureSettings`
（去掉 `:` 与连字符）。完整映射表在 `ios/README.md`。

不在 Gradle 构建里、没有 tag、没有 registry、没有 `.podspec`：**iOS 侧不发布**，作为源码包
跟随仓库走。两半之间唯一的连接是 `docs/adr/`。

### 1b. 部署目标是 iOS 27.0，不背兼容矩阵

和 Android 侧把 `targetSdk` 顶到最新 API level 是同一个取向：这套脚手架只支持当前 iOS
大版本。好处是可以直接用最新 API（例如 MetricKit 的崩溃/hang 诊断、`@Observable`
这类新观察模型）而不必到处写 `@available` 回退分支。

写法是 `.iOS("27.0")` 而不是 `.iOS(.v27)`：`.v27` 这个 enum case 要求
`swift-tools-version >= 6.x`，而抬 tools-version 会让整个包默认切到 Swift 6 语言模式
（严格并发检查），那是另一次独立迁移，不该搭在"改部署目标"这次改动里。等真要做 Swift 6
语言模式迁移时，顺手把这里换成 `.v27`。

`macOS(.v13)` 保留，但它只是宿主构建用（`swift build` / `swift test` 不需要模拟器），
不是产品平台。

### 2. 四层规则用脚本机检，不靠自觉

`ios/Tools/check-module-graph.swift` 是 iOS 版的 `verifyModuleGraph`，跑在 CI 和本地
`Tools/build-test.sh` 里。它读 `Package.swift` 的方式是 `swift package dump-package`
（**不是**正则扫文本——正则版在别人重排 manifest 之后会静默通过，那正是最坏的失败方式），
断言：`AppKitUI` 不依赖 `AppKitNet`/`AppKitData`；`AppKitUpdateChecker`/`AppKitLogKit`/
`AppKitBackupKit`/`AppKitSafeModeKit` 零内部依赖；`AppKitCommon`/`AppKitInit` 零内部依赖；
任何 `AppKit*` 不依赖 `Feature*`、`Feature*` 互不依赖；每个 library target 都有同名测试 target。

### 3. 没有 DI 框架，装配是"协议 + 一个组合根"

Android 的 6 个 `-hilt` 伴生模块在 iOS 侧**不建**（例外见下面第 3b 条）。原因不是偷懒：让每个模块依赖某个 DI
框架，等于给每个模块加一条指向框架的外部边，而框架既不是 Tier 1 也不是 Tier 0，四层规则
会立刻失效。替代方案是 `ios/Examples/Composition/Composition.swift`——一个约 150 行的
组合根，逐段对应那 6 个 Hilt 模块，也是"跨 Tier 1 边界的两条桥"（`NetworkMetricsSink → Telemetry`、
`AuthTokenProvider → WebSocketTokenProvider`）唯一允许存在的地方，和 Android 把它们关在
`-hilt` 模块里的思路一致。

### 3b. 但两个 Tier-3 桥是**真 target**，不是组合根里的代码

`auth-net-hilt` / `net-telemetry-hilt` 不是"装配细节"，它们是 Android 侧唯一允许跨越
Tier-1 边界的两个地方。把它们留在组合根示例里等于把这条规则变成一段没有机检的注释，
所以 iOS 侧建了两个真 target：`AppKitAuthNetBridge`（`Authorization` 注入 + 401 单飞
刷新重放一次 + WebSocket token 适配）和 `AppKitNetTelemetryBridge`（`NetworkMetricsSink`
→ `Telemetry`）。规则同样进脚本：桥的依赖必须**正好**是自己那两个 Tier-1 侧，且
**包内任何 library target 都不得依赖桥**——只有宿主的组合根可以。

代价是 `AppKitNet` 必须提供一个接缝。做法是 additive 的：新增 `HTTPRequestInterceptor`
协议（`decorate` + `authorizeRetry` 两个钩子，对应 OkHttp 的 `Interceptor` + `Authenticator`）
和两个带 `nil` 默认值的构造参数，既有签名一个没改，`AppKitNet` 依旧 import 不到
`AppKitAuth`。

### 4. vendor leaf 只写文档，不加依赖

`telemetry-firebase` / `auth-firebase` / `backupkit-drive` 在 iOS 侧没有代码。`Package.swift`
的 `dependencies:` 保持空数组。将来要加，唯一合法形态是独立 target，且必须逐条满足
ADR 0011 的四条件（`ios/README.md` 里有对照表），外加过图检查脚本。

### 5. 平台强制的差异：写进文档，不假装 parity

这几条是**做不到**，不是没做，`ios/README.md` 的"差异清单"里与"待办"分开列：

| 差异 | 原因 |
|---|---|
| `AppKitSafeModeKit` 不能伪装应用图标 | iOS 没有 `activity-alias` 的等价物，运行时换图标不存在。退化为场景级伪装（进 app 先见伪装网页 + 下拉长按 + 设备凭据） |
| `AppKitUpdateChecker` 不下载/不校验/不安装 APK | iOS 上这条链既无必要也不合规；`UpdateInfo` 用 `appStoreID` 取代 `apkUrl`+`sha256`，跳 App Store |
| `Feature*` 屏幕全部无状态 | 纯 CLT 工具链下 `@State` 宏（`SwiftUIMacros`）不可用；恰好和 Android 的 Screen(无状态)/Route 拆分对齐，宿主自己持状态 |
| `AppKitBackupKit` 与 Android 容器**不兼容** | iOS 用 `SBKI`、Android 是 `SBK1`（48B 固定头 + AES-CTR 流式 + HMAC + PBKDF2 + zip 载荷），移植 >900 行且 CryptoKit 没有 AES-CTR。`AppKitLogKit` **已经**双向兼容 `LKF1`（见第 8 条），别再把它算进这一条 |
| `AppKitDownloadKit → AppKitNet` 保留 | ADR 0013 破例的三个理由在 iOS 由 `URLSession` 白给，这条边**不必要**；保留只为映射 1:1 + 复用 `NetworkMetricsSink`。单独用 downloadkit 时删掉它是安全的（要同步改三处，README 写明） |

### 6. `swift test` 依赖 Xcode 的 XCTest，脚本负责兜住

XCTest 随 Xcode 提供，不随 Command Line Tools 提供。`xcode-select -p` 指向 CLT 时
`swift build` 能过、`swift test` 报 `unable to resolve module dependency: 'XCTest'`。
`ios/Tools/build-test.sh` 检测到这种情况会**只为这次运行**导出 `DEVELOPER_DIR`，
不改机器全局设置；CI 上直接用 macOS runner 自带的 Xcode。

### 7. 数值口径能对齐的都对齐，对齐不了的写进差异清单

"和 Android 同构"不只是模块形状，还包括用户/后端能看到的数值。已经对齐并加测试的：

- `DownloadSummary.overallPercent`：照 Android `DownloadService.summarize` —— 只算 **running**
  的任务、任一 running 任务的总大小未知就整体 `-1`、其余情况用**字节加权** `sum(done)/sum(total)`
  （不是各任务比率的算术平均：1 GB 和 10 MB 两个任务，均值会说"50%"，而 99% 的字节还没下）。
  截断而非四舍五入，也是照 Android 的整数除法。

一时对不齐的（都已写进 `ios/README.md` 的差异清单，不是"忘了"）：`activeCount` 在 iOS 拆出了
`queuedCount`、WS 的 `handshake_millis` 只能是下界、`MetricKit` 仍在用 `MX*` 而不是 iOS 27 的
`MetricReport` 异步流。

### 8. 跨端"同一份数据"靠 fixture 锁，不靠约定

iOS 的 `AppKitLogKit` 现在写/读 Android 已发布的 `LKF1`（逐字节对齐），验收方式是**两份提交进仓库的
golden vector**：Android 写的档（Swift 逐字段断言）+ Swift 写的档（Kotlin 用独立解码器断言，同一条路
`tools/logkit-decrypt` 也解得了）。两侧的 writer 都有可注入的随机源/时钟/pid/进程标签，所以"提交的
fixture 仍然等于今天 writer 的输出"本身是可断言的——改一侧而忘了重生成，另一侧立刻红。

配套的是运维工具 `logkit-decrypt`（`ios/Sources/LogKitDecrypt`）：参数/输出/退出码与 Android 的
`tools/logkit-decrypt` 逐字相同，所以一份 runbook 两端通用。它作为**可执行 target** 进图检查：
不需要测试 target，且任何库不得依赖它——一个支持工具不该成为 SDK 的链接期依赖。

`AppKitBackupKit` 的容器**没有**做同样的对齐，判断依据是成本而不是价值：Android 的 `SBK1` 是
48B 固定头 + AES-CTR 流式 + HMAC + PBKDF2 + zip 载荷，而 CryptoKit 连 AES-CTR 都没有
（要 `CommonCrypto`），移植量过 900 行。README 的"待办 1"写了建议的落地顺序（头 → 流式管线 →
zip 载荷，每步一个共享 fixture 收口），下一个人照着做即可。

## Consequences

- **两半各自独立可验，互不阻塞**：Android 侧 `./gradlew ...`，iOS 侧
  `cd ios && ./Tools/build-test.sh`。改了一边不需要跑另一边的 gate，除非改动同时触及
  两半（比如新增一个能力模块——那时映射表、图检查脚本、ADR 都要同步）。
- **iOS 侧仍然是脚手架，不是完整产品**：21 个 target 都能编、每个都有测试，能力层已补齐
  到"和 Android 同构"的程度（认证拦截 + 全局 WS metrics + 卡顿/崩溃与 hang 采集 + 下载并发
  队列），但 `feature-*` 只有最小屏幕，logkit/backupkit 与 Android 的线格式尚未打通，
  backupkit 没有增量与媒体上传——剩下的 7 条都在 `ios/README.md` 的"待办"里，别当完成品用。
- **`ios/` 可以整个删掉**，不影响 Android 构建的任何一行（没有 `settings.gradle.kts`
  引用，没有 Gradle 任务依赖）。反之亦然。
- 验证矩阵（本轮全绿）：`swift build`（clean，0 warning）、`swift test`（21 个 test bundle /
  370 个用例全通过）、`swift Tools/check-module-graph.swift`（21 library + 21 test target +
  1 可执行工具，无非法边；脚本的失败形态——非法边、禁止边、反向依赖、桥表漂移、库依赖工具
  ——都实测过会非零退出）、`swift run logkit-decrypt`（对两侧 golden vector 实跑，退出码 0/1/2
  都验过）、**iOS 27.0 模拟器**（iPhone 17）上 `xcodebuild test -scheme SanatoAppKit-Package` 全套通过
  ——这是唯一能覆盖 `#if canImport(UIKit)` / `MessageUI` / `MetricKit` 那半边的验证，macOS 宿主永远编不到
  （每个 library target 也都能单独 `xcodebuild -scheme <Target> -destination 'generic/platform=iOS Simulator' build`）、
  Android 侧 `:logkit:test :logkit:apiCheck :logkit-decrypt:test spotlessCheck`、以及
  `ios/Demo/run-demo.sh` 把 demo 装进 **iPhone 17 / iOS 27.0 模拟器**逐 tab 截图，其中 "Runs" 页
  真跑能力层（logkit 安装/写入/flush/导出、设置往返、下载汇总、更新节流、备份增量、卡顿聚合、
  网络状态）七项全绿——这一趟抓出了两个真问题：`BackupIncrement.plan` 的 `remoteEntryKeys` 文档与
  实现相反（已改文档）、`NetworkMonitor.currentIsOnline` 在首次 path 更新前是 `false`（已写进协议注释）。
  部署目标是 iOS 27.0，见 1b。
- **一个真实的 flake 与它的修法值得记下**：`JankSampler.flush()` 原先按 `Dictionary` 顺序
  输出每个屏幕的 `FrameReport`，字典序在两次运行之间会变，导致"按位置断言上报顺序"的测试
  约 50% 概率红。修法不是放松测试，而是让实现**按首见顺序**输出（内部 `screenOrder` 数组）：
  一份顺序不稳定的上报列表本身就是回归来源。
