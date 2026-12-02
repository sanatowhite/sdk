package io.sanato.logkit

import io.sanato.logkit.format.Envelope
import io.sanato.logkit.format.FrameCodec
import io.sanato.logkit.format.LogRecordData
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.KeyPair

/**
 * [LogReader] end-to-end: archives are produced by the real write path
 * ([LogWriter] + [RealCrypto], real ECDH/HKDF/AES-GCM), then read back through
 * the public read API. No Robolectric — the reader is pure JVM + `java.security`.
 */
class LogReaderTest {
    @get:Rule val tempFolder = TemporaryFolder()

    private class NoopCoordinator : FlushCoordinator {
        override fun pendingFlushTarget(): Long = -1L

        override fun onSynced(throughSeq: Long) = Unit

        override fun onDrained(count: Int) = Unit
    }

    private fun keyPair() = Envelope.generateRecipientKeyPair()

    /** Every field differs between records so a full round trip is actually asserted, not just the count. */
    private fun record(i: Int) =
        LogRecordData(
            seq = i.toLong(),
            wallMillis = 1_700_000_000_000L + i,
            elapsedNanos = i * 1_000_000L,
            threadId = 100 + (i % 3),
            level = i % 5,
            tag = "tag${i % 4}",
            threadName = "worker-${i % 2}",
            message = "record $i — 消息 $i",
        )

    /**
     * Writes [count] records through the real writer. A small `maxFileBytes`
     * rotates the archive into several files, which is what a "view logs"
     * screen actually reads in the field.
     */
    private fun writeArchive(
        dir: File,
        kp: KeyPair,
        count: Int,
        maxFileBytes: Long = 900,
    ): List<LogRecordData> {
        val queue = ManualPollQueue()
        val config =
            LogKitConfig
                .Builder()
                .setRecipientPublicKey(KEY_ID, kp.public.encoded)
                .setMaxFileBytes(maxFileBytes)
                .setTotalBudgetBytes(maxFileBytes * 24)
                .setMaxFileCount(24)
                .setMaxFrameBytes(400)
                .setMaxMessageBytes(200)
                .setFrameLingerMillis(0)
                .build()
        val writer =
            LogWriter(
                queue,
                config,
                FileLogDirectory(dir),
                RealCrypto(kp.public.encoded, KEY_ID),
                FakeClock(),
                Diagnostics(),
                NoopCoordinator(),
                { "test" },
            )
        val written = (0 until count).map(::record)
        written.forEach {
            queue.offer(QueueItem.Entry(it))
            writer.loopOnceForTest()
        }
        writer.drainAndFlushInline()
        return written
    }

    private fun filesOf(dir: File): List<File> = dir.listFiles { f -> f.extension == "logkit" }!!.sortedBy { it.name }

    private fun headerLengthOf(bytes: ByteArray): Int =
        ((bytes[8].toInt() and 0xFF) shl 24) or
            ((bytes[9].toInt() and 0xFF) shl 16) or
            ((bytes[10].toInt() and 0xFF) shl 8) or
            (bytes[11].toInt() and 0xFF)

    /** Frame start offsets, in file order — used to address one specific frame for corruption. */
    private fun frameOffsets(bytes: ByteArray): List<Int> {
        val offsets = mutableListOf<Int>()
        var offset = headerLengthOf(bytes)
        while (offset + FrameCodec.HEADER_LEN <= bytes.size) {
            offsets.add(offset)
            offset += FrameCodec.HEADER_LEN + FrameCodec.decodeHeader(bytes, offset).payloadLen
        }
        return offsets
    }

    @Test
    fun `round trips every field of every record across rotated files, in seq order`() {
        val kp = keyPair()
        val dir = tempFolder.newFolder("logs")
        val written = writeArchive(dir, kp, count = 60)

        val archive = LogReader(kp.private).read(dir)

        assertEquals("rotation should have produced more than one file", true, filesOf(dir).size > 1)
        assertEquals(written.size, archive.recordCount)
        assertEquals(written.map { it.seq }, archive.records.map { it.seq }) // seq order, not time order
        assertEquals(written.map { it.seq }.sorted(), archive.records.map { it.seq })

        val bySeq = written.associateBy { it.seq }
        archive.records.forEach { actual ->
            val expected = bySeq.getValue(actual.seq)
            assertEquals(expected.wallMillis, actual.wallMillis)
            assertEquals(expected.elapsedNanos, actual.elapsedNanos)
            assertEquals(expected.threadId, actual.threadId)
            assertEquals(LogLevel.fromWireValue(expected.level), actual.level)
            assertEquals(expected.tag, actual.tag)
            assertEquals(expected.threadName, actual.threadName)
            assertEquals(expected.message, actual.message)
        }
        // Every record knows which rotated file it came from, and it is a file we actually read.
        val fileNames = archive.files.map { it.name }
        archive.records.forEach { assertTrue(it.sourceFile in fileNames) }

        // Clean archives report clean diagnostics, per file and in aggregate.
        assertTrue(archive.files.all { it.status == LogFileStatus.OK })
        assertTrue(archive.files.all { it.recordCount > 0 })
        assertEquals(0, archive.authenticationFailures)
        assertEquals(0, archive.resyncs)
        assertEquals(0L, archive.truncatedTailBytes)
        assertEquals(0, archive.keyMismatches)
        assertEquals(0, archive.unreadableFiles)
        assertEquals(filesOf(dir).sumOf { it.length() }, archive.totalBytes)
        assertEquals(
            filesOf(dir).mapNotNull { LogFileNaming.parse(it.name)?.fileSeq },
            archive.files.map { it.fileSeq }, // smallest fileSeq first: never mtime
        )
    }

