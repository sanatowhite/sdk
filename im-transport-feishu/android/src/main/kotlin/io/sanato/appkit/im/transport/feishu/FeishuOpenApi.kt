package io.sanato.appkit.im.transport.feishu

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import io.sanato.appkit.core.net.HttpClientFactory
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.URLEncoder
import kotlin.coroutines.resume

/**
 * Real Feishu open-platform client over OkHttp (a project dependency, kept
 * `implementation` — the class is `internal`, so no OkHttp type can reach a
 * published signature).
 *
 * Feishu facts encoded here that are easy to get wrong:
 * - every business error is **HTTP 200** with a non-zero `code`; a non-2xx means
 *   a real transport failure (or `429`, whose `Retry-After` is in **seconds**).
 * - `tenant_access_token` lives **2 h** and is tenant-wide; it is cached here and
 *   refreshed 5 minutes early. A token invalidated out of band (`99991663`) is
 *   detected and refreshed once, not retried forever.
 * - `POST /im/v1/messages` honours `uuid` for idempotency (≤ 50 chars, 1 h
 *   window), unlike Slack's ignored `client_msg_id` — that is the only reason a
 *   retried `send()` can be safe without a history scan first.
 * - `GET /im/v1/messages`' `start_time` is in **seconds** and is **inclusive**;
 *   `create_time` on each item is in **milliseconds**. The transport converts
 *   between them and dedupes by `message_id` (§7.5 坑).
 * - `page_size` is capped at 50 and paging follows `page_token`; advancing the
 *   cursor without draining every page drops messages.
 */
