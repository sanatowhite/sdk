package io.sanato.apptemplate.logging

import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.DiagnosticLevel
import io.sanato.appkit.core.telemetry.DiagnosticLogSink
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.core.telemetry.NetworkRequestReport
import io.sanato.appkit.core.telemetry.StartupReport
import io.sanato.appkit.core.telemetry.Telemetry

/**
 * 把 `Telemetry` 绑成 `@IntoSet` 后端(见 [LogKitModule])—— `RingLogBuffer` 已经
 * 证明了这条路可以免费收到全部 `startup/frame/networkRequest/crash/anr/
 * screenView/event` 信号,不需要在每个 collector 里额外穿一个 sink 参数。
 * `:core-telemetry` 因此零改动——这正是两通道设计(见 [DiagnosticLogSink])
 * 把"结构上能覆盖的信号"和"崩溃处理器/ANR trace 这两个例外"分开的意义。
 *
 * 落盘走注入的 [DiagnosticLogSink](生产是 [LogKitDiagnosticSink]),不是直接调
 * `LogKit.*` 静态方法:同一个桥接实现共用一个映射表,而且[同意门控]的行为可以在纯 JVM
 * 测试里用一个记录型 sink 断言——`LogKit` 是 `object` + `@JvmStatic`,mockk 对它的
 * 静态桥接并不可靠,而"关掉之后确实没写"这件事必须被测到。
 *
 * ## 同意门控
 *
 * 这里以前写死 `isEnabled = true`,注释还写着"本期不做同意门控"——于是用户关掉
 * "Share diagnostics" 之后遥测信号照样一行行写进日志文件,开关对外承诺的东西是假的。
 * 现在的规则和 `FirebaseTelemetry` 一致:**构造即关闭**(opt-in),由
 * `TelemetryConsentInitializer` 按持久化偏好在启动早期打开。
 *
 * ⚠️ 注意范围:`:logkit` 落盘本身**不**由这个开关控制。`AppTemplateApp` 里那几条
 * `LogKit.i/e`(启动、版本号、崩溃现场)是"设备上的取证记录",从不自动外发,
 * 只有用户在反馈页显式勾选"附带日志"时才会被带走(默认不勾)。这个开关控制的是
 * "哪些遥测信号被写进那份记录"。
 */
class LogKitTelemetry(
    private val logSink: DiagnosticLogSink = LogKitDiagnosticSink,
) : Telemetry {
    /** 恒从 `false` 起步——opt-in 的默认值不该是一个能传错的可选参数。 */
    @Volatile
    private var collectionEnabled: Boolean = false

    override val isEnabled: Boolean get() = collectionEnabled

    override fun setCollectionEnabled(enabled: Boolean) {
        collectionEnabled = enabled
    }

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) {
        if (!collectionEnabled) return
        logSink.log(DiagnosticLevel.DEBUG, TAG, "event: $name $params", null)
    }

    override fun screenView(screenName: String) {
        if (!collectionEnabled) return
        logSink.log(DiagnosticLevel.INFO, TAG, "screenView: $screenName", null)
    }

    override fun startup(report: StartupReport) {
        if (!collectionEnabled) return
        logSink.log(
            DiagnosticLevel.INFO,
            TAG,
            "startup: launchType=${report.launchType} ttid=${report.timeToInitialDisplayMillis}ms " +
                "ttfd=${report.timeToFullDisplayMillis}ms",
            null,
        )
    }

    override fun frame(report: FrameReport) {
        if (!collectionEnabled) return
        val message =
            "frame: screen=${report.screenName} total=${report.totalFrames} " +
                "janky=${report.jankyFrames} ratio=${report.jankyFrameRatio}"
        val level =
            if (report.jankyFrameRatio > JANKY_RATIO_WARN_THRESHOLD) DiagnosticLevel.WARN else DiagnosticLevel.DEBUG
        logSink.log(level, TAG, message, null)
    }

    override fun networkRequest(report: NetworkRequestReport) {
        if (!collectionEnabled) return
        val message =
            "networkRequest: ${report.method} ${report.routeTemplate} status=${report.httpStatus} " +
                "totalMillis=${report.totalMillis} failed=${report.failed}"
        val httpStatus = report.httpStatus
        val isWarn = report.failed || (httpStatus != null && httpStatus >= HTTP_ERROR_STATUS_THRESHOLD)
        logSink.log(if (isWarn) DiagnosticLevel.WARN else DiagnosticLevel.INFO, TAG, message, null)
    }

    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) {
        if (!collectionEnabled) return
        logSink.log(
            DiagnosticLevel.ERROR,
            TAG,
            "crash: fatal=$fatal ${throwable.javaClass.name}: ${throwable.message}",
            throwable,
        )
    }

    override fun anr(report: AnrReport) {
        if (!collectionEnabled) return
        logSink.log(DiagnosticLevel.WARN, TAG, "anr: source=${report.source}", null)
    }

    private companion object {
        const val TAG = "Telemetry"
        const val JANKY_RATIO_WARN_THRESHOLD = 0.1f
        const val HTTP_ERROR_STATUS_THRESHOLD = 400
    }
}
