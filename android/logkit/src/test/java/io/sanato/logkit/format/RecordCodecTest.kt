package io.sanato.logkit.format

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class RecordCodecTest {
    @Test
    fun `round trips including emoji and multibyte text`() {
        val record = LogRecordData(1L, 2L, 3L, 100, 2, "tag", "main", "hello 😀 world 中文")
        val encoded = RecordCodec.encode(record, maxMessageBytes = 8192)
        val decoded = RecordCodec.decode(encoded, 0)
        assertEquals(record, decoded.record)
        assertEquals(encoded.size, decoded.bytesConsumed)
    }

    @Test
    fun `handles empty tag and message`() {
        val record = LogRecordData(0L, 0L, 0L, 0, 0, "", "t", "")
        val encoded = RecordCodec.encode(record, maxMessageBytes = 100)
        val decoded = RecordCodec.decode(encoded, 0)
        assertEquals(record, decoded.record)
    }

    @Test
    fun `truncates an over-long message at a UTF-8 boundary`() {
        val message = "x".repeat(10) + "😀".repeat(10) // 10 ASCII + 10 emoji (4 bytes each)
        val record = LogRecordData(0L, 0L, 0L, 0, 0, "t", "th", message)
        val encoded = RecordCodec.encode(record, maxMessageBytes = 13) // 落在 emoji 中间
        val decoded = RecordCodec.decode(encoded, 0)
        // 截断后的字节数组本身必须是合法 UTF-8(不能抛 MalformedInputException)。
        val messageBytes = decoded.record.message.toByteArray(Charsets.UTF_8)
        assertEquals(String(messageBytes, Charsets.UTF_8), decoded.record.message)
    }

    @Test
    fun `decodeAll decodes a concatenation of several records in order`() {
        val records =
            (0 until 5).map {
                LogRecordData(
                    it.toLong(),
                    it.toLong(),
                    it.toLong(),
                    it,
                    1,
                    "t$it",
                    "th",
                    "m$it",
                )
            }
        val bytes = records.fold(ByteArray(0)) { acc, r -> acc + RecordCodec.encode(r, 100) }
        val decoded = RecordCodec.decodeAll(bytes, records.size)
        assertEquals(records, decoded)
    }

    /** 负数和 Int.MAX_VALUE 的 recordCount 必须报 LogFormatException,不能是 ArrayList 的两个 unchecked 异常。 */
    @Test
    fun `decodeAll rejects a record count that cannot fit in the plaintext`() {
        val bytes = RecordCodec.encode(LogRecordData(1L, 1L, 1L, 1, 1, "t", "th", "m"), 100)
        listOf(-1, Int.MAX_VALUE).forEach { count ->
            try {
                RecordCodec.decodeAll(bytes, count)
                fail("recordCount=$count should have been rejected")
            } catch (e: LogFormatException) {
                // expected
            }
        }
    }

    /**
     * 记录长度写成 Int.MAX_VALUE 时,旧实现里的 `offset + 4 + recordLen > bytes.size`
     * 会整数溢出、放行这条记录,再死在 String(bytes, ...) 上抛
     * StringIndexOutOfBoundsException。msgLen 取成让"长度相等"校验也凑得上的值
     * (Int.MAX_VALUE = FIXED_LEN 36 + 2147483611),否则旧实现会先报一个
     * LogFormatException,这条测试就测不到溢出。
     */
    @Test
    fun `a record whose length is Int max is rejected as a format error, not an index error`() {
        val crafted = craftedRecord(recordLen = Int.MAX_VALUE, tagLen = 0, threadNameLen = 0, msgLen = 2_147_483_611)
        try {
            RecordCodec.decode(crafted, 0)
            fail("expected LogFormatException")
        } catch (e: LogFormatException) {
            // expected
        }
        // 空输入同样只能报格式错误。
        try {
            RecordCodec.decode(ByteArray(0), 0)
            fail("expected LogFormatException")
        } catch (e: LogFormatException) {
            // expected
        }
    }

    @Test
    fun `a record with a negative message length is rejected as a format error`() {
        // 长度校验若只在 Int 上加和,负数 msgLen 能被 tagLen/threadNameLen 凑成"总长相等"
        // (36 + 255 + 65535 - 100 = 65726),随后 String(bytes, offset, 负数) 抛
        // StringIndexOutOfBoundsException。
        val crafted = craftedRecord(recordLen = 65_726, tagLen = 255, threadNameLen = 65_535, msgLen = -100)
        try {
            RecordCodec.decode(crafted, 0)
            fail("expected LogFormatException")
        } catch (e: LogFormatException) {
            // expected
        }
    }

    /** 攒一条"长度前缀 36 字节固定区"的手工记录,后面的变长区留零。布局见 [RecordCodec] 的 KDoc。 */
    private fun craftedRecord(
        recordLen: Int,
        tagLen: Int,
        threadNameLen: Int,
        msgLen: Int,
    ): ByteArray =
        ByteBuffer
            .allocate(4 + 36 + tagLen + threadNameLen)
            .order(ByteOrder.BIG_ENDIAN)
            .putInt(recordLen)
            .putLong(0L)
            .putLong(0L)
            .putLong(0L)
            .putInt(0)
            .put(0) // level
            .put(tagLen.toByte())
            .putShort(threadNameLen.toShort())
            .putInt(msgLen)
            .array()
}
