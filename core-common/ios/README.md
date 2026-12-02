# AppKitCommon — 跨模块共享的值类型：`AppResult` / `UiState` / `AppBuildInfo` / `BuildEnvironment`

> Android 对应：`:core-common`｜依赖（机检）：**无**（Tier 1，零内部依赖，可单独 `swift build --target AppKitCommon`）｜谁依赖它：`AppKitUI`、`AppKitNet`、`AppKitData`、`AppKitTelemetry`、`AppKitAuth`、`AppKitDownloadKit`，以及 `FeatureSettings`/`FeatureFeedback`/`FeatureAuth`（Tier 3 桥与 `AppKitInit`/`AppKit*Kit` 不依赖它）

## 它做什么 / 不做什么

做四件事：

1. `AppResult<Success>` —— 每个能力模块对外返回的统一结果类型（`.success` / `.failure(any Error)`）。
2. `UiState<Data>` —— "数据 + 加载中 + 错误"的组合态，`AppKitUI` 的四态视图就是它的渲染器。
3. `AppBuildInfo` —— 从 `Bundle` 零配置读出包名/版本/构建号，并提供 `displayVersion` / `formattedBuildTime()`。
4. `BuildEnvironment` / `RuntimeBuildEnvironment` —— 运行时判断"这是不是调试构建"。

**不做**：

