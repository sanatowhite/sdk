# AppKitTelemetry — 遥测抽象 + 采样/组合子 + 卡顿与崩溃/hang 采集

> Android 对应：`:core-telemetry`｜依赖（机检）：`AppKitCommon`、`AppKitInit`（后者只为 `StartupReportingInitializer` 是 `AppInitializer`）｜谁依赖它：`FeatureFeedback`、Tier-3 桥 `AppKitNetTelemetryBridge`，以及宿主组合根

## 它做什么 / 不做什么

做四件事：

1. `Telemetry` 抽象 —— 固定 schema 的强类型方法（`startup`/`frame`/`networkRequest`/`crash`/`anr`/`screenView`）+ `event(_:params:)` 逃生口；实现有 `NoOpTelemetry` / `OSLogTelemetry` / `CompositeTelemetry` / `SamplingTelemetry`。
2. `DiagnosticLogSink` —— `Telemetry` 结构上装不下的两类信号的落点（崩溃处理器自己、hang 的原始文本），外加 `InMemoryDiagnosticLogSink` / `TelemetryDiagnosticLogSink`。
3. 启动耗时 —— `StartupReportingInitializer`（唯一一个 `AppInitializer`）。
4. 卡顿与崩溃/hang 采集 —— `JankSampler`（纯逻辑）+ `JankFrameDriver`/`JankMonitor`（帧源）、`MetricKitReporter`（映射）+ `MetricKitCollector`（订阅 MetricKit）。

**不做**：

