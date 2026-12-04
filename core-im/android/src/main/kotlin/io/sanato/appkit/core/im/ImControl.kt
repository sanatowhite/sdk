package io.sanato.appkit.core.im

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

/** The nine control operations in v1 (docs/im-sdk-architecture.md §5.3.1). */
public enum class ImControlOp(
    public val wireValue: String,
) {
    DeviceRegister("device.register"),
    DeviceRegistered("device.registered"),
    SessionRequest("session.request"),
    SessionResponse("session.response"),
    SessionExpired("session.expired"),
    DeviceRotate("device.rotate"),
    DeviceRevoke("device.revoke"),
    SyncPull("sync.pull"),
    SyncPage("sync.page"),
    ;

    public companion object {
        public fun fromWire(value: String): ImControlOp? = entries.firstOrNull { it.wireValue == value }
    }
}

/**
 * A control-channel frame.
 *
 * Control frames are **plaintext signed JSON** and never carry message bodies:
 * they contain public keys, nonces, signatures and sync requests only, so it is
 * harmless that the carrier (Slack channel / RTDB node) can read them
 * (docs/im-sdk-architecture.md §5.3.1).
 *
 * `body` is a flat `String -> String` map. Every value is already a string on
 * the wire (base64 for binary, decimal for numbers) so that a server in any
 * language can parse it without schema negotiation; the exact keys each op uses
 * are listed in the module README and asserted by the contract tests.
 *
 * Control frames are **not** routed through `IME1` and **not** written to the
 * message store (§5.3.1 "控制消息不进 `IME1`、不进 `ImStore` 消息表").
 */
public class ImControlFrame private constructor(
    public val op: ImControlOp,
    public val deviceId: String,
    public val targetDeviceId: String,
    public val nonce: String,
    public val ts: Long,
    public val body: Map<String, String>,
    public val sig: String,
) {
    public class Builder(
        private val op: ImControlOp,
        private val deviceId: String,
        private val nonce: String,
    ) {
        private var targetDeviceId: String = ""
        private var ts: Long = 0L
        private var body: Map<String, String> = emptyMap()
        private var sig: String = ""

        public fun setTargetDeviceId(value: String): Builder = apply { targetDeviceId = value }

        public fun setTs(value: Long): Builder = apply { ts = value }

        public fun setBody(value: Map<String, String>): Builder = apply { body = value }

        public fun addBody(
            key: String,
            value: String?,
        ): Builder = apply { body = body + (key to (value ?: "")) }

        public fun setSignature(value: String): Builder = apply { sig = value }

        public fun build(): ImControlFrame {
            require(deviceId.isNotEmpty()) { "deviceId must not be empty" }
            require(nonce.isNotEmpty()) { "nonce must not be empty" }
            return ImControlFrame(op, deviceId, targetDeviceId, nonce, ts, body, sig)
        }
    }

    override fun toString(): String =
        "ImControlFrame(op=${op.wireValue}, deviceId=$deviceId, target=$targetDeviceId, nonce=$nonce, ts=$ts)"
}

/**
 * Wire codec for [ImControlFrame]. Deliberately separate from [ImEnvelopeCodec]:
 * a control frame that is mistaken for an envelope (or vice versa) must be
 * impossible, and the two have different auth rules (DIK/SIK signatures vs
 * AEAD).
 */
public object ImControlCodec {
    public const val TYPE: String = "im.control.v1"

    private val json = Json { explicitNulls = false }

    public fun encode(frame: ImControlFrame): String =
        buildJsonObject {
            put("type", TYPE)
            put("op", frame.op.wireValue)
            put("deviceId", frame.deviceId)
            put("targetDeviceId", frame.targetDeviceId)
            put("nonce", frame.nonce)
            put("ts", frame.ts)
            put(
                "body",
                buildJsonObject {
                    frame.body.forEach { (key, value) -> put(key, value) }
                },
            )
            put("sig", frame.sig)
        }.toString()

    /** @return `null` for anything that is not an `im.control.v1` frame. */
    public fun decode(text: String): ImControlFrame? {
        val obj = runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return null
        if (obj.str("type") != TYPE) return null
        val op = obj.str("op")?.let(ImControlOp::fromWire) ?: return null
        val deviceId = obj.str("deviceId").orEmpty()
        val nonce = obj.str("nonce").orEmpty()
        if (deviceId.isEmpty() || nonce.isEmpty()) return null
        val bodyObject = obj["body"] as? JsonObject
        val body =
            bodyObject
                ?.entries
                ?.associate { (key, value) ->
                    key to ((value as? JsonPrimitive)?.contentOrNull ?: "")
                }.orEmpty()
        return ImControlFrame
            .Builder(op = op, deviceId = deviceId, nonce = nonce)
            .setTargetDeviceId(obj.str("targetDeviceId").orEmpty())
            .setTs(obj["ts"]?.let { (it as? JsonPrimitive)?.longOrNull } ?: 0L)
            .setBody(body)
            .setSignature(obj.str("sig").orEmpty())
            .build()
    }

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() }
}

/**
 * A carrier-side control channel. Both v1 transports implement it (Slack: the
 * dedicated control channel; Firebase: `/handshake_req` + `/handshake_res`).
 *
 * The implementation owns request/response correlation by `(deviceId, nonce)`
 * and must drop a response whose signature does not cover the request
 * (docs/im-sdk-architecture.md §5.3.1, review S2).
 */
public interface ImControlChannel {
    /** @return the matching response frame, or a failure on timeout/transport error. */
    public suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long = DEFAULT_TIMEOUT_MILLIS,
    ): io.sanato.appkit.core.common.AppResult<ImControlFrame>

    /**
     * Request/response with a caller-supplied authenticity predicate (typically
     * SIK signature verification). Channels that poll shared streams (Slack)
     * must ignore any matching-nonce frame that [accept] rejects so a spoofed
     * frame cannot abort the wait for the real server answer (review S2).
     */
    public suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long = DEFAULT_TIMEOUT_MILLIS,
        accept: (ImControlFrame) -> Boolean,
    ): io.sanato.appkit.core.common.AppResult<ImControlFrame> = request(frame, timeoutMillis)

    public companion object {
        public const val DEFAULT_TIMEOUT_MILLIS: Long = 15_000L
    }
}
