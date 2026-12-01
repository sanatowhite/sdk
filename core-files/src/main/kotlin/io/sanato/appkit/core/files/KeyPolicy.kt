package io.sanato.appkit.core.files

/**
 * The single place that decides whether a string may be used as an object key.
 *
 * [FileStore] and [ObjectStore] both route through it, so "what is a legal key" cannot drift between the two.
 * The rule it enforces is the one that makes `File(rootDirectory, key)` unable to escape [FileStoreConfig.rootDirectory]:
 * a legal key has no absolute prefix, no `.`/`..` segment, and no backslash. Everything else here (length, control
 * characters, the temporary suffix) exists to fail with a typed error instead of an OS error or a silently
 * unreachable object.
 */
object KeyPolicy {
    /**
     * Longest allowed segment in characters. Held at or below 255 because that is the per-name limit of the
     * filesystems Android ships (`ext4`, `f2fs`).
     */
    const val MAX_SEGMENT_LENGTH: Int = 255

    /**
     * Longest allowed segment in UTF-8 bytes. The filesystem limit is on bytes, not characters, so a 200-character
     * CJK name would pass the character check and then fail at the OS boundary with `ENAMETOOLONG`; checking both
     * keeps long non-ASCII keys a [FileStoreError.InvalidKey] instead of a [FileStoreError.Io].
     */
    const val MAX_SEGMENT_BYTES: Int = 255

    private const val SEPARATOR = '/'

    /**
     * `null` when [key] is legal, otherwise a human-readable explanation of the first rule it breaks.
     *
     * @param temporarySuffix the owning [FileStore]'s suffix; a key ending with it is rejected because that name is
     * reserved for the in-flight temporary file of an atomic write.
     */
    fun invalidReason(
        key: String,
        temporarySuffix: String = FileStoreConfig.DEFAULT_TEMPORARY_SUFFIX,
    ): String? {
        if (key.isEmpty()) return "key is empty"
        if (key.startsWith(SEPARATOR)) return "key must be relative (no leading '/')"
        if (key.endsWith(SEPARATOR)) return "key must not end with '/'"
        if (key.contains("$SEPARATOR$SEPARATOR")) return "key must not contain an empty segment ('//')"
        if (temporarySuffix.isNotEmpty() && key.endsWith(temporarySuffix)) {
            return "key must not end with the temporary suffix '$temporarySuffix'"
        }
        // The root-level version marker belongs to DirectoryMigrator. `FileStore.list` already hides it, so a
        // host writing an object under that name would create something it can never enumerate — and could
        // reset a migration sequence. Reserved, not merely hidden.
        if (key == DirectoryMigrator.VERSION_FILE_NAME) {
            return "key must not be the migration version file '${DirectoryMigrator.VERSION_FILE_NAME}'"
        }
        key.split(SEPARATOR).forEach { segment ->
            when {
                segment == "." -> {
                    return "key must not contain a '.' segment"
                }

                segment == ".." -> {
                    return "key must not contain a '..' segment"
                }

                segment.length > MAX_SEGMENT_LENGTH -> {
                    return "segment is longer than $MAX_SEGMENT_LENGTH characters"
                }

                segment.toByteArray(Charsets.UTF_8).size > MAX_SEGMENT_BYTES -> {
                    return "segment is longer than $MAX_SEGMENT_BYTES bytes in UTF-8"
                }
            }
            segment.forEach { character ->
                when {
                    character == '\\' -> {
                        return "key must not contain '\\'"
                    }

                    character == '\u0000' -> {
                        return "key must not contain NUL"
                    }

                    character.code < 0x20 || character.code == 0x7F -> {
                        return "key must not contain control characters"
                    }
                }
            }
        }
        return null
    }

    fun isValid(
        key: String,
        temporarySuffix: String = FileStoreConfig.DEFAULT_TEMPORARY_SUFFIX,
    ): Boolean = invalidReason(key, temporarySuffix) == null
}
