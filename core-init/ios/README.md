# AppKitInit — 启动编排：两趟初始化（eager / deferred）+ 首帧信号

> Android 对应：`:core-init`｜依赖（机检）：**无**（Tier 1，零内部依赖）｜谁依赖它：包内只有 `AppKitTelemetry`（`StartupReportingInitializer` 是 `AppInitializer`）；宿主组合根直接用

## 它做什么 / 不做什么

做三件事：

1. `AppInitializer` —— "一个启动工作单元"的协议，自己声明属于 `.eager`（启动阻塞）还是 `.deferred`（首帧之后）。
2. `AppInitializers` —— 两趟遍历的驱动器，`runEager()` / `runDeferred()` / `runDeferredAfterFirstFrame()`。
3. `FirstFrame` —— "首帧真的画完了"的唯一信号，幂等、可重入安全。

**不做**：

- **不含任何具体初始化逻辑。** 采集器（`StartupReportingInitializer`）在 `AppKitTelemetry`，宿主的初始化在宿主里。
- **不依赖 `AppKitCommon`。** 所以它不能复用 `AppBuildInfo`，自己定义了 `AppLaunchContext`（只有 launch 时刻需要的那几个字段）。
- **不自动安装任何钩子。** 没有 `+load`、没有 `ContentProvider` 等价物、没有 `Notifier`/`NotificationCenter` 的自动订阅——连 `didBecomeActive` 的便利方法也要宿主手动调。这正是它存在的理由（启动顺序必须能在一处读出来）。
- **不猜首帧。** 没有 `Task.sleep`、没有 `DispatchQueue.main.asyncAfter` 之类的"差不多画完了"。
- **不保证组内顺序**（见不变量 1）。

## 公开 API 速查

| 类型 / 方法 | 签名 | 用途 | 关键约束 |
|---|---|---|---|
| `AppLaunchContext` | `struct { let bundleIdentifier: String?; let launchDate: Date; let launchUptime: TimeInterval }` | 传给每个 initializer 的最小上下文 | `launchUptime` 是**构造那一刻**的 `systemUptime` |
| `AppLaunchContext.init` | `init(bundleIdentifier: String? = Bundle.main.bundleIdentifier, launchDate: Date = Date(), launchUptime: TimeInterval = ProcessInfo.processInfo.systemUptime)` | 默认值即"现在" | 想量启动耗时就**必须**在 `main`/`App.init` 里构造一次并复用 |
| `AppLaunchContext.elapsedSinceLaunchMillis` | `func elapsedSinceLaunchMillis(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int64` | 已过毫秒（单调时钟） | `max(0, now - launchUptime) * 1000`，回拨不会得到负数 |
| `InitializerGroup` | `enum { case eager; case deferred }` | 跑在哪一趟 | — |
| `AppInitializer` | `protocol: AnyObject { var group: InitializerGroup { get }; func initialize(_ context: AppLaunchContext) }` | 一个启动工作单元 | `group` 有默认实现 `.deferred` |
| `AppInitializers.init` | `init(eager: [any AppInitializer], deferred: [any AppInitializer])` | 已知分组时用 | 数组顺序被保留但**无契约** |
| `AppInitializers.init` | `init(all: [any AppInitializer])` | 按每个实例的 `group` 分桶 | 桶内保持原数组顺序 |
| `AppInitializers.eagerCount` / `.deferredCount` | `var: Int` | 断言/诊断 | — |
| `AppInitializers.runEager` | `func runEager(_ context: AppLaunchContext = AppLaunchContext())` | 同步、阻塞启动的一趟 | 默认参数在**调用时**求值（见常见坑 1） |
| `AppInitializers.runDeferred` | `func runDeferred(_ context: AppLaunchContext = AppLaunchContext())` | 首帧之后的一趟 | 同上；别在首帧之前调 |
| `AppInitializers.runDeferredAfterFirstFrame` | `func runDeferredAfterFirstFrame(_ firstFrame: FirstFrame = .shared, context: AppLaunchContext = AppLaunchContext())` | 把 deferred 挂到首帧信号 | 传宿主自己的 `FirstFrame` 实例，别隐式取 `.shared` |
| `FirstFrame` | `final class`，`static let shared`、`init()` | 首帧信号源 | 幂等；可在任何线程调用 |
| `FirstFrame.didFire` | `var: Bool` | 已触发？ | 读锁保护 |
| `FirstFrame.onFirstFrame` | `func onFirstFrame(runImmediatelyIfFired: Bool = true, _ action: @escaping () -> Void)` | 注册首帧回调 | 已触发时：`true` 立即执行，`false` 直接丢弃 |
| `FirstFrame.markRendered` | `func markRendered()` | 首帧真的画完了 | 第二次及以后是 no-op |
| `FirstFrame.resetForTesting` | `func resetForTesting()` | 模拟一次新启动 | **只给测试/宿主开关**；生产调它会让 deferred 再跑一遍 |
| `FirstFrame.observeApplicationDidBecomeActive` | `func observeApplicationDidBecomeActive()`（**仅 `#if canImport(UIKit)`**） | 订阅一次 `UIApplication.didBecomeActiveNotification` → `markRendered()` | 比"首帧画完"稍晚；需要宿主自己调；不自动装 |

