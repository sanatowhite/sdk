package io.sanato.appkit.download

import io.sanato.appkit.download.store.FileNamePolicy
import java.io.File

/**
 * What to download. [id] is *not* part of this type — [Downloader.enqueue]
 * derives a stable id from [url] + [fileName] (see `taskIdFor` in
 * `store/TaskStore.kt`) so that calling `enqueue` again with an
 * equivalent request — e.g. after a process restart — resumes the same
 * on-disk task instead of starting a duplicate download.
 *
 * [fileName] is validated at construction (`IllegalArgumentException`): it is a
 * *file name*, not a path, and `"../x"` must fail at the call site rather than
 * becoming a write outside the target directory. The rule is
 * `store/FileNamePolicy.kt` — no separators, no `.`/`..`, no control characters,
 * not blank, at most 255 characters. A caller that wants a subdirectory sets
 * [destDir] instead.
 */
data class DownloadRequest(
    val url: String,
    val fileName: String,
    /** `null` means "use [DownloadConfig.downloadDir]". */
    val destDir: File? = null,
    /** Optional integrity check, verified after the transfer completes. */
    val sha256: String? = null,
    val headers: Map<String, String> = emptyMap(),
    val allowMetered: Boolean = true,
    /** Higher runs first; ties broken by enqueue order. */
    val priority: Int = 0,
) {
    init {
        FileNamePolicy.require(fileName)
    }
}
