package io.sanato.appkit.core.telemetry

/**
 * 混合形态:固定 schema 用强类型方法(startup/frame/networkRequest/crash/anr)+
 * `event()` 泛化逃生口 + `isEnabled` 保证关闭态下 `event()` 的调用方可以
 * 用 [eventIfEnabled] 完全跳过 params 构造,不产生任何分配。
 */
interface Telemetry {
    val isEnabled: Boolean

    /**
     * 这个后端是否受"用户同意"约束。
     *
     * - `true`(默认)= 数据会离开设备或被持久化(崩溃上报、分析事件、落盘日志)——用户说
     *   "别采集"之后就不该再收任何数据。
     * - `false` = 纯本机、随进程消失、只有用户的显式动作才能把它带走(`LogcatTelemetry`
     *   只在 debuggable 构建装配;`RingLogBuffer` 仅当用户在反馈页勾选"附带日志"时被读一次)。
     *   关掉诊断开关并不收回"我的内存里不准记最后 200 条事件"这种授权——把这类后端也一起
     *   关掉只会让反馈附件变成空文件,而不是变得更私密。
     *
     * 默认 `true` 是 fail-closed 的方向:新增一个会外发的后端却忘了宣告,结果是"同意关闭时
     * 它也不收数据",而不是"偷偷继续收"。
     */
    val isConsentScoped: Boolean get() = true

    /**
     * 运行时开关"采集"(不是"本地转发")。
     *
     * 语义:
     *  - `false` = 这个后端**不该再收任何数据**。真实 SDK 必须在这里关掉自己的采集开关
     *    (`FirebaseAnalytics.setAnalyticsCollectionEnabled`、`Crashlytics.setCrashlyticsCollectionEnabled`),
     *    而不是继续采集、只是不打印。
     *  - `true` = 恢复采集。
     *
     * 默认实现是空操作,给"本来就没有可关的采集"的后端([NoOpTelemetry]、[LogcatTelemetry]
     * 这种只写本机 Logcat 的调试后端)用——它们不需要为自己的存在向用户解释。
     *
     * 由宿主在启动早期按持久化的用户偏好调用一次(模板见 `:app` 的
     * `TelemetryConsentInitializer`),之后随偏好变化再调用。
     *
     * 与 [isEnabled] 的关系:实现方必须让 `isEnabled` 反映这里的状态,这样
     * [eventIfEnabled] 才能在关闭态下完全跳过 params 构造。
     */
    fun setCollectionEnabled(enabled: Boolean) {}

    fun event(
        name: String,
        params: Map<String, Any?> = emptyMap(),
    )

    fun screenView(screenName: String)

    fun startup(report: StartupReport)

    fun frame(report: FrameReport)

    fun networkRequest(report: NetworkRequestReport)

    /**
     * 崩溃永远不受**采样**影响——各实现(尤其 [SamplingTelemetry])必须无条件转发。
     *
     * 但它受**同意**约束:同意关闭时,会外发的后端不该收到崩溃(见 [isConsentScoped] 与
     * [setCollectionEnabled])。"采样"是精度取舍,"同意"是用户明确说了别收,后者优先。
     */
    fun crash(
        throwable: Throwable,
        fatal: Boolean,
    )

    fun anr(report: AnrReport)
}

inline fun Telemetry.eventIfEnabled(
    name: String,
    params: () -> Map<String, Any?>,
) {
    if (isEnabled) event(name, params())
}

enum class LaunchType { COLD, WARM }

data class StartupReport(
    val launchType: LaunchType,
    val timeToInitialDisplayMillis: Long,
    val timeToFullDisplayMillis: Long? = null,
)

// 故意不暴露 androidx.metrics 的 FrameData——那会让所有 Telemetry 实现方
// 被迫依赖 JankStats。
data class FrameReport(
    val screenName: String,
    val totalFrames: Long,
    val jankyFrames: Long,
    val jankyFrameRatio: Float,
)

data class NetworkRequestReport(
    val routeTemplate: String,
    val method: String,
    val httpStatus: Int?,
    val totalMillis: Long,
    val failed: Boolean,
)

enum class AnrSource { EXIT_INFO, FOREGROUND_BEACON }

data class AnrReport(
    val source: AnrSource,
)
