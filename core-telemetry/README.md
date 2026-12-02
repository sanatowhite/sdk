# :core-telemetry

## 这是什么 / 不是什么

薄采集层 + `Telemetry` 抽象:启动耗时(冷/温分类 + TTID + TTFD 挂钩)、按屏幕聚合的卡顿(JankStats)、崩溃(链式 handler + 延迟上报)、ANR(API 30+ `ApplicationExitInfo` 回捞 / API 24-29 前台异常退出信标)、内存(廉价 `Runtime.*` + 昂贵 `Debug.MemoryInfo` 限定时刻),以及四个 `AppInitializer` 实现(启动编排的驱动单元)。

**不是**:不含任何具体云端上报实现——`LogcatTelemetry`/`NoOpTelemetry`/`CompositeTelemetry`/`SamplingTelemetry` 都是通用组合子,真正对接 Firebase 的实现在独立的 `:telemetry-firebase` 模块。不自行注册到任何生命周期——所有采集器的启动顺序统一由 `:core-init` 的 `AppInitializers`(Eager/Deferred 两组)驱动,本模块只提供"能被驱动的类",不做自注册。不含 Hilt 绑定——那是 `:core-telemetry-hilt` 的职责。

## 一行接入

不用 Hilt:

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-telemetry:1.0.0")
}
```

自己 new 需要的采集器,`AppInitializers`(来自 `:core-init`)手动构造,参考 `:core-telemetry-hilt` 的 `TelemetryModule` 代码抄一遍装配逻辑即可——这条路径完整可用,不需要 Hilt 运行时。

用 Hilt(推荐,开箱即用):

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-telemetry-hilt:1.0.0")
}
```

```kotlin
@HiltAndroidApp
class MyApp : TelemetryApplication()
```

两行接入启动计时、崩溃/ANR 采集、卡顿、内存采样。想加 Firebase 后端?再加一行 `implementation("com.github.sanatowhite.sdk:telemetry-firebase:1.0.0")`,`Set<Telemetry>` 自动多一个后端,不用改代码。

传递依赖:`androidx.metrics:metrics-performance`(JankStats)。没有其他重量级依赖——崩溃/ANR/内存/启动耗时采集全部基于 Android 框架自带 API,不需要任何第三方 SDK。

## AI 接入指南(可直接执行)

**要不要用这个模块**:需要启动耗时/卡顿/崩溃/ANR/内存采集时用。想要真实上报到某个后端(而不是只打 Logcat),额外加 `:telemetry-firebase` 或自己写一个 `Telemetry` 实现。

**接入步骤(用 Hilt,推荐)**:
1. 加坐标:`implementation("com.github.sanatowhite.sdk:core-telemetry-hilt:1.0.0")`。
2. 自己的 `Application` 继承 `TelemetryApplication`,加 `@HiltAndroidApp`。
3. 想采集卡顿,在每个 Activity 里手动接 `ScreenJankReporter(window, telemetry)`(需要注入 `Telemetry`),`onScreenChanged("屏幕名")` 切屏时调用,`onPause()` 里调用 `flush()`。
4. 想要真实上报,额外加 `implementation("com.github.sanatowhite.sdk:telemetry-firebase:1.0.0")`,不需要改代码。

**验证**:装 debug 包,触发一次崩溃(比如 `:debug-tools` 的 `CrashTriggers.triggerCrash()`),重启 app,确认崩溃日志出现在 Logcat(或 Firebase Crashlytics 后台,如果接了 `:telemetry-firebase` 且用了真实 `google-services.json`)。

**不要做的事**:不要用 `androidx.startup` 初始化任何采集器(见下面"已知限制");不要定时采集 `Debug.MemoryInfo`;不要从崩溃 handler 内部直接调用 `Telemetry` 上报(会造成 fatal + non-fatal 双重上报,见 `CLAUDE.md` 的 telemetry 章节)。

## 公开 API