- **不含任何真后端**（Firebase/APM）。本包 `dependencies: []`，vendor 实现只写文档（`../README.md` 的"vendor 实现的唯一合法位置"）。
- **不采集内存**（Android 有 `MemorySampler`），也没有 `RingLogBuffer`（内存环形缓冲）——持久化日志是 Tier-0 的 `AppKitLogKit` 的事。
- **不自己注册。** 没有 `+load`、没有全局单例自动订阅、没有"装上就采集"。卡顿与 MetricKit 采集**默认关闭**，宿主显式打开；`AppInitializers` 由组合根驱动。
- **不写崩溃文件、不在下次启动 drain。** iOS 的崩溃/hang 由系统（MetricKit）回捞，本模块不碰文件系统（这也是它没有 `CrashRecorder` 的原因）。
- **不 import `AppKitLogKit`。** 反方向的桥（`DiagnosticLogSink` → logkit）留在组合根，见 `Examples/Composition/Composition.swift` 的 `LogKitDiagnosticLogSink`。
- **不在 `Telemetry.event` 里做类型转换。** 参数是 `[String: String]`，数字由调用方格式化。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `Telemetry` | `protocol: AnyObject { var isEnabled: Bool; event(_:params:); screenView(_:); startup(_:); frame(_:); networkRequest(_:); crash(_:fatal:); anr(_:) }` | 遥测后端 | `crash` **永不采样** |
| `Telemetry.event` | `func event(_ name: String)` （扩展） | 无参事件 | 等价于 `params: [:]` |
| `Telemetry.eventIfEnabled` | `func eventIfEnabled(_ name: String, params: () -> [String: String])` | 关闭时零成本 | `isEnabled == false` 时**根本不构造**参数 |
| `LaunchType` | `enum { case cold; case warm }` | 启动类型 | — |
| `StartupReport` | `init(launchType:timeToInitialDisplayMillis:timeToFullDisplayMillis: Int64? = nil)` | 启动耗时 | 单位毫秒 |
| `FrameReport` | `init(screenName:totalFrames:jankyFrames:jankyFrameRatio:)` | 按屏聚合的卡顿 | 不暴露任何 UI 框架类型 |
| `NetworkRequestReport` | `init(routeTemplate:method:httpStatus: Int?, totalMillis:failed:)` | 单请求耗时 | `httpStatus == nil` 表示**传输失败**（不是 0/-1） |
| `AnrSource` | `enum { case watchdog; case foregroundBeacon }` | hang 来源 | iOS 侧实际只会出现 `.watchdog`（MetricKit） |
| `AnrReport` | `init(source: AnrSource)` | 不响应的**计数** | 只有 `source`，时长走 `anr` 事件的参数 |
| `NoOpTelemetry` | `static let shared`、`init()` | 默认后端 | `isEnabled == false`，`crash` 也丢 |
| `CompositeTelemetry` | `init(_ backends: [any Telemetry])` | 扇出 | `isEnabled = 任一为 true`；**`crash` 无视 `isEnabled`** |
| `SamplingTelemetry` | `init(delegate: any Telemetry, sampleRate: Double, randomValue: Double)` | 会话级采样 | `sampleRate` 被 clamp 到 `0…1`；`randomValue < rate` 即入选 |
| `SamplingTelemetry.isSessionSampledIn` | `var: Bool` | 本次会话是否入选 | 调试浮层用 |
| `OSLogTelemetry` | `init(subsystem: String, category: String = "telemetry", enabled: Bool = false)` | 开发期日志后端 | `enabled` **默认 `false`**（opt-in）；`crash` **无视** `enabled`；输出 payload 默认 `.private`，仅 `#if DEBUG` 为 `.public` |
| `DiagnosticLevel` | `enum { debug, info, warning, error, fatal }` | 诊断级别 | 刻意**不是** `AppKitLogKit.LogLevel` |
| `DiagnosticLogSink` | `protocol { func log(level:tag:message:error:) }` | 诊断日志落点 | 只有两类信号走这里 |
| `NoOpDiagnosticLogSink` | `static let shared` | 默认 sink | 什么都丢 |
| `InMemoryDiagnosticLogSink` | `Line`（`level`/`tag`/`message`/`hasError`）+ `var lines: [Line]` | 测试 / 调试查看器 | 只存"有没有 error"，不存 error 本体 |
| `TelemetryDiagnosticLogSink` | `init(telemetry:tagPrefix: String = "")` | sink → `Telemetry` | 每条发 `diagnostic_log` 事件；`error` 且 level 为 `error`/`fatal` 时**另外**补一条 `crash` |
| `StartupReportingInitializer` | `init(telemetry: any Telemetry, launchType: LaunchType = .cold)` | 启动耗时上报 | `group == .eager`；交给 `AppInitializers` |
| `TelemetrySignalName` | `static let jank = "jank"`、`static let anr = "anr"` | 两个事件名的唯一来源 | 别的信号都用强类型方法 |
| `JankPolicy` | `init(jankyFrameMillis: 16, reportThresholdMillis: 100, reportCooldownMillis: 5_000)` | 卡顿阈值 | 120Hz 设备应传 `jankyFrameMillis: 8` |
| `JankSampler` | `init(telemetry:policy:screenName: String = unknownScreenName, nowMillis: @escaping () -> Int64 = { 墙钟毫秒 })` | 纯逻辑采样器 | 不 import UIKit/MetricKit，不读 `Date()`（可注入） |
| `JankSampler.unknownScreenName` | `static let = "unknown"` | 默认屏名 | — |
| `JankSampler.screenName` | `var: String` / `func setScreen(_ name: String)` | 读/切当前屏名 | 帧按 `record` 时的屏名归桶 |
| `JankSampler.longestFrameMillis` | `var: Double` | 当前窗口最长帧 | `flush()` 后归 0 |
| `JankSampler.record` | `func record(frameDurationMillis: Double)` | 喂一帧 | 非有限/负值**被忽略**（不 clamp） |
| `JankSampler.flush` | `func flush()` | 每屏一条 `FrameReport` 并清窗口 | 按**首见顺序**输出；空窗口不报 |
| `JankFrameDriver` | `protocol: AnyObject { start(onFrame: @escaping (Double) -> Void); stop() }` | 帧源接缝 | 重复 `start` 是 no-op |
| `ManualJankFrameDriver` | `init()`、`deliver(frameDurationMillis:)`、`isRunning` | 手工喂帧（无 UIKit / 测试 / 自建帧源） | 唯一入口是 `deliver` |
| `DisplayLinkJankDriver` | `init()`（**仅 `#if canImport(UIKit)`**） | `CADisplayLink` 差分 | 首个 tick 的绝对时间戳被丢弃 |
| `JankMonitor` | `init(sampler: JankSampler, driver: (any JankFrameDriver)? = nil)` | "开没开 + 有没有帧源" | `isEnabled` 初始 `false` |
| `JankMonitor.isEnabled` | `var: Bool`（可写） | 宿主/同意书的开关 | 置 `false` 会**立刻** `stop()` |
| `JankMonitor.start` | `@discardableResult func start() -> Bool` | 开始采集 | 只有 `enabled && driver != nil` 才 `true` |
| `JankMonitor.stop` / `.flush` / `.isRunning` | `func stop()` / `func flush()` / `var isRunning: Bool` | 停 / 上报窗口 / 查询 | `flush` 只上报，不停采集 |
| `MetricKitReporter` | `init(telemetry: any Telemetry)`；`report(_: MetricKitMetricSummary)`、`report(_: MetricKitDiagnosticSummary)` | MetricKit 汇总 → `Telemetry` | 无状态、线程安全 |
| `MetricKitCollector` | `init(reporter: MetricKitReporter, enabled: Bool = false)`；`install() -> Bool`、`uninstall()`、`isRunning` | 订阅 `MXMetricManager` | 默认关；`install()` 可重复调 |
| `MetricKitHistogram` | `init(buckets: [MetricKitHistogramBucket])`；`sampleCount`/`meanMillis: Int64?`/`totalMillis: Int64?` | 桶化直方图 | 代表值取桶**上界**；空直方图 → `nil`（不是 0） |
| `MetricKitHistogramBucket` | `init(upperBoundMillis: Double, count: Int64)` | 一个桶 | — |
| `MetricKitLaunchSummary` | `init(timeToFirstDrawMillis: Int64?, timeToResumeMillis: Int64?)` | 启动 | TTFD → `.cold`；resume → `.warm` |
| `MetricKitHangSummary` | `init(meanHangMillis:totalHangMillis:hangCount:)` | 不响应聚合 | — |
| `MetricKitMetricSummary` | `init(launch: MetricKitLaunchSummary? = nil, hang: MetricKitHangSummary? = nil)` | `MXMetricPayload` 的替身 | — |
| `MetricKitCrashDiagnosticSummary` | `init(exceptionType: String?, signal: Int?, terminationReason: String?, hasCallStack: Bool)` | 一次崩溃 | 调用栈本体**不转发**（多 KB JSON） |
| `MetricKitHangDiagnosticSummary` | `init(hangMillis: Int64, hasCallStack: Bool)` | 一次 hang | — |
| `MetricKitDiagnosticSummary` | `init(crashes: [...], hangs: [...])` | `MXDiagnosticPayload` 的替身 | — |
| `MetricKitCrashError` | `init(exceptionType:signal:terminationReason:hasCallStack:)` | 交给 `crash` 的 `Error` | `fatal` 恒为 `true` |

