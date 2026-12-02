package io.sanato.appkit.core.telemetry

import android.util.Log

class LogcatTelemetry(
    private val tag: String = "Telemetry",
) : Telemetry {
    override val isEnabled = true

    /**
     * 只在 debuggable 构建装配、只写本机 Logcat——不受诊断同意开关约束(见
     * [Telemetry.isConsentScoped]):debug 构建里的"用户"就是开发者本人。
     */
    override val isConsentScoped = false

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) {
        Log.d(tag, "event: $name $params")
    }

    override fun screenView(screenName: String) {
        Log.d(tag, "screenView: $screenName")
    }

    override fun startup(report: StartupReport) {
        Log.d(tag, "startup: $report")
    }

    override fun frame(report: FrameReport) {
        Log.d(tag, "frame: $report")
    }

    override fun networkRequest(report: NetworkRequestReport) {
        Log.d(tag, "networkRequest: $report")
    }

    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) {
        Log.e(tag, "crash(fatal=$fatal)", throwable)
    }

    override fun anr(report: AnrReport) {
        Log.w(tag, "anr: $report")
    }
}