- `Telemetry` — 核心接口:`event()`(逃生口)+ `screenView`/`startup`/`frame`/`networkRequest`/`crash`/`anr`(固定 schema)。`isEnabled` 配合内联的 `eventIfEnabled` 保证关闭态零分配。`setCollectionEnabled(Boolean)` 是**用户同意开关**的契约(见下面"同意门控"),默认空实现——只有"确实有采集要关"的后端才覆写它。
- `NoOpTelemetry` / `LogcatTelemetry` / `CompositeTelemetry(backends)`(故障隔离,一个后端异常不拖垮其他)/ `SamplingTelemetry(delegate, sampleRate, randomValue)`(会话级采样,崩溃永不采样)。
- `AppForegroundState(application)` — 前台/后台状态的唯一真源(基于 started-Activity 计数,与 `ProcessLifecycleOwner` 同源信号)。
- `startup.AppStartTime` / `startup.StartupTracker` — 冷/温启动分类 + TTID,含后台启动否决 + 非主进程否决两道过滤。
- `crash.CrashRecorder` — 链式安装 `Thread.UncaughtExceptionHandler`,崩溃现场只做同步文件写,下次启动通过 `drainPendingCrashReports` 取出上报。`install(context, logSink)` 的 `logSink` 是可选的 `DiagnosticLogSink`(默认 `NoOp`),写完文件后转发一条 FATAL,不代替、不影响原有的文件写入流程。
- `anr.AnrExitInfoReaper`(API 30+)/ `anr.ForegroundExitBeacon`(API 24-29)。
- `memory.MemorySampler` — 前台 30s 周期廉价采样 + 三个明确时刻(冷启动完成/应用进后台/系统低内存)的 `Debug.MemoryInfo` 采样。
- `jank.ScreenJankReporter` — 每 Activity/Window 一个实例,用 `PerformanceMetricsState` 给帧数据打屏幕名标签,按屏幕聚合上报。
- `RingLogBuffer` — 内存环形缓冲(200 行),同时是一个 `@IntoSet Telemetry` 后端(自动捕获全部事件)和一个可注入的单例(`FeedbackViewModel` 直接读 `snapshot()` 拼进反馈邮件)。**只在本进程存活期间有效,重启即丢**——它不是持久化日志,不要把它当成持久化日志的替代品。持久化/加密/跨会话日志是 `:logkit`(独立模块)的职责,见 `docs/adr/0010`。
  ⚠️ **它只记键名和类型,不记值**:`event("checkout", mapOf("session_token" to "tok_live_…"))` 存下来的是 `event: checkout {session_token: String}`。`crash` 同理只留异常类型名,不留 `message`。原因:这个缓冲区的全部意义就是被用户附进反馈邮件发出去,写进来一个字符就等于发出去一个字符。需要值的上下文就自己脱敏后再放进事件名(如 `event("http_401 route=/v1/items/{id}")`)。
- `DiagnosticLogSink` — `Telemetry` 结构上覆盖不到的两个例外的落点(崩溃处理器本身、ANR trace 字节),归本模块所有(和 `:core-net` 的 `NetworkMetricsSink` 同一模式),默认值 `DiagnosticLogSink.NoOp`。本模块**不知道**接收方是谁——`:app` 提供桥接实现,本模块因此不需要依赖任何日志 SDK。
- `anr.AnrExitInfoReaper.readAnrTrace(info, maxBytes)` — 读取 ANR 现场的主线程栈(API 30+,`@WorkerThread`,默认截断 64 KiB)。**⚠️ `reapNewAnrExits()` 是消耗性的**(用当前系统历史记录整体覆盖已见过的 key 集合)——每次进程启动只能有一个调用方;`readAnrTrace` 是独立的非消耗性方法,不受这条约束。
- `StartupTrackerInitializer` / `AnrCheckInitializer` / `CrashReportingInitializer` / `MemorySamplerInitializer` — 四个 `AppInitializer`(来自 `:core-init`)实现,只用 `javax.inject.Inject` 构造器标注,不用 Hilt 也能手动构造。

## 同意门控(用户说"别采集"之后真的不采集)

`:core-telemetry` 拥有开关契约,不拥有偏好存储、也不拥有"要不要问用户"的产品决定。

```kotlin
val telemetry: Telemetry = …            // 通常是 Hilt 给的 CompositeTelemetry
telemetry.setCollectionEnabled(false)   // 关:后端必须真的停采集
telemetry.setCollectionEnabled(true)    // 开
```

契约的三条:

1. **`setCollectionEnabled(false)` 必须传到真正的采集开关上**,不是"本地不再打印"。
   `:telemetry-firebase` 因此在收到 `false` 时调
   `FirebaseAnalytics.setAnalyticsCollectionEnabled(false)` +
   `FirebaseCrashlytics.setCrashlyticsCollectionEnabled(false)`;`LogKitTelemetry` 停止写日志。
