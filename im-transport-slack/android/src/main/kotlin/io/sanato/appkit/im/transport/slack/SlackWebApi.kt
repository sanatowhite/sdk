package io.sanato.appkit.im.transport.slack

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
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.Callback
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.resume

/**
 * Real Slack Web API client over OkHttp (a project dependency, kept
 * `implementation` — the class is `internal`, so no OkHttp type can reach a
 * published signature).
 *
 * Slack facts encoded here that are easy to get wrong:
 * - every response is `HTTP 200` with an `ok` boolean; a non-2xx is not how
 *   Slack reports errors, except `429` (`Retry-After` is in **seconds**).
 * - `conversations.history` returns `metadata` only when
 *   `include_all_metadata=true` is sent; without it `metadata.event_payload`
 *   silently disappears and idempotency breaks (§7.3.3.1).
 * - `conversations.history` paginates via `response_metadata.next_cursor`;
 *   advancing `lastTs` without draining every page drops missed messages.
 * - `chat.postMessage` requests to one channel are serialised: Slack's
 *   per-channel tier limit turns concurrent posts into `ratelimited`.
 */
internal class SlackWebApi(
    private val client: OkHttpClient = HttpClientFactory.okHttpClient(),
    private val baseUrl: String = DEFAULT_BASE_URL,
    private val credentials: SlackCredentialProvider,
) : SlackApi {
    private val json =
        Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }
    private val postLocks = ConcurrentHashMap<String, Mutex>()

    override suspend fun postMessage(
        channelId: String,
        text: String,
        metadataEventType: String,
        metadata: Map<String, String>,
        threadTs: String?,
    ): AppResult<String> {
        if (text.length > SlackApi.MAX_TEXT_LENGTH) {
            return AppResult.Failure(ImError.ContentTooLarge(SlackApi.MAX_TEXT_LENGTH.toLong(), text.length.toLong()))
        }
        val form =
            FormBody
                .Builder()
                .add("channel", channelId)
                .add("text", text)
                .add("unfurl_links", "false")
                .add("unfurl_media", "false")
                .add("metadata", encodeMetadata(metadataEventType, metadata))
                .apply { if (threadTs != null) add("thread_ts", threadTs) }
                .build()
        return withPostLock(channelId) {
            execute("chat.postMessage", channelId, form) { obj ->
                obj["ts"]?.jsonPrimitive?.contentOrNull
                    ?: throw ImError.Protocol("MISSING_TS", "chat.postMessage returned no ts")
            }
        }
    }

    override suspend fun history(
        channelId: String,
        oldestExclusive: String?,
        limit: Int,
    ): AppResult<List<SlackMessage>> {
        val collected = mutableListOf<SlackMessage>()
        var cursor: String? = null
        var pages = 0
        val pageLimit = limit.coerceIn(1, 200).toString()
        while (pages < MAX_HISTORY_PAGES) {
            val form =
                FormBody
                    .Builder()
                    .add("channel", channelId)
                    .add("inclusive", "false")
                    .add("include_all_metadata", "true")
                    .add("limit", pageLimit)
                    .apply {
                        if (oldestExclusive != null) add("oldest", oldestExclusive)
                        if (!cursor.isNullOrEmpty()) add("cursor", cursor)
                    }.build()
            val pageResult =
                execute("conversations.history", channelId, form) { obj ->
                    val items =
                        obj["messages"]
                            ?.let { it as? JsonArray }
                            ?.mapNotNull { element -> runCatching { element.jsonObject.toSlackMessage() }.getOrNull() }
                            .orEmpty()
                    val nextCursor =
                        (obj["response_metadata"] as? JsonObject)
                            ?.get("next_cursor")
                            ?.let { it as? JsonPrimitive }
                            ?.contentOrNull
                            ?.takeIf { it.isNotEmpty() }
                    items to nextCursor
                }
            when (pageResult) {
                is AppResult.Success -> {
                    collected += pageResult.data.first
                    cursor = pageResult.data.second
                    pages++
                    if (cursor == null) break
                }

                is AppResult.Failure -> {
                    return pageResult
                }
            }
        }
        return AppResult.Success(collected)
    }

    override suspend fun authTest(): AppResult<SlackAuth> =
        execute("auth.test", channelId = "auth", form = FormBody.Builder().build()) { obj ->
            val teamId =
                obj["team_id"]?.jsonPrimitive?.contentOrNull
                    ?: throw ImError.Protocol("MISSING_TEAM_ID", "auth.test returned no team_id")
            val userId =
                obj["user_id"]?.jsonPrimitive?.contentOrNull
                    ?: throw ImError.Protocol("MISSING_USER_ID", "auth.test returned no user_id")
            SlackAuth
                .Builder(teamId, userId)
                .setTeamName(obj["team"]?.jsonPrimitive?.contentOrNull)
                .setBotId(obj["bot_id"]?.jsonPrimitive?.contentOrNull)
                .build()
        }

    // ── plumbing ──────────────────────────────────────────────────────

    private suspend fun <T> execute(
        method: String,
        channelId: String,
        form: FormBody,
        parse: (JsonObject) -> T,
    ): AppResult<T> {
        val token =
            when (val result = credentials.credentials()) {
                is AppResult.Success -> result.data.bearerToken
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            } ?: return AppResult.Failure(ImError.NotAuthenticated())

        val request =
            Request
                .Builder()
                .url(baseUrl + method)
                .header("Authorization", "Bearer $token")
                .post(form)
                .build()
        return awaitCall(request, method, channelId, parse)
    }

    private suspend fun <T> awaitCall(
        request: Request,
        method: String,
        channelId: String,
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
                                        AppResult.Failure(ImError.RateLimited(retryAfterSeconds * 1000L))
                                    } else {
                                        val payload = res.body.string()
                                        val obj =
                                            runCatching {
                                                json
                                                    .parseToJsonElement(
                                                        payload,
                                                    ).jsonObject
                                            }.getOrNull()
                                        when {
                                            obj == null || !res.isSuccessful -> {
                                                AppResult.Failure(ImError.Protocol("HTTP_${res.code}", method))
                                            }

                                            obj["ok"]?.jsonPrimitive?.booleanOrNull != true -> {
                                                val code = obj["error"]?.jsonPrimitive?.contentOrNull ?: "unknown_error"
                                                AppResult.Failure(slackError(code, channelId))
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

    private suspend fun <T> withPostLock(
        channelId: String,
        block: suspend () -> AppResult<T>,
    ): AppResult<T> {
        val mutex = postLocks.getOrPut(channelId) { Mutex() }
        return mutex.withLock { block() }
    }

    private fun encodeMetadata(
        eventType: String,
        payload: Map<String, String>,
    ): String =
        buildJsonObject {
            put("event_type", eventType)
            put(
                "event_payload",
                buildJsonObject { payload.forEach { (key, value) -> put(key, value) } },
            )
        }.toString()

    private fun JsonObject.toSlackMessage(): SlackMessage? {
        val ts = this["ts"]?.jsonPrimitive?.contentOrNull ?: return null
        val metadata = this["metadata"] as? JsonObject
        val payload = metadata?.get("event_payload") as? JsonObject
        return SlackMessage
            .Builder(ts)
            .setText(this["text"]?.jsonPrimitive?.contentOrNull)
            .setSubtype(this["subtype"]?.jsonPrimitive?.contentOrNull)
            .setBotId(this["bot_id"]?.jsonPrimitive?.contentOrNull)
            .setMetadata(
                payload
                    ?.entries
                    ?.associate { (key, value) ->
                        key to ((value as? JsonPrimitive)?.contentOrNull ?: "")
                    }.orEmpty(),
            ).setHasFiles((this["files"] as? JsonArray)?.isNotEmpty() == true)
            .build()
    }

    private companion object {
        const val DEFAULT_BASE_URL = "https://slack.com/api/"
        const val MAX_HISTORY_PAGES = 10
    }
}
