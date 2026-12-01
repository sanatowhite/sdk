package io.sanato.appkit.core.flags

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/**
 * [Flags.refresh] and its staleness gate. The invariants: a successful fetch is
 * persisted and becomes visible; a failed one changes nothing at all; the throttle
 * is measured with the injected clock and a backwards clock jump cannot wedge it.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class FlagsRefreshTest {
    private val id = "sample_bool"
    private val flag = BoolFlag(id, defaultValue = false)
    private val clock = FakeClock(now = 1_000L)

    private fun flagsWith(
        source: FakeFlagSource,
        cache: FlagCache = RecordingFlagCache(),
        config: FlagsConfig = FlagsConfig(),
    ) = Flags(source = source, cache = cache, config = config, clock = clock::now)

    @Test
    fun refreshWritesTheCacheAndFlipsTheEffectiveMap() =
        runTest {
            val cache = RecordingFlagCache()
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, cache)

            assertFalse("default before any refresh", flags.get(flag))

            val outcome = flags.refresh().requireSuccess()

            assertTrue(outcome.updated)
            assertEquals(Layer.Remote, outcome.layer)
            assertEquals(1_000L, outcome.fetchedAtMillis)
            assertTrue(flags.get(flag))
            assertEquals(mapOf(id to FlagValue.Bool(true)), cache.writes.last())
            assertEquals(mapOf(id to FlagValue.Bool(true)), flags.observe().value)
        }

    /**
     * Run against [NoFlagCache] on purpose: with a cache layer in play it would
     * rescue the value on its own, and the test could not tell "the remote snapshot
     * was kept" from "the remote snapshot was blanked".
     */
    @Test
    fun failedRefreshKeepsEveryValueExactlyAsItWas() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, NoFlagCache())
            flags.refresh()
            val before = flags.observe().value
            assertEquals(mapOf(id to FlagValue.Bool(true)), before)

            source.alwaysFail(IOException("offline"))
            val failure = flags.refresh().requireFailure()

            assertTrue(failure is IOException)
            assertEquals("a failed refresh must never blank the flags", before, flags.observe().value)
            assertTrue(flags.get(flag))
            assertEquals(2, source.calls)
        }

    @Test
    fun failedRefreshDoesNotRewriteTheStore() =
        runTest {
            val cache = RecordingFlagCache()
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, cache)
            flags.refresh()

            source.alwaysFail(IOException("offline"))
            flags.refresh()

            assertEquals("the store was not rewritten", 1, cache.writes.size)
        }

    @Test
    fun aStoreThatSuddenlyReadsEmptyDoesNotBlankTheFlagsOnAFailedRefresh() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Bool(true)), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysFail(IOException("offline"))
            val flags = flagsWith(source, cache)
            flags.refresh()
            assertTrue("the cache layer serves while the remote is dead", flags.get(flag))

            cache.stored = emptyMap()
            flags.refresh()

            assertTrue(flags.get(flag))
        }

    @Test
    fun theSecondSourceIsUsedWhenTheFirstFails() =
        runTest {
            val broken = FakeFlagSource()
            broken.alwaysFail(IOException("offline"))
            val bundled = FakeFlagSource()
            bundled.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = Flags(listOf(broken, bundled), RecordingFlagCache())

            flags.refresh().requireSuccess()

            assertTrue(flags.get(flag))
        }

    @Test
    fun aThrowingSourceIsTreatedExactlyLikeAFailedOne() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Bool(true)), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, cache)
            flags.refresh()
            val before = flags.observe().value

            source.onFetch = { throw IllegalStateException("vendor SDK blew up") }
            val failure = flags.refresh().requireFailure()

            assertTrue("the exception must not reach the caller", failure is IllegalStateException)
            assertEquals(before, flags.observe().value)
            assertTrue("the cached value still serves", flags.get(flag))
        }

    @Test
    fun refreshIfStaleThrottlesInsideTheWindow() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, config = FlagsConfig(minimumRefreshIntervalMillis = 5_000))

            assertTrue(flags.refreshIfStale().requireSuccess().updated)

            clock.advanceBy(4_999)
            val throttled = flags.refreshIfStale().requireSuccess()

            assertFalse(throttled.updated)
            assertEquals(Layer.Remote, throttled.layer)
            assertEquals("the throttled call answers with the snapshot it reused", 1_000L, throttled.fetchedAtMillis)
            assertEquals(1, source.calls)
        }

    @Test
    fun refreshIfStaleRefreshesOnceTheWindowHasPassed() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, config = FlagsConfig(minimumRefreshIntervalMillis = 5_000))
            flags.refreshIfStale()

            clock.advanceBy(5_000)

            assertTrue(flags.refreshIfStale().requireSuccess().updated)
            assertEquals(2, source.calls)
        }

    @Test
    fun aBackwardsClockJumpStillAllowsARefresh() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source, config = FlagsConfig(minimumRefreshIntervalMillis = 5_000))
            flags.refreshIfStale()

            clock.advanceBy(-60_000)

            assertTrue("a snapshot from the future is not 'fresh'", flags.refreshIfStale().requireSuccess().updated)
            assertEquals(2, source.calls)
        }

    @Test
    fun refreshIfStaleWithoutAWindowAlwaysRefreshes() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = flagsWith(source)

            flags.refreshIfStale()
            flags.refreshIfStale()

            assertEquals(2, source.calls)
        }

    @Test
    fun concurrentRefreshesLeaveOneConsistentSnapshotAndNeverWriteAPartialMap() =
        runTest {
            val snapshot = mapOf(id to FlagValue.Bool(true), "sample_other" to FlagValue.Int(7))
            val cache = RecordingFlagCache()
            val source =
                FakeFlagSource {
                    // Park here, so the other refreshes are certainly queued behind this one.
                    delay(1)
                    AppResult.Success(snapshot)
                }
            val flags = flagsWith(source, cache)

            repeat(8) { launch { flags.refresh() } }
            advanceUntilIdle()

            assertEquals(8, source.calls)
            assertEquals("refreshes must be single-flight, not interleaved", 1, source.maxConcurrentFetches)
            assertEquals(8, cache.writes.size)
            cache.writes.forEach { written ->
                assertEquals("a write must carry the whole snapshot", snapshot, written)
            }
            assertEquals("what the store holds and what the app reads agree", cache.stored, flags.observe().value)
            assertEquals(snapshot, flags.observe().value)
        }

    @Test
    fun anEmptyStateReadsDefaults() =
        runTest {
            val flags = Flags()

            assertEquals(0, flags.get(IntFlag("anything", defaultValue = 0)))
            assertTrue(flags.refresh().requireFailure() is FlagsError.NoSource)
        }

    @Test
    fun aSourceReturningAnEmptyMapReadsDefaults() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Bool(true)), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(emptyMap())
            val flags = flagsWith(source, cache)

            val outcome = flags.refresh().requireSuccess()

            assertEquals("the cache still serves the one flag it knows", Layer.Cache, outcome.layer)
            assertTrue("the empty snapshot is what got persisted", cache.writes.last().isEmpty())

            val empty = Flags(FakeFlagSource(), RecordingFlagCache())

            assertEquals(Layer.Defaults, empty.refresh().requireSuccess().layer)
            assertFalse(empty.get(flag))
        }
}
