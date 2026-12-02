# :core-telemetry-hilt

## 这是什么 / 不是什么

`:core-telemetry` 的 Hilt 装配:`Set<Telemetry>` 的 `@Multibinds` + 默认后端(`Logcat`/`NoOp` 按 `isDebuggableBuild()` 二选一、`RingLogBuffer`、`CompositeTelemetry`)、`AppForegroundState`/`MemorySampler` 的 provider、四个 `AppInitializer` 的 `@Binds @IntoSet` 绑定,以及消费方最终继承的 `TelemetryApplication` 基类。

**不是**:不含任何具体云端上报实现——那是 `:telemetry-firebase`(可选)。

## 一行接入

```kotlin
dependencies {
    implementation("com.github.sanatowhite.sdk:core-telemetry-hilt:1.0.0")
}
```

```kotlin
@HiltAndroidApp
class MyApp : TelemetryApplication()
```

两行接入:启动计时、崩溃/ANR 采集、卡顿(需要 Activity 侧接 `ScreenJankReporter`,见 `:core-telemetry` README)、内存采样,`Logcat` 后端在可调试构建下自动开启。

想加自己的后端(除了 `:telemetry-firebase`)?在自己的 app 模块写 4 行:

```kotlin
@Module
@InstallIn(SingletonComponent::class)
object MyTelemetryModule {
    @Provides
    @IntoSet
    fun provideMyBackend(application: Application): Telemetry = MyTelemetry(application)
}
```

`CompositeTelemetry` 自动 fan-out,不需要改任何我们的代码。

## AI 接入指南(可直接执行)

**要不要用这个模块**:用了 `:core-telemetry` 且用 Hilt 时几乎总是要加——不用 Hilt 才需要手动组装(见 `:core-telemetry` README)。

**接入步骤**:
1. 加坐标:`implementation("com.github.sanatowhite.sdk:core-telemetry-hilt:1.0.0")`。
2. `Application` 继承 `TelemetryApplication`(不是 `:core-init-hilt` 的 `HiltInitializingApplication`——这个基类已经包含了它),加 `@HiltAndroidApp`。
3. (可选)追加自己的后端,照抄本文件上面的 `MyTelemetryModule` 代码块。

**验证**:`./gradlew :app:hiltJavaCompileDebug` 编译通过;运行时确认 Logcat 里出现 `startup`/`crash` 等 `Telemetry` 事件的日志(可调试构建下默认后端是 `Logcat`)。

**不要做的事**:见"已知限制"——不要指望能 opt-out 某个默认后端(不用这个模块、自己手动构造是唯一完全绕过方式);不要再单独提供一条 `Telemetry` binding 试图覆盖 `CompositeTelemetry`(会撞 duplicate binding)。

## 同意门控:宿主必须接的一根线

`:core-telemetry-hilt` 提供的是"能被关掉的 `Telemetry`",**不**替你决定什么时候关:

```kotlin
// 宿主(模板里是 :app 的 di/TelemetryConsentModule)必须做这一步
@Provides @IntoSet @Eager
fun provideTelemetryConsentInitializer(
    telemetry: Telemetry,                       // = CompositeTelemetry
    userSettingsRepository: UserSettingsRepository,
): AppInitializer = TelemetryConsentInitializer(
    telemetry = telemetry,
    telemetryEnabled = userSettingsRepository.settings.map { it.telemetryEnabled },
)
```

不接这条线的后果:默认后端里 `FirebaseTelemetry`/`LogKitTelemetry` 都是**构造即关闭**的
(见 `:telemetry-firebase` README),于是什么都采集不到——安全但不完整。接上之后,用户在设置页
关掉开关的效果在同一进程内立刻生效(不需要重启)。

⚠️ `@Eager` 是必需的:`StartupTrackerInitializer` 也是 `@Eager`、崩溃补报是 `@Deferred`,
偏好读取必须和前一组同时起步。

## 公开 API

- `TelemetryBackendsModule` — `@Module`,`Set<Telemetry>` 的 `@Multibinds` + 四个 `AppInitializer` 的 `@Binds @IntoSet` 绑定(遥测相关的启动追踪/ANR 检查/崩溃上报/内存采样)。
- `TelemetryModule` — `@Module`,`Logcat`/`NoOp` 默认后端、`RingLogBuffer`、`CompositeTelemetry`、`AppForegroundState`、`MemorySampler` 的 provider。
- `TelemetryApplication` — 抽象 `Application` 基类(继承 `:core-init-hilt` 的 `HiltInitializingApplication`),覆盖 `onPreDiSetup` 装崩溃 handler + 启动计时。消费方需要在这之上再加自己的初始化,记得调用 `super.onPreDiSetup(application)`。

## 已知限制 / 不要做的事

- **不要**指望 `Set<Telemetry>` 天然支持"opt-out 某个默认后端"——Hilt 的 `@InstallIn` 模块只要在 classpath 上就无条件安装,`Logcat`/`NoOp`/`RingLogBuffer` 这几条都是加法,不会挡住任何人,但也去不掉(不用这个模块、自己手动构造 `AppInitializers` 是唯一的完全绕过方式)。
- 想追加自己后端时套一层 decorator(比如采样)?目前 `provideTelemetry` 是硬绑定 `CompositeTelemetry`,直接再提供一条 `Telemetry` binding 会撞 duplicate binding——这个场景暂不支持,已知限制。
