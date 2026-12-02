package io.sanato.logkit

import io.sanato.logkit.format.DecodedFile
import io.sanato.logkit.format.LogFileDecoder
import java.io.File
import java.security.PrivateKey

/**
 * Read-only view over the `.logkit` archives that are already on disk.
 *
 * This is the in-app counterpart of the `logkit-decrypt` command-line tool: same
 * format, same recovery rules (see `format/LogFileDecoder`), same diagnostics.
 * A host uses it to power a "view logs" screen, or to attach the last N records
 * to a crash report without shelling out.
 *
 * Contract:
 *  - [read] never throws because of a corrupt, truncated, foreign or unreadable
 *    file. Every failure is reported through [LogArchive] / [LogFileStatus]
 *    instead. The only way a read fails is if the *directory listing itself*
 *    fails (a [SecurityException], reported as an empty archive).
 *  - Records come back in **`seq` order across all files** — `seq` is the only
 *    total order in the format. Timestamps are for display only and may run
 *    backwards (see `logkit/README.md`, "五条不可动摇的格式不变量" #5). Note
 *    `seq` is *per process*: with more than one `processTag` in the directory the
 *    order is per-process, which is also why [LogArchive.seqGaps] is grouped by
 *    tag.
 *  - Authentication failures are per frame, not per file: one bad frame drops
 *    that frame and keeps its neighbours alive.
 *  - A wrong key is reported as [LogFileStatus.KEY_MISMATCH] on the affected
 *    files — never as an "empty archive", which would look like "nothing was
 *    ever logged".
 *  - [LogArchive.incompleteFinalFrameBytes] (a half-written last frame) and
 *    [LogArchive.damagedTailBytes] (bytes after the last frame that are not a
 *    frame prefix) are **different diagnostics**, because only the first is
 *    what a killed process produces. Do not collapse them back into one number.
 *  - [LogArchive.seqGaps] is the only in-file witness of removed bytes, and it
 *    is a **lead, not a verdict**: ordinary queue-overflow drops leave the same
 *    hole. It is computed per [LogFileReport.processTag] (`seq` restarts at 0
 *    in every process), which is also why the `seq` order this class returns is
 *    per-process, not global, when a directory holds several `processTag`s.
 *  - **These diagnostics cannot see a whole file being deleted.** A standalone
 *    `.logkit` file has no external anchor — nothing outside it records how many
 *    records it should contain, and no signature chain links it to its
 *    neighbours — so deleting the newest file (or the only one) is
 *    indistinguishable from it never having existed. What the reader can do is
 *    "bytes trimmed *inside* a surviving file", plus the rotation-boundary case
 *    where two surviving files leave a `seq` hole between them.
 *  - Rotation, deletion and live tailing are deliberately **not** here. This
 *    reads a snapshot of the directory; a writer appending to the newest file
 *    concurrently may make that one file report a truncated tail.
 *
 * [privateKey] is the recipient private key the archives were encrypted to —
 * the same `java.security.PrivateKey` type `format.Envelope.unwrap` takes. It is
 * never persisted or logged by this class; the caller owns its lifetime.
 * `logkit/README.md` has a copy-pasteable PKCS#8 PEM → `PrivateKey` snippet.
 */
