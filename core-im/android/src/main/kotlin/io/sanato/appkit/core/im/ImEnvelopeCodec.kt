package io.sanato.appkit.core.im

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

/**
 * The one JSON codec for the outer envelope (normative schema in
 * `docs/im-server-interaction.md` §3.1).
 *
 * Used by **every** transport (`SlackTransport` puts the result in
 * `chat.postMessage.text`, the Firebase RTDB driver writes it to a path), which
 * is why it lives here rather than in a transport module: two transports with
 * two slightly different serialisers would be a silent interop bug.
 *
 * [decode] returns `null` instead of throwing for "not one of ours" — a Slack
 * channel legitimately contains human messages, join notices and so on.
 */
public object ImEnvelopeCodec {
    private val json = Json { explicitNulls = false }

    /** Compact JSON, no whitespace — Slack's 3,500-char budget is tight. */
    public fun encode(envelope: ImEnvelope): String =
        buildJsonObject {
            put("v", envelope.version)
            put("dir", envelope.direction.wireValue)
            put("id", envelope.id)
            put("cid", envelope.conversationId)
            put("cmid", envelope.clientMessageId)
            put(
                "from",
                buildJsonObject {
                    put("uid", envelope.fromUserId)
                    put("did", envelope.fromDeviceId)
                },
            )
            put("to_did", envelope.toDeviceId)
            put("origin", if (envelope.origin == ImOrigin.Server) 1 else 0)
            put("seq", envelope.seq)
            put("sync_seq", envelope.syncSeq)
            put("client_sent_at", envelope.clientSentAtMillis)
            put("server_ts", envelope.serverTs)
            put("kind", envelope.contentType)
            put("reply_to", envelope.replyTo)
            put("thread_id", envelope.threadId)
            put("edit_target_id", envelope.editTargetId)
            put("edit_version", envelope.editVersion)
            put("attachment_manifest_hash", envelope.attachmentManifestHash)
            put("sealed", ImBase64.encode(envelope.sealed))
        }.toString()

    public fun decode(text: String): ImEnvelope? {
        val obj = runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return null
        val version = obj["v"]?.jsonPrimitive?.intOrNull ?: return null
        val direction = EnvelopeDirection.fromWire(obj["dir"]?.jsonPrimitive?.contentOrNull) ?: return null
        val conversationId = obj.str("cid")?.takeIf { it.isNotEmpty() } ?: return null
        val clientMessageId = obj.str("cmid")?.takeIf { it.isNotEmpty() } ?: return null
        val sealed = obj.str("sealed")?.let { ImBase64.decode(it) } ?: return null
        if (sealed.isEmpty()) return null
        val from = obj["from"] as? JsonObject
        val origin = if ((obj["origin"]?.jsonPrimitive?.longOrNull ?: 0L) == 1L) ImOrigin.Server else ImOrigin.Client
        return runCatching {
            ImEnvelope
                .Builder(conversationId = conversationId, clientMessageId = clientMessageId, sealed = sealed)
                .setDirection(direction)
                .setId(obj.str("id"))
                .setFrom(userId = from?.str("uid").orEmpty(), deviceId = from?.str("did").orEmpty())
                .setToDeviceId(obj.str("to_did").orEmpty())
                .setOrigin(origin)
                .setSeq(obj["seq"]?.jsonPrimitive?.longOrNull ?: ImMessage.UNKNOWN_SEQ)
                .setSyncSeq(obj["sync_seq"]?.jsonPrimitive?.longOrNull ?: ImMessage.UNKNOWN_SEQ)
                .setClientSentAtMillis(obj["client_sent_at"]?.jsonPrimitive?.longOrNull ?: 0L)
                .setServerTs(obj["server_ts"]?.jsonPrimitive?.longOrNull ?: 0L)
                .setContentType(obj.str("kind") ?: "text")
                .setReplyTo(obj.str("reply_to"))
                .setThreadId(obj.str("thread_id"))
                .setEditTargetId(obj.str("edit_target_id"))
                .setEditVersion(obj["edit_version"]?.jsonPrimitive?.intOrNull ?: 0)
                .setAttachmentManifestHash(obj.str("attachment_manifest_hash"))
                .build()
        }.getOrNull()
    }

    private fun JsonObject.str(key: String): String? =
        (this[key] as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotEmpty() }
}

/**
 * Strict standard Base64 with padding, hand-rolled.
 *
 * `java.util.Base64` is API 26 and `android.util.Base64` is not available on a
 * plain JVM test, while `kotlin.io.encoding.Base64` is still
 * `@ExperimentalEncodingApi` on this Kotlin version. ~50 table-driven lines is
 * the smallest dependency-free option that behaves identically on Android,
 * plain JVM and (mirrored) Swift.
 */
internal object ImBase64 {
    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    private val reverse =
        IntArray(128) { -1 }.also { table ->
            ALPHABET.forEachIndexed { index, c -> table[c.code] = index }
        }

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

    fun decode(text: String): ByteArray? {
        if (text.isEmpty()) return ByteArray(0)
        if (text.length % 4 != 0) return null
        val out = ByteArray(text.length / 4 * 3)
        var outLength = 0
        var i = 0
        while (i < text.length) {
            val c0 = value(text[i])
            val c1 = value(text[i + 1])
            if (c0 < 0 || c1 < 0) return null
            val pad: Int
            var c2 = 0
            var c3 = 0
            if (text[i + 2] == '=') {
                if (text[i + 3] != '=') return null
                pad = 2
            } else {
                c2 = value(text[i + 2])
                if (c2 < 0) return null
                if (text[i + 3] == '=') {
                    pad = 1
                } else {
                    c3 = value(text[i + 3])
                    if (c3 < 0) return null
                    pad = 0
                }
            }
            val n = (c0 shl 18) or (c1 shl 12) or (c2 shl 6) or c3
            out[outLength++] = (n ushr 16 and 0xFF).toByte()
            if (pad < 2) out[outLength++] = (n ushr 8 and 0xFF).toByte()
            if (pad < 1) out[outLength++] = (n and 0xFF).toByte()
            i += 4
        }
        return out.copyOf(outLength)
    }

    private fun value(c: Char): Int = if (c.code < 128) reverse[c.code] else -1
}
