package io.sanato.logkit

import io.sanato.logkit.format.Envelope
import io.sanato.logkit.format.FileHeader
import io.sanato.logkit.format.FileHeaderCodec
import io.sanato.logkit.format.FrameCodec
import io.sanato.logkit.format.FrameHeader
import io.sanato.logkit.format.LogRecordData
import io.sanato.logkit.format.RecordCodec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * **Direction B** of the cross-toolchain golden vector: a file written by the *Swift* writer must
 * be readable by the *Kotlin* one.
 *
 * The decoder below is deliberately independent of the writer: it uses only the normative
 * `io.sanato.logkit.format` functions plus `Envelope.unwrap`, exactly like
 * `tools/logkit-decrypt` does, so "the writer agrees with itself" can never be the reason this
 * passes.
 *
 * See [GoldenVectors] for the fixture contract and the regeneration procedure.
 */
class GoldenVectorInteropTest {
    private class DecodedFixture(
        val header: FileHeader,
        val frames: List<FrameHeader>,
        val records: List<LogRecordData>,
    )

    private fun decode(bytes: ByteArray): DecodedFixture {
        val header = FileHeaderCodec.decode(bytes)
        val contentKey =
            Envelope.unwrap(
                GoldenVectors.loadPrivateKey(),
                header.wrappedKey,
                header.keyId,
                header.fileSeq,
            )

        val frames = mutableListOf<FrameHeader>()
        val records = mutableListOf<LogRecordData>()
        var offset = headerLengthOf(bytes)
        while (offset + FrameCodec.HEADER_LEN <= bytes.size) {
            val frame = FrameCodec.decodeHeader(bytes, offset)
            frames.add(frame)
            val plaintext = FrameCodec.open(contentKey, header.nonceSalt, frame, bytes, offset)
            records.addAll(RecordCodec.decodeAll(plaintext, frame.recordCount))
            offset += FrameCodec.HEADER_LEN + frame.payloadLen
        }
        assertEquals("fixture must have no trailing bytes beyond the last frame", bytes.size, offset)
        return DecodedFixture(header, frames, records)
    }

    private fun headerLengthOf(bytes: ByteArray): Int =
        ((bytes[8].toInt() and 0xFF) shl 24) or
            ((bytes[9].toInt() and 0xFF) shl 16) or
            ((bytes[10].toInt() and 0xFF) shl 8) or
            (bytes[11].toInt() and 0xFF)

    @Test
    fun `android decoder reads the ios-written fixture and every field matches`() {
        val file = GoldenVectors.fixture(GoldenVectors.IOS_FIXTURE)
        assertTrue("missing fixture ${file.path} — regenerate it with the Swift test", file.isFile)

        val decoded = decode(file.readBytes())

        // `FileHeaderCodec.decode` already rejected a non-"LKF1" magic; what is left to pin is
        // every other field, plus the bytes that follow the header.
        assertEquals(FileHeaderCodec.FORMAT_VERSION, decoded.header.formatVersion)
        assertEquals(Envelope.KEM_ID_ECIES_P256.toInt(), decoded.header.kemId)
        assertEquals(1, decoded.header.aeadId)
        assertEquals(1, decoded.header.compressionId)
        assertEquals(GoldenVectors.KEY_ID, decoded.header.keyId)
        assertEquals(GoldenVectors.FILE_SEQ, decoded.header.fileSeq)
        assertEquals(GoldenVectors.PROCESS_TAG, decoded.header.processTag)
        assertEquals(GoldenVectors.PID, decoded.header.pid)
        assertEquals(GoldenVectors.CREATED_AT_WALL_MILLIS, decoded.header.createdAtWallMillis)
        assertEquals(GoldenVectors.CREATED_AT_ELAPSED_NANOS, decoded.header.createdAtElapsedNanos)
        assertEquals(Envelope.WRAPPED_KEY_LEN, decoded.header.wrappedKey.size)
        assertEquals(GoldenVectors.metadata("ios"), decoded.header.metadata)

        assertEquals("expected two frames", 2, decoded.frames.size)
        assertEquals(0L, decoded.frames[0].frameIndex)
        assertEquals(0L, decoded.frames[0].firstRecordSeq)
        assertEquals(2, decoded.frames[0].recordCount)
        assertEquals(FrameCodec.FLAG_DEFLATED, decoded.frames[0].frameFlags)
        assertEquals(1L, decoded.frames[1].frameIndex)
        assertEquals(2L, decoded.frames[1].firstRecordSeq)
        assertEquals(1, decoded.frames[1].recordCount)

        assertEquals(GoldenVectors.records(), decoded.records)
    }

    /**
     * The committed Android fixture must still be what today's writer produces. When
     * `LOGKIT_GOLDEN_WRITE=1` is set this rewrites it instead, which is the only supported way to
     * move the golden vector.
     */
    @Test
    fun `committed android fixture matches the current writer byte for byte`() {
        val produced = GoldenVectors.buildAndroidFixtureBytes()
        val file = GoldenVectors.fixture(GoldenVectors.ANDROID_FIXTURE)

        if (GoldenVectors.shouldWrite() || !file.isFile) {
            file.writeBytes(produced)
            return
        }

        val committed = file.readBytes()
        assertArrayEquals(
            "the writer changed but ${GoldenVectors.ANDROID_FIXTURE} was not regenerated — " +
                "run LOGKIT_GOLDEN_WRITE=1 ./gradlew :logkit:test, then the Swift test with the same env var",
            committed,
            produced,
        )
    }

    /** The fixture is self-consistent even if nobody has the private key: the header CRC must hold. */
    @Test
    fun `android fixture header survives a re-decode without the private key`() {
        val file = GoldenVectors.fixture(GoldenVectors.ANDROID_FIXTURE)
        if (!file.isFile) return
        val header = FileHeaderCodec.decode(file.readBytes())
        assertEquals(GoldenVectors.metadata("android"), header.metadata)
    }

    @Test
    fun `frame boundaries match the documented golden content`() {
        val file = GoldenVectors.fixture(GoldenVectors.ANDROID_FIXTURE)
        if (!file.isFile) return
        val decoded = decode(file.readBytes())
        assertEquals(GoldenVectors.records(), decoded.records)
        assertEquals(GoldenVectors.FRAME_BOUNDARIES.size, decoded.frames.size)
        decoded.frames.forEachIndexed { index, frame ->
            val expected = GoldenVectors.FRAME_BOUNDARIES[index]
            assertEquals(expected.first.toLong(), frame.firstRecordSeq)
            assertEquals(expected.count(), frame.recordCount)
            assertEquals(index.toLong(), frame.frameIndex)
        }
    }
}