public class LogReader(
    private val privateKey: PrivateKey,
) {
    /**
     * Decodes every `*.logkit` file directly inside [directory] (non-recursive;
     * other files and subdirectories are ignored). A missing or empty directory
     * yields an archive with zero records and zero files.
     */
    public fun read(directory: File): LogArchive {
        val onDisk =
            try {
                directory.listFiles { file -> file.isFile && file.name.endsWith(".logkit") }
            } catch (e: SecurityException) {
                null
            }.orEmpty()
        // Same "smallest fileSeq is oldest" rule as the writer: never mtime
        // (user clock changes / NTP / 1s mtime granularity reorder it).
        val ordered =
            onDisk.sortedWith(
                compareBy(
                    { LogFileNaming.parse(it.name)?.fileSeq ?: -1L },
                    { it.name },
                ),
            )

        val files = ArrayList<LogFileReport>(ordered.size)
        val records = ArrayList<LogRecord>()
        ordered.forEach { file ->
            val (report, fileRecords) = readOne(file)
            files.add(report)
            records.addAll(fileRecords)
        }
        records.sortBy { it.seq }
        return LogArchive(records, files)
    }

    private fun readOne(file: File): Pair<LogFileReport, List<LogRecord>> {
        val bytes =
            try {
                file.readBytes()
            } catch (e: Exception) {
                // Permission denied, I/O error, or the file vanished between
                // listing and reading — report it, never propagate it.
                null
            }

        val decoded: DecodedFile? =
            if (bytes == null) {
                null
            } else {
                try {
                    LogFileDecoder.decode(bytes, file.name, privateKey)
                } catch (e: Exception) {
                    // The decoder only throws for inputs it cannot classify at
                    // all (e.g. a provider-level failure). Treat that as unreadable
                    // rather than letting one bad file abort the whole archive.
                    null
                }
            }

        val status =
            when {
                decoded == null -> LogFileStatus.UNREADABLE
                decoded.headerUnusable -> LogFileStatus.HEADER_UNUSABLE
                decoded.formatUnsupported -> LogFileStatus.FORMAT_UNSUPPORTED
                decoded.keyMismatch -> LogFileStatus.KEY_MISMATCH
                else -> LogFileStatus.OK
            }

        val fileSeq = decoded?.fileSeq?.takeIf { it >= 0 } ?: LogFileNaming.parse(file.name)?.fileSeq ?: -1L
        val fileRecords =
            decoded
                ?.records
                .orEmpty()
                .map { record ->
                    LogRecord(
                        seq = record.seq,
                        wallMillis = record.wallMillis,
                        elapsedNanos = record.elapsedNanos,
                        threadId = record.threadId,
                        level = LogLevel.fromWireValue(record.level),
                        tag = record.tag,
                        threadName = record.threadName,
                        message = record.message,
                        sourceFile = file.name,
                    )
                }

        val report =
            LogFileReport(
                name = file.name,
                fileSeq = fileSeq,
                status = status,
                recordCount = fileRecords.size,
                sizeBytes = (bytes?.size?.toLong()) ?: file.length(),
                resyncs = decoded?.resyncs ?: 0,
                authFailures = decoded?.authFailures ?: 0,
                truncatedTailBytes = decoded?.truncatedTailBytes ?: 0,
                incompleteFinalFrameBytes = decoded?.incompleteFinalFrameBytes ?: 0,
                damagedTailBytes = decoded?.damagedTailBytes ?: 0,
                processTag = decoded?.processTag ?: (LogFileNaming.parse(file.name)?.processTag ?: ""),
            )
        return report to fileRecords
    }
}

/** One decoded record. Every field mirrors the on-disk record layout. */
public class LogRecord(
    public val seq: Long,
    public val wallMillis: Long,
    public val elapsedNanos: Long,
    public val threadId: Int,
    public val level: LogLevel,
    public val tag: String,
    public val threadName: String,
    public val message: String,
    /** File name this record came from; rotation splits a single session across files. */
    public val sourceFile: String,
) {
    override fun toString(): String = "seq=$seq ${level.name.first()}/$tag/$threadName: $message"
}

/** Per-file diagnostics. `status` is the only field that decides whether the file's records can be trusted. */
public enum class LogFileStatus {
    /** Header, key and every frame were fine. */
    OK,

    /** This key is not the one the file was encrypted to (`keyId` did not unwrap). */
    KEY_MISMATCH,

    /** The header says it is a format version this SDK does not know — do not guess. */
    FORMAT_UNSUPPORTED,

    /** The header itself is missing or corrupt; no partial header recovery is attempted. */
    HEADER_UNUSABLE,

    /** The file could not be read at all (I/O, permission). */
    UNREADABLE,
}

