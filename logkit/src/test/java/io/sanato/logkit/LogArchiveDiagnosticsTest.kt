package io.sanato.logkit

import io.sanato.logkit.format.Envelope
import io.sanato.logkit.format.FrameCodec
import io.sanato.logkit.format.LogRecordData
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.security.KeyPair

/**
 * The diagnostics that distinguish **"the app was killed mid-write"** from
 * **"somebody removed bytes from the middle/end of this file"**, plus the `seq`
 * holes that a removed frame leaves behind.
 *
 * Separate file from [LogReaderTest] on purpose: that one asserts the reader's
 * happy path and the pre-existing diagnostics, this one is about the two tail
 * counters and [LogArchive.seqGaps].
 */
class LogArchiveDiagnosticsTest {
    @get:Rule val tempFolder = TemporaryFolder()

    private class NoopCoordinator : FlushCoordinator {
        override fun pendingFlushTarget(): Long = -1L

        override fun onSynced(throughSeq: Long) = Unit

        override fun onDrained(count: Int) = Unit
    }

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

    /** One file, several frames — the shape every test here needs to poke at. */
    private fun writeSingleFileArchive(
        dir: File,
        kp: KeyPair,
        count: Int,
    ): List<LogRecordData> {
        val queue = ManualPollQueue()
        val config =
            LogKitConfig
                .Builder()
                .setRecipientPublicKey(KEY_ID, kp.public.encoded)
                .setMaxFileBytes(400_000)
                .setTotalBudgetBytes(400_000)
                .setMaxFileCount(4)
                .setMaxFrameBytes(220)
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

    private fun onlyFile(dir: File): File = dir.listFiles { f -> f.extension == "logkit" }!!.single()

    private fun headerLengthOf(bytes: ByteArray): Int =
        ((bytes[8].toInt() and 0xFF) shl 24) or
            ((bytes[9].toInt() and 0xFF) shl 16) or
            ((bytes[10].toInt() and 0xFF) shl 8) or
            (bytes[11].toInt() and 0xFF)

    private fun frameOffsets(bytes: ByteArray): List<Int> {
        val offsets = mutableListOf<Int>()
        var offset = headerLengthOf(bytes)
        while (offset + FrameCodec.HEADER_LEN <= bytes.size) {
            offsets.add(offset)
            offset += FrameCodec.HEADER_LEN + FrameCodec.decodeHeader(bytes, offset).payloadLen
        }
        return offsets
    }

    /**
     * A kill mid-`write()` leaves a **prefix** of the final frame: either fewer
     * than 40 bytes (not even a header) or a complete header whose payload runs
     * past EOF. Both are the benign shape and must land in
     * [LogArchive.incompleteFinalFrameBytes], never in the "damaged" bucket —
     * otherwise every routine "app was killed" case would look like tampering.
     */
    @Test
    fun `a tail cut inside the final payload is incomplete, not damaged`() {
        val kp = Envelope.generateRecipientKeyPair()
        val dir = tempFolder.newFolder("logs")
        writeSingleFileArchive(dir, kp, count = 40)
        val file = onlyFile(dir)
        val bytes = file.readBytes()
        val lastFrameOffset = frameOffsets(bytes).last()

        // Cut inside the last frame's payload — the header is complete, the body is not.
        val truncated = bytes.copyOfRange(0, bytes.size - 7)
        file.writeBytes(truncated)

        val archive = LogReader(kp.private).read(dir)

        assertEquals(
            "the bytes of the final, half-written frame",
            (truncated.size - lastFrameOffset).toLong(),
            archive.incompleteFinalFrameBytes,
        )
        assertEquals("nothing here suggests tampering", 0L, archive.damagedTailBytes)
        assertEquals(
            "the legacy aggregate is still the sum of both",
            archive.incompleteFinalFrameBytes + archive.damagedTailBytes,
            archive.truncatedTailBytes,
        )
        assertEquals(
            archive.incompleteFinalFrameBytes,
            archive.files
                .single()
                .incompleteFinalFrameBytes
                .toLong(),
        )
        assertEquals(0, archive.files.single().damagedTailBytes)
    }

    /**
     * A tail whose first 40 bytes fail their CRC **cannot** be a prefix of a
     * frame: the writer hands one contiguous `sealed` array to `write()`, so a
     * partial flush always leaves a well-formed header at that offset. Bytes
     * that are not a frame prefix at all are the "bytes were removed/replaced"
     * shape, which is why they get their own bucket.
     */
    @Test
    fun `bytes at the tail that fail their frame-header CRC are damaged, not incomplete`() {
        val kp = Envelope.generateRecipientKeyPair()
        val dir = tempFolder.newFolder("logs")
        writeSingleFileArchive(dir, kp, count = 40)
        val file = onlyFile(dir)
        val bytes = file.readBytes()
        val lastFrameOffset = frameOffsets(bytes).last()

        // Flip one byte inside the last frame's header: the CRC no longer matches,
        // so the header is not a prefix of anything the writer produced.
        val corrupted = bytes.copyOf()
        corrupted[lastFrameOffset + 4] = (corrupted[lastFrameOffset + 4] + 1).toByte()
        file.writeBytes(corrupted)

        val archive = LogReader(kp.private).read(dir)

        assertEquals(
            "everything from the broken header to EOF",
            (bytes.size - lastFrameOffset).toLong(),
            archive.damagedTailBytes,
        )
        assertEquals("no complete header was there to be cut short", 0L, archive.incompleteFinalFrameBytes)
        assertEquals(0, archive.resyncs) // nothing valid to resync to
    }

    /**
     * Removing a whole frame from the middle leaves every remaining frame
     * self-consistent, so nothing else in the format notices. `seq` is the only
     * witness — this is the "file internally trimmed" case the diagnostics exist
     * for.
     */
    @Test
    fun `a whole frame removed from the middle shows up as one seq gap`() {
        val kp = Envelope.generateRecipientKeyPair()
        val dir = tempFolder.newFolder("logs")
        writeSingleFileArchive(dir, kp, count = 40)
        val clean = LogReader(kp.private).read(dir)
        val file = onlyFile(dir)
        val bytes = file.readBytes()
        val offsets = frameOffsets(bytes)
        assertTrue("need at least 3 frames to remove one from the middle", offsets.size >= 3)

        val victim = offsets[1]
        val victimHeader = FrameCodec.decodeHeader(bytes, victim)
        val victimEnd = victim + FrameCodec.HEADER_LEN + victimHeader.payloadLen
        file.writeBytes(bytes.copyOfRange(0, victim) + bytes.copyOfRange(victimEnd, bytes.size))

        val archive = LogReader(kp.private).read(dir)

        assertEquals("exactly one hole", 1, archive.seqGaps.size)
        val gap = archive.seqGaps.single()
        assertEquals(victimHeader.firstRecordSeq - 1, gap.previousSeq)
        assertEquals(victimHeader.firstRecordSeq + victimHeader.recordCount, gap.nextSeq)
        assertEquals(victimHeader.recordCount.toLong(), gap.missingCount)
        assertEquals(victimHeader.recordCount.toLong(), archive.missingRecordCount)
        assertEquals("test", gap.processTag)
        assertEquals(
            "the records on both sides of the hole are still served",
            clean.recordCount - victimHeader.recordCount,
            archive.recordCount,
        )
        // The tail is intact: this is a hole in the middle, not a truncation.
        assertEquals(0L, archive.truncatedTailBytes)
        assertEquals(0, archive.authenticationFailures)
    }

    @Test
    fun `a clean archive has no seq gaps and no missing records`() {
        val kp = Envelope.generateRecipientKeyPair()
        val dir = tempFolder.newFolder("logs")
        val written = writeSingleFileArchive(dir, kp, count = 40)

        val archive = LogReader(kp.private).read(dir)

        assertTrue(archive.seqGaps.isEmpty())
        assertEquals(0L, archive.missingRecordCount)
        assertEquals(0L, archive.incompleteFinalFrameBytes)
        assertEquals(0L, archive.damagedTailBytes)
        assertEquals(written.size, archive.recordCount)
        assertEquals("test", archive.files.single().processTag)
    }

    private companion object {
        const val KEY_ID = 7
    }
}