`internal`（改实现时会碰）：`JankSampler.droppedFrames(for:budgetMillis:)`、`MetricKitReporter.params(...)`、`MetricKitSubscriber`、`MetricKitPayloadReader`（全部在 `#if canImport(MetricKit) && os(iOS)` 里）。

## 不变量（改代码前必读）

1. **崩溃永不采样。** 三个位置都必须无条件转发：`SamplingTelemetry.crash`（不判会话）、`CompositeTelemetry.crash`（不判 `isEnabled`）、`OSLogTelemetry.crash`（不判 `enabled`）。违反的后果是系统性的：采样掉崩溃 = 崩溃率被按采样率稀释，而崩溃率恰恰是最不能有偏差的指标。三条各有一个用例（`testCrashBypassesSampling` / `testCrashReachesDisabledBackends`）。
2. **采样是会话级的一次抽样，不是每事件抽样。** `SamplingTelemetry` 在 `init` 里做**一次** `randomValue < sampleRate` 判定，之后整个会话共用。违反的后果：同一条漏斗的 A、B 两步被独立抽样，漏斗转化率变成噪声。所以在组合根里传 `Double.random(in: 0..<1)`，一次启动只抽一次。
3. **`event` 的参数类型是 `[String: String]`。** 数字必须由调用方格式化（`String(Int(...))`），布尔用 `"1"/"0"`（桥与 `MetricKitReporter` 都这么做）。违反的后果：`Any` 会让 `Telemetry` 不再是 `Sendable`，并且每个调用点都要装箱。
4. **后端永不自己注册。** `JankMonitor.isEnabled` 初始 `false`、`MetricKitCollector(enabled:)` 默认 `false`、`StartupReportingInitializer` 由组合根塞进 `AppInitializers`。这就是 Android "collectors never self-register" 的 iOS 形态。违反了会怎样：用户撤回同意后还在采集，而这在测试里看不出来。
5. **`JankSampler.flush()` 按首见顺序输出，不是字典序。** 实现里为此专门维护了 `screenOrder: [String]`。原因是一个真实的 flake：按 `windows.values` 迭代时顺序在两次运行之间会变，`JankSamplerTests` 有 50% 概率红，任何"按位置消费上报列表"的下游都会跟着抖。**不要"优化"掉 `screenOrder`。**
6. **`record` 忽略非有限/负的帧时长，而不是 clamp 成 0。** `CADisplayLink` 的第一个 tick 只有绝对时间戳（没有前一个时间戳），driver 会丢掉它；如果调用方自己报了一个绝对时间戳，这里必须把它挡在门外，否则每个会话的聚合里都会混进一个巨大的假帧。
7. **"计入聚合"和"单条上报"是两个阈值。** `jankyFrameMillis`（默认 16ms）决定这一帧算不算 janky；`reportThresholdMillis`（默认 100ms）决定要不要为它发一条 `jank` 事件；`reportCooldownMillis`（默认 5s）限制事件频率。冷却只压事件，**聚合照常计数**（`testSecondSlowFrameInsideTheCooldownIsSuppressedAndTheAggregateStillCountsIt`），而且冷却**不因 `flush()` 重置**。
8. **`flush()` 之后窗口清零（`longestFrameMillis` 归 0）**，空的窗口不产出任何 `FrameReport`。否则下一个窗口会继续为上一个窗口的"最长帧"背锅。
9. **卡顿的可测判断必须留在纯逻辑层。** `JankSampler` 与 `MetricKitReport.swift` **不许** `import UIKit` / `import MetricKit`——测试在 macOS 宿主上跑，那两层只负责"喂数据"。`#if canImport(UIKit)` / `#if canImport(MetricKit) && os(iOS)` 只能出现在 `JankMonitor.swift` 与 `MetricKitCollector.swift` 里。
10. **`MetricKitReporter` 的通道分工固定。** TTFD → `startup(.cold)`；resume → `startup(.warm)`（**不是**塞进 cold 报告的 `timeToFullDisplayMillis`，否则两个不同测量变成一条曲线）；hang 聚合/诊断 → `anr(.watchdog)` **加**一条 `anr` 事件（`AnrReport` 只有 `source`，毫秒数只能走事件）；崩溃 → **只**走 `crash(fatal: true)`，**不发伴生事件**（`SamplingTelemetry` 会采样 `event` 但不采样 `crash`，伴生事件恰好会在最需要它的会话里消失）。
11. **空直方图返回 `nil` 而不是 `0`。** `MetricKitHistogram.meanMillis` / `totalMillis` 的 `nil` 表示"这次没有样本"；返回 0 会在每个仪表盘上画出一个"瞬间启动"。
12. **桶化直方图的代表值取桶上界。** MetricKit 的原始样本不可恢复，取上界是"宁高不低"的偏差方向——对一个用来抓回归的延迟指标来说，这是正确方向。
13. `TelemetryDiagnosticLogSink` 只在 level 是 `error`/`fatal`、且同时带了 `error` 时才补一条 `crash`。`info` 级别的异常不该变成崩溃记录（`testTelemetryBridgeReportsCrashOnlyForSevereLevels`）。

