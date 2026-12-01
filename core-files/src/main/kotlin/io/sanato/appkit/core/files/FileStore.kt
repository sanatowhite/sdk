package io.sanato.appkit.core.files

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/**
 * One object found by [FileStore.list].
 *
 * @param key the same string a caller passes to [FileStore.read]; always `/`-separated regardless of platform.
 * @param sizeBytes size on disk at the moment of listing, not the size of the previous write.
 * @param modifiedAtMillis `File.lastModified()`; not a version token — two writes can land in the same millisecond.
 */
data class StoredObject(
    val key: String,
    val sizeBytes: Long,
    val modifiedAtMillis: Long,
)

/**
 * A keyed byte store on top of one directory, intended to replace the hand-written "File(context.filesDir, name)"
 * code hosts keep rewriting for settings blobs, cached JSON and small assets.
 *
 * Invariants:
 * - **Atomic writes.** [write] never touches the destination in place: it writes a temporary file in the *same*
 *   directory, optionally fsyncs it, then renames it over the destination. A concurrent [read] therefore observes
 *   either the complete previous value or the complete new one, and a write that fails leaves the previous value
 *   intact with no temporary file behind.
 * - **Containment.** Every key is validated by [KeyPolicy] before any path is built, so no key can address anything
 *   outside [FileStoreConfig.rootDirectory].
 * - **Synchronous semantics under suspension.** Each call does its blocking work on [ioDispatcher]; the result is
 *   already final when the `AppResult` is returned, never lazily.
 *
 * There is no encryption (that is `:logkit`'s job), no in-memory cache, and no `Context`: a `File` is the only
 * input, so the same class works in a unit test, a JVM tool and an Android app.
 */
