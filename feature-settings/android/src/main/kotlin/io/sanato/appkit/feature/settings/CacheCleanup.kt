package io.sanato.appkit.feature.settings

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import java.io.File

/**
 * The built-in "clear cache" action behind the settings screen's 清除缓存 row.
 *
 * The old implementation ran `context.cacheDir.deleteRecursively()` straight from a
 * `Modifier.clickable { … }` lambda, i.e. a full recursive filesystem walk on the main
 * thread — with any real amount of cache that is an ANR waiting to happen. It also
 * removed the `cacheDir` directory *itself*, not just its contents, so any component
 * that had already resolved that path afterwards failed with `FileNotFound`.
 *
 * Deletion is therefore dispatched to [dispatcher] (production: [Dispatchers.IO]) and
 * only the children of [cacheDir] are removed. [dispatcher] is purely a test seam —
 * [CacheCleanupTest] asserts the walk is dispatched rather than executed inline.
 *
 * Deliberately not special-casing `.part`/`.meta` scratch files: their names are agreed
 * on outside this module (`:downloadkit` writes its own), and deleting them here is
 * exactly what the previous implementation did. Keeping the root directory is the part
 * that made an in-place delete unsafe.
 */
internal fun clearCacheAsync(
    scope: CoroutineScope,
    cacheDir: File,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
): Job =
    scope.launch(dispatcher) {
        cacheDir.listFiles()?.forEach { child -> child.deleteRecursively() }
    }
