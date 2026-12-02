package io.sanato.appkit.download.store

import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.download.DownloadError
import io.sanato.appkit.download.taskIdFor
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.IOException

/**
 * Owns the `<id>.part` / `<id>.meta` pair for every task under one
 * [downloadDir]. Deliberately holds no coroutine/dispatcher state — callers
 * (`queue/DownloadQueue.kt`) decide which thread this runs on. All methods do
 * blocking file I/O.
 *
 * ### What [downloadDir] is trusted for, and what a file in it is not
 *
 * The directory is the module's own working area; the `.meta` files inside it
 * are treated as **untrusted input on every launch**. Two different reasons,
 * both of which used to be unhandled:
 *
 * 1. **Anything that can write the directory can write a sidecar.** With a
 *    download directory on external storage (API 24–28 `WRITE_EXTERNAL_STORAGE`)
 *    another app could drop `evil.meta` pointing at its own server and at
 *    `/data/user/0/<pkg>/files/databases/app.db`, and the next launch wrote
 *    attacker content into the host's private storage with no user interaction.
 *    [loadAll] therefore only accepts `<id>.meta` whose id is one this module
 *    could have produced, whose `fileName` passes [FileNamePolicy], and whose
 *    `destDir` is inside this store's own directory.
 * 2. **A crash between "persisted" and "started" must not become "auto-start".**
 *    [loadAll] downgrades every `QUEUED` to `PAUSED`: `QUEUED` is an in-memory
 *    phase only, and a restored task runs only when the host asks
 *    (`Downloader.resume`).
 *
 * ### Credential headers and external storage
 *
 * [redactCredentialHeaders] is set when [downloadDir] is somewhere other apps
 * can read (see `DownloadConfig.isOnExternalStorage`). In that mode [save]
 * writes the sidecar without `Authorization`/`Cookie`/`Proxy-Authorization`/
 * `Set-Cookie` (case-insensitive) and marks the sidecar
 * [TaskMetadata.credentialsStripped], which is what makes a restored task fail
 * with [DownloadError.CredentialsUnavailable] instead of retrying into an
 * endless `401` — the bytes of a credentialed download cannot be resumed after
 * a restart, and a host that needs that must re-`enqueue` with the headers.
 */