## 不变量（改代码前必读）

1. **组内顺序没有契约。** `AppInitializers` 内部是两个数组（插入序保留），但**任何代码都不得依赖它**：Android 侧同样的警告来自 Dagger multibinding 的 `Set`（顺带是 `LinkedHashSet`，重排 `@Binds` 会静默改执行顺序）。违反了会怎样：一次无关的数组重排就改了启动行为，且没有任何测试会红——`AppInitializersTests.testEagerPassRunsEveryEagerInitializer` 因此只断言**集合成员**，不断言顺序。真要顺序，就在组合根按一个显式的 sequence 字段排序。
2. **`AppInitializer.group` 默认 `.deferred`。** 忘记写就是"首帧之后跑"，这是安全侧默认：默认 `.eager` 会让每个忘记声明的初始化器都挤进启动阻塞路径。
3. **`.eager` 里不许碰磁盘/网络/钥匙串。** 这一趟是同步、在主线程、在首帧之前；任何 IO 都直接进冷启动耗时。重活一律 `.deferred`。
4. **首帧必须由真实信号触发**（SwiftUI 根视图 `.onAppear` / UIKit `viewDidAppear` / 手动 `markRendered()`），**绝不**用 `Task.sleep` 或 `postDelayed` 猜。违反的后果：TTFD/首帧耗时这类指标测量的其实是"你猜的那个延迟"，而不是这个 app 的真实表现。
5. **`markRendered()` 幂等。** 第二次调用什么都不做（多 scene、didBecomeActive 重入都会重复触发）。
6. **回调用锁外 drain。** `markRendered()` 先把 `pendingActions` 取出、清空、解锁，再逐个调用——所以回调里再调 `FirstFrame`（非常容易犯）不会死锁。把 `for action in actions` 挪进锁里就是死锁。
7. **已触发后注册的回调默认立即执行**（`runImmediatelyIfFired: true`），这样"schedule-or-run"的调用点不存在竞态；需要"过期就丢弃"的语义显式传 `false`。
8. **`elapsedSinceLaunchMillis` 用单调时钟并钳到 ≥ 0。** 用墙钟算耗时会因为时钟校准/手动改时间出现负数或巨大值。
9. **`FirstFrame.shared` 是单例，但接口都不强依赖它。** `runDeferredAfterFirstFrame(_:)` 与 `FirstFrame.markRendered()` 都接受实例，宿主已经有自己的实例时传进去，避免出现两个"首帧"。

## 最小用法（可直接复制）

```swift
import AppKitInit

// ① 一个启动工作单元：默认落在 deferred，想占启动路径才写 .eager
final class BootBreadcrumb: AppInitializer {
    let group: InitializerGroup = .eager

    func initialize(_ context: AppLaunchContext) {
        // Eager must stay tiny: no disk, no network, no keychain.
        print("boot +\(context.elapsedSinceLaunchMillis())ms \(context.bundleIdentifier ?? "-")")
    }
}

// ② 组合根持有唯一实例；context 在 App.init / @main 里构造一次，之后一直复用。
//    `init(all:)` 按每个实例自己的 `group` 分桶，所以这里不用手写两组数组。
let launchContext = AppLaunchContext()
let initializers = AppInitializers(all: [BootBreadcrumb()])

initializers.runEager(launchContext)          // called from App.init, before any scene exists

// ③ 首帧之后跑 deferred：注册一次，信号由根视图的 .onAppear 发出
initializers.runDeferredAfterFirstFrame(.shared, context: launchContext)

// ④ 根视图侧（SwiftUI）
// Text("…").onAppear { FirstFrame.shared.markRendered() }
```

测试里驱动一遍（不依赖任何 UI）：

```swift
final class DeferredProbe: AppInitializer {
    var ran = false
    func initialize(_ context: AppLaunchContext) { ran = true }   // group defaults to .deferred
}

let probe = DeferredProbe()
let firstFrame = FirstFrame()
let container = AppInitializers(all: [probe])
container.runDeferredAfterFirstFrame(firstFrame, context: AppLaunchContext(launchUptime: 0))

precondition(!probe.ran)              // deferred work must not run before the first frame
firstFrame.markRendered()
precondition(probe.ran && firstFrame.didFire)
```

> 注：`AppInitializers(eager:deferred:)` **不检查**每个实例的 `group`——你把它放进哪一组，它就在哪一组跑。只有 `init(all:)` 会看 `group`。混用这两种写法是最容易出的错。

## 常见坑 / 不要做

