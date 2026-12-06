package io.sanato.appkit.im.transport.relay

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.ImTransport
import io.sanato.appkit.core.im.ImTransportState
import io.sanato.appkit.core.im.crypto.Ime1Transcript
import io.sanato.appkit.core.im.crypto.ImDeviceKeyStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.BufferedReader
import java.io.InputStreamReader
import java.security.SecureRandom
import java.util.concurrent.TimeUnit

/**
 * Direct transport: the device talks to im-hub over HTTPS (or plain HTTP on a trusted network).
 *
 * This is the same `IME1` bytes the Slack carrier moves — only the pipe changes. What it buys:
 *
 * - **No third party.** Slack can be down, revoke the token or change policy; the hub cannot.
 * - **Lower latency.** `GET /im/v1/sync/stream` pushes s2c envelopes as they are stored, instead of
 *   waiting for the next poll.
 * - **Honest identity.** Every request is signed with the device key over `IM-REQ-V2` (host-bound),
 *   so the connection does not need to be trusted: no long-lived secret crosses the wire at all.
 *
 * Fallback to a carrier stays the host's job (see `RelayAware` in the app layer): this class only
 * knows how to talk to a hub it can reach.
 */
public class RelayTransport(
    private val config: RelayConfig,
    private val keys: ImDeviceKeyStore,
    private val http: OkHttpClient = defaultClient(),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
) : ImTransport {
    private val stateFlow = MutableStateFlow<ImTransportState>(ImTransportState.Idle)
    private val incomingFlow =
        MutableSharedFlow<ImEnvelope>(
            extraBufferCapacity = 128,
            onBufferOverflow = BufferOverflow.DROP_OLDEST,
        )

    private var pollJob: Job? = null
    private var streamCall: Call? = null

    /** Sync watermark for this conversation; the stream resumes from here after a reconnect. */
    @Volatile
    private var afterSyncSeq: Long = 0

    override val state: StateFlow<ImTransportState> = stateFlow.asStateFlow()

    override val incoming: SharedFlow<ImEnvelope> = incomingFlow.asSharedFlow()

    override suspend fun send(envelope: ImEnvelope): AppResult<Unit> {
        if (envelope.direction != EnvelopeDirection.C2S) {
            // Sending an s2c envelope from the device would let it forge server messages.
            return AppResult.Failure(ImError.Protocol("WRONG_DIRECTION", "relay only sends c2s"))
        }
        val body = ImEnvelopeCodec.encode(envelope).toByteArray(Charsets.UTF_8)
        return when (val result = signedCall("POST", "/im/v1/messages", body)) {
            is AppResult.Success -> AppResult.Success(Unit)
            is AppResult.Failure -> AppResult.Failure(result.error)
        }
    }

    override suspend fun ack(
        conversationId: String,
        contiguousSyncSeq: Long,
    ): AppResult<Unit> {
        // The hub uses this to GC acknowledged s2c rows, so a failure here is not worth failing the
        // whole receive loop over: it retries on the next contiguous watermark.
        val body =
            buildJsonObject {
                put("cid", conversationId)
                put("sync_seq", contiguousSyncSeq)
            }.toString().toByteArray(Charsets.UTF_8)
        return when (val result = signedCall("POST", "/im/v1/sync/ack", body)) {
            is AppResult.Success -> AppResult.Success(Unit)
            is AppResult.Failure -> AppResult.Failure(result.error)
        }
    }

    override suspend fun connect() {
        if (pollJob?.isActive == true) return
        stateFlow.value = ImTransportState.Connecting
        // One cheap signed call proves the hub is reachable and the key is accepted before the UI is
        // told "connected".
        when (val probe = signedCall("GET", "/im/v1/sync?cid=${encode(config.conversationId)}&after_sync_seq=$afterSyncSeq&limit=1", null)) {
            is AppResult.Success -> {
                stateFlow.value = ImTransportState.Connected
                pollJob = scope.launch { receiveLoop() }
            }

            is AppResult.Failure -> {
                stateFlow.value = ImTransportState.Failed((probe.error as? ImError) ?: ImError.Network(probe.error))
            }
        }
    }

    override suspend fun close() {
        pollJob?.cancel()
        pollJob = null
        streamCall?.cancel()
        streamCall = null
        stateFlow.value = ImTransportState.Idle
    }

    // ── receive ───────────────────────────────────────────────────────

    private suspend fun receiveLoop() {
        var attempt = 0
        while (scope.isActive) {
            val delivered =
                if (config.preferStream) {
                    try {
                        streamOnce()
                    } catch (e: Exception) {
                        false
                    }
                } else {
                    pollOnce()
                }
            if (delivered) {
                attempt = 0
            } else {
                attempt++
                val wait = (config.pollIntervalMillis shl attempt.coerceAtMost(3)).coerceAtMost(60_000)
                delay(wait)
            }
        }
    }

    /**
     * One SSE connection: blocks while frames arrive.
     *
     * @return true when at least one envelope was delivered (so the caller does not back off).
     */
    private suspend fun streamOnce(): Boolean {
        val path = "/im/v1/sync/stream?cid=${encode(config.conversationId)}&after_sync_seq=$afterSyncSeq"
        val request = try {
            signedRequest("GET", path, null)
        } catch (e: Exception) {
            stateFlow.value = ImTransportState.Failed(ImError.Crypto(e.message ?: "sign failed", e))
            return false
        }
        val call = http.newCall(request)
        streamCall = call
        var delivered = false
        try {
            call.execute().use { response ->
                if (!response.isSuccessful) {
                    stateFlow.value = ImTransportState.Failed(mapStatus(response))
                    return false
                }
                stateFlow.value = ImTransportState.Connected
                val reader = BufferedReader(InputStreamReader(response.body!!.byteStream(), Charsets.UTF_8))
                var event = ""
                while (scope.isActive) {
                    val line = reader.readLine() ?: break
                    when {
                        line.startsWith("event: ") -> event = line.removePrefix("event: ")
                        line.startsWith("data: ") -> {
                            val data = line.removePrefix("data: ")
                            when (event) {
                                "envelope" -> {
                                    ImEnvelopeCodec.decode(data)?.let { envelope ->
                                        if (envelope.direction == EnvelopeDirection.S2C) {
                                            if (envelope.syncSeq > afterSyncSeq) afterSyncSeq = envelope.syncSeq
                                            incomingFlow.emit(envelope)
                                            delivered = true
                                        }
                                    }
                                }

                                "error" -> {
                                    stateFlow.value = ImTransportState.Failed(ImError.Protocol("STREAM_ERROR", data))
                                    return delivered
                                }

                                "watermark" -> {
                                    runCatching {
                                        Json.parseToJsonElement(data).jsonObject["sync_seq"]?.jsonPrimitive?.longOrNull
                                    }.getOrNull()?.let { if (it > afterSyncSeq) afterSyncSeq = it }
                                }
                            }
                        }
                    }
                }
            }
        } catch (e: Exception) {
            // A cancelled stream is the normal close path, not a failure worth surfacing.
            if (!scope.isActive) return delivered
            stateFlow.value = ImTransportState.Reconnecting(1, config.pollIntervalMillis, ImError.Network(e))
        } finally {
            streamCall = null
        }
        return delivered
    }

    private suspend fun pollOnce(): Boolean {
        val path = "/im/v1/sync?cid=${encode(config.conversationId)}&after_sync_seq=$afterSyncSeq&limit=50"
        return when (val result = signedCall("GET", path, null)) {
            is AppResult.Success -> {
                stateFlow.value = ImTransportState.Connected
                var delivered = false
                val obj = runCatching { Json.parseToJsonElement(result.data).jsonObject }.getOrNull() ?: return false
                val items = obj["items"] as? kotlinx.serialization.json.JsonArray ?: return false
                items.forEach { element ->
                    val text = element.toString()
                    ImEnvelopeCodec.decode(text)?.let { envelope ->
                        if (envelope.direction == EnvelopeDirection.S2C) {
                            if (envelope.syncSeq > afterSyncSeq) afterSyncSeq = envelope.syncSeq
                            incomingFlow.tryEmit(envelope)
                            delivered = true
                        }
                    }
                }
                obj["next_after_sync_seq"]?.jsonPrimitive?.longOrNull?.let { if (it > afterSyncSeq) afterSyncSeq = it }
                if (!delivered) delay(config.pollIntervalMillis)
                delivered
            }

            is AppResult.Failure -> {
                stateFlow.value = ImTransportState.Failed((result.error as? ImError) ?: ImError.Network(result.error))
                false
            }
        }
    }

    // ── signed HTTP ───────────────────────────────────────────────────

    private fun signedCall(method: String, path: String, body: ByteArray?): AppResult<String> =
        try {
            val request = signedRequest(method, path, body)
            http.newCall(request).execute().use { response ->
                val text = response.body?.string().orEmpty()
                if (response.isSuccessful) {
                    AppResult.Success(text)
                } else {
                    AppResult.Failure(mapStatus(response, text))
                }
            }
        } catch (e: Exception) {
            AppResult.Failure(ImError.Network(e))
        }

    /**
     * Builds one `IM-REQ-V2` signed request.
     *
     * The signature covers method, path+query, `sha256(body)`, timestamp, seq and nonce, all bound to
     * `hostId` — so a request captured on one Power host cannot be replayed against another, and no
     * bearer token has to exist.
     */
    private fun signedRequest(method: String, path: String, body: ByteArray?): Request {
        val ts = System.currentTimeMillis()
        val nonce = ByteArray(16).also { SecureRandom().nextBytes(it) }.let(::base64)
        val seq = nextSeq()
        val transcript =
            Ime1Transcript.request(
                hostId = config.hostId,
                deviceId = config.deviceId,
                method = method,
                path = path,
                body = body ?: ByteArray(0),
                timestamp = ts,
                seq = seq,
                nonce = nonce,
            )
        val signature = keys.sign(transcript)

        val builder = Request.Builder().url(config.baseURL.trimEnd('/') + path)
        builder.header("X-Im-Device", config.deviceId)
        builder.header("X-Im-Ts", ts.toString())
        builder.header("X-Im-Seq", seq.toString())
        builder.header("X-Im-Nonce", nonce)
        builder.header("X-Im-Sig", base64(signature))
        builder.header("Accept", "text/event-stream, application/json")
        when (method) {
            "POST" -> builder.post((body ?: ByteArray(0)).toRequestBody())
            "GET" -> builder.get()
            else -> builder.method(method, null)
        }
        return builder.build()
    }

    private fun mapStatus(response: Response, body: String = ""): ImError {
        val code =
            runCatching {
                Json.parseToJsonElement(body.ifEmpty { response.body?.string().orEmpty() })
                    .jsonObject["code"]?.jsonPrimitive?.contentOrNull
            }.getOrNull()
        return when (response.code) {
            401 -> if (code == "SESSION_EXPIRED") ImError.SessionExpired(null) else ImError.NotAuthenticated()
            403 -> ImError.DeviceRevoked(config.deviceId)
            429 -> ImError.RateLimited(response.header("Retry-After")?.toLongOrNull()?.times(1000) ?: 1000)
            in 500..599 -> ImError.Network(null)
            else -> ImError.Protocol(code ?: "HTTP_${response.code}", body.take(160))
        }
    }

    private fun encode(value: String): String =
        java.net.URLEncoder.encode(value, "UTF-8")

    private fun base64(bytes: ByteArray): String = RelayBase64.encode(bytes)

    /** Monotonic per device, as the hub's replay window requires. */
    private var seqCounter: Long = 0

    private fun nextSeq(): Long = synchronized(this) { ++seqCounter }

    private companion object {
        fun defaultClient(): OkHttpClient =
            OkHttpClient
                .Builder()
                .connectTimeout(15, TimeUnit.SECONDS)
                // No read timeout: an idle SSE connection is supposed to sit there.
                .readTimeout(0, TimeUnit.MILLISECONDS)
                .build()
    }
}

