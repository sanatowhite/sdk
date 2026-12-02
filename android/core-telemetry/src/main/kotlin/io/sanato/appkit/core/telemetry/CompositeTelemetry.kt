package io.sanato.appkit.core.telemetry

import android.util.Log

/**
 * 故障隔离:一个后端抛异常不能拖垮其他后端,也不能拖垮调用方。
 *
 * 同时是**同意状态的唯一入口**:宿主持有的 `Telemetry` 通常就是这个 Composite(见
 * `:core-telemetry-hilt` 的 `TelemetryModule`),所以
 * [`setCollectionEnabled`][setCollectionEnabled] 在这里既维护自己的有效状态,也把开关转发给
 * 每个受约束的后端——真实 SDK 的采集开关必须由后端自己关,只在上层"不发"是不够的。
 *
 * 门控范围:[Telemetry.isConsentScoped] 为 `true`(默认,会外发/会持久化)的后端在同意关闭
 * 时完全不收到信号;纯本机后端(`RingLogBuffer`、`LogcatTelemetry`)继续收——它们只在用户
 * 显式动作(勾选"附带日志"、debug 构建看 Logcat)下才有意义,关掉它们只会让反馈附件变成
 * 空文件。
 *
 * 分类在**构造时算一次**,不是每个事件算一遍:这是每个遥测信号都要走的路径,
 * 逐次判定会给热路径加开销;顺带把"某个后端根本没实现 [Telemetry.isConsentScoped]"
 * (老版本编译的第三方后端)也一次性收敛成默认值 `true`。
 *
 * 默认(没有人调用过 `setCollectionEnabled`)保持开启:这是既有行为,老宿主升级 SDK 不会
 * 突然变成"什么都采集不到"。决定"默认关"的位置在会外发的后端自己身上——比如
 * `:telemetry-firebase` 的 `FirebaseTelemetry` 构造时就是关的。
 */
class CompositeTelemetry(
    backends: Set<Telemetry>,
) : Telemetry {
    /** 会外发/会持久化:同意关闭时一个字都不给。 */
    private val consentScopedBackends: List<Telemetry>

    /** 纯本机:同意关闭时照常收(见 [Telemetry.isConsentScoped])。 */
    private val localOnlyBackends: List<Telemetry>

    @Volatile
    private var collectionEnabled: Boolean = true

    init {
        val (scoped, local) = backends.partition { runCatching { it.isConsentScoped }.getOrDefault(true) }
        consentScopedBackends = scoped
        localOnlyBackends = local
    }

    override val isEnabled: Boolean
        get() =
            localOnlyBackends.any { it.isEnabled } ||
                (collectionEnabled && consentScopedBackends.any { it.isEnabled })

    override fun setCollectionEnabled(enabled: Boolean) {
        collectionEnabled = enabled
        // 只发给受约束的后端:纯本机后端没有"可关的采集",把 false 传过去只会让它们错误地
        // 把自己关掉(而它们的价值恰恰是"用户显式要的时候还在")。这里不走 eachBackend,
        // 因为那条路径会按门控过滤,而"关闭"本身要传出去。
        consentScopedBackends.forEach { backend ->
            runCatching { backend.setCollectionEnabled(enabled) }.onFailure { error ->
                logBackendFailure(backend, error)
            }
        }
    }

    private inline fun eachBackend(action: (Telemetry) -> Unit) {
        consentScopedBackends.forEach { backend ->
            if (!collectionEnabled) return@forEach
            runCatching { action(backend) }.onFailure { error -> logBackendFailure(backend, error) }
        }
        localOnlyBackends.forEach { backend ->
            runCatching { action(backend) }.onFailure { error -> logBackendFailure(backend, error) }
        }
    }

    private fun logBackendFailure(
        backend: Telemetry,
        error: Throwable,
    ) {
        // Log 本身在纯 JVM 单测里也是未 mock 的 Android 类,连日志这一步都不能让它反过来
        // 炸掉调用方——所以再包一层 runCatching。
        runCatching { Log.w("CompositeTelemetry", "backend ${backend::class.simpleName} failed", error) }
    }

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) = eachBackend { it.event(name, params) }

    override fun screenView(screenName: String) = eachBackend { it.screenView(screenName) }

    override fun startup(report: StartupReport) = eachBackend { it.startup(report) }

    override fun frame(report: FrameReport) = eachBackend { it.frame(report) }

    override fun networkRequest(report: NetworkRequestReport) = eachBackend { it.networkRequest(report) }

    /**
     * 崩溃也不受采样影响(见 [SamplingTelemetry]),但**受同意影响**:同意关闭时崩溃同样
     * 不会扇出到受约束的后端。两个规则管的是不同的东西——"采样"是预测精度的取舍,"同意"是
     * 用户明确说了别收。
     */
    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) = eachBackend { it.crash(throwable, fatal) }

    override fun anr(report: AnrReport) = eachBackend { it.anr(report) }
}
