package io.sanato.appkit.telemetry.firebase

import android.os.Bundle
import com.google.firebase.analytics.FirebaseAnalytics
import com.google.firebase.crashlytics.FirebaseCrashlytics
import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.core.telemetry.NetworkRequestReport
import io.sanato.appkit.core.telemetry.StartupReport
import io.sanato.appkit.core.telemetry.Telemetry

/**
 * 只用 Analytics + Crashlytics——Firebase Performance Monitoring 有意不接入:
 * `:core-telemetry` 已经自己采集了启动/帧/网络耗时,再叠一层 Firebase Perf 纯属重复,
 * 还多引入一个 Gradle 插件依赖。
 *
 * ## 采集开关(同意门控)
 *
 * 以前这个类的 `isEnabled` 是写死的 `true`,`setAnalyticsCollectionEnabled` /
 * `setCrashlyticsCollectionEnabled` 全仓 0 命中——结果是"设置里的 Share diagnostics"
 * 关掉之后事件照样上报、崩溃照样上传。"开关不生效"比"没有开关"更糟:界面在骗人。
 *
 * 现在的契约:
 *  - **构造即关闭**,而且没有"构造时就开着"的参数:opt-in 的默认值不该是一个能传错的
 *    可选参数。要打开只能显式 [setCollectionEnabled]。
 *  - 构造时立刻把两个 SDK 开关都设为 `false`,不等第一条事件。
 *  - 运行时切换:关 = 两个 SDK 都停采集;开 = 都恢复。
 *  - 关闭态下 [event]/[screenView]/[crash]/[anr] 直接返回,不构造 `Bundle`、不碰 SDK。
 *
 * 谁来打开它 `:app` 的 `di/TelemetryConsentModule` 负责把持久化的
 * `UserSettings.telemetryEnabled` 接到 `Telemetry.setCollectionEnabled` 上。
 */
class FirebaseTelemetry(
    private val analytics: FirebaseAnalytics,
    private val crashlytics: FirebaseCrashlytics,
) : Telemetry {
    @Volatile
    private var collectionEnabled: Boolean = false

    init {
        // 放在 init 里而不是等第一次 `setCollectionEnabled`:Hilt 装配完这个后端之后,
        // `StartupTracker` 之类的 @Eager 采集器随时可能发第一条事件,而 Crashlytics
        // 自己的 uncaught-exception handler 也在 `FirebaseCrashlytics` 初始化时就装好了
        // ——它同样受这个开关约束,所以必须最早关掉。
        applyCollectionEnabled(false)
    }

    override val isEnabled: Boolean get() = collectionEnabled

    override fun setCollectionEnabled(enabled: Boolean) {
        collectionEnabled = enabled
        applyCollectionEnabled(enabled)
    }

    private fun applyCollectionEnabled(enabled: Boolean) {
        analytics.setAnalyticsCollectionEnabled(enabled)
        crashlytics.setCrashlyticsCollectionEnabled(enabled)
    }

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) {
        if (!collectionEnabled) return
        analytics.logEvent(name, params.toBundle())
    }

    override fun screenView(screenName: String) {
        if (!collectionEnabled) return
        val bundle = Bundle().apply { putString(FirebaseAnalytics.Param.SCREEN_NAME, screenName) }
        analytics.logEvent(FirebaseAnalytics.Event.SCREEN_VIEW, bundle)
    }

    override fun startup(report: StartupReport) {
        event(
            "app_startup",
            mapOf(
                "launch_type" to report.launchType.name,
                "ttid_ms" to report.timeToInitialDisplayMillis,
                "ttfd_ms" to report.timeToFullDisplayMillis,
            ),
        )
    }

    override fun frame(report: FrameReport) {
        event(
            "screen_jank",
            mapOf(
                "screen_name" to report.screenName,
                "total_frames" to report.totalFrames,
                "janky_frames" to report.jankyFrames,
                "janky_ratio" to report.jankyFrameRatio,
            ),
        )
    }

    override fun networkRequest(report: NetworkRequestReport) {
        event(
            "network_request",
            mapOf(
                "route" to report.routeTemplate,
                "method" to report.method,
                "status" to report.httpStatus,
                "duration_ms" to report.totalMillis,
                "failed" to report.failed,
            ),
        )
    }

    /**
     * fatal/non-fatal 都调同一个 `recordException` API——真正的 fatal 崩溃上报
     * 由 Crashlytics 自己的默认 handler 负责,这里(经由我们自己的
     * `CrashRecorder` 链路,延后一次启动才调用)记录的是"已经发生过的崩溃事后
     * 补报",用 `log` 附带 fatal 标记方便在 Crashlytics 后台区分来源。
     *
     * 关闭态下不报:崩溃也是用户数据。这一条与 `SamplingTelemetry` 的"崩溃永不采样"
     * 不冲突——那条讲的是精度,这条讲的是同意。
     */
    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) {
        if (!collectionEnabled) return
        crashlytics.log("fatal=$fatal")
        crashlytics.recordException(throwable)
    }

    override fun anr(report: AnrReport) {
        if (!collectionEnabled) return
        crashlytics.log("anr_suspected source=${report.source}")
        crashlytics.recordException(IllegalStateException("Suspected ANR: ${report.source}"))
    }

    private fun Map<String, Any?>.toBundle(): Bundle =
        Bundle().apply {
            forEach { (key, value) ->
                when (value) {
                    is String -> putString(key, value)
                    is Int -> putInt(key, value)
                    is Long -> putLong(key, value)
                    is Double -> putDouble(key, value)
                    is Float -> putFloat(key, value)
                    is Boolean -> putBoolean(key, value)
                    null -> Unit
                    else -> putString(key, value.toString())
                }
            }
        }
}
