package io.sanato.appkit.core.im

import io.sanato.appkit.core.im.crypto.Ime1ContentType
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put

/** One attachment/media descriptor, already uploaded and encrypted as `IMA1`. */
public class ImMediaItem private constructor(
    public val attachmentId: String,
    public val name: String,
    public val mimeType: String,
    public val sizeBytes: Long,
    public val width: Int?,
    public val height: Int?,
    public val durationMillis: Long?,
) {
    public class Builder(
        private val attachmentId: String,
        private val name: String,
        private val mimeType: String,
        private val sizeBytes: Long,
    ) {
        private var width: Int? = null
        private var height: Int? = null
        private var durationMillis: Long? = null

        public fun setWidth(value: Int?): Builder = apply { width = value }

        public fun setHeight(value: Int?): Builder = apply { height = value }

        public fun setDurationMillis(value: Long?): Builder = apply { durationMillis = value }

        public fun build(): ImMediaItem =
            ImMediaItem(attachmentId, name, mimeType, sizeBytes, width, height, durationMillis)
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImMediaItem) return false
        return attachmentId == other.attachmentId &&
            name == other.name &&
            mimeType == other.mimeType &&
            sizeBytes == other.sizeBytes &&
            width == other.width &&
            height == other.height &&
            durationMillis == other.durationMillis
    }

    override fun hashCode(): Int {
        var result = attachmentId.hashCode()
        result = 31 * result + name.hashCode()
        result = 31 * result + mimeType.hashCode()
        result = 31 * result + sizeBytes.hashCode()
        return result
    }
}

/**
 * The decrypted body of a message.
 *
 * [Unsupported] is mandatory, not optional: Slack `message` subtypes, WhatsApp
 * interactive payloads and Feishu cards will never be fully modelled. Unknown
 * content is stored and displayed as "unsupported" — **never dropped**
 * (docs/im-sdk-architecture.md §4.2).
 */
public sealed interface ImContent {
    public class Text(
        public val text: String,
    ) : ImContent {
        override fun equals(other: Any?): Boolean = other is Text && text == other.text

        override fun hashCode(): Int = text.hashCode()
    }

    public class Markdown(
        public val markdown: String,
    ) : ImContent {
        override fun equals(other: Any?): Boolean = other is Markdown && markdown == other.markdown

        override fun hashCode(): Int = markdown.hashCode()
    }

    public class Media(
        public val items: List<ImMediaItem>,
        public val caption: String? = null,
    ) : ImContent {
        override fun equals(other: Any?): Boolean = other is Media && items == other.items && caption == other.caption

        override fun hashCode(): Int = 31 * items.hashCode() + (caption?.hashCode() ?: 0)
    }

    public class File(
        public val name: String,
        public val mimeType: String,
        public val sizeBytes: Long,
        public val attachmentId: String,
    ) : ImContent {
        override fun equals(other: Any?): Boolean =
            other is File &&
                name == other.name &&
                mimeType == other.mimeType &&
                sizeBytes == other.sizeBytes &&
                attachmentId == other.attachmentId

        override fun hashCode(): Int = 31 * attachmentId.hashCode() + name.hashCode()
    }

    public class Location(
        public val latitude: Double,
        public val longitude: Double,
        public val label: String? = null,
    ) : ImContent {
        override fun equals(other: Any?): Boolean =
            other is Location && latitude == other.latitude && longitude == other.longitude && label == other.label

        override fun hashCode(): Int = 31 * latitude.hashCode() + longitude.hashCode()
    }

    public class Card(
        public val json: String,
    ) : ImContent {
        override fun equals(other: Any?): Boolean = other is Card && json == other.json

        override fun hashCode(): Int = json.hashCode()
    }

    public class Receipt(
        public val messageId: String,
        public val upToSeq: Long,
        public val status: ImDeliveryStatus,
    ) : ImContent {
        override fun equals(other: Any?): Boolean =
            other is Receipt && messageId == other.messageId && upToSeq == other.upToSeq && status == other.status

        override fun hashCode(): Int = 31 * messageId.hashCode() + upToSeq.hashCode()
    }

    public class System(
        public val code: String,
        public val text: String? = null,
    ) : ImContent {
        override fun equals(other: Any?): Boolean = other is System && code == other.code && text == other.text

        override fun hashCode(): Int = 31 * code.hashCode() + (text?.hashCode() ?: 0)
    }