internal class TaskStore(
    private val downloadDir: File,
    /**
     * Strip credential headers before they reach the disk. `true` whenever
     * [downloadDir] is external storage — set from
     * [io.sanato.appkit.download.DownloadConfig.isOnExternalStorage], never
     * guessed here (this class has no `Context`).
     */
    private val redactCredentialHeaders: Boolean = false,
) {
    // Reuses :core-net's Json config (ignoreUnknownKeys + explicitNulls=false)
    // rather than standing up a second, presumably-identical instance.
    private val json = HttpClientFactory.defaultJson

    init {
        downloadDir.mkdirs()
    }

    fun partFile(id: String): File = File(downloadDir, "$id.part")

    fun metaFile(id: String): File = File(downloadDir, "$id.meta")

    /**
     * Where the finished file lands once a transfer completes — not necessarily
     * inside [downloadDir]; see [io.sanato.appkit.download.DownloadRequest.destDir].
     *
     * [fileName] is checked here *and* at request construction: this is the
     * layer a restored task also goes through, and it is the last one before a
     * write.
     */
    fun destinationFile(
        destDir: File?,
        fileName: String,
    ): File {
        FileNamePolicy.require(fileName)
        return File(destDir ?: downloadDir, fileName)
    }

    /**
     * Write-then-rename: `File.renameTo` is atomic on the same filesystem
     * (POSIX `rename(2)`), so a reader never observes a half-written `.meta`
     * file even if the process dies mid-write. Falls back to copy+delete for
     * the rare case `renameTo` fails (e.g. destination on a different
     * filesystem) rather than silently losing the checkpoint.
     */
    fun save(meta: TaskMetadata) {
        val persisted = withoutCredentialHeaders(meta)
        val tmp = File(downloadDir, "${meta.id}.meta.tmp")
        tmp.writeText(json.encodeToString(persisted))
        val target = metaFile(meta.id)
        if (!tmp.renameTo(target)) {
            tmp.copyTo(target, overwrite = true)
            tmp.delete()
        }
    }

    fun load(id: String): TaskMetadata? =
        runCatching {
            json.decodeFromString<TaskMetadata>(metaFile(id).readText())
        }.getOrNull()

    /** Every resumable task found on disk that passes [restorable], in no particular order — the caller sorts by [TaskMetadata.priority]. */
    fun loadAll(): List<TaskMetadata> =
        downloadDir
            .listFiles { file -> file.name.endsWith(".meta") }
            ?.mapNotNull { file ->
                runCatching { json.decodeFromString<TaskMetadata>(file.readText()) }
                    .getOrNull()
                    ?.let { restorable(it, file) }
            }.orEmpty()

    /**
     * Moves a finished transfer's bytes to [destDir]/[fileName] **without ever
     * destroying what is already there**.
     *
     * `File.copyTo(overwrite = true)` deletes the target first and then streams
     * into it, so a process death or a full disk halfway through left the
     * destination truncated *and* the previously complete file gone. Two cases:
     *
     * - same directory (the default: `.part` and the destination both live in
     *   [downloadDir]): one `rename`, atomic on POSIX, old file either fully
     *   replaced or untouched.
     * - different directory (`DownloadRequest.destDir`): copy to a temp file
     *   *in the destination directory* first, then rename it into place. Same
     *   guarantee, one extra copy — and the temp file is the only thing a
     *   failure can damage.
     */
    fun publish(
        partFile: File,
        destDir: File?,
        fileName: String,
    ): File {
        val target = destinationFile(destDir, fileName)
        val parent = target.parentFile ?: throw DownloadError.Io(IOException("`$target` has no parent directory"))
        if (!parent.isDirectory && !parent.mkdirs() && !parent.isDirectory) {
            throw DownloadError.Io(IOException("could not create `$parent`"))
        }

        if (partFile.absoluteFile.normalize().parentFile == parent.absoluteFile.normalize()) {
            if (partFile.renameTo(target)) return target
            // Same directory but the rename still failed — fall through to the
            // copy path rather than giving up on a recoverable case.
        }

        // Short, fixed prefix on purpose: a temp name that embedded the target's name could exceed
        // `NAME_MAX` for a long (but still legal) file name.
        val tmp = File.createTempFile(".downloadkit-", ".tmp", parent)
        try {
            partFile.copyTo(tmp, overwrite = true)
            if (!tmp.renameTo(target)) {
                throw DownloadError.Io(IOException("could not move the finished transfer onto `$target`"))
            }
        } finally {
            // No-op after a successful rename; on failure it is the only thing
            // that gets deleted.
            tmp.delete()
        }
        partFile.delete()
        return target
    }

    /** Deletes every file belonging to [id] — both the finished-download path (`Completed`) and the give-up path (`Canceled`) call this. */
    fun delete(id: String) {
        metaFile(id).delete()
        partFile(id).delete()
        File(downloadDir, "$id.meta.tmp").delete()
    }

    // ── Persistence policy ───────────────────────────────────────────

    private fun withoutCredentialHeaders(meta: TaskMetadata): TaskMetadata {
        if (!redactCredentialHeaders) return meta
        val kept = meta.headers.filterKeys { key -> key.lowercase() !in CREDENTIAL_HEADERS }
        if (kept.size == meta.headers.size) return meta
        return meta.copy(headers = kept, credentialsStripped = true)
    }

    /**
     * `null` when [meta] may be turned back into a running task. Every rejection
     * is silent on purpose — the caller is a launch path with no user to ask, and
     * a hostile sidecar must not be able to produce a visible "download X
     * failed" for something the user never asked for.
     */
    private fun restorable(
        meta: TaskMetadata,
        file: File,
    ): TaskMetadata? {
        if (file.name != "${meta.id}.meta") return null
        // The id is a pure function of url + fileName, so a sidecar whose id
        // does not match its own content cannot be a task this module created —
        // and a restored task can only ever collide with a request the host
        // itself would build.
        if (meta.id != taskIdFor(meta.url, meta.fileName)) return null
        if (FileNamePolicy.violation(meta.fileName) != null) return null
        if (!isInsideDownloadDir(meta.destDir)) return null
        // QUEUED never survives a restart: it means "waiting for a slot in a
        // queue that is still in memory", and there is no such queue yet.
        return meta.copy(state = PersistedState.PAUSED)
    }

    private fun isInsideDownloadDir(destDir: String): Boolean {
        if (destDir.isBlank()) return false
        val dir = File(destDir)
        if (!dir.isAbsolute) return false
        // A `..` segment would make the containment check below meaningless.
        if (destDir.split('/').any { it == ".." }) return false
        val root = downloadDir.absoluteFile.normalize()
        val resolved = dir.absoluteFile.normalize()
        return resolved == root || resolved.path.startsWith(root.path.trimEnd('/') + "/")
    }

    private companion object {
        /**
         * Headers that are credentials by definition. Matching is
         * case-insensitive (HTTP header names are), and the list is deliberately
         * closed rather than a heuristic on names containing "token"/"key" — a
         * policy that guesses would strip `X-Request-Id` from a resumable
         * request while still leaking the next auth header nobody thought of.
         */
        val CREDENTIAL_HEADERS = setOf("authorization", "cookie", "proxy-authorization", "set-cookie")
    }
}
