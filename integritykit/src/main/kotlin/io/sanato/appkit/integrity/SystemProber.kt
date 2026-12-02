package io.sanato.appkit.integrity

/**
 * The seam between "what the device looks like" and "what that means".
 *
 * Root detection is a pile of file/property/memory reads, and none of them can be made
 * deterministic on a device you do not control. Splitting the reads out is therefore the only way
 * the *judgement* (which observation maps to which [RootConfidence]) can be tested at all: the
 * tests drive a fake implementation, production drives [AndroidSystemProber].
 *
 * Every method that can fail says so with `null` instead of an empty value, because "the property
 * table was unreadable" and "the property table says nothing" are different facts and only one of
 * them is evidence of anything.
 */
public interface SystemProber {
    /** `Build.VERSION.SDK_INT`. Present so a signal can be API-gated without reading `Build`. */
    public val sdkInt: Int

    /** `Build.TAGS`, e.g. `release-keys` or `test-keys`. */
    public val buildTags: String?

    /** `Build.TYPE`, e.g. `user`, `userdebug`, `eng`. */
    public val buildType: String?

    /** The whole property table, or `null` when it could not be read. */
    public fun properties(): Map<String, String>?

    /** Whether [path] exists (and is readable as a file/directory). A plain `false` is definitive. */
    public fun exists(path: String): Boolean

    /** Whether this process can write to [directory]. A plain `false` is definitive. */
    public fun isWritable(directory: String): Boolean

    /** Content of a `/proc` file (e.g. `/proc/self/maps`), or `null` when it could not be read. */
    public fun readProcFile(path: String): String?

    /** Whether [command] ran and reported root (`uid=0`). `false` when it did not or was refused. */
    public fun runsAsRoot(command: String): Boolean
}