internal class FeishuOpenApi(
    private val credentials: FeishuCredentialProvider,
    private val client: OkHttpClient = HttpClientFactory.okHttpClient(),
    private val baseUrl: String = DEFAULT_BASE_URL,
    private val clock: () -> Long = System::currentTimeMillis,
) : FeishuApi {
    private val json =
        Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }
    private val tokenLock = Mutex()

    @Volatile
    private var cachedToken: String? = null

    @Volatile
    private var cachedTokenExpiresAtMillis: Long = 0L

    @Volatile
    private var cachedFor: FeishuCredentials? = null

    override suspend fun sendText(
        chatId: String,
        text: String,
        uuid: String?,
    ): AppResult<String> {
        if (text.length > FeishuApi.MAX_TEXT_LENGTH) {
            return AppResult.Failure(
                ImError.ContentTooLarge(FeishuApi.MAX_TEXT_LENGTH.toLong(), text.length.toLong()),
            )
        }
        if (uuid != null && uuid.length > FeishuApi.MAX_UUID_LENGTH) {
            return AppResult.Failure(ImError.Protocol("UUID_TOO_LONG", "max ${FeishuApi.MAX_UUID_LENGTH} chars"))
        }
        val payload =
            buildJsonObject {
                put("receive_id", chatId)
                put("msg_type", "text")
                // Feishu wants the message body as a *stringified* JSON document.
                put(
                    "content",
                    buildJsonObject { put("text", text) }.toString(),
                )
                if (uuid != null) put("uuid", uuid)
            }.toString()
        return executeAuthed("POST", "im/v1/messages?receive_id_type=chat_id", chatId, payload) { obj ->
            (obj["data"] as? JsonObject)
                ?.get("message_id")
                ?.jsonPrimitive
                ?.contentOrNull
                ?.takeIf { it.isNotEmpty() }
                ?: throw ImError.Protocol("MISSING_MESSAGE_ID", "im/v1/messages returned no message_id")
        }
    }

    override suspend fun history(
        chatId: String,
        startTimeSeconds: Long?,
        limit: Int,
    ): AppResult<List<FeishuMessage>> {
        val collected = mutableListOf<FeishuMessage>()
        var pageToken: String? = null
        var pages = 0
        val pageSize = limit.coerceIn(1, FeishuApi.MAX_PAGE_SIZE)
        while (pages < MAX_HISTORY_PAGES) {
            val query =
                buildString {
                    append("im/v1/messages?container_id_type=chat&container_id=")
                    append(urlEncode(chatId))
                    append("&sort_type=ByCreateTimeAsc&page_size=")
                    append(pageSize)
                    if (startTimeSeconds != null) {
                        append("&start_time=")
                        append(startTimeSeconds)
                    }
                    if (!pageToken.isNullOrEmpty()) {
                        append("&page_token=")
                        append(urlEncode(pageToken))
                    }
                }
            val pageResult =
                executeAuthed("GET", query, chatId, body = null) { obj ->
                    val data = obj["data"] as? JsonObject
                    val items =
                        data
                            ?.get("items")
                            ?.let { it as? JsonArray }
                            ?.mapNotNull { element -> runCatching { element.jsonObject.toFeishuMessage() }.getOrNull() }
                            .orEmpty()
                    val hasMore = data?.get("has_more")?.jsonPrimitive?.booleanOrNull == true
                    val next =
                        data
                            ?.get("page_token")
                            ?.jsonPrimitive
                            ?.contentOrNull
                            ?.takeIf { hasMore && it.isNotEmpty() }
                    items to next
                }
            when (pageResult) {
                is AppResult.Success -> {
                    collected += pageResult.data.first
                    pageToken = pageResult.data.second
                    pages++
                    if (pageToken == null) break
                }

                is AppResult.Failure -> {
                    return pageResult
                }
            }
        }
        return AppResult.Success(collected)
    }

    override suspend fun botInfo(): AppResult<FeishuBot> =
        executeAuthed("GET", "bot/v3/info", chatId = "bot", body = null) { obj ->
            val bot = obj["bot"] as? JsonObject ?: throw ImError.Protocol("MISSING_BOT", "bot/v3/info returned no bot")
            FeishuBot
                .Builder()
                .setAppName(bot.str("app_name"))
                .setOpenId(bot.str("open_id"))
                .setTenantKey(bot.str("tenant_key"))
                .build()
        }

    // ── plumbing ──────────────────────────────────────────────────────

    /**
     * Runs one request with a valid tenant token, refreshing **once** when the
     * token is rejected. Anything else (rate limit, missing chat, bad scope) is
     * returned as-is: retrying it with a new token would only burn quota.
     */
    private suspend fun <T> executeAuthed(
        method: String,
        path: String,
        chatId: String,
        body: String?,
        parse: (JsonObject) -> T,
    ): AppResult<T> {
        val firstToken =
            when (val result = token(forceRefresh = false)) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            }
        val first = executeOnce(method, path, chatId, body, firstToken, parse)
        if (first is AppResult.Failure && first.error is ImError.NotAuthenticated) {
            // The cached token may have been revoked/expired out of band. One
            // forced refresh, one retry; otherwise fail closed.
            val retryToken =
                when (val refreshed = token(forceRefresh = true)) {
                    is AppResult.Success -> refreshed.data
                    is AppResult.Failure -> return AppResult.Failure(refreshed.error.asImError())
                }
            return executeOnce(method, path, chatId, body, retryToken, parse)
        }
        return first
    }

    private suspend fun <T> executeOnce(
        method: String,
        path: String,
        chatId: String,
        body: String?,
        token: String,
        parse: (JsonObject) -> T,
    ): AppResult<T> {
        val request =
            Request
                .Builder()
                .url(baseUrl + path)
                .header("Authorization", "Bearer $token")
                .apply {
                    if (method == "GET") {
                        get()
                    } else {
                        post((body ?: "{}").toRequestBody(JSON_MEDIA_TYPE))
                    }
                }.build()
        return awaitCall(request, chatId, parse)
    }

    private suspend fun token(forceRefresh: Boolean): AppResult<String> {
        val current =
            when (val result = credentials.credentials()) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            }
        return when (current) {
            is FeishuCredentials.AccessToken -> {
                if (current.expiresAtMillis <= clock() + CLOCK_SKEW_MILLIS) {
                    AppResult.Failure(ImError.NotAuthenticated())
                } else {
                    AppResult.Success(current.accessToken)
                }
            }

            is FeishuCredentials.TenantApp -> {
                tokenLock.withLock { tenantToken(current, forceRefresh) }
            }
        }
    }

    private suspend fun tenantToken(
        app: FeishuCredentials.TenantApp,
        forceRefresh: Boolean,
    ): AppResult<String> {
        val cached = cachedToken
        if (!forceRefresh &&
            cached != null &&
            cachedFor === app &&
            cachedTokenExpiresAtMillis > clock() + REFRESH_BEFORE_MILLIS
        ) {
            return AppResult.Success(cached)
        }
        val payload =
            buildJsonObject {
                put("app_id", app.appId)
                put("app_secret", app.appSecret)
            }.toString()
        val request =
            Request
                .Builder()
                .url(baseUrl + "auth/v3/tenant_access_token/internal")
                .post(payload.toRequestBody(JSON_MEDIA_TYPE))
                .build()
        val result =
            awaitCall(request, chatId = "auth") { obj ->
                val token =
                    obj["tenant_access_token"]
                        ?.jsonPrimitive
                        ?.contentOrNull
                        ?.takeIf { it.isNotEmpty() }
                        ?: throw ImError.Protocol("MISSING_TENANT_TOKEN", "tenant_access_token response has no token")
                val expireSeconds = obj["expire"]?.jsonPrimitive?.longOrNull ?: DEFAULT_TOKEN_TTL_SECONDS
                token to expireSeconds
            }
        return when (result) {
            is AppResult.Success -> {
                val (fresh, ttlSeconds) = result.data
                cachedToken = fresh
                cachedFor = app
                cachedTokenExpiresAtMillis = clock() + ttlSeconds * 1_000L
                AppResult.Success(fresh)
            }

            is AppResult.Failure -> {
                AppResult.Failure(result.error.asImError())
            }
        }
    }

    private suspend fun <T> awaitCall(
        request: Request,
        chatId: String,
        parse: (JsonObject) -> T,
    ): AppResult<T> =
        suspendCancellableCoroutine { cont ->
            val call = client.newCall(request)
            cont.invokeOnCancellation { call.cancel() }
            call.enqueue(
                object : Callback {
                    override fun onFailure(
                        call: Call,
                        e: IOException,
                    ) {
                        if (!cont.isActive) return
                        cont.resume(AppResult.Failure(ImError.Network(e)))
                    }

                    override fun onResponse(
                        call: Call,
                        response: Response,
                    ) {
                        if (!cont.isActive) {
                            response.close()
                            return
                        }
                        val result =
                            try {
                                response.use { res ->
                                    if (res.code == 429) {
                                        val retryAfterSeconds =
                                            (res.header("Retry-After")?.toLongOrNull() ?: 1L).coerceAtLeast(1L)
                                        AppResult.Failure(ImError.RateLimited(retryAfterSeconds * 1_000L))
                                    } else if (res.code == 401) {
                                        AppResult.Failure(ImError.NotAuthenticated())
                                    } else {
                                        val raw = res.body.string()
                                        val obj =
                                            runCatching {
                                                json.parseToJsonElement(raw).jsonObject
                                            }.getOrNull()
                                        val code = obj?.get("code")?.jsonPrimitive?.intOrNull ?: 0
                                        when {
                                            obj == null || !res.isSuccessful -> {
                                                AppResult.Failure(ImError.Protocol("HTTP_${res.code}", request.method))
                                            }

                                            code != 0 -> {
                                                val msg = obj.str("msg").orEmpty()
                                                AppResult.Failure(feishuError(code, msg, chatId))
                                            }

                                            else -> {
                                                AppResult.Success(parse(obj))
                                            }
                                        }
                                    }
                                }
                            } catch (e: SocketTimeoutException) {
                                AppResult.Failure(ImError.Network(e))
                            } catch (e: IOException) {
                                AppResult.Failure(ImError.Network(e))
                            } catch (e: ImError) {
                                AppResult.Failure(e)
                            }
                        cont.resume(result)
                    }
                },
            )
        }

    private fun JsonObject.toFeishuMessage(): FeishuMessage? {
        val messageId = str("message_id") ?: return null
        val body = this["body"] as? JsonObject
        val text =
            body
                ?.str("content")
                ?.let { content ->
                    runCatching {
                        json
                            .parseToJsonElement(content)
                            .jsonObject
                            .str("text")
                    }.getOrNull()
                }
        val sender = this["sender"] as? JsonObject
        return FeishuMessage
            .Builder(messageId)
            .setText(text)
            .setMsgType(str("msg_type"))
            .setCreateTimeMillis(this["create_time"]?.jsonPrimitive?.contentOrNull?.toLongOrNull() ?: 0L)
            .setSender(
                id = sender?.str("id"),
                type = sender?.str("sender_type"),
            ).setDeleted(this["deleted"]?.jsonPrimitive?.booleanOrNull == true)
            .build()
    }

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() }

    /** Percent-encodes the few characters a Feishu id or page token may carry. */
    private fun urlEncode(raw: String): String = URLEncoder.encode(raw, "UTF-8").replace("+", "%20")

    private companion object {
        const val DEFAULT_BASE_URL = "https://open.feishu.cn/open-apis/"
        const val MAX_HISTORY_PAGES = 10
        const val DEFAULT_TOKEN_TTL_SECONDS = 7_200L
        const val REFRESH_BEFORE_MILLIS = 5 * 60 * 1_000L
        const val CLOCK_SKEW_MILLIS = 60_000L
        val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()
    }
}
