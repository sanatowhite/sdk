package io.sanato.appkit.core.flags

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/**
 * [Flags.observe] is the "re-render on flag change" stream. The invariant that
 * matters for a UI: a subscriber gets a value *immediately*, before any refresh has
 * ever run, so a screen can collect it in `LaunchedEffect` without a null/loading
 * branch — and it gets a new value on every refresh and every override change.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class FlagsObserveTest {
    private val id = "sample_bool"
    private val flag = BoolFlag(id, defaultValue = false)

    @Test
    fun observeEmitsTheCurrentMapImmediatelyOnSubscribe() =
        runTest {
            val flags = Flags(source = FakeFlagSource())

            // withTimeout runs on this test's virtual clock, so a flow that needed a
            // refresh/scheduler kick would time out instead of hanging the test.
            val first = withTimeout(1_000) { flags.observe().first() }

            assertEquals(emptyMap<String, FlagValue>(), first)
        }

    @Test
    fun observeEmitsAgainAfterARefreshAndAfterAnOverride() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = Flags(source = source, config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            val emitted = mutableListOf<Map<String, FlagValue>>()
            val collection = backgroundScope.launch { flags.observe().toList(emitted) }

            runCurrent()
            assertEquals(listOf(emptyMap<String, FlagValue>()), emitted)

            flags.refresh()
            runCurrent()
            assertEquals(mapOf(id to FlagValue.Bool(true)), emitted.last())
            assertEquals("a change, not a re-emitted duplicate of the empty map", 2, emitted.size)

            flags.setLocalOverride(id, FlagValue.Bool(false))
            runCurrent()
            assertEquals(mapOf(id to FlagValue.Bool(false)), emitted.last())

            flags.clearAllLocalOverrides()
            runCurrent()
            assertEquals("clearing the override publishes the remote value again", 4, emitted.size)

            collection.cancel()
        }

    @Test
    fun observeAndGetAgreeAfterAFailedRefresh() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = Flags(source = source)
            flags.refresh()

            source.alwaysFail(IOException("offline"))
            flags.refresh()

            assertEquals(mapOf(id to FlagValue.Bool(true)), flags.observe().value)
            assertTrue(flags.get(flag))
        }
}
