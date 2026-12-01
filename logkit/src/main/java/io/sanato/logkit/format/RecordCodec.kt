package io.sanato.logkit.format

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets

/** 帧明文里的一条记录,纯数据,不含任何 android.* 类型。 */
internal data class LogRecordData(
    val seq: Long,
    val wallMillis: Long,
    val elapsedNanos: Long,
    val threadId: Int,
    val level: Int,
    val tag: String,
    val threadName: String,
    val message: String,
)

internal data class DecodedRecord(
    val record: LogRecordData,
    val bytesConsumed: Int,
)

/**
 * 单条记录的编解码。`recordLen` 前缀让"长度前缀的记录序列"天然支持部分帧恢复——
 * 一份被截断的帧明文仍能按记录边界正确解出前面完整的记录。
 *
 * 布局:recordLen(4) | seq(8) | wallMillis(8) | elapsedNanos(8) | threadId(4) |
 *      level(1) | tagLen(1) | threadNameLen(2) | msgLen(4) | tag‖threadName‖message
 */
internal object RecordCodec {
    private const val FIXED_LEN = 36 // 8+8+8+4+1+1+2+4
    const val MAX_TAG_BYTES = 255
    const val MAX_THREAD_NAME_BYTES = 65535

    /**
     * 一条记录编码后的最小字节数:`recordLen` 前缀(4)+ [FIXED_LEN],变长字段全为空时
     * 就是这么多。读方拿它把帧头里的 `recordCount` 反推上界——见
     * [FrameCodec.decodeHeader] 的同名检查。
     */
    const val MIN_ENCODED_BYTES = 4 + FIXED_LEN

    fun encode(
        record: LogRecordData,
        maxMessageBytes: Int,
    ): ByteArray {
        val tagBytes = truncateUtf8(record.tag, MAX_TAG_BYTES)
        val threadNameBytes = truncateUtf8(record.threadName, MAX_THREAD_NAME_BYTES)
        val messageBytes = truncateUtf8(record.message, maxMessageBytes)

        val totalLen = FIXED_LEN + tagBytes.size + threadNameBytes.size + messageBytes.size
        val buffer = ByteBuffer.allocate(totalLen + 4).order(ByteOrder.BIG_ENDIAN)
        buffer.putInt(totalLen)
        buffer.putLong(record.seq)
        buffer.putLong(record.wallMillis)
        buffer.putLong(record.elapsedNanos)
        buffer.putInt(record.threadId)
        buffer.put(record.level.toByte())
        buffer.put(tagBytes.size.toByte())
        buffer.putShort(threadNameBytes.size.toShort())
        buffer.putInt(messageBytes.size)
        buffer.put(tagBytes)
        buffer.put(threadNameBytes)
        buffer.put(messageBytes)
        return buffer.array()
    }

    /** [offset] 处必须是一条完整记录的起点;调用方负责按 `bytesConsumed` 前进。 */
    fun decode(
        bytes: ByteArray,
        offset: Int,
    ): DecodedRecord {
        if (bytes.size - offset < 4) throw LogFormatException("truncated record length field")
        val buffer = ByteBuffer.wrap(bytes, offset, bytes.size - offset).order(ByteOrder.BIG_ENDIAN)
        val recordLen = buffer.int
        // 写成减法而不是 `offset + 4 + recordLen > bytes.size`:后者在 recordLen 接近
        // Int.MAX_VALUE 时整数溢出,比较结果反过来成立,构造过的记录于是穿过这里,
        // 死在后面 String(bytes, ...) 上抛 StringIndexOutOfBoundsException——不是
        // LogFormatException,解密工具只 catch 后者的那两个 catch 都拦不住。
        if (recordLen < FIXED_LEN || recordLen > bytes.size - offset - 4) {
            throw LogFormatException("record length out of range: $recordLen")
        }
        val seq = buffer.long
        val wallMillis = buffer.long
        val elapsedNanos = buffer.long
        val threadId = buffer.int
        val level = buffer.get().toInt() and 0xFF
        val tagLen = buffer.get().toInt() and 0xFF
        val threadNameLen = buffer.short.toInt() and 0xFFFF
        val msgLen = buffer.int
        // msgLen 是带符号 int:负数(比如 -1)在下面的加和校验里能被凑成"长度相等",
        // 然后在 String(bytes, offset, -1) 上抛 StringIndexOutOfBoundsException。
        if (msgLen < 0) throw LogFormatException("negative message length: $msgLen")
        // 用 Long 比较:tagLen+threadNameLen+msgLen 本身可以在 Int 上溢出(三者都来自
        // 攻击者可构造的数据),那样长度校验会恒假、后面的定长读取就踩着越界走了。
        val expectedVariable = tagLen.toLong() + threadNameLen.toLong() + msgLen.toLong()
        if (FIXED_LEN.toLong() + expectedVariable != recordLen.toLong()) {
            throw LogFormatException("record length mismatch")
        }

        var varOffset = offset + 4 + FIXED_LEN
        val tag = String(bytes, varOffset, tagLen, StandardCharsets.UTF_8)
        varOffset += tagLen
        val threadName = String(bytes, varOffset, threadNameLen, StandardCharsets.UTF_8)
        varOffset += threadNameLen
        val message = String(bytes, varOffset, msgLen, StandardCharsets.UTF_8)

        val record = LogRecordData(seq, wallMillis, elapsedNanos, threadId, level, tag, threadName, message)
        return DecodedRecord(record, bytesConsumed = 4 + recordLen)
    }

    /**
     * 解出一段明文里从 0 开始、恰好 [recordCount] 条的记录。
     *
     * [recordCount] 来自帧头,而公钥随 APK 分发、任何人都能造出认证通过的文件,所以
     * 这里不能直接拿它去分配:[FrameCodec.decodeHeader] 已经按明文长度卡过一遍,这
     * 一层是给其它调用方兜底——`ArrayList(-1)` 抛 IllegalArgumentException、
     * `ArrayList(2_000_000_000)` 抛 OutOfMemoryError,两个都不是 [LogFormatException],
     * 解密工具只 catch 后者的那两个 catch 都拦不住。
     */
    fun decodeAll(
        bytes: ByteArray,
        recordCount: Int,
    ): List<LogRecordData> {
        if (recordCount < 0 || recordCount > bytes.size / MIN_ENCODED_BYTES) {
            throw LogFormatException("record count out of range for ${bytes.size} plaintext bytes: $recordCount")
        }
        val out = ArrayList<LogRecordData>(recordCount)
        var offset = 0
        repeat(recordCount) {
            val decoded = decode(bytes, offset)
            out.add(decoded.record)
            offset += decoded.bytesConsumed
        }
        return out
    }

    private fun truncateUtf8(
        value: String,
        maxBytes: Int,
    ): ByteArray {
        var bytes = value.toByteArray(StandardCharsets.UTF_8)
        if (bytes.size <= maxBytes) return bytes
        // 按 UTF-8 边界截断,不能在多字节字符中间切断——从上限位置往前找到一个
        // 合法的字符边界(高位不是 0x80..0xBF 的续接字节)。
        var cut = maxBytes
        while (cut > 0 && (bytes[cut].toInt() and 0xC0) == 0x80) cut--
        bytes = bytes.copyOfRange(0, cut)
        return bytes
    }
}
