package io.sanato.appkit.core.flags

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

/**
 * A layer value of the wrong type is *skipped*, never coerced and never fatal —
 * and the skip is recorded, because a silent fall-through is indistinguishable from
 * a deliberate default when you are staring at a debug screen.
 */
class FlagDiagnosticsTest {
    private val id = "sample_int"
    private val flag = IntFlag(id, defaultValue = 4)

    @Test
    fun wronglyTypedRemoteValueFallsThroughToCacheAndIsReported() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.Int(3)), persistWrites = false)
            val source = FakeFlagSource()
            // The console stored a string where the app declares an Int.
            source.alwaysReturn(mapOf(id to FlagValue.String("2")))
            val flags = Flags(source, cache)

            flags.refresh()

            assertEquals("cache answers, the string is not parsed into 2", 3, flags.get(flag))
            val diagnostic = flags.diagnostics.value.single()
            assertEquals(id, diagnostic.flagId)
            assertEquals(Layer.Remote, diagnostic.layer)
            assertEquals(FlagDiagnosticReason.WrongType, diagnostic.reason)
            assertEquals(FlagValue.String("2"), diagnostic.rawValue)
        }

    @Test
    fun wronglyTypedValuesInEveryLayerFallToTheDefault() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.String("three")), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Bool(true)))
            val flags = Flags(source, cache, FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            flags.refresh()
            flags.setLocalOverride(id, FlagValue.Bool(false))

            assertEquals(4, flags.get(flag))
            assertEquals(
                setOf(Layer.LocalOverride, Layer.Remote, Layer.Cache),
                flags.diagnostics.value
                    .map { it.layer }
                    .toSet(),
            )
        }

    @Test
    fun aLayerThatStartsDecodingAgainDropsItsOwnDiagnostic() =
        runTest {
            val flags = Flags(source = FakeFlagSource(), config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            flags.setLocalOverride(id, FlagValue.String("not an int"))
            assertEquals(4, flags.get(flag))
            assertTrue(flags.diagnostics.value.any { it.layer == Layer.LocalOverride })

            flags.setLocalOverride(id, FlagValue.Int(1))

            assertEquals(1, flags.get(flag))
            assertFalse(flags.diagnostics.value.any { it.layer == Layer.LocalOverride })
        }

    @Test
    fun repeatedReadsOfTheSameBadValueKeepOneEntry() =
        runTest {
            val flags = Flags(source = FakeFlagSource(), config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            flags.setLocalOverride(id, FlagValue.Bool(true))

            repeat(5) { assertEquals(4, flags.get(flag)) }

            assertEquals(1, flags.diagnostics.value.size)
        }

    @Test
    fun diagnosticsStayBoundedEvenWithManyDistinctFlags() =
        runTest {
            val flags = Flags(source = FakeFlagSource(), config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            repeat(100) { index ->
                flags.setLocalOverride("flag_$index", FlagValue.Bool(true))
                assertEquals(0, flags.get(IntFlag("flag_$index", defaultValue = 0)))
            }

            assertTrue(flags.diagnostics.value.size <= 32)
            assertEquals(
                "flag_99",
                flags.diagnostics.value
                    .first()
                    .flagId,
            )
        }

    @Test
    fun wrongTypeNeverThrowsAndIsNeverCoerced() =
        runTest {
            val flags = Flags(source = FakeFlagSource(), config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            val cases: List<Triple<Flag<*>, FlagValue, Any>> =
                listOf(
                    Triple(BoolFlag("b", defaultValue = false), FlagValue.String("true"), false),
                    // "1" must not become the int 1 — a coercion here would be a
                    // silent data-integrity bug, not a convenience.
                    Triple(IntFlag("i", defaultValue = 0), FlagValue.String("1"), 0),
                    Triple(StringFlag("s", defaultValue = "default"), FlagValue.Int(5), "default"),
                    Triple(EnumFlag("e", defaultValue = Theme.Light), FlagValue.Int(1), Theme.Light),
                )

            for ((flag, wrongValue, fallback) in cases) {
                flags.setLocalOverride(flag.id, wrongValue)
                assertEquals("${flag.id} must answer its default", fallback, flags.get(flag))
                assertEquals(
                    FlagDiagnosticReason.WrongType,
                    flags.diagnostics.value
                        .first()
                        .reason,
                )
            }
        }

    @Test
    fun cacheReadFailureDoesNotFailTheRefresh() =
        runTest {
            val cache = RecordingFlagCache()
            cache.readFailure = IOException("corrupt snapshot")
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Int(2)))
            val flags = Flags(source, cache)

            flags.refresh().requireSuccess()
            assertEquals(2, flags.get(flag))
        }

    @Test
    fun cacheWriteFailureDoesNotFailTheRefresh() =
        runTest {
            val cache = RecordingFlagCache()
            cache.writeFailure = IOException("disk full")
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.Int(2)))
            val flags = Flags(source, cache)

            assertTrue(flags.refresh().requireSuccess().updated)
            assertEquals("values are already in memory", 2, flags.get(flag))
        }
}
