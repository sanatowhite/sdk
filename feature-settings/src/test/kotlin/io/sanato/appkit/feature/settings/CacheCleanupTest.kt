package io.sanato.appkit.feature.settings

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * The regression pin for "clear cache deletes the whole cache dir recursively on the
 * main thread" (previously `Modifier.clickable { context.cacheDir.deleteRecursively() }`).
 *
 * What is pinned: the walk is *dispatched*, never executed in the caller's execution
 * context (production caller = the composition/main thread), and the cache directory
 * itself survives so components that resolved that path keep working.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class CacheCleanupTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun cacheWithStuff(): File =
        tmp.newFolder("cache").also { cache ->
            File(cache, "logs/a.bin").apply {
                parentFile!!.mkdirs()
                writeBytes(ByteArray(8) { 1 })
            }
            File(cache, "sub/deeper/b.bin").apply {
                parentFile!!.mkdirs()
                writeBytes(ByteArray(8) { 2 })
            }
        }

    @Test
    fun `the deletion is dispatched to the given dispatcher, not run in the caller's context`() =
        runTest {
            val cache = cacheWithStuff()
            // An Unconfined caller stands in for "the click handler on the main thread": a
            // `launch` without an explicit dispatcher runs *right here, inline* — which is
            // exactly the old `Modifier.clickable { context.cacheDir.deleteRecursively() }`.
            val callerScope = CoroutineScope(Dispatchers.Unconfined)

            clearCacheAsync(callerScope, cache, StandardTestDispatcher(testScheduler))

            assertTrue("the walk must not run in the caller's context", File(cache, "logs/a.bin").exists())

            advanceUntilIdle()

            assertTrue("logs/a.bin must be gone", File(cache, "logs/a.bin").let { !it.exists() })
            assertTrue("sub/deeper/b.bin must be gone", File(cache, "sub/deeper/b.bin").let { !it.exists() })
            assertTrue("the cache dir itself must survive", cache.isDirectory)
        }

    /**
     * The default dispatcher path. No `Dispatchers.setMain` is installed anywhere in this
     * class, so in a plain JVM unit test `Dispatchers.Main` is *unavailable* — if the
     * built-in implementation still ran on the main dispatcher, this test would throw
     * instead of succeeding.
     */
    @Test
    fun `the default implementation works without a main dispatcher`() =
        runTest {
            val cache = cacheWithStuff()

            clearCacheAsync(scope = backgroundScope, cacheDir = cache).join()

            assertTrue("logs/a.bin must be gone", File(cache, "logs/a.bin").let { !it.exists() })
            assertTrue("sub must be gone", File(cache, "sub").let { !it.exists() })
            assertTrue("the cache dir itself must survive", cache.isDirectory)
        }
}