- **不做错误分类。** `.failure` 只装 `any Error`；`AppError`（网络）、`AuthError`、`UserSettingsError`、`DownloadError` 各自归自己模块所有，永不提升到这里。
- **不 import 任何 UI 框架**（没有 `SwiftUI`/`UIKit`）——否则每个依赖它的模块都会被动拉进 UI。
- **不做 DI。** Android 侧同一模块里的 `IoDispatcher`/`DefaultDispatcher`/`MainImmediateDispatcher` 三个 qualifier 在 iOS **没有对应物**（见"与 Android 的差异"）。
- **不写 `UserDefaults`、不发请求、不读钥匙串。** 它是纯值类型 + 两个纯函数。
- **不猜 `gitSHA` / `buildTimeMillis`。** 本包没有 codegen 步骤，真值由宿主注入。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AppResult` | `enum AppResult<Success> { case success(Success); case failure(any Error) }` | 跨公开边界的返回值 | `.failure` 的 `Error` 是**原实例**，不重新包装 |
| `AppResult.value` | `var value: Success? { get }` | `.failure` 时为 `nil` | 只读糖；管道里优先用 `map`/`onSuccess` |
| `AppResult.error` | `var error: (any Error)? { get }` | `.success` 时为 `nil` | — |
| `AppResult.isSuccess` | `var isSuccess: Bool { get }` | 分支 | — |
| `AppResult.get` | `func get() throws -> Success` | 适配会 `throw` 的老 API | `.failure` 时原样抛那个 `Error`；包内只有 `AppKitDownloadKit.Downloader.run(id:)` 一处用它 |
| `AppResult.map` | `func map<NewSuccess>(_ transform: (Success) -> NewSuccess) -> AppResult<NewSuccess>` | 变换成功值 | 失败侧**同一个** `Error` 穿过 |
| `AppResult.flatMap` | `func flatMap<NewSuccess>(_ t: (Success) -> AppResult<NewSuccess>) -> AppResult<NewSuccess>` | 串两个可能失败的步骤 | 压平一层嵌套 |
| `AppResult.onSuccess` / `onFailure` | `@discardableResult func onSuccess(_:) -> AppResult<Success>`（`onFailure` 同理） | 中途加副作用 | 返回 `self`，可链式 |
| `AppResult.==` | `Equatable where Success: Equatable` | 测试断言 | **两个 `.failure` 永远相等**（只比"有没有错"） |
| `UiState` | `struct UiState<Data> { var data: Data?; var isLoading: Bool; var error: (any Error)? }` | 页面组合态 | **struct + 可空字段，不是 enum** |
| `UiState.init` | `init(data: Data? = nil, isLoading: Bool = false, error: (any Error)? = nil)` | 直接构造 | 三个字段都能同时非空/非 nil（这是特性） |
| `UiState.isEmpty` | `var isEmpty: Bool` | 该渲染空态 | `!isLoading && error == nil && data == nil` |
| `UiState.isInitialLoading` | `var isInitialLoading: Bool` | 全屏 spinner | `isLoading && data == nil` |
| `UiState.isRefreshing` | `var isRefreshing: Bool` | 小刷新指示器 | `isLoading && data != nil` |
| `UiState.loading` | `static func loading(previous: Data? = nil) -> UiState<Data>` | 开始/重开一次加载 | 传 `previous` 就保留旧数据 |
| `UiState.success` | `static func success(_ data: Data) -> UiState<Data>` | 加载成功 | — |
| `UiState.failure` | `static func failure(_ error: any Error, previous: Data? = nil) -> UiState<Data>` | 失败但可展示旧数据 | 传 `previous` 时 `isEmpty == false` |
| `UiState.==` | `Equatable where Data: Equatable` | 测试断言 | 错误**按有无**比较，不比内容 |
| `AppBuildInfo` | `struct`：`bundleIdentifier`/`appName`/`versionName`/`buildNumber`/`versionCode`/`gitSHA`/`buildTimeMillis`/`isDebugBuild` | 构建信息快照 | 全部 `let`；`Equatable` |
| `AppBuildInfo.current` | `static func current(bundle: Bundle = .main, environment: BuildEnvironment = RuntimeBuildEnvironment.makeCurrent(), gitSHA: String = "", buildTimeMillis: Int64 = 0) -> AppBuildInfo` | 从 `Info.plist` 读 | 组合根调**一次**，往下传 |
| `AppBuildInfo.numericVersionCode` | `static func numericVersionCode(from buildNumber: String) -> Int` | `"42"→42`，`"1.2.3"→0`，`""→0` | 只接受**纯数字**；溢出/非法 → `0` |
| `AppBuildInfo.displayVersion` | `var displayVersion: String` | `"1.4.0 (42)"` | `buildNumber` 为空或等于 `versionName` 时只给 `versionName` |
| `AppBuildInfo.formattedBuildTime` | `func formattedBuildTime(locale: Locale = .current, timeZone: TimeZone = .current) -> String` | `yyyy-MM-dd HH:mm` | `buildTimeMillis <= 0` → `"-"`；测试里必须显式传 locale/时区 |
| `BuildEnvironment` | `protocol { var isDebugBuild: Bool { get } }` | "是不是调试构建"的接缝 | 只有一个属性，便于注入 stub |
| `RuntimeBuildEnvironment` | `init(isDebugBuild: Bool)` / `static func makeCurrent(bundle: Bundle = .main)` | 生产实现 | 运行时信号优先，编译期 `DEBUG` 只是兜底 |

`internal`（不是 API，但改实现时会碰到）：`RuntimeBuildEnvironment.hasTaskAllowEntitlement(bundle:)`、`RuntimeBuildEnvironment.compileTimeDebugFlag`。

## 不变量（改代码前必读）

1. **`.failure` 只带 `any Error`，不带分类。** 分类属于各能力模块（`AppError.kind` / `AuthError.kind` / `UserSettingsError.kind`）。违反了会怎样：一旦在这里引入一个"通用错误枚举"，六个能力模块的错误都要上爬，`AppKitCommon` 就得反过来依赖它们，零内部依赖当场不成立（`check-module-graph.swift` 会报 `illegal edge`）。
2. **`map` / `flatMap` 透传同一个 `Error` 实例，绝不重新包装。** 违反的后果是"分类丢失"：`error is AppError` 在这条链上变成 `false`，上层再也分不清超时和 500。`AppResultTests.testMapPassesFailureThroughUnchanged` 守着它。
3. **两个 `.failure` 恒相等。** `==` 只比"有没有错"（`any Error` 不是 `Equatable`）。违反了会怎样：想断言"失败原因是哪个错误"的测试会**永远通过**，等于没有断言——要断言原因就显式 `as?` 到具体类型。
4. **`UiState` 必须是 struct + 可空字段，不能改成 enum。** "正在刷新但旧数据还在"（`isLoading && data != nil`）、"失败但旧数据还在"（`error != nil && data != nil`）都是合法组合；封成 enum 要么多出中间态类型，要么状态数随字段指数增长。改成 enum 会让 `AppKitUI.StatePresentation` 的四处分支和每个页面都要重写。
5. **`UiState.loading(previous:)` / `failure(_:previous:)` 必须真的保留 `previous`。** 违反的后果：刷新瞬间内容闪成空白，这是最容易被用户看见的退化。
6. **`UiState` 的 `==` 只比较错误的有无**（同第 3 条的理由）。测试要断言具体错误类型时别用 `UiState` 相等。
7. **`numericVersionCode` 只接受纯数字串**（`"1.2.3"` / `"-1"` / `""` 都是 `0`）。因为 Apple 的 `CFBundleVersion` 是字符串，`"1.2.3"` 合法。违反的后果：把一个点分版本硬塞进 `Int` 会抛/截断，而 `0` 是"不知道"，恰好让 `AppKitUpdateChecker` 退化到点分比较（正确的兜底）。
8. **`isDebugBuild` 先看运行时信号，再退到编译期 `DEBUG`。** 顺序是：① `XCTestConfigurationFilePath` 环境变量（测试进程一定有）→ ② 内嵌 `mobileprovision` 里的 `get-task-allow` 权限 → ③ 本包编译时的 `DEBUG`。违反的后果：宿主用预编译的 Release 依赖图时，`#if DEBUG` 描述的是**依赖**怎么编的，不是 app 怎么编的，会把线上包判成 debug（进而打开 os_log 全量输出或关掉采样）。
9. **`AppBuildInfo.current` 不猜 `gitSHA` / `buildTimeMillis`。** 本包没有 codegen；想把它们塞进 `Info.plist` 由宿主的构建脚本负责，然后照现在这样传进来。
10. **`AppBuildInfo` 的全部字段是 `let`。** 它是启动时的快照，不是可变配置。

