package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.map
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import io.sanato.appkit.core.net.HttpClientFactory
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

/** One node pushed by [FirebaseRelayDriver.observe]. `json == null` means deleted. */
public class FirebaseNode private constructor(
    public val relativePath: String,
    public val json: String?,
) {
    public class Builder(
        private val relativePath: String,
        private val json: String?,
    ) {
        public fun build(): FirebaseNode = FirebaseNode(relativePath, json)
    }

    override fun toString(): String = "FirebaseNode($relativePath, ${json?.length ?: 0} bytes)"
}

/**
 * The RTDB I/O seam. Exists so the transport logic is testable without a Firebase
 * project, and so the module has **no Firebase SDK dependency** at all: the v1
 * driver is plain REST + Server-Sent Events over `:core-net`'s OkHttp
 * (docs/im-sdk-architecture.md §7.6.5 — the same choice that keeps iOS at zero
 * third-party dependencies, since the Firebase iOS SDK would be a new dependency
 * the repo's ADR 0017 forbids).
 *
 * All paths are **relative** to the database URL and are given without `.json`:
 * `c2s/<uid>/<cmid>`, `s2c/<uid>/<deviceId>`, `handshake_req/<uid>/<nonce>`.
 */
public interface FirebaseRelayDriver {
    /** Overwrites the node. Used for `c2s` writes and cursor updates. */
    public suspend fun put(
        relativePath: String,
        json: String,
    ): AppResult<Unit>

    /** @return the raw JSON text at that node, or `null` when absent. */
    public suspend fun read(relativePath: String): AppResult<String?>

    public suspend fun delete(relativePath: String): AppResult<Unit>

    /**
     * Long-lived realtime subscription (`Accept: text/event-stream`). Emits one
     * [FirebaseNode] per child item on `put`/`patch` events, never for `keep-alive`.
     */
    public fun observe(relativePath: String): Flow<FirebaseNode>

    /**
     * Incremental realtime subscription starting strictly after [startAfterKey]
     * (`orderBy="$key"&startAfter="<key>"`). Defaults to [observe] without a
     * cursor so existing implementations remain binary-compatible.
     */
    public fun observe(
        relativePath: String,
        startAfterKey: String?,
    ): Flow<FirebaseNode> = observe(relativePath)

    public suspend fun close()
}

/**
 * RTDB REST/SSE driver.
 *
 * Authentication is `?auth=<Firebase ID token>` — RTDB's REST equivalent of an
 * authenticated SDK session, so Security Rules see `request.auth.uid` exactly as
 * they do for the SDK. **Never** put a service account or a database secret here.
 */