/**
 * Standard Base64, hand-rolled.
 *
 * `android.util.Base64` returns `null` on a plain JVM test (`isReturnDefaultValues`), which would
 * turn every signed request into a silent `Network` failure, and `java.util.Base64` is API 26 while
 * this module supports 24. `core-im` keeps the same helper for the same reason.
 */
internal object RelayBase64 {
    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    fun encode(bytes: ByteArray): String {
        val out = StringBuilder((bytes.size + 2) / 3 * 4)
        var i = 0
        while (i + 3 <= bytes.size) {
            val n =
                ((bytes[i].toInt() and 0xFF) shl 16) or
                    ((bytes[i + 1].toInt() and 0xFF) shl 8) or
                    (bytes[i + 2].toInt() and 0xFF)
            out.append(ALPHABET[n ushr 18 and 0x3F])
            out.append(ALPHABET[n ushr 12 and 0x3F])
            out.append(ALPHABET[n ushr 6 and 0x3F])
            out.append(ALPHABET[n and 0x3F])
            i += 3
        }
        when (bytes.size - i) {
            1 -> {
                val n = (bytes[i].toInt() and 0xFF) shl 16
                out.append(ALPHABET[n ushr 18 and 0x3F])
                out.append(ALPHABET[n ushr 12 and 0x3F])
                out.append("==")
            }

            2 -> {
                val n = ((bytes[i].toInt() and 0xFF) shl 16) or ((bytes[i + 1].toInt() and 0xFF) shl 8)
                out.append(ALPHABET[n ushr 18 and 0x3F])
                out.append(ALPHABET[n ushr 12 and 0x3F])
                out.append(ALPHABET[n ushr 6 and 0x3F])
                out.append('=')
            }
        }
        return out.toString()
    }
}
