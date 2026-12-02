package io.sanato.appkit.download.store

/**
 * The rule for `DownloadRequest.fileName`, applied wherever a name turns into a
 * path: request construction (`DownloadRequest.init`), restore (`TaskStore.loadAll`)
 * and the last-mile resolution (`TaskStore.destinationFile`).
 *
 * `fileName` is the only request field that becomes a path fragment, and it was
 * the only one with no policy: `File(destDir, "../../../databases/app.db")`
 * escaped the download directory, and `File.copyTo` would happily `mkdirs()`
 * its way there. Three layers enforce the same rule because each one is
 * reachable on its own — a host-built request, a sidecar found on disk after a
 * restart, and the final rename.
 *
 * ### Why this is a copy, and not `:core-files`' file-name sanitizer
 *
 * `:downloadkit`'s only internal dependency is `:core-net` (ADR 0013), and
 * `verifyModuleGraph` enforces it. Depending on `:core-files` for ~20 lines
 * would drag a file-repository/object-store implementation into every consumer
 * of a download library, and a *pure function* with no I/O is the last thing
 * worth paying that for. Same reasoning as `HashUtils.kt`'s `Sha256`.
 */
internal object FileNamePolicy {
    /**
     * Longest name a mainstream filesystem accepts (`NAME_MAX`, 255 bytes).
     * Checked in code units rather than encoded bytes: a 255-character name of
     * non-ASCII text is already far past anything a caller means to do, and the
     * platform will reject whatever really is too long at `open(2)` time.
     */
    const val MAX_LENGTH = 255

    /**
     * `null` when [name] is a plain file name inside one directory, otherwise a
     * short description of what is wrong — suitable for a message, and useful to
     * a caller that wants to report instead of throw.
     */
    fun violation(name: String): String? =
        when {
            name.isEmpty() -> "file name is empty"
            name.isBlank() -> "file name is blank"
            name.length > MAX_LENGTH -> "file name is longer than $MAX_LENGTH characters"
            name == "." || name == ".." -> "file name is a directory reference"
            name.any { it == '/' || it == '\\' } -> "file name contains a path separator"
            name.any { it.isISOControl() } -> "file name contains a control character"
            else -> null
        }

    /** Throws [IllegalArgumentException] with a message naming the offending value. */
    fun require(name: String) {
        val violation = violation(name) ?: return
        throw IllegalArgumentException("`$name` is not a usable file name: $violation")
    }
}