    @Test
    fun `a wrong key reports a key mismatch instead of an empty archive`() {
        val kp = keyPair()
        val other = keyPair()
        val dir = tempFolder.newFolder("logs")
        writeArchive(dir, kp, count = 20)

        val archive = LogReader(other.private).read(dir)

        assertEquals(0, archive.recordCount)
        assertEquals(filesOf(dir).size, archive.keyMismatches)
        assertTrue(archive.files.all { it.status == LogFileStatus.KEY_MISMATCH })
        assertEquals(0, archive.unreadableFiles) // a wrong key is not corruption
        assertNotEquals(0L, archive.totalBytes) // the bytes were there; they just did not open
    }

    @Test
    fun `one corrupted frame in the middle drops only that frame`() {
        val kp = keyPair()
        val dir = tempFolder.newFolder("logs")
        val written = writeArchive(dir, kp, count = 40, maxFileBytes = 4000)
        val clean = LogReader(kp.private).read(dir)
        assertEquals(written.size, clean.recordCount)

        val file = filesOf(dir).first() // the first rotated file has several frames
        val bytes = file.readBytes()
        val offsets = frameOffsets(bytes)
        assertTrue("need at least 3 frames to corrupt one in the middle", offsets.size >= 3)
        val frameOffset = offsets[1]
        val frameHeader = FrameCodec.decodeHeader(bytes, frameOffset)

        // Flip one byte inside the payload: the GCM tag no longer verifies.
        val corrupted = bytes.copyOf()
        corrupted[frameOffset + FrameCodec.HEADER_LEN + 2] =
            (corrupted[frameOffset + FrameCodec.HEADER_LEN + 2] + 1).toByte()
        file.writeBytes(corrupted)

        val archive = LogReader(kp.private).read(dir)

        assertEquals(1, archive.authenticationFailures)
        assertEquals(
            frameHeader.recordCount,
            clean.recordCount - archive.recordCount,
        )
        // The dropped records are exactly that frame's seq range; its neighbours survive.
        val missing = clean.records.map { it.seq }.toSet() - archive.records.map { it.seq }.toSet()
        assertEquals((0 until frameHeader.recordCount).map { frameHeader.firstRecordSeq + it }.toSet(), missing)
        assertEquals(0, archive.resyncs) // a bad payload is not a bad frame header
    }

    @Test
    fun `a truncated tail is reported by size and the complete frames still decode`() {
        val kp = keyPair()
        val dir = tempFolder.newFolder("logs")
        val written = writeArchive(dir, kp, count = 40, maxFileBytes = 4000)
        val clean = LogReader(kp.private).read(dir)
        assertEquals(written.size, clean.recordCount)

        val file = filesOf(dir).last()
        val bytes = file.readBytes()
        val lastFrameOffset = frameOffsets(bytes).last()
        val lastFrame = FrameCodec.decodeHeader(bytes, lastFrameOffset)
        val truncated = bytes.copyOfRange(0, bytes.size - 7) // cut inside the final payload
        file.writeBytes(truncated)

        val archive = LogReader(kp.private).read(dir)

        assertEquals((truncated.size - lastFrameOffset).toLong(), archive.truncatedTailBytes)
        assertTrue(archive.truncatedTailBytes > 0)
        assertEquals(clean.recordCount - lastFrame.recordCount, archive.recordCount)
        val dropped = (0 until lastFrame.recordCount).map { lastFrame.firstRecordSeq + it }.toSet()
        assertEquals(clean.records.map { it.seq }.toSet() - dropped, archive.records.map { it.seq }.toSet())
    }

    @Test
    fun `read on an empty or missing directory returns zero records rather than failing`() {
        val kp = keyPair()
        val emptyDir = tempFolder.newFolder("empty")
        val missingDir = File(tempFolder.root, "does-not-exist")

        listOf(emptyDir, missingDir).forEach { dir ->
            val archive = LogReader(kp.private).read(dir)
            assertEquals(0, archive.recordCount)
            assertTrue(archive.records.isEmpty())
            assertTrue(archive.files.isEmpty())
            assertEquals(0L, archive.totalBytes)
            assertEquals(0, archive.keyMismatches)
            assertEquals(0, archive.unreadableFiles)
        }
    }

    @Test
    fun `a file that is not a logkit archive is reported as unreadable, not thrown`() {
        val kp = keyPair()
        val dir = tempFolder.newFolder("logs")
        writeArchive(dir, kp, count = 5)
        File(dir, "logkit-000000000099-1700000000000-main.logkit").writeText("not an archive")

        val archive = LogReader(kp.private).read(dir)

        assertEquals(1, archive.unreadableFiles)
        assertEquals(LogFileStatus.HEADER_UNUSABLE, archive.files.last { it.name.contains("000000000099") }.status)
        assertEquals(5, archive.recordCount) // the good file is still served
    }

    private companion object {
        const val KEY_ID = 7
    }
}