2. **`CompositeTelemetry` 是唯一入口**:它记住状态、按 `isConsentScoped` 决定哪些后端在关闭态下
   仍继续收信号,并把开关转发给受约束的后端(转发路径不经过门控过滤,否则永远传不出去)。
   `isConsentScoped` 默认 `true`(会外发/会持久化);纯本机后端显式声明 `false`:
   `LogcatTelemetry`(只在 debuggable 构建装配)和 `RingLogBuffer`(内存 200 行,只有用户在反馈页
   勾选"附带日志"时才会被读一次)。把它们也关掉只会让"附带日志"变成空文件,不会更私密——
   `:app` 的 demo 矩阵 row 正是断言这条扇出。新加一个会外发的后端却忘了宣告 → 默认按受约束处理
   (fail-closed),结果是"同意关闭时它也不收数据"。
3. **默认值是各后端自己的事,而且方向是"先关再说"**。`CompositeTelemetry` 自身默认放行,
   会外发的后端(`FirebaseTelemetry`)在**构造时就是关闭的**,由宿主读到偏好后再显式打开;
   读盘失败或读得太慢时结果是"没数据",不是"没经过判断就开始上报"。纯本机后端
   (`LogcatTelemetry`/`RingLogBuffer`)不需要门控——它们不外发任何东西。

谁来调:`:app` 的 `TelemetryConsentInitializer`(`di/TelemetryConsentModule.kt`)把持久化的
`UserSettings.telemetryEnabled` 接上来,并且必须是 `@Eager`(理由见该文件的注释)。库不知道
偏好存在哪,**也不要**在本模块里加 DataStore 依赖——那会把存储形态焊死在 SDK 里。

## 已知限制 / 不要做的事

- **不要**用 `androidx.startup:startup-runtime` 初始化这里的任何采集器——它自己注册一个 `ContentProvider`,等于往正要测量的 provider 初始化窗口里再塞一个 provider。统一走 `:core-init` 的显式 `Application.onCreate`/`attachBaseContext` 编排。
- **不要**定时采集 `Debug.MemoryInfo`——`getProcessMemoryInfo` 很贵,且 API 29+ 起被系统限流 5 分钟一次;`MemorySampler` 只在冷启动完成/进后台/系统低内存三个时刻采集昂贵档,其余时间只用几乎零开销的 `Runtime.*`。
- **不要**写看门狗线程去检测 ANR——主线程轮询自身本身就有性能开销,且自己可能成为 ANR 的一部分。`ForegroundExitBeacon` 是零运行时开销的启发式方案,聚合统计交给 Play Vitals。
- **不要**在 `FrameReport` 里暴露 `androidx.metrics` 的 `FrameData`——那会让所有 `Telemetry` 实现方被迫依赖 JankStats;`FrameReport` 只包含聚合后的原始类型字段。
- `SamplingTelemetry.crash()` 永远无条件转发,不受采样影响——采样掉崩溃报告等于系统性低估崩溃率。
- `CompositeTelemetry` 关闭态下崩溃同样不扇出(对 `isConsentScoped = true` 的后端)——**"崩溃永不采样"讲精度,`setCollectionEnabled(false)` 讲同意**,后者优先。两个规则不是同一条的两种说法。
- **不要**给会外发的后端声明 `isConsentScoped = false` 来"绕开"同意门控。它存在的唯一理由是"数据根本没离开这台设备、离开时也一定是用户当场点的"——`LogcatTelemetry` 与 `RingLogBuffer` 是这一类的全部成员。
- `setCollectionEnabled` / `isConsentScoped` 是**接口上新增的带默认实现的方法**(纯增量,`apiCheck` 无删除)。但本仓库没开 `-Xjvm-default=all`,所以:第三方后端若是**对着旧版本编出来的二进制**,它没有这两个方法;`CompositeTelemetry` 在构造时用 `runCatching` 兜住 `isConsentScoped`(读不到就按 `true` 处理)、转发 `setCollectionEnabled` 时也包了 `runCatching`,所以组合路径不会因此崩。**直接**对这类老后端调 `setCollectionEnabled` 会 `AbstractMethodError`——重编一下即可(本仓所有模块同版本发布,不受影响)。