14. **`OSLogTelemetry` 的 payload 默认是 `.private`，只有 `#if DEBUG` 才 `.public`。** 那些插值里装着事件参数、屏名、`routeTemplate`、`String(describing: error)`——宿主最可能塞进用户数据的地方。`.public` 会把它们原样写进系统统一日志，`sysdiagnose` 能完整取出。用**编译期**的 `#if DEBUG` 而不是运行时 flag：运行时的开关能被配置错误打开，编译期的不能进正式包。
15. **`OSLogTelemetry.enabled` 默认 `false`。** 与 Android 侧"logcat 后端只在 debuggable 构建装配"同一条规矩的 iOS 形态：组合根显式传 `buildInfo.isDebugBuild`，Release 构建不会因为"忘了传"而默认开启。`testDefaultsToDisabled` 钉住这一条。
16. **同意门控的位置在"会外发的后端"，不在设备日志后端。** Android 的 `Telemetry.setCollectionEnabled` 关的是 `FirebaseTelemetry`（上传）与 LogKit 遥测写入；`LogcatTelemetry`/`RingLogBuffer` 这类纯本机、调试用的后端不受它约束。iOS 侧的对应关系：`OSLogTelemetry` ≈ `LogcatTelemetry`（不受 `enabled` 以外的门控，且 `crash` 仍无视 `enabled`），本仓库没有 iOS 的上传后端，所以没有 iOS 版的 `setCollectionEnabled`。宿主接自己的 APM 时需要自己实现等价开关。
14. **`JankMonitor.start()` 在没有帧源时返回 `false` 而不是假装采集。** `driver == nil` 是"这台机器没有帧源"的诚实答案。

