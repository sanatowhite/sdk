package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.map
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.asImError
import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.core.net.ws.WebSocketFactory
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.URLEncoder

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
     * [FirebaseNode] per `put`/`patch` event, never for `keep-alive`.
     */
    public fun observe(relativePath: String): Flow<FirebaseNode>

    public suspend fun close()
}

/**
 * RTDB REST/SSE driver.
 *
 * Authentication is `?auth=<Firebase ID token>` — RTDB's REST equivalent of an
 * authenticated SDK session, so Security Rules see `request.auth.uid` exactly as
 * they do for the SDK. **Never** put a service account or a database secret here.
 */
public class RtdbRestDriver(
    private val config: FirebaseTransportConfig,
    private val tokens: FirebaseIdTokenProvider,
) : FirebaseRelayDriver {
    // OkHttp stays out of the public constructor: a host that wants custom
    // timeouts/interceptors supplies its own `FirebaseRelayDriver` instead
    // (ADR 0009/0011 — no vendor type in a published signature).
    private val client: OkHttpClient = HttpClientFactory.okHttpClient()
    private val streamClient: OkHttpClient =
        WebSocketFactory.webSocketOkHttpClient(HttpClientFactory.okHttpClient())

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

    override fun observe(relativePath: String): Flow<FirebaseNode> =
        callbackFlow {
            val request =
                Request
                    .Builder()
                    .url(url(relativePath))
                    .header("Accept", "text/event-stream")
                    .get()
                    .build()
            val call = streamClient.newCall(request)
            val source = call.execute()
            try {
                if (!source.isSuccessful) {
                    close(ImError.Protocol("HTTP_${source.code}", relativePath))
                    return@callbackFlow
                }
                val body =
                    source.body ?: run {
                        close(ImError.Protocol("EMPTY_STREAM", relativePath))
                        return@callbackFlow
                    }
                body.source().use { sourceReader ->
                    var eventName: String? = null
                    while (!sourceReader.exhausted()) {
                        val line = sourceReader.readUtf8Line() ?: break
                        when {
                            line.startsWith("event:") -> {
                                eventName = line.removePrefix("event:").trim()
                            }

                            line.startsWith("data:") -> {
                                val payload = line.removePrefix("data:").trim()
                                if (eventName == "put" || eventName == "patch") {
                                    parseNode(relativePath, payload)?.let { trySend(it) }
                                }
                                eventName = null
                            }
                        }
                    }
                }
                close()
            } catch (e: IOException) {
                close(ImError.Network(e))
            } finally {
                call.cancel()
            }
            awaitClose { call.cancel() }
        }

    override suspend fun close() {
        // Stateless REST: nothing to tear down. Kept for SPI completeness.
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
        return try {
            client.newCall(authorized).execute().use { response ->
                when {
                    response.code == 429 -> {
                        val seconds = response.header("Retry-After")?.toLongOrNull() ?: 1L
                        AppResult.Failure(ImError.RateLimited(seconds * 1000L))
                    }

                    response.code == 401 || response.code == 403 -> {
                        AppResult.Failure(ImError.NotAuthenticated())
                    }

                    response.code == 404 -> {
                        AppResult.Failure(ImError.NotFound(request.url.encodedPath))
                    }

                    response.code >= 500 -> {
                        AppResult.Failure(ImError.Unknown(IOException("HTTP ${response.code}")))
                    }

                    !response.isSuccessful -> {
                        AppResult.Failure(ImError.Protocol("HTTP_${response.code}", request.url.encodedPath))
                    }

                    else -> {
                        AppResult.Success(response.body?.string().orEmpty())
                    }
                }
            }
        } catch (e: SocketTimeoutException) {
            AppResult.Failure(ImError.Network(e))
        } catch (e: IOException) {
            AppResult.Failure(ImError.Network(e))
        }
    }

    private fun url(relativePath: String): String = config.databaseUrl + "/" + relativePath.trimStart('/') + ".json"

    private fun parseNode(
        base: String,
        payload: String,
    ): FirebaseNode? {
        val obj = runCatching { json.parseToJsonElement(payload).jsonObject }.getOrNull() ?: return null
        val path = (obj["path"] as? kotlinx.serialization.json.JsonPrimitive)?.contentOrNull.orEmpty()
        val data = obj["data"]
        val dataJson =
            when (data) {
                null, kotlinx.serialization.json.JsonNull -> null
                is JsonObject -> data.toString()
                is kotlinx.serialization.json.JsonPrimitive -> data.contentOrNull
                else -> data.toString()
            }
        val relative = (base.trimEnd('/') + "/" + path.trimStart('/')).trimEnd('/')
        return FirebaseNode.Builder(relative, dataJson).build()
    }

    @Suppress("unused")
    private fun encode(value: String): String = URLEncoder.encode(value, "UTF-8")
}
