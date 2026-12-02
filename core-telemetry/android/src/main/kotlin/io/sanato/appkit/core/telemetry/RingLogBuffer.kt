package io.sanato.appkit.core.telemetry

import java.util.concurrent.ConcurrentLinkedDeque

/**
 * 有界环形日志——不是给云端上报用的,是给反馈页"附带最近日志"这个功能用的
 * 本地快照,不需要持久化、不需要多进程共享。实现 [Telemetry] 本身,这样把它
 * 当作 Composite 的一个后端贡献进去(`@IntoSet`)就能自动捕获所有事件,不需要
 * 额外接一遍。
 *
 * ⚠️ **只存键名与类型,不存任何值**(`event: checkout {session_token: String,
 * item_count: Long}`)。原因:这个缓冲区的全部意义就是被用户附进反馈邮件发给
 * 支持工程师——写进来的一个字符就等于发出去的一个字符。宿主用它记 API 调试
 * 信息时,params 里出现 `authorization`/`token`/`email` 是常态而非例外。
 *
 * 想保留某个值的上下文?先自己脱敏(截断、掩码、只留长度/枚举名)再作为**键**
 * 或事件名传进来,例如 `event("http_401 route=/v1/items/{id}")`——事件名不受这条
 * 规则限制,它本来就是调用方自己命名的一小段文本。**不要**指望这里帮你脱敏。
 *
 * [crash] 同理只留异常类型名:异常 message 里塞满响应体、URL、令牌同样是常态。
 * 需要完整 message 的地方是 `LogcatTelemetry`(仅 debuggable 构建装配)和
 * `:telemetry-firebase` 的 `recordException`(受用户同意门控)。
 */
class RingLogBuffer(
    private val capacity: Int = 200,
) : Telemetry {
    private val lines = ConcurrentLinkedDeque<String>()

    override val isEnabled = true

    /**
     * 纯内存、随进程消失、只有用户在反馈页显式勾选"附带日志"时才会被读一次——所以不受
     * 诊断同意开关约束(见 [Telemetry.isConsentScoped])。关掉它只会让"附带日志"变成空文件。
     */
    override val isConsentScoped = false

    fun snapshot(): List<String> = lines.toList()

    private fun push(line: String) {
        lines.addLast(line)
        while (lines.size > capacity) lines.pollFirst()
    }

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) = push("event: $name ${params.shape()}")

    override fun screenView(screenName: String) = push("screenView: $screenName")

    override fun startup(report: StartupReport) = push("startup: $report")

    override fun frame(report: FrameReport) = push("frame: $report")

    override fun networkRequest(report: NetworkRequestReport) = push("networkRequest: $report")

    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) = push("crash(fatal=$fatal): ${throwable.javaClass.name}")

    override fun anr(report: AnrReport) = push("anr: $report")

    /**
     * `{key: Type, key2: Type?}`——按键名排序(否则两行本可对比的日志会因为 map 的
     * 迭代顺序不同而不可对比)。`null` 值渲染成 `null` 而不是 `Any?`:类型为 null
     * 这件事本身是诊断信息。
     */
    private fun Map<String, Any?>.shape(): String =
        entries
            .sortedBy { it.key }
            .joinToString(prefix = "{", postfix = "}") { (key, value) ->
                "$key: ${value?.let { it::class.simpleName ?: "?" } ?: "null"}"
            }
}
