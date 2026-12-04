package io.sanato.appkit.im.transport.slack

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import io.sanato.appkit.core.net.HttpClientFactory
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import okhttp3.FormBody
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.concurrent.ConcurrentHashMap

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
 * - requests to one channel are serialised: Slack's per-channel tier limit turns
 *   concurrent posts into `ratelimited` and interleaves `ts`.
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
    private val channelLocks = ConcurrentHashMap<String, Mutex>()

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
        return withChannelLock(channelId) {
            execute("chat.postMessage", form) { obj ->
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
        val form =
            FormBody
                .Builder()
                .add("channel", channelId)
                .add("inclusive", "false")
                .add("include_all_metadata", "true")
                .add("limit", limit.coerceIn(1, 200).toString())
                .apply { if (oldestExclusive != null) add("oldest", oldestExclusive) }
                .build()
        return withChannelLock(channelId) {
            execute("conversations.history", form) { obj ->
                obj["messages"]
                    ?.let { it as? JsonArray }
                    ?.mapNotNull { element -> runCatching { element.jsonObject.toSlackMessage() }.getOrNull() }
                    .orEmpty()
            }
        }
    }

    override suspend fun authTest(): AppResult<SlackAuth> =
        execute("auth.test", FormBody.Builder().build()) { obj ->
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
        return try {
            client.newCall(request).execute().use { response ->
                if (response.code == 429) {
                    val retryAfterSeconds = response.header("Retry-After")?.toLongOrNull() ?: 1L
                    return AppResult.Failure(ImError.RateLimited(retryAfterSeconds * 1000L))
                }
                val payload = response.body?.string().orEmpty()
                val obj =
                    runCatching { json.parseToJsonElement(payload).jsonObject }.getOrNull()
                        ?: return AppResult.Failure(ImError.Protocol("HTTP_${response.code}", method))
                if (!response.isSuccessful) {
                    return AppResult.Failure(ImError.Protocol("HTTP_${response.code}", method))
                }
                if (obj["ok"]?.jsonPrimitive?.contentOrNull?.toBoolean() != true) {
                    val code = obj["error"]?.jsonPrimitive?.contentOrNull ?: "unknown_error"
                    return AppResult.Failure(slackError(code, method))
                }
                AppResult.Success(parse(obj))
            }
        } catch (e: SocketTimeoutException) {
            AppResult.Failure(ImError.Network(e))
        } catch (e: IOException) {
            AppResult.Failure(ImError.Network(e))
        } catch (e: ImError) {
            AppResult.Failure(e)
        }
    }

    private suspend fun <T> withChannelLock(
        channelId: String,
        block: suspend () -> AppResult<T>,
    ): AppResult<T> {
        val mutex = channelLocks.getOrPut(channelId) { Mutex() }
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
    }
}