public class RtdbRestDriver private constructor(
    private val config: FirebaseTransportConfig,
    private val tokens: FirebaseIdTokenProvider,
    private val baseUrl: String,
) : FirebaseRelayDriver {
    public constructor(
        config: FirebaseTransportConfig,
        tokens: FirebaseIdTokenProvider,
    ) : this(config, tokens, config.databaseUrl)

    internal companion object {
        const val PERMISSION_DENIED_CODE: String = "PERMISSION_DENIED"

        fun forTesting(
            config: FirebaseTransportConfig,
            tokens: FirebaseIdTokenProvider,
            baseUrl: String,
        ): RtdbRestDriver = RtdbRestDriver(config, tokens, baseUrl.trimEnd('/'))
    }

    // Share a single connection pool across REST calls and SSE streams; OkHttp
    // stays out of the public constructor (ADR 0009/0011).
    private val client: OkHttpClient = HttpClientFactory.okHttpClient()
    private val streamClient: OkHttpClient =
        client
            .newBuilder()
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .build()

    private val json =
        Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }
    private val jsonMedia = "application/json; charset=utf-8".toMediaType()

    override suspend fun put(
        relativePath: String,
        json: String,
    ): AppResult<Unit> =
        execute(
            Request
                .Builder()
                .url(url(relativePath))
                .put(json.toRequestBody(jsonMedia))
                .build(),
        ).map { }

    override suspend fun read(relativePath: String): AppResult<String?> =
        execute(
            Request
                .Builder()
                .url(url(relativePath))
                .get()
                .build(),
        ).map { body -> body.takeIf { it.isNotBlank() && it != "null" } }

    override suspend fun delete(relativePath: String): AppResult<Unit> =
        execute(
            Request
                .Builder()
                .url(url(relativePath))
                .delete()
                .build(),
        ).map { }

    override fun observe(relativePath: String): Flow<FirebaseNode> = observe(relativePath, startAfterKey = null)

    override fun observe(
        relativePath: String,
        startAfterKey: String?,
    ): Flow<FirebaseNode> =
        callbackFlow {
            val token =
                when (val result = tokens.token()) {
                    is AppResult.Success -> {
                        result.data
                    }

                    is AppResult.Failure -> {
                        close(result.error.asImError())
                        return@callbackFlow
                    }
                }
            val baseUrl =
                Request
                    .Builder()
                    .url(url(relativePath))
                    .build()
                    .url
            val urlBuilder =
                baseUrl
                    .newBuilder()
                    .addQueryParameter("auth", token)
            if (!startAfterKey.isNullOrEmpty()) {
                urlBuilder
                    .addQueryParameter("orderBy", "\"\$key\"")
                    .addQueryParameter("startAfter", "\"$startAfterKey\"")
            }
            val request =
                Request
                    .Builder()
                    .url(urlBuilder.build())
                    .header("Accept", "text/event-stream")
                    .get()
                    .build()
            val call = streamClient.newCall(request)
            try {
                call.execute().use { source ->
                    if (!source.isSuccessful) {
                        val bodyText = runCatching { source.body.string() }.getOrDefault("")
                        close(mapHttpError(source.code, bodyText, relativePath, source.header("Retry-After")))
                        return@callbackFlow
                    }
                    source.body.source().use { sourceReader ->
                        var eventName: String? = null
                        while (!sourceReader.exhausted()) {
                            val line = sourceReader.readUtf8Line() ?: break
                            when {
                                line.startsWith("event:") -> {
                                    eventName = line.removePrefix("event:").trim()
                                }

                                line.startsWith("data:") -> {
                                    val payload = line.removePrefix("data:").trim()
                                    val currentEvent = eventName
                                    when (currentEvent) {
                                        "put", "patch" -> {
                                            parseNodes(relativePath, currentEvent, payload).forEach { node ->
                                                trySend(node)
                                            }
                                        }

                                        "auth_revoked", "cancel" -> {
                                            // Firebase closes/invalidates the stream when the 1h ID token expires.
                                            close(ImError.NotAuthenticated())
                                            return@callbackFlow
                                        }
                                    }
                                    eventName = null
                                }
                            }
                        }
                    }
                    close()
                }
            } catch (e: IOException) {
                close(ImError.Network(e))
            } finally {
                call.cancel()
            }
            awaitClose { call.cancel() }
        }.flowOn(Dispatchers.IO)

    override suspend fun close() {
        // Stateless REST: active SSE streams are cancelled via coroutine cancellation.
    }

    private suspend fun execute(request: Request): AppResult<String> {
        val token =
            when (val result = tokens.token()) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> return AppResult.Failure(result.error.asImError())
            }
        val authorized =
            request
                .newBuilder()
                .url(
                    request.url
                        .newBuilder()
                        .addQueryParameter("auth", token)
                        .build(),
                ).build()
        return awaitCall(authorized)
    }

    private suspend fun awaitCall(request: Request): AppResult<String> =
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
                                    val bodyText = res.body.string()
                                    if (!res.isSuccessful) {
                                        AppResult.Failure(
                                            mapHttpError(
                                                res.code,
                                                bodyText,
                                                request.url.encodedPath,
                                                res.header("Retry-After"),
                                            ),
                                        )
                                    } else {
                                        AppResult.Success(bodyText)
                                    }
                                }
                            } catch (e: SocketTimeoutException) {
                                AppResult.Failure(ImError.Network(e))
                            } catch (e: IOException) {
                                AppResult.Failure(ImError.Network(e))
                            }
                        cont.resume(result)
                    }
                },
            )
        }

    private fun mapHttpError(
        code: Int,
        body: String,
        path: String,
        retryAfterHeader: String?,
    ): ImError =
        when {
            code == 429 -> {
                val seconds = (retryAfterHeader?.toLongOrNull() ?: 1L).coerceAtLeast(1L)
                ImError.RateLimited(seconds * 1000L)
            }

            code == 401 || code == 403 -> {
                // RTDB Security Rules rejection (e.g. `!data.exists()` on retry)
                // returns HTTP 401 with `{"error":"Permission denied"}`, whereas
                // an expired/invalid ID token reports `Auth token is expired`.
                if (body.contains("Permission denied", ignoreCase = true)) {
                    ImError.Protocol(PERMISSION_DENIED_CODE, path)
                } else {
                    ImError.NotAuthenticated()
                }
            }

            code == 404 -> {
                ImError.NotFound(path)
            }

            code >= 500 -> {
                ImError.Unknown(IOException("HTTP $code"))
            }

            else -> {
                ImError.Protocol("HTTP_$code", path)
            }
        }

    private fun url(relativePath: String): String = baseUrl + "/" + relativePath.trimStart('/') + ".json"

    /**
     * Parses a Firebase RTDB SSE `put` or `patch` frame into one or more child
     * [FirebaseNode]s.
     *
     * On initial connect RTDB pushes a single `put` at `path: "/"` whose `data`
     * is the entire child map (`{"000000000001": {...}, "000000000002": {...}}`),
     * and `patch` frames likewise deliver `{childKey: value}` maps. Expanding
     * container maps in sorted key order keeps offline backlog intact.
     */
    internal fun parseNodes(
        base: String,
        eventName: String,
        payload: String,
    ): List<FirebaseNode> {
        val obj = runCatching { json.parseToJsonElement(payload).jsonObject }.getOrNull() ?: return emptyList()
        val path = (obj["path"] as? JsonPrimitive)?.contentOrNull.orEmpty()
        val data = obj["data"]
        val trimmedBase = base.trimEnd('/')
        val trimmedPath = path.trim('/')

        if (data == null || data is JsonNull) {
            val rel = if (trimmedPath.isEmpty()) trimmedBase else "$trimmedBase/$trimmedPath"
            return listOf(FirebaseNode.Builder(rel, null).build())
        }

        val isRootPutMap =
            eventName == "put" &&
                trimmedPath.isEmpty() &&
                data is JsonObject &&
                !looksLikeEnvelope(data)
        val isPatchMap = eventName == "patch" && data is JsonObject

        if (isRootPutMap || isPatchMap) {
            val mapObj = data
            val prefix = if (trimmedPath.isEmpty()) trimmedBase else "$trimmedBase/$trimmedPath"
            return mapObj.entries
                .sortedBy { it.key }
                .map { (key, value) ->
                    val childPath = "$prefix/${key.trimStart('/')}"
                    val childJson =
                        when (value) {
                            is JsonNull -> null
                            is JsonObject -> value.toString()
                            is JsonPrimitive -> value.contentOrNull
                            else -> value.toString()
                        }
                    FirebaseNode.Builder(childPath, childJson).build()
                }
        }

        val dataJson =
            when (data) {
                is JsonObject -> data.toString()
                is JsonPrimitive -> data.contentOrNull
                else -> data.toString()
            }
        val relative = if (trimmedPath.isEmpty()) trimmedBase else "$trimmedBase/$trimmedPath"
        return listOf(FirebaseNode.Builder(relative, dataJson).build())
    }

    private fun looksLikeEnvelope(obj: JsonObject): Boolean =
        obj.containsKey("v") && obj.containsKey("dir") && obj.containsKey("sealed")
}
