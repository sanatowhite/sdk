package io.sanato.appkit.core.files

/**
 * Everything `:core-files` reports through `AppResult.Failure`.
 *
 * Hosts are expected to branch on these types (retry on [Io], treat [NotFound] as "nothing stored yet",
 * refuse to start on [NewerSchema]) instead of matching exception messages, so every subclass is a stable,
 * documented case rather than an implementation detail of the call site that threw it.
 */
sealed class FileStoreError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    /**
     * The key is not a legal object key. [reason] is the same explanation [KeyPolicy.invalidReason] returns,
     * so a host can surface one wording for both "I checked before calling" and "the write was refused".
     */
    class InvalidKey(
        val key: String,
        val reason: String,
    ) : FileStoreError("Invalid key '$key': $reason")

    class NotFound(
        val key: String,
    ) : FileStoreError("No object is stored under key '$key'")

    /**
     * Rejected before a single byte was written: an oversized value never replaces the previous value and never
     * leaves a temporary file behind.
     */
    class TooLarge(
        val key: String,
        val limit: Long,
        val actual: Long,
    ) : FileStoreError("Object '$key' is $actual bytes, above the configured limit of $limit bytes")

    /**
     * The payload on disk is at [found] and this reader is at [expected], and no usable migration hook could
     * lift it. The on-disk payload is left untouched.
     */
    class SchemaMismatch(
        val found: Int,
        val expected: Int,
    ) : FileStoreError(
            "Payload schema version $found cannot be read as version $expected (no migration produced a usable payload)",
        )

    /**
     * A [Migration] failed. [step] is the `toVersion` that was not reached, which is what the migration log should
     * name; the version file still holds the previous step's version, so the next [DirectoryMigrator.run] retries it.
     */
    class MigrationFailed(
        val step: Int,
        cause: Throwable? = null,
    ) : FileStoreError("Migration step to version $step failed", cause)

    /**
     * The directory was written by a build that knows a newer format than this one. Never fall through to decoding:
     * an old build that rewrote the data would corrupt an install that was only temporarily downgraded.
     */
    class NewerSchema(
        val found: Int,
        val supported: Int,
    ) : FileStoreError(
            "On-disk schema version $found is newer than the highest version this build supports ($supported)",
        )

    /**
     * The bytes on disk are not the JSON envelope they claim to be, or they do not match the registered type.
     * Deleting the object (or re-deriving it from its source of truth) is the only recovery; retrying will not help.
     */
    class Corrupt(
        val key: String,
        cause: Throwable? = null,
    ) : FileStoreError("Payload under key '$key' is corrupt or not valid JSON", cause)

    class Io(
        cause: Throwable,
    ) : FileStoreError("I/O failure: ${cause.message ?: cause::class.java.simpleName}", cause)
}