## 最小用法（可直接复制）

```swift
import AppKitInit
import AppKitTelemetry

// ① 采样链：一个 debug 日志后端，外面套会话级采样（一次启动只抽一次）
// enabled 默认 false：只有 Debug 构建才打开（生产构建不要把遥测写进系统统一日志）
let console = OSLogTelemetry(subsystem: "io.example.app", enabled: buildInfo.isDebugBuild)
let telemetry: any Telemetry = SamplingTelemetry(
    delegate: CompositeTelemetry([console]),
    sampleRate: 0.1,
    randomValue: Double.random(in: 0..<1)
)

// ② 启动耗时：唯一的 eager initializer
let startupInitializer = StartupReportingInitializer(telemetry: telemetry)
let initializers = AppInitializers(all: [startupInitializer])
initializers.runEager(AppLaunchContext())      // 见 AppKitInit：要量准耗时必须在 App.init 构造一次 context

// ③ 卡顿：默认关，宿主（或同意书）打开后才开始采集
let sampler = JankSampler(telemetry: telemetry, screenName: "Home")
let monitor = JankMonitor(sampler: sampler, driver: DisplayLinkJankDriver())  // iOS host
monitor.isEnabled = true
precondition(monitor.start())                  // false = enabled 没开或没有帧源
sampler.setScreen("Settings")                  // 切屏
monitor.flush()                                // 屏退出 / 进后台
monitor.isEnabled = false                      // 撤回同意：立刻 stop()

// ④ 崩溃 / hang：MetricKit 回捞，默认关
let reporter = MetricKitReporter(telemetry: telemetry)
let collector = MetricKitCollector(reporter: reporter, enabled: true)
precondition(collector.install())              // false = 未启用，或这个平台没有 MetricKit
// collector.uninstall()                       // 幂等
```

只想验证"卡顿聚合对不对"时不需要任何帧源（Demo 就是这么干的）：

```swift
let sampler = JankSampler(
    telemetry: NoOpTelemetry.shared,
    policy: JankPolicy(jankyFrameMillis: 16, reportThresholdMillis: 50, reportCooldownMillis: 0),
    screenName: "Home",
    nowMillis: { 0 }
)
sampler.record(frameDurationMillis: 8)
sampler.record(frameDurationMillis: 120)
sampler.flush()     // → 一条 jank 事件 + 一条 FrameReport(Home, 2 帧, 1 janky)
```

