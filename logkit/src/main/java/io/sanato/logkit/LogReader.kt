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
 *    backwards (see `logkit/README.md`, "五条不可动摇的格式不变量" #5).
 *  - Authentication failures are per frame, not per file: one bad frame drops
 *    that frame and keeps its neighbours alive.
 *  - A wrong key is reported as [LogFileStatus.KEY_MISMATCH] on the affected
 *    files — never as an "empty archive", which would look like "nothing was
 *    ever logged".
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
public class LogFileReport(
    public val name: String,
    public val fileSeq: Long,
    public val status: LogFileStatus,
    public val recordCount: Int,
    public val sizeBytes: Long,
    public val resyncs: Int,
    public val authFailures: Int,
    public val truncatedTailBytes: Int,
)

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

    /** Bytes of an incomplete final frame (the app was killed mid-write, or the file is still being appended). */
    public val truncatedTailBytes: Long get() = files.fold(0L) { acc, file -> acc + file.truncatedTailBytes }

    /** Files encrypted to a different key. Non-zero means "use the other private key", not "empty log". */
    public val keyMismatches: Int get() = files.count { it.status == LogFileStatus.KEY_MISMATCH }

    /** Files damaged in some other way (unreadable header, unknown format version, I/O error). */
    public val unreadableFiles: Int
        get() = files.count { it.status != LogFileStatus.OK && it.status != LogFileStatus.KEY_MISMATCH }
}