    public class Unsupported(
        public val channelType: String,
        public val rawJson: String,
    ) : ImContent {
        override fun equals(other: Any?): Boolean =
            other is Unsupported && channelType == other.channelType && rawJson == other.rawJson

        override fun hashCode(): Int = 31 * channelType.hashCode() + rawJson.hashCode()
    }
}

/** One-line, plain-text fallback for conversation lists and generic notifications. */
public fun ImContent.preview(): String =
    when (this) {
        is ImContent.Text -> text
        is ImContent.Markdown -> markdown
        is ImContent.Media -> caption ?: "[media]"
        is ImContent.File -> "[file] $name"
        is ImContent.Location -> "[location]"
        is ImContent.Card -> "[card]"
        is ImContent.Receipt -> "[receipt]"
        is ImContent.System -> "[system]"
        is ImContent.Unsupported -> "[unsupported]"
    }

/**
 * Maps [ImContent] to and from the bytes sealed inside an `IME1` payload.
 *
 * Text/markdown are raw UTF-8 (no JSON envelope, so a 1-character message costs
 * 1 byte); everything structured is a small JSON object. Decoding never throws:
 * a payload this build cannot parse becomes [ImContent.Unsupported], because
 * losing a message is worse than showing "unsupported" (docs §4.2).
 */
internal object ImContentCodec {
    private val json =
        Json {
            ignoreUnknownKeys = true
            explicitNulls = false
        }

    fun encode(content: ImContent): Pair<Ime1ContentType, ByteArray> =
        when (content) {
            is ImContent.Text -> {
                Ime1ContentType.TEXT to content.text.toByteArray(Charsets.UTF_8)
            }

            is ImContent.Markdown -> {
                Ime1ContentType.MARKDOWN to content.markdown.toByteArray(Charsets.UTF_8)
            }

            is ImContent.Media -> {
                Ime1ContentType.MEDIA_MANIFEST to
                    buildJsonObject {
                        put("caption", content.caption)
                        put(
                            "items",
                            buildJsonArray {
                                content.items.forEach { item ->
                                    add(
                                        buildJsonObject {
                                            put("attachmentId", item.attachmentId)
                                            put("name", item.name)
                                            put("mimeType", item.mimeType)
                                            put("sizeBytes", item.sizeBytes)
                                            put("width", item.width)
                                            put("height", item.height)
                                            put("durationMillis", item.durationMillis)
                                        },
                                    )
                                }
                            },
                        )
                    }.toString().toByteArray(Charsets.UTF_8)
            }

            is ImContent.File -> {
                Ime1ContentType.FILE_MANIFEST to
                    buildJsonObject {
                        put("name", content.name)
                        put("mimeType", content.mimeType)
                        put("sizeBytes", content.sizeBytes)
                        put("attachmentId", content.attachmentId)
                    }.toString().toByteArray(Charsets.UTF_8)
            }

            is ImContent.Location -> {
                Ime1ContentType.SYSTEM to
                    buildJsonObject {
                        put("t", "location")
                        put("latitude", content.latitude)
                        put("longitude", content.longitude)
                        content.label?.let { put("label", it) }
                    }.toString().toByteArray(Charsets.UTF_8)
            }

            is ImContent.Card -> {
                Ime1ContentType.CARD_JSON to content.json.toByteArray(Charsets.UTF_8)
            }

            is ImContent.Receipt -> {
                Ime1ContentType.RECEIPT to
                    buildJsonObject {
                        put("messageId", content.messageId)
                        put("upToSeq", content.upToSeq)
                        put("status", content.status.name)
                    }.toString().toByteArray(Charsets.UTF_8)
            }

            is ImContent.System -> {
                Ime1ContentType.SYSTEM to
                    buildJsonObject {
                        put("t", "system")
                        put("code", content.code)
                        content.text?.let { put("text", it) }
                    }.toString().toByteArray(Charsets.UTF_8)
            }

            is ImContent.Unsupported -> {
                Ime1ContentType.SYSTEM to
                    buildJsonObject {
                        put("t", "unsupported")
                        put("channelType", content.channelType)
                        put("rawJson", content.rawJson)
                    }.toString().toByteArray(Charsets.UTF_8)
            }
        }

