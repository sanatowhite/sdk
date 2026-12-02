package io.sanato.appkit.core.flags

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The enum names [EnumFlagTest] round-trips through the wire format. */
internal enum class Theme {
    Light,
    Dark,
}

/**
 * [EnumFlag] runs the compiler's enum through the string wire format and back. The
 * invariant that matters: an app build can be older *or* newer than the console, so
 * a name this build does not know must degrade to the default instead of throwing
 * during `get()` — a remote knob is never allowed to crash a launch.
 */
class EnumFlagTest {
    private val id = "theme"
    private val flag = EnumFlag(id, defaultValue = Theme.Light)

    @Test
    fun knownRawValueDecodesToTheConstant() =
        runTest {
            val source = FakeFlagSource()
            source.alwaysReturn(mapOf(id to FlagValue.String(Theme.Dark.name)))
            val flags = Flags(source)
            flags.refresh()

            assertEquals(Theme.Dark, flags.get(flag))
            assertTrue(flags.diagnostics.value.isEmpty())
        }

    @Test
    fun unknownRawValueFallsBackToTheDefaultAndIsReported() =
        runTest {
            val source = FakeFlagSource()
            // A constant the console knows and this build does not (or the other way round).
            source.alwaysReturn(mapOf(id to FlagValue.String("Sepia")))
            val flags = Flags(source)
            flags.refresh()

            assertEquals(Theme.Light, flags.get(flag))
            val diagnostic = flags.diagnostics.value.single()
            assertEquals(FlagDiagnosticReason.UnknownEnumValue, diagnostic.reason)
            assertEquals(Layer.Remote, diagnostic.layer)
        }

    @Test
    fun unknownRawValueInTheCacheAlsoFallsBackInsteadOfThrowing() =
        runTest {
            val cache = RecordingFlagCache(mapOf(id to FlagValue.String("Sepia")), persistWrites = false)
            val source = FakeFlagSource()
            source.alwaysReturn(emptyMap())
            val flags = Flags(source, cache)
            flags.refresh()

            assertEquals(Theme.Light, flags.get(flag))
            assertEquals(
                Layer.Cache,
                flags.diagnostics.value
                    .single()
                    .layer,
            )
        }

    @Test
    fun aNonStringValueForAnEnumIsAWrongTypeNotAnUnknownName() =
        runTest {
            val flags = Flags(source = FakeFlagSource(), config = FlagsConfig(debugOverridesEnabled = true))
            flags.isDebugBuild = { true }
            flags.setLocalOverride(id, FlagValue.Int(1))

            assertEquals(Theme.Light, flags.get(flag))
            assertEquals(
                FlagDiagnosticReason.WrongType,
                flags.diagnostics.value
                    .single()
                    .reason,
            )
        }
}
