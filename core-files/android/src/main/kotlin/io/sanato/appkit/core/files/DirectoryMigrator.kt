package io.sanato.appkit.core.files

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.File

/**
 * One ordered step of a directory migration.
 *
 * @param fromVersion the directory version this step expects to start from.
 * @param toVersion the version the directory is at once this step succeeds; must be greater than [fromVersion].
 * @param block the work. **Must be idempotent**: a step that fails is retried on the next [DirectoryMigrator.run]
 * with the version file still pointing at the previous step, so a half-applied step can run twice. A step that was
 * already fully applied and only failed afterwards (say, on the version write) is also re-run verbatim.
 */
data class Migration(
    val fromVersion: Int,
    val toVersion: Int,
    val block: suspend () -> Unit,
) {
    init {
        require(toVersion > fromVersion) { "toVersion ($toVersion) must be greater than fromVersion ($fromVersion)" }
    }
}

/**
 * Runs [Migration]s over one directory exactly once, recording progress in a plain-integer [VERSION_FILE_NAME] file.
 *
 * Contract:
 * - A directory with no version file is a fresh directory at version 0.
 * - Every step whose `fromVersion` is at or above the version on disk runs, in ascending order. The version file is
 *   atomically rewritten (through a [FileStore], so the same temp-then-rename rule applies) *after* each step
 *   succeeds, never before.
 * - A step that throws stops the sequence with [FileStoreError.MigrationFailed] and leaves the version file at the
 *   last successful step; the next [run] retries the failed step. This is why [Migration.block] must be idempotent.
 * - A version file newer than the highest `toVersion` known to this build is refused with
 *   [FileStoreError.NewerSchema] before any step runs — a downgraded install must not rewrite newer data.
 * - [run] is serialised by an internal mutex, so two concurrent calls cannot interleave steps.
 */
class DirectoryMigrator(
    rootDirectory: File,
    steps: List<Migration>,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val store = FileStore(FileStoreConfig(rootDirectory), ioDispatcher)
    private val orderedSteps: List<Migration> =
        steps.sortedWith(compareBy({ it.fromVersion }, { it.toVersion }))
    private val highestKnownVersion: Int = orderedSteps.maxOfOrNull { it.toVersion } ?: 0
    private val mutex = Mutex()

    /** @return the directory version after this call: the last step's `toVersion`, or the version it already had. */
    suspend fun run(): AppResult<Int> =
        mutex.withLock {
            withContext(ioDispatcher) {
                try {
                    AppResult.Success(execute())
                } catch (cancellation: CancellationException) {
                    throw cancellation
                } catch (error: FileStoreError) {
                    AppResult.Failure(error)
                } catch (error: Exception) {
                    AppResult.Failure(FileStoreError.Io(error))
                }
            }
        }

    private suspend fun execute(): Int {
        val diskVersion = readVersion()
        if (diskVersion > highestKnownVersion) {
            throw FileStoreError.NewerSchema(diskVersion, highestKnownVersion)
        }
        // Filtered against the version found on disk, not against a running total: a step whose own `fromVersion`
        // is below the disk version is treated as already applied, even if an earlier step in this run bumped past it.
        val pending = orderedSteps.filter { it.fromVersion >= diskVersion }
        var current = diskVersion
        for (step in pending) {
            try {
                step.block()
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (error: Exception) {
                throw FileStoreError.MigrationFailed(step.toVersion, error)
            }
            writeVersion(step.toVersion)
            current = step.toVersion
        }
        return current
    }

    private suspend fun readVersion(): Int =
        when (val stored = store.readReserved(VERSION_FILE_NAME)) {
            is AppResult.Success -> {
                String(stored.data, Charsets.UTF_8).trim().toIntOrNull()
                    ?: throw FileStoreError.Corrupt(VERSION_FILE_NAME)
            }

            is AppResult.Failure -> {
                if (stored.error is FileStoreError.NotFound) {
                    0
                } else {
                    throw stored.error
                }
            }
        }

    private suspend fun writeVersion(version: Int) {
        when (val written = store.writeReserved(VERSION_FILE_NAME, version.toString().toByteArray(Charsets.UTF_8))) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> throw written.error
        }
    }

    companion object {
        /**
         * Name of the progress file in the root. `FileStore.list` hides it, so it never shows up as an object; it lives
         * in the same directory because that is what makes the atomic version bump a same-filesystem rename.
         */
        const val VERSION_FILE_NAME: String = ".version"
    }
}