/** What one file contributed: its size on disk plus the recovery diagnostics of the read. */
public class LogFileReport
    @JvmOverloads
    public constructor(
        public val name: String,
        public val fileSeq: Long,
        public val status: LogFileStatus,
        public val recordCount: Int,
        public val sizeBytes: Long,
        public val resyncs: Int,
        public val authFailures: Int,
        /** Bytes at the tail no frame covered: [incompleteFinalFrameBytes] + [damagedTailBytes]. */
        public val truncatedTailBytes: Int,
        /**
         * Bytes of the final frame that were never written — the app was killed mid-write (or the
         * writer is appending to this file right now). Expected, not evidence of tampering.
         */
        public val incompleteFinalFrameBytes: Int = 0,
        /**
         * Bytes after the last readable frame that are **not a prefix of a frame**: the 40 bytes
         * at that offset failed their header CRC and no later valid frame was found. A partial
         * `write()` cannot produce that shape, so this is the "bytes were removed or rewritten"
         * bucket — report it differently from [incompleteFinalFrameBytes].
         */
        public val damagedTailBytes: Int = 0,
        /**
         * The `processTag` from the file header — which process wrote this file. Falls back to the
         * name when the header is unusable.
         *
         * It matters for [LogArchive.seqGaps]: every process has its **own** `seq` sequence, so a
         * hole is only meaningful inside one tag.
         */
        public val processTag: String = "",
    )

/**
 * One hole in a `seq` sequence — see [LogArchive.seqGaps] for what a hole does and does not prove.
 *
 * The missing numbers are exactly `previousSeq + 1 … nextSeq - 1`, so
 * [missingCount] is `nextSeq - previousSeq - 1`.
 */
public class SeqGap internal constructor(
    /** Which process's sequence this hole belongs to (see [LogFileReport.processTag]). */
    public val processTag: String,
    /** The highest `seq` that is present before the hole. */
    public val previousSeq: Long,
    /** The lowest `seq` that is present after the hole. */
    public val nextSeq: Long,
    /** File the record after the hole came from — a hole can span a rotation boundary. */
    public val resumedInFile: String,
) {
    /** How many `seq` values are missing: `nextSeq - previousSeq - 1`. */
    public val missingCount: Long get() = nextSeq - previousSeq - 1

    override fun toString(): String =
        "seq $previousSeq→$nextSeq ($missingCount missing) in $processTag, resumed in $resumedInFile"
}

/**
 * Result of [LogReader.read] — records first, diagnostics alongside them.
 * All aggregate values are derived from [files]; nothing is hidden in a log
 * line, so a "view logs" screen can show "2 files could not be read with this
 * key" without parsing strings.
 */
