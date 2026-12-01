package io.sanato.appkit.core.files

import java.io.File

/**
 * @param rootDirectory the only directory a [FileStore] may ever touch. Every key is resolved relative to it, and
 * [KeyPolicy] is what makes that guarantee hold — there is no second, weaker traversal check anywhere else.
 * @param temporarySuffix appended to the temporary file an atomic write creates next to its destination. Keys
 * ending with it are rejected (a temp file must never be addressable as an object) and `list`/`purgeStaleTemporaries`
 * use it to recognise leftovers. Must not be empty and must not contain `/`.
 * @param fsyncOnWrite whether to `fsync` the temporary file before renaming it over the destination. Turning this off
 * keeps atomicity (a reader still never sees a half-written value) but loses durability: after a power cut the
 * rename may be visible while the bytes it points at are not. Default is on because these are user-visible settings,
 * not a cache. Note the parent directory is not fsynced, so the rename itself is not guaranteed durable on every
 * filesystem.
 * @param maxObjectBytes hard ceiling per object, checked against the caller's byte array *before* the temporary file
 * is even created. `null` means no ceiling.
 */
data class FileStoreConfig(
    val rootDirectory: File,
    val temporarySuffix: String = DEFAULT_TEMPORARY_SUFFIX,
    val fsyncOnWrite: Boolean = true,
    val maxObjectBytes: Long? = null,
) {
    init {
        require(temporarySuffix.isNotEmpty()) { "temporarySuffix must not be empty" }
        require('/' !in temporarySuffix) { "temporarySuffix must not contain '/'" }
    }

    companion object {
        const val DEFAULT_TEMPORARY_SUFFIX: String = ".tmp"
    }
}
