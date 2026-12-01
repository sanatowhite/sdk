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

### 1. `ios/` 是一个独立的 SPM 包，17 个 library target 与 Android 一一对应

命名规则机械可推导：`core-common` → `AppKitCommon`，`feature-settings` → `FeatureSettings`
（去掉 `:` 与连字符）。完整映射表在 `ios/README.md`。

不在 Gradle 构建里、没有 tag、没有 registry、没有 `.podspec`：**iOS 侧不发布**，作为源码包
跟随仓库走。两半之间唯一的连接是 `docs/adr/`。

### 2. 四层规则用脚本机检，不靠自觉

`ios/Tools/check-module-graph.swift` 是 iOS 版的 `verifyModuleGraph`，跑在 CI 和本地
`Tools/build-test.sh` 里。它读 `Package.swift` 的方式是 `swift package dump-package`
（**不是**正则扫文本——正则版在别人重排 manifest 之后会静默通过，那正是最坏的失败方式），
断言：`AppKitUI` 不依赖 `AppKitNet`/`AppKitData`；`AppKitUpdateChecker`/`AppKitLogKit`/
`AppKitBackupKit`/`AppKitSafeModeKit` 零内部依赖；`AppKitCommon`/`AppKitInit` 零内部依赖；
任何 `AppKit*` 不依赖 `Feature*`、`Feature*` 互不依赖；每个 library target 都有同名测试 target。

### 3. 没有 DI 框架，装配是"协议 + 一个组合根"

Android 的 6 个 `-hilt` 伴生模块在 iOS 侧**不建**。原因不是偷懒：让每个模块依赖某个 DI
框架，等于给每个模块加一条指向框架的外部边，而框架既不是 Tier 1 也不是 Tier 0，四层规则
会立刻失效。替代方案是 `ios/Examples/Composition/Composition.swift`——一个约 150 行的
组合根，逐段对应那 6 个 Hilt 模块，也是"跨 Tier 1 边界的两条桥"（`NetworkMetricsSink → Telemetry`、
`AuthTokenProvider → WebSocketTokenProvider`）唯一允许存在的地方，和 Android 把它们关在
`-hilt` 模块里的思路一致。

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
| `AppKitLogKit` / `AppKitBackupKit` 与 Android 格式**不兼容** | 刻意用不同 magic（`LKFI`/`SBKI` vs `LKF1`/`SBK1`）：混喂立刻 `.badMagic` 失败，而不是解出垃圾。打通需要跨工具链 golden vector 测试集，属于待办 |
| `AppKitDownloadKit → AppKitNet` 保留 | ADR 0013 破例的三个理由在 iOS 由 `URLSession` 白给，这条边**不必要**；保留只为映射 1:1 + 复用 `NetworkMetricsSink`。单独用 downloadkit 时删掉它是安全的（要同步改三处，README 写明） |

### 6. `swift test` 依赖 Xcode 的 XCTest，脚本负责兜住

XCTest 随 Xcode 提供，不随 Command Line Tools 提供。`xcode-select -p` 指向 CLT 时
`swift build` 能过、`swift test` 报 `unable to resolve module dependency: 'XCTest'`。
`ios/Tools/build-test.sh` 检测到这种情况会**只为这次运行**导出 `DEVELOPER_DIR`，
不改机器全局设置；CI 上直接用 macOS runner 自带的 Xcode。

## Consequences

- **两半各自独立可验，互不阻塞**：Android 侧 `./gradlew ...`，iOS 侧
  `cd ios && ./Tools/build-test.sh`。改了一边不需要跑另一边的 gate，除非改动同时触及
  两半（比如新增一个能力模块——那时映射表、图检查脚本、ADR 都要同步）。
- **iOS 侧现在是脚手架，不是完整产品**：17 个 target 都能编、每个都有测试，但
  `feature-*` 只有最小屏幕，`AppKitNet` 没有认证拦截器，telemetry 没有 ANR/卡顿采集器，
  downloadkit 的并发上限没真正执行——10 条都在 `ios/README.md` 的"待办"里，别当完成品用。
- **`ios/` 可以整个删掉**，不影响 Android 构建的任何一行（没有 `settings.gradle.kts`
  引用，没有 Gradle 任务依赖）。反之亦然。
- 验证矩阵（本次全绿）：`swift build`（clean，0 warning）、`swift test`（17 个 test bundle
  全通过）、`swift Tools/check-module-graph.swift`（17 library + 17 test target，无非法边；
  脚本的失败形态——非法边、禁止边、反向依赖——也实测过会非零退出）。