class FileStore(
    private val config: FileStoreConfig,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    /**
     * Atomically replaces whatever is stored under [key].
     *
     * Failures: [FileStoreError.InvalidKey] before anything is touched, [FileStoreError.TooLarge] before the
     * temporary file exists, [FileStoreError.Io] for filesystem trouble — in every failure case the previous value
     * is still readable and no `temporarySuffix` file is left behind.
     */
    suspend fun write(
        key: String,
        bytes: ByteArray,
    ): AppResult<Unit> = io { writeBlocking(key, bytes) }

    /**
     * Returns the exact bytes written by the last successful [write].
     *
     * Never returns a partially written value: the atomic rename in [write] means the destination either still holds
     * the previous bytes or already holds the new ones.
     */
    suspend fun read(key: String): AppResult<ByteArray> = io { readBlocking(key) }

    /**
     * Whether [key] currently holds an object. Returns `false` for an illegal key rather than throwing, because this
     * method has no failure channel and "cannot exist" is the honest answer for a key that can never be written.
     */
    suspend fun exists(key: String): Boolean =
        withContext(ioDispatcher) {
            val file = resolveOrNull(key) ?: return@withContext false
            file.isFile
        }

    /**
     * Idempotent: deleting a key that is not there is a success, so a caller can make deletion part of a retried
     * cleanup sequence without distinguishing "already gone" from "just removed". Empty parent directories are left
     * in place.
     */
    suspend fun delete(key: String): AppResult<Unit> = io { deleteBlocking(key) }

    /**
     * Every object in the store whose key starts with [prefix] (a plain string prefix, not a path-segment prefix:
     * `"a/b"` also matches `"a/bc"`), sorted ascending by key.
     *
     * Temporary files and the [DirectoryMigrator] version file are not objects and never appear. Returns an empty list
     * when the root does not exist yet.
     */
    suspend fun list(prefix: String = ""): AppResult<List<StoredObject>> = io { listBlocking(prefix) }

    /**
     * Moves the object at [from] to [to] in a single rename, replacing anything already at [to].
     *
     * [FileStoreError.NotFound] when [from] does not exist; an illegal [to] is rejected by [KeyPolicy] before the
     * source is touched.
     */
    suspend fun move(
        from: String,
        to: String,
    ): AppResult<Unit> = io { moveBlocking(from, to) }

    /**
     * Deletes every leftover `temporarySuffix` file under the root and returns how many were removed.
     *
     * Call this at startup: a process killed between creating a temporary file and renaming it leaves one behind, and
     * [write] deliberately never adopts a temp file it did not create, so only this sweep reclaims them.
     */
    suspend fun purgeStaleTemporaries(): AppResult<Int> = io { purgeBlocking() }

    private suspend fun <T> io(block: () -> T): AppResult<T> =
        withContext(ioDispatcher) {
            try {
                AppResult.Success(block())
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (error: FileStoreError) {
                AppResult.Failure(error)
            } catch (error: Exception) {
                AppResult.Failure(FileStoreError.Io(error))
            }
        }

    /** [KeyPolicy] is the only gate here: after it passes, the joined path cannot leave the root. */
    private fun resolve(key: String): File {
        val reason = KeyPolicy.invalidReason(key, config.temporarySuffix)
        if (reason != null) throw FileStoreError.InvalidKey(key, reason)
        return File(config.rootDirectory, key.replace('/', File.separatorChar))
    }

    private fun resolveOrNull(key: String): File? =
        if (KeyPolicy.isValid(key, config.temporarySuffix)) {
            File(config.rootDirectory, key.replace('/', File.separatorChar))
        } else {
            null
        }

    private fun writeBlocking(
        key: String,
        bytes: ByteArray,
    ) = writeFile(resolve(key), key, bytes)

    /**
     * The same atomic write, without the [KeyPolicy] gate.
     *
     * Only [DirectoryMigrator] uses it, for the one name [KeyPolicy] reserves; that name is a module constant,
     * never host input, so skipping the gate cannot re-introduce a path escape. Everything else — temp file,
     * fsync, rename, size cap — is identical to [write], which is the point: the marker must be as crash-safe as
     * an object.
     */
    internal suspend fun writeReserved(
        key: String,
        bytes: ByteArray,
    ): AppResult<Unit> = io { writeFile(File(config.rootDirectory, key), key, bytes) }

    private fun writeFile(
        destination: File,
        key: String,
        bytes: ByteArray,
    ) {
        val limit = config.maxObjectBytes
        if (limit != null && bytes.size.toLong() > limit) {
            throw FileStoreError.TooLarge(key, limit, bytes.size.toLong())
        }
        val parent = ensureParent(directoryOf(destination, key))
        val temporary =
            try {
                File.createTempFile(temporaryPrefix(destination.name), config.temporarySuffix, parent)
            } catch (error: IOException) {
                throw IOException("Cannot create a temporary file for key '$key' in $parent", error)
            }
        try {
            FileOutputStream(temporary).use { output ->
                output.write(bytes)
                output.flush()
                if (config.fsyncOnWrite) output.fd.sync()
            }
            if (!temporary.renameTo(destination)) {
                throw IOException("Cannot rename $temporary over $destination")
            }
        } catch (throwable: Throwable) {
            // The destination was never opened, so dropping the temporary keeps the previous value readable.
            temporary.delete()
            throw throwable
        }
    }

    private fun readBlocking(key: String): ByteArray = readFile(resolve(key), key)

    /** Counterpart of [writeReserved]: reads the migration marker without the [KeyPolicy] gate. */
    internal suspend fun readReserved(key: String): AppResult<ByteArray> =
        io { readFile(File(config.rootDirectory, key), key) }

    private fun readFile(
        file: File,
        key: String,
    ): ByteArray {
        if (!file.isFile) throw FileStoreError.NotFound(key)
        return file.readBytes()
    }

    private fun deleteBlocking(key: String) {
        val file = resolve(key)
        if (!file.exists()) return
        if (!file.delete()) throw IOException("Cannot delete $file")
    }

    private fun listBlocking(prefix: String): List<StoredObject> {
        val root = config.rootDirectory
        if (!root.isDirectory) return emptyList()
        val collected = ArrayList<StoredObject>()
        collect(root, root, collected)
        return collected.filter { it.key.startsWith(prefix) }.sortedBy { it.key }
    }

    private fun collect(
        root: File,
        directory: File,
        out: MutableList<StoredObject>,
    ) {
        val children = directory.listFiles() ?: return
        children.forEach { child ->
            if (child.isDirectory) {
                collect(root, child, out)
            } else if (child.isFile && isObjectFile(root, child)) {
                out +=
                    StoredObject(
                        key = child.relativeTo(root).invariantSeparatorsPath,
                        sizeBytes = child.length(),
                        modifiedAtMillis = child.lastModified(),
                    )
            }
        }
    }

    private fun isObjectFile(
        root: File,
        file: File,
    ): Boolean {
        if (file.name.endsWith(config.temporarySuffix)) return false
        return file.relativeTo(root).invariantSeparatorsPath != DirectoryMigrator.VERSION_FILE_NAME
    }

    private fun moveBlocking(
        from: String,
        to: String,
    ) {
        val source = resolve(from)
        val destination = resolve(to)
        if (!source.isFile) throw FileStoreError.NotFound(from)
        if (source == destination) return
        ensureParent(directoryOf(destination, to))
        if (!source.renameTo(destination)) {
            throw IOException("Cannot move $source to $destination")
        }
    }

    private fun purgeBlocking(): Int {
        val root = config.rootDirectory
        if (!root.isDirectory) return 0
        var removed = 0
        root.walkTopDown().forEach { file ->
            if (file.isFile && file.name.endsWith(config.temporarySuffix) && file.delete()) removed++
        }
        return removed
    }

    private fun directoryOf(
        file: File,
        key: String,
    ): File = file.parentFile ?: throw FileStoreError.InvalidKey(key, "key has no parent directory")

    private fun ensureParent(parent: File): File {
        if (!parent.isDirectory && !parent.mkdirs() && !parent.isDirectory) {
            throw IOException("Cannot create directory $parent")
        }
        return parent
    }

    /**
     * `File.createTempFile` requires a prefix of at least three characters, so short keys are padded; the random
     * middle part is what keeps two concurrent writes to the same key from sharing one temporary file. The numbers are
     * locals on purpose — a companion constant would surface as a public static field in the API snapshot.
     */
    private fun temporaryPrefix(name: String): String {
        val maxLength = 24
        val minLength = 3
        val head = name.take(maxLength)
        val padding = minLength - head.length
        return if (padding <= 0) head else head + "_".repeat(padding)
    }
}
