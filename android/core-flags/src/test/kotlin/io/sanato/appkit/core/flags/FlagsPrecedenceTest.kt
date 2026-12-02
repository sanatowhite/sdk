package io.sanato.appkit.core.flags

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The precedence matrix of [Flags.get]: local override > remote > cache > default,
 * with a distinct value per layer so "which layer answered" is never ambiguous.
 */
class FlagsPrecedenceTest {
    private val id = "sample_int"
    private val flag = IntFlag(id, defaultValue = 4, description = "one distinct value per layer")

    @Test
    fun localOverrideWinsOverRemoteCacheAndDefault() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Int(3)), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Int(2)))
            val flags = Flags(source, cache, FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            flags.refresh()
            assertEquals("remote beats cache", 2, flags.get(flag))

            flags.setLocalOverride(id, FlagValue.Int(1)).requireSuccess()
            assertEquals("override beats remote", 1, flags.get(flag))

            flags.clearAllLocalOverrides()
            assertEquals("clearing the override falls back to remote", 2, flags.get(flag))
        }

    @Test
    fun cacheAnswersWhenRemoteHasNoEntryForTheFlag() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Int(3)), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(emptyMap())
            val flags = Flags(source, cache)

            flags.refresh()

            assertEquals(3, flags.get(flag))
        }

    @Test
    fun defaultAnswersWhenNoLayerHasTheFlag() =
        runTest {
            val flags = Flags(FakeFlagSource())

            assertEquals(4, flags.get(flag))
        }

    @Test
    fun localOverrideIsUnreachableAndRejectedWhenDebugOverridesAreDisabled() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Int(2)))
            val flags = Flags(source, RecordingFlagCache(), FlagsConfig(debugOverridesEnabled = false))
            flags.refresh()

            val error = flags.setLocalOverride(id, FlagValue.Int(1)).requireFailure()

            assertTrue(error is FlagsError.LocalOverridesDisabled)
            assertEquals("nothing changed", 2, flags.get(flag))
            assertTrue(flags.describeOverrides().isEmpty())
            assertTrue(flags.clearLocalOverride(id).requireFailure() is FlagsError.LocalOverridesDisabled)
            assertTrue(flags.clearAllLocalOverrides().requireFailure() is FlagsError.LocalOverridesDisabled)
        }

    @Test
    fun describeOverridesReportsExactlyWhatWasPinned() =
        runTest {
            val flags =
                Flags(
                    source = FakeFlagSource(),
                    config = FlagsConfig(debugOverridesEnabled = true),
                ).also { it.isDebugBuild = { true } }

            flags.setLocalOverride("a", FlagValue.Bool(true))
            flags.setLocalOverride("b", FlagValue.String("dark"))
            assertEquals(
                mapOf("a" to FlagValue.Bool(true), "b" to FlagValue.String("dark")),
                flags.describeOverrides(),
            )

            flags.clearLocalOverride("a")
            assertEquals(mapOf("b" to FlagValue.String("dark")), flags.describeOverrides())
        }

    // ── release-safety gate ──────────────────────────────────────────────

    @Test
    fun releaseBuildCannotHonourALocalOverride() {
        // The point of this gate: `debugOverridesEnabled = true` alone must not be enough.
        // A host that leaves a debug panel wired into `src/main`, or a variant that forgets
        // to flip the boolean, would otherwise let anyone who can reach that panel rewrite
        // remote-controlled behaviour — which is the one thing :core-flags exists to prevent.
        val releaseBuild = Flags(config = FlagsConfig(debugOverridesEnabled = true))
        releaseBuild.isDebugBuild = { false }

        val result = releaseBuild.setLocalOverride(id, FlagValue.Int(99))
        assertTrue("setLocalOverride must fail in a release build", result is AppResult.Failure)
        assertEquals("the override must not be readable", 4, releaseBuild.get(flag))
    }

    @Test
    fun debugBuildStillHonoursALocalOverride() {
        // Positive control for the test above: without it, deleting the override layer
        // altogether would make the release test pass too.
        val debugBuild = Flags(config = FlagsConfig(debugOverridesEnabled = true))
        debugBuild.isDebugBuild = { true }

        debugBuild.setLocalOverride(id, FlagValue.Int(99))
        assertEquals(99, debugBuild.get(flag))
    }

    @Test
    fun theGateDefaultsToRefusingOverrides() {
        // A host that upgrades without wiring `isDebugBuild` must land on the safe side.
        val notWired = Flags(config = FlagsConfig(debugOverridesEnabled = true))
        // deliberately not wired
        assertTrue(notWired.setLocalOverride(id, FlagValue.Int(99)) is AppResult.Failure)
    }
}