public class LogArchive internal constructor(
    /** All records from every readable file, in `seq` order. Never null, possibly empty. */
    public val records: List<LogRecord>,
    /** One entry per `*.logkit` file found, ordered by `fileSeq` (then name). */
    public val files: List<LogFileReport>,
) {
    public val recordCount: Int get() = records.size

    /** Bytes of archive read from disk — includes the files that failed to decode. */
    public val totalBytes: Long get() = files.fold(0L) { acc, file -> acc + file.sizeBytes }

    /** Frames dropped because the GCM tag did not verify. */
    public val authenticationFailures: Int get() = files.fold(0) { acc, file -> acc + file.authFailures }

    /** Frame-header CRC failures that were recovered by scanning forward for the next frame. */
    public val resyncs: Int get() = files.fold(0) { acc, file -> acc + file.resyncs }

    /**
     * Bytes at the tail of a file that no frame covers — kept as the sum of
     * [incompleteFinalFrameBytes] and [damagedTailBytes] for callers that only want
     * "how much could not be read". Prefer the two specific counters: they answer *why*.
     */
    public val truncatedTailBytes: Long
        get() = files.fold(0L) { acc, file -> acc + file.truncatedTailBytes }

    /**
     * Bytes of the **last, never-finished frame** across the archive — the benign half of
     * [truncatedTailBytes]: the process was killed (or is still writing) mid-append.
     *
     * How a host should present it: "the last N bytes were never finished being written; the
     * records before them are complete." Nothing to act on.
     */
    public val incompleteFinalFrameBytes: Long
        get() = files.fold(0L) { acc, file -> acc + file.incompleteFinalFrameBytes }

    /**
     * Bytes past the last readable frame that **cannot be a half-written frame** — the frame
     * header at that offset failed its CRC and no later valid frame was found.
     *
     * How a host should present it, and why it is not the same as
     * [incompleteFinalFrameBytes]: a truncated append always leaves a well-formed frame header
     * (the writer hands one contiguous `header ‖ payload` array to a single `write()`), so bytes
     * that are not a frame prefix at all mean the region was **cut out or rewritten** — this
     * archive was edited after the fact, or the transfer that produced it lost bytes unevenly.
     * Worth surfacing as "this log may have been tampered with", never as "the app was killed".
     *
     * ⚠️ What neither counter can see: a **whole file** removed from the directory. There is no
     * external anchor — no signed count, no signature chain, no cross-file manifest — so a
     * `.logkit` file deleted wholesale (in particular the newest one, or the only one) leaves no
     * trace here. These diagnostics cover "bytes trimmed *inside* a file", not deletion of a file.
     * [seqGaps] is the one partial exception: a hole between two files that both survived is
     * visible because `seq` keeps increasing across rotation.
     */
    public val damagedTailBytes: Long
        get() = files.fold(0L) { acc, file -> acc + file.damagedTailBytes }

    /**
     * Holes in the `seq` sequence: places where the records present skip over one or more
     * sequence numbers. Empty for a continuous archive.
     *
     * Computed **per [LogFileReport.processTag]**, because `seq` is a per-process counter
     * (`AtomicLong(0)` at install time) — two processes writing into one directory produce two
     * interleaved number lines, not one, so a cross-process comparison would report a hole
     * everywhere. Within one tag, a hole means one of:
     *
     *  - **frames were lost from this file** — a frame removed whole (nothing else in the format
     *    notices: the remaining frames are all individually authentic), a frame dropped by an
     *    authentication failure (see [authenticationFailures]), or bytes cut out between frames;
     *  - **records were dropped before they were ever written** — normally because the caller's
     *    queue was full (`LogKit.droppedRecordCount()` is the authority; the writer consumes the
     *    `seq` even when the enqueue fails, so a drop leaves a real hole);
     *  - **the archive was rotated/evicted and the missing file is gone** — an evicted file in the
     *    middle of a sequence leaves its range missing.
     *
     * So a hole is a **lead, not a verdict**: it is the only in-file evidence of removed bytes,
     * and it is equally what ordinary log loss looks like. Order is by [SeqGap.nextSeq].
     */
    public val seqGaps: List<SeqGap> = computeSeqGaps()

    /** Total number of `seq` values missing across [seqGaps] — "N records are not in this archive". */
    public val missingRecordCount: Long = seqGaps.fold(0L) { acc, gap -> acc + gap.missingCount }

    /**
     * Walks the archive per `processTag` and records where `seq` skips.
     *
     * One pass over `(tag, seq)`-sorted records rather than a nested loop per file: [records] is
     * already sorted by `seq`, but a stable per-tag sort is what makes the comparison sound when
     * two processes interleave their own number lines in one directory.
     */
    private fun computeSeqGaps(): List<SeqGap> {
        if (records.isEmpty()) return emptyList()
        val tagByFile = files.associate { it.name to it.processTag }
        val ordered =
            records
                .map { it to (tagByFile[it.sourceFile] ?: "") }
                .sortedWith(compareBy({ it.second }, { it.first.seq }))

        val gaps = ArrayList<SeqGap>()
        var previousSeq = Long.MIN_VALUE
        var previousTag: String? = null
        for ((record, tag) in ordered) {
            if (tag == previousTag && record.seq > previousSeq + 1) {
                gaps.add(SeqGap(tag, previousSeq, record.seq, record.sourceFile))
            }
            previousSeq = record.seq
            previousTag = tag
        }
        gaps.sortWith(compareBy({ it.nextSeq }, { it.processTag }))
        return gaps
    }

    /** Files encrypted to a different key. Non-zero means "use the other private key", not "empty log". */
    public val keyMismatches: Int get() = files.count { it.status == LogFileStatus.KEY_MISMATCH }

    /** Files damaged in some other way (unreadable header, unknown format version, I/O error). */
    public val unreadableFiles: Int
        get() = files.count { it.status != LogFileStatus.OK && it.status != LogFileStatus.KEY_MISMATCH }
}