- **不要在启动路径上让 `runEager()` / `runDeferred()` 用默认的 `AppLaunchContext()`。** 默认参数在**调用时**求值，`launchUptime` 会变成"调用那一刻"——于是 `elapsedSinceLaunchMillis()` 恒为 ~0，`StartupReportingInitializer` 上报的 TTID 就是一个假 0。必须在 `App.init` 里构造一次 context 并一路传下去。⚠️ 现状：`Examples/Composition/Composition.swift` 的 `runEagerInitialization()` / `handleFirstFrame()` 调的是 `initializers.runEager()`（不带 context），照抄那段代码会踩这条坑。
- **不要在 initializer 里自注册**（`NotificationCenter.addObserver`、生命周期回调、`Task {}` 定时器）。顺序必须能集中在 `AppInitializers` 一处读出来——这也是 `FirstFrame.observeApplicationDidBecomeActive()` 只提供方法、不自动安装的原因。
- **不要依赖组内顺序。** 见不变量 1。
- **不要用 `FirstFrame.resetForTesting()` 做生产里的"重新开始"**：已经跑过的 initializer 会再跑一遍，非幂等的工作（写文件、上报）会重复。
- **不要在 `.eager` 里 `await`。** 协议是同步的；`Task {}` 派发出去的工作不属于启动路径，别把它当成"eager 已经完成"。
- **不要把 `markRendered()` 从后台线程的"我猜 UI 好了"里调用。** 它本身线程安全，但语义要求它代表"屏幕上已经有东西"。

## 测试

```bash
cd ios
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppInitializersTests'"  # 3 个：按 group 分桶、eager 全部跑到、deferred 等首帧信号
swift test   # 全量跑，按 suite 名 grep "Test Suite 'FirstFrameTests'"       # 4 个：一次性触发、已触发后立即执行、可丢弃、resetForTesting
swift test   # 全量跑，按 suite 名 grep "Test Suite 'AppLaunchContextTests'" # 1 个：单调时钟毫秒、时钟回拨钳 0
```

成功判据：XCTest 输出 `Executed N tests, with 0 failures`。

- 测试文件：`core-init/ios/Tests/AppKitInitTests/AppInitializersTests.swift`（三个 suite 同文件）。
- **没测到的**（改这些地方要自己补）：
  - `FirstFrame.observeApplicationDidBecomeActive()`：`#if canImport(UIKit)`，macOS 宿主**根本不参与编译**，只能用模拟器跑（`xcodebuild test -scheme SanatoAppKit-Package -destination 'platform=iOS Simulator,name=iPhone 17'`）。
  - `runDeferredAfterFirstFrame(_:context:)` 在"首帧已触发**之后**才注册"时的行为（走 `onFirstFrame` 的立即执行分支，没有直接用例）。
  - `markRendered()` 从多个线程并发调用的行为（锁本身没问题，但没有并发用例）。
  - `AppInitializers` 默认参数 context 的行为（也就是上面"常见坑 1"——**当前没有测试守着这个坑**）。

## 与 Android 的差异

1. **没有 `@Eager` / `@Deferred` 注解散列。** Swift 没有注解，改成协议属性 `group`，并用 `init(all:)` 做分桶；Android 侧靠 `@Binds @IntoSet` + qualifier 分两个 `Set`。
2. **`initialize(_ context: AppLaunchContext)` 取代 `init(application: Application)`，而且它是同步的。** Android 能拿到 `Application` 实例（可以随手 `registerActivityLifecycleCallbacks`）；iOS 没有 `Application` 单例，且本模块不能依赖 `AppKitCommon`（零内部依赖），所以自带一个只含启动时刻信息的 `AppLaunchContext`。异步工作由实现自己派发，但要守住"不自注册"。
3. **`FirstFrame` 从"观察视图树"退化成"两个诚实信号"。** Android 用 `ViewTreeObserver.OnDrawListener` 精确知道首帧画完；框架模块在 iOS 上拿不到宿主视图树，于是提供 ① `markRendered()`（宿主在根视图 `.onAppear` / `viewDidAppear` 调，最准）② 仅 UIKit 的 `observeApplicationDidBecomeActive()` 便利方法（略晚，但不需要视图层级）。这两条都写进了 `FirstFrame` 的 doc comment。
4. **`AppInitializers` 是 struct、不是 `@Inject` 构造的容器。** Android 侧由 `:core-init-hilt` 提供 `HiltInitializingApplication` 基类自动跑两趟；iOS 没有 DI，组合根 `new` 一个实例并在 `App.init` / 首帧回调里显式调。
5. **首帧后注册的回调立即执行**（`runImmediatelyIfFired` 参数）。Android 的 `FirstFrame.onFirstDraw` 是一次性 listener，行为接近但没有这个显式开关。
6. **`resetForTesting()` 是 iOS 独有的。** Android 的 `FirstFrame` 是进程级一次性状态，没有重置入口；iOS 需要它才能在一个测试进程里模拟多次"启动"。