## 最小用法（可直接复制）

```swift
import AppKitCommon

enum DemoError: Error { case offline }

// ① 结果管道：失败侧原样穿过，分类信息不丢
let ok: AppResult<Int> = .success(21)
let doubled = ok.map { $0 * 2 }                       // .success(42)
let failed: AppResult<Int> = .failure(DemoError.offline)
precondition(failed.map { $0 * 2 }.error is DemoError) // 同一个错误实例

// ② 页面组合态：刷新时保留旧数据，而不是先清空
let loaded = UiState<[String]>.success(["a"])
let refreshing = UiState<[String]>.loading(previous: loaded.data)
precondition(refreshing.isRefreshing && !refreshing.isInitialLoading && !refreshing.isEmpty)

// ③ 构建信息：组合根构造一次，往后各模块共享同一个快照
let buildInfo = AppBuildInfo.current(bundle: .main)
print(buildInfo.displayVersion)          // "1.4.0 (42)"
print(buildInfo.versionCode, buildInfo.isDebugBuild)

// ④ 测试里替换"是不是 debug"，不要碰真实的 provisioning profile
let asDebug = AppBuildInfo.current(
    bundle: .main,
    environment: RuntimeBuildEnvironment(isDebugBuild: true)
)
print(asDebug.isDebugBuild)              // true
```

## 常见坑 / 不要做

