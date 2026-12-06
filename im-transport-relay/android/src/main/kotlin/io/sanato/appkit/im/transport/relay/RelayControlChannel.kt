package io.sanato.appkit.im.transport.relay

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.ImControlChannel
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImError
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.util.concurrent.TimeUnit

/**
 * Handshake over the direct transport.
 *
 * A carrier control channel is a **stream of frames** you post and then watch for an answer. A hub you
 * can reach directly is a request/response: `POST /im/v1/sessions` answers immediately. This adapter
 * keeps that difference out of `ImHandshake`, which only knows `ImControlChannel` — so the handshake,
 * its transcripts and its signature checks are literally the same code on both pipes.
 *
 * The request is self-authenticating (the `DIK` signature covers the transcript), so no device
 * request signature is added on top: one proof of identity is enough, and adding a second one would
 * mean two things to keep in sync.
 */
public class RelayControlChannel(
    private val config: RelayConfig,
    private val http: OkHttpClient = defaultClient(),
) : ImControlChannel {
    private val json = Json { ignoreUnknownKeys = true }

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
    ): AppResult<ImControlFrame> = request(frame, timeoutMillis) { true }

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
        accept: (ImControlFrame) -> Boolean,
    ): AppResult<ImControlFrame> =
        withContext(Dispatchers.IO) {
            val payload =
                buildJsonObject {
                    put("deviceId", frame.deviceId)
                    put("serverKeyId", frame.body["serverKeyId"].orEmpty())
                    put("keyAgreement", frame.body["keyAgreement"].orEmpty())
                    put("clientEphPub", frame.body["clientEphPub"].orEmpty())
                    put("clientNonce", frame.nonce)
                    put("clientTimestamp", frame.ts)
                    put("dikSignature", frame.sig)
                    put("platform", "android")
                }.toString().toByteArray(Charsets.UTF_8)

            val request =
                Request
                    .Builder()
                    .url(config.baseURL.trimEnd('/') + "/im/v1/sessions")
                    .post(payload.toRequestBody(JSON))
                    .header("Content-Type", "application/json")
                    .build()
            try {
                http.newCall(request).execute().use { response ->
                    val text = response.body?.string().orEmpty()
                    if (!response.isSuccessful) {
                        val code =
                            runCatching {
                                json.parseToJsonElement(text).jsonObject["code"]?.jsonPrimitive?.contentOrNull
                            }.getOrNull()
                        return@withContext AppResult.Failure(
                            if (response.code == 401 || response.code == 403) {
                                ImError.NotAuthenticated()
                            } else {
                                ImError.Protocol(code ?: "HTTP_${response.code}", text.take(160))
                            },
                        )
                    }
                    val obj = json.parseToJsonElement(text).jsonObject
                    val answer = toFrame(frame, obj)
                    if (!accept(answer)) {
                        return@withContext AppResult.Failure(
                            ImError.Protocol("UNACCEPTABLE_SESSION", "hub response failed the caller's checks"),
                        )
                    }
                    AppResult.Success(answer)
                }
            } catch (e: Exception) {
                AppResult.Failure(ImError.Network(e))
            }
        }

    /** Maps the hub's `SessionResponse` into the control-frame shape the handshake expects. */
    private fun toFrame(request: ImControlFrame, obj: JsonObject): ImControlFrame {
        fun str(key: String): String = obj[key]?.jsonPrimitive?.contentOrNull.orEmpty()
        fun num(key: String): Long = obj[key]?.jsonPrimitive?.longOrNull ?: 0L
        return ImControlFrame
            .Builder(ImControlOp.SessionResponse, request.deviceId, request.nonce)
            .setTs(num("serverTimestamp"))
            .setBody(
                mapOf(
                    "hostId" to str("hostId"),
                    "sessionId" to str("sessionId"),
                    "dskId" to num("dskId").toString(),
                    "serverKeyId" to str("serverKeyId"),
                    "keyAgreement" to str("keyAgreement"),
                    "serverEphPub" to str("serverEphPub"),
                    "wrappedMasterSecret" to str("wrappedMasterSecret"),
                    "serverNonce" to str("serverNonce"),
                    "serverTimestamp" to num("serverTimestamp").toString(),
                    "expiresAt" to num("expiresAt").toString(),
                ),
            ).setSignature(str("serverSignature"))
            .build()
    }

    private companion object {
        val JSON = "application/json".toMediaType()

        fun defaultClient(): OkHttpClient =
            OkHttpClient
                .Builder()
                .connectTimeout(15, TimeUnit.SECONDS)
                .readTimeout(30, TimeUnit.SECONDS)
                .build()
    }
}