## 常见坑 / 不要做

- **不要给 `SamplingTelemetry` 传"每次调用都抽一次"的随机值。** 见不变量 2。
- **不要给 `Telemetry` 加 `event(_:params: [String: Any?])` 的重载。** 它会让协议不再是 `Sendable`，并且每个后端都要处理类型擦除（Android 侧的 `Any?` 是历史包袱，别搬过来）。
- **不要在 `MetricKitReporter` 里给崩溃补发 `event`。** 见不变量 10。
- **不要在 `JankSampler` / `MetricKitReport` 里 `import UIKit` / `MetricKit`。** macOS 宿主上直接编不过（`./tools/build-test.sh` 会红），而且会让阈值逻辑无法单测。
- **不要把 `MetricKitCollector(enabled:)` 的默认值改成 `true`。** 那等于替用户同意采集崩溃/hang 诊断。
- **不要把 `JankMonitor.flush()` 当成 `stop()`。** `flush` 只上报并清窗口，采集还在继续；反过来"只 `stop()` 不 `flush()`"会丢掉最后一屏的数据。
- **不要用 `OSLogTelemetry` 当生产后端。** 它是开发期可见性工具（`enabled: buildInfo.isDebugBuild`），不聚合、不上报、不留存。
- **不要在 `DiagnosticLogSink` 实现里调用 `AppKitLogKit`。** `DiagnosticLogSink` 归本模块所有、`AppKitLogKit` 是 Tier-0 零依赖管道；桥必须放在组合根（`LogKitDiagnosticLogSink`），否则 `AppKitTelemetry` 会多一条指向 logkit 的边。
- **不要在没有测试的地方删掉 `@available(iOS 14.0, *)`。** 它们包着的是 `#if canImport(MetricKit) && os(iOS)` 那段；包级部署目标是 27.0，但这些标记是那段代码"什么时候真的存在"的说明，删之前先确认 `#if` 的语义没被一起拆掉（`docs/ios-agents.md` 有同一条）。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'SamplingTelemetryTests'"   # 3 个：未入选全丢、崩溃绕过采样、入选全转发
swift test   # 全量跑，按 suite 名 grep "Test Suite 'CompositeTelemetryTests'"  # 3 个：扇出到每个后端、崩溃到禁用后端、isEnabled 取或
swift test   # 全量跑，按 suite 名 grep "Test Suite 'NoOpTelemetryTests'"       # 2 个：静默且禁用、eventIfEnabled 不构造参数
swift test   # 全量跑，按 suite 名 grep "Test Suite 'DiagnosticLogSinkTests'"   # 2 个：内存 sink 保序、只有 error/fatal 才补 crash
swift test   # 全量跑，按 suite 名 grep "Test Suite 'JankSamplerTests'"         # 7 个：双阈值、单条事件字段、冷却、最长帧与 flush 清零、按屏归桶、非法时长、关闭后端
swift test   # 全量跑，按 suite 名 grep "Test Suite 'JankMonitorTests'"         # 3 个：默认关且不自启、无帧源诚实拒绝、开→喂帧→关停
swift test   # 全量跑，按 suite 名 grep "Test Suite 'MetricKitReporterTests'"   # 9 个：cold+warm、缺直方图、hang 聚合、hang 诊断、崩溃只走 crash、空载荷、collector 默认关、NoOp 后端
swift test   # 全量跑，按 suite 名 grep "Test Suite 'MetricKitHistogramTests'"  # 2 个：按桶上界加权、空直方图 nil
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-telemetry/ios/Tests/AppKitTelemetryTests/{TelemetryTests,JankSamplerTests,MetricKitReporterTests}.swift`（三个文件里共 9 个 suite）。
- **没测到的**（改这些地方要自己补，或者只能靠模拟器验）：
  - `OSLogTelemetry` 的**日志内容**：`os.Logger` 的输出没法断言；`#if canImport(os)` 的两条分支只保证能编。能测的都测了：`enabled` 默认值、显式打开、关闭态下各信号不抛异常（`OSLogTelemetryPrivacyTests`）。
  - `privacy: .private` 这个注解本身没法在单测里断言（拿不到统一日志），只能靠代码审查 + "Release 构建跑一次 `log stream` 看到 `<private>`"这种手工验证。
  - `DisplayLinkJankDriver`：`#if canImport(UIKit)`，macOS 宿主**不参与编译**，只能 `xcodebuild test -scheme SanatoAppKit-Package -destination 'platform=iOS Simulator,name=iPhone 17'`。
  - `MetricKitSubscriber` / `MetricKitPayloadReader`：`#if canImport(MetricKit) && os(iOS)`，同样只能在模拟器/真机上验证（`MX*` 对象无法手工构造，这正是把映射抽到 `MetricKitReport.swift` 的原因）。
  - `StartupReportingInitializer`：**没有专门用例**，只有组合根与 Demo 间接用到。
  - `TelemetryDiagnosticLogSink` 的 `tagPrefix` 拼接、`InMemoryDiagnosticLogSink` 的并发写入。
  - `JankMonitor` 在 `isEnabled = true` 之后由"另一个线程"调用 `start()` 的竞态。
  - 冷却跨 `flush()` 保持这件事（不变量 7 的后半句）没有被显式断言。