- **不要给 `AppResult` 加 `Failure` 泛型参数，也不要换成 `Result`。** 换成 `Result<Success, Failure>` 会逼每个签名写两遍错误类型，`map` 链也跟着变味；Android 侧刻意同样的取舍。
- **不要在 `AppKitCommon` 里 `import SwiftUI`。** 它现在是"纯 Foundation 值类型"包，`AppKitDownloadKit`、`AppKitLogKit` 之类的非 UI 消费者都靠这一点保持轻；一旦引入 UI，`swift build --target AppKitCommon` 也会变慢，且破坏了"UI 归 AppKitUI"的边界。
- **不要把 `isDebuggableBuild()` 简化成 `#if DEBUG`。** 见不变量 8，这在预编译依赖图里是**静默错误**。
- **不要用 `versionCode` 当唯一的版本比较依据。** 非纯数字的 `CFBundleVersion`（如 `"1.0-beta"`）会得到 `0`；要比较版本请用 `AppKitUpdateChecker.VersionCompare`（数字优先，退化到逐段比较）。
- **不要在测试里裸调 `formattedBuildTime()`。** 它默认 `Locale.current` / `TimeZone.current`，CI 机器时区一变断言就红——`AppBuildInfoTests` 里传的是 `en_US_POSIX` + UTC。
- **不要把 `UiState.error` 换成 `String`。** 上层需要 `as? AppError` 做分支（例如"离线"要不要显示重试按钮）。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppResultTests'"    # 4 个：map 变换、失败透传、两个副作用钩子、get 重抛
swift test   # 全量跑，按 suite 名 grep "Test Suite 'UiStateTests'"      # 3 个：loading 保旧数据、failure 保旧数据、空态判定
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppBuildInfoTests'" # 4 个：纯数字 versionCode、displayVersion、formattedBuildTime、current 读 Bundle
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-common/ios/Tests/AppKitCommonTests/AppResultTests.swift`（一个文件里三个 suite：`AppResultTests` / `UiStateTests` / `AppBuildInfoTests`）。
- **没测到的**（改这些地方要自己补）：
  - `RuntimeBuildEnvironment.hasTaskAllowEntitlement(bundle:)` 的真实 `mobileprovision` 解析（只测了 `RuntimeBuildEnvironment(isDebugBuild:)` 这个注入路径，`makeCurrent` 没测）。
  - `AppBuildInfo.current` 的 `appName` 回退链（`CFBundleDisplayName` → `CFBundleName` → `bundleIdentifier` → `""`）与缺失 key 的情形。
  - `displayVersion` 的 `buildNumber == versionName` 分支。
  - `UiState.isLoading == true` 且 `error != nil` 的组合（合法但没有用例）。

## 与 Android 的差异

1. **少了三个 dispatcher qualifier**（`IoDispatcher` / `DefaultDispatcher` / `MainImmediateDispatcher`）。Swift 用 `async`/`await` + actor 表达调度，没有"注入一个 `CoroutineDispatcher`"这件事；对应的 `:core-common-hilt` provider 也就没有 iOS 等价物（组合根直接 `new`）。
2. **`AppBuildInfo` 的字段名和字段集不同**：`applicationId` → `bundleIdentifier`，`appLabel` → `appName`，`gitSha` → `gitSHA`；**多两个字段** `buildNumber: String`（Apple 的 `CFBundleVersion` 是字符串，`"1.2.3"` 合法）与 `versionCode: Int`（它的纯数字投影）。Android 只有一个 `Long` 型的 `versionCode`，所以那边不需要 `numericVersionCode` 这层投影。
3. **`isDebuggableBuild()` → `BuildEnvironment` 协议 + `RuntimeBuildEnvironment`。** Android 读 `ApplicationInfo.FLAG_DEBUGGABLE`（一个同步查询）；iOS 没有等价标志，只能看 `get-task-allow` 权限，并为此提供了可注入的协议（测试/预发能强制取值）。
4. **`UiState` 的静态构造多一个 `previous:` 参数**（`loading(previous:)` / `failure(_:previous:)`）。Android 侧是 `loading()` / `failure(error)`，刷新时"保留旧值"由 ViewModel 自己拼；iOS 把这件事做成显式参数，因为 `AppKitUI.StateContent` 直接吃 `UiState`。
5. **`AppResult` 是 `enum` + `any Error`**（Swift 没有 sealed class）；`AppResult.==` 是 iOS 独有的便利（Android 侧 `AppResult` 不带 `equals`）。
6. **没有 `AppBuildInfo` 的 Hilt provider**：Android 由 `:core-common-hilt` 提供单例绑定，iOS 由组合根调一次 `AppBuildInfo.current(bundle:)` 再往下传（`Examples/Composition/Composition.swift` 的 `buildInfo`）。