    fun decode(
        type: Ime1ContentType,
        bytes: ByteArray,
    ): ImContent {
        val text = runCatching { bytes.toString(Charsets.UTF_8) }.getOrNull() ?: return unsupported(type, bytes)
        if (type == Ime1ContentType.TEXT) return ImContent.Text(text)
        if (type == Ime1ContentType.MARKDOWN) return ImContent.Markdown(text)
        if (type == Ime1ContentType.CARD_JSON) return ImContent.Card(text)
        val obj =
            runCatching { json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return unsupported(type, bytes)
        return runCatching {
            when (type) {
                Ime1ContentType.MEDIA_MANIFEST -> {
                    ImContent.Media(
                        items = obj["items"]?.jsonArray.orEmpty().map { it.jsonObject.toMediaItem() },
                        caption = obj["caption"]?.jsonPrimitive?.contentOrNull,
                    )
                }

                Ime1ContentType.FILE_MANIFEST -> {
                    ImContent.File(
                        name = obj.str("name") ?: "file",
                        mimeType = obj.str("mimeType") ?: "application/octet-stream",
                        sizeBytes = obj["sizeBytes"]?.jsonPrimitive?.longOrNull ?: 0L,
                        attachmentId = obj.str("attachmentId").orEmpty(),
                    )
                }

                Ime1ContentType.RECEIPT -> {
                    ImContent.Receipt(
                        messageId = obj.str("messageId").orEmpty(),
                        upToSeq = obj["upToSeq"]?.jsonPrimitive?.longOrNull ?: 0L,
                        status =
                            obj.str("status")?.let { runCatching { ImDeliveryStatus.valueOf(it) }.getOrNull() }
                                ?: ImDeliveryStatus.Delivered,
                    )
                }

                Ime1ContentType.SYSTEM -> {
                    val tag = obj.str("t")
                    when {
                        tag == "unsupported" || (obj["channelType"] != null && obj["rawJson"] != null) -> {
                            ImContent.Unsupported(
                                channelType = obj.str("channelType") ?: "unknown",
                                rawJson = obj.str("rawJson") ?: text,
                            )
                        }

                        obj["code"] != null -> {
                            ImContent.System(obj.str("code").orEmpty(), obj.str("text"))
                        }

                        tag == "location" || (obj["latitude"] != null && obj["longitude"] != null) -> {
                            val lat = obj["latitude"]?.jsonPrimitive?.doubleOrNull
                            val lng = obj["longitude"]?.jsonPrimitive?.doubleOrNull
                            if (lat != null && lng != null) {
                                ImContent.Location(latitude = lat, longitude = lng, label = obj.str("label"))
                            } else {
                                unsupported(type, bytes)
                            }
                        }

                        else -> {
                            unsupported(type, bytes)
                        }
                    }
                }

                Ime1ContentType.TEXT, Ime1ContentType.MARKDOWN, Ime1ContentType.CARD_JSON -> {
                    unsupported(type, bytes)
                }
            }
        }.getOrElse { unsupported(type, bytes) }
    }

    private fun unsupported(
        type: Ime1ContentType,
        bytes: ByteArray,
    ): ImContent =
        ImContent.Unsupported(
            channelType = type.name.lowercase(),
            rawJson = runCatching { bytes.toString(Charsets.UTF_8) }.getOrDefault(""),
        )

    private fun JsonObject.str(key: String): String? = this[key]?.jsonPrimitive?.contentOrNull

    private fun JsonObject.toMediaItem(): ImMediaItem =
        ImMediaItem
            .Builder(
                attachmentId = str("attachmentId").orEmpty(),
                name = str("name") ?: "file",
                mimeType = str("mimeType") ?: "application/octet-stream",
                sizeBytes = this["sizeBytes"]?.jsonPrimitive?.longOrNull ?: 0L,
            ).setWidth(this["width"]?.jsonPrimitive?.intOrNull)
            .setHeight(this["height"]?.jsonPrimitive?.intOrNull)
            .setDurationMillis(this["durationMillis"]?.jsonPrimitive?.longOrNull)
            .build()

    private fun JsonArray?.orEmpty(): List<kotlinx.serialization.json.JsonElement> = this ?: emptyList()
}