## 与 Android 的差异

1. **没有 `CrashRecorder` / `AnrExitInfoReaper` / `ForegroundExitBeacon`。** Android 靠"崩溃时同步写文件 + 下次启动 drain"和 `ApplicationExitInfo` 回捞；iOS 唯一受支持的等价物是 MetricKit：`MXDiagnosticPayload` 的崩溃 → `crash(error, fatal: true)`，hang → `anr(.watchdog)`。所以本模块**不碰文件系统**，崩溃日志的落盘是 `AppKitLogKit` 的事（桥在组合根）。
2. **没有 `MemorySampler`**（Android 的前台 30s 廉价采样 + 三个时刻的 `Debug.MemoryInfo`）和 **`RingLogBuffer`**：iOS 侧本轮没做内存采集；内存环形日志由 `AppKitLogKit` 的持久化管道取代（不是等价物，只是覆盖了"排查时能看到最近发生了什么"这个用途）。
3. **`event` 的参数是 `[String: String]`**，Android 是 `[String: Any?]`（见不变量 3）。
4. **`LogcatTelemetry` → `OSLogTelemetry`**：同一件事（开发期可见性工具），设备日志 API 不同。
5. **卡顿：JankStats → `JankSampler`（纯逻辑）+ `JankFrameDriver`（CADisplayLink / 手工）。** Android 的 `ScreenJankReporter` 同时持窗口与 JankStats；iOS 把它拆成"决策"和"喂帧"两层，于是阈值/窗口/冷却可以在 macOS 上单测。`flush()` 对应 Android 的 `onPause` 上报，`setScreen` 对应 `onScreenChanged`。
6. **`JankPolicy` 与 Android 的阈值参数不共用命名**（Android 在 `ScreenJankReporter` 构造参数里），但语义一致：`jankyFrameMillis` ≈ "16ms 一帧"，`reportThresholdMillis` 与 `reportCooldownMillis` 是 iOS 侧显式化的两个旋钮。
7. **采集器默认关 + 显式 `install()`/`isEnabled`**，Android 靠 `AppInitializer` + Hilt multibinding 在启动时自动跑。iOS 侧只有 `StartupReportingInitializer` 是 `AppInitializer`；卡顿与 MetricKit 必须由宿主（通常是同意书回调）打开。
8. **`DiagnosticLevel` 与 `AppKitLogKit.LogLevel` 是两个类型**（Android 同样：`:core-telemetry` 的 `DiagnosticLevel` vs `:logkit` 的级别），桥在组合根逐 case 映射。
9. **MetricKit 仍在用 `MX*`，没有迁到 iOS 27 的 `MetricReport`**（`../README.md` 待办 6）：SDK 已把 `MX*` 标成 `API_TO_BE_DEPRECATED` 但未强制，而 `MetricReport` 是异步报告流、投递模型不同，属于另一次设计。
