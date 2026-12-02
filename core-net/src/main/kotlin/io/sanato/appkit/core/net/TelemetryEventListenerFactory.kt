package io.sanato.appkit.core.net

import okhttp3.Call
import okhttp3.EventListener
import okhttp3.Request
import okhttp3.Response
import retrofit2.Invocation
import java.io.IOException

/**
 * per-call Factory,无并发无泄漏(OkHttp 对每个 Call 都会调一次 [create])。
 * URL 走路由模板化——不模板化会导致指标基数爆炸。优先读 Retrofit 挂的
 * `Invocation` tag 拿精确模板,零猜测零 PII;拿不到(比如手写的裸 OkHttp 请求)
 * 就把路径里的**高熵段**替换成 `{id}`,而不是回落到原始路径。
 *
 * 为什么回落分支不能直接上报 `request.url.encodedPath`:`/v1/users/8811` 里的
 * `8811` 是真实资源 ID——它既让指标基数随用户数线性膨胀(每个用户一条路由),
 * 又让遥测里留下可关联到具体账号的标识。query 早就排除了,path 里的 ID 是同一
 * 类问题的另一半。`ws` 侧(`WebSocketMetricsSink` 的调用方)一直按"模板化"的
 * 规矩走,这条回落分支现在与它对齐。
 *
 * 判断规则(宁可多脱敏,不可漏):
 *  - 纯数字段(含 `2024` 这类) → `{id}`
 *  - 长度 ≥ 8 的十六进制段 → `{id}`(objectId/sha 前缀/短哈希)
 *  - UUID 段 → `{id}`
 *  - 长度 ≥ 24 且同时含字母和数字的不透明段 → `{id}`(JWT 片段、分享码、session)
 *
 * 代价:像 `/v2/account/me` 这种纯静态路径原样保留(基数本来就小),
 * 而 `/archive/2024/12/01` 会被模板化成 `/archive/{id}/{id}/{id}`——把"具体哪一天"
 * 的信息换成"这条路由被打了多少次",这是遥测该看到的东西。
 */
class TelemetryEventListenerFactory(
    private val sink: NetworkMetricsSink,
) : EventListener.Factory {
    override fun create(call: Call): EventListener = TelemetryEventListener(call.request(), sink)
}

private val NUMERIC_SEGMENT = Regex("""^\d+$""")
private val LONG_HEX_SEGMENT = Regex("""^[0-9a-fA-F]{8,}$""")
private val UUID_SEGMENT = Regex("""^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$""")

internal fun templatedPath(encodedPath: String): String =
    encodedPath.split('/').joinToString("/") { segment ->
        if (isVolatilePathSegment(segment)) "{id}" else segment
    }

private fun isVolatilePathSegment(segment: String): Boolean =
    when {
        segment.isEmpty() -> false
        NUMERIC_SEGMENT.matches(segment) -> true
        UUID_SEGMENT.matches(segment) -> true
        LONG_HEX_SEGMENT.matches(segment) -> true
        segment.length >= 24 && segment.any(Char::isDigit) && segment.any(Char::isLetter) -> true
        else -> false
    }

private class TelemetryEventListener(
    private val request: Request,
    private val sink: NetworkMetricsSink,
) : EventListener() {
    private var callStartNanos = 0L
    private var lastHttpStatus: Int? = null

    override fun callStart(call: Call) {
        callStartNanos = System.nanoTime()
    }

    override fun responseHeadersEnd(
        call: Call,
        response: Response,
    ) {
        lastHttpStatus = response.code
    }

    override fun callEnd(call: Call) {
        report(failed = false)
    }

    override fun callFailed(
        call: Call,
        ioe: IOException,
    ) {
        report(failed = true)
    }

    private fun report(failed: Boolean) {
        val totalMillis = (System.nanoTime() - callStartNanos) / 1_000_000
        sink.onRequestCompleted(
            routeTemplate = routeTemplateOf(),
            method = request.method,
            httpStatus = lastHttpStatus,
            totalMillis = totalMillis,
            failed = failed,
        )
    }

    private fun routeTemplateOf(): String {
        val invocation = request.tag(Invocation::class.java)
        // Retrofit 的 `method().name` 是注解里的模板串(`getUser`),零 PII 零猜测;
        // 拿不到 Invocation 才走模板化的 path。
        return invocation?.method()?.name ?: templatedPath(request.url.encodedPath)
    }
}
