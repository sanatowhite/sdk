package io.sanato.appkit.integrity

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The root judgement, on the JVM, with a fake device. Every case names *one* observation and
 * asserts both halves of the answer: which signal id fired, and what that adds up to. The ids are
 * part of the contract (telemetry cardinality), so a test that only checked the confidence would
 * let a rename land silently.
 */
class RootDetectorTest {
    @Test
    fun `a stock device produces no signal at all`() {
        val verdict = RootDetector.detect(Device())

        assertEquals(RootConfidence.None, verdict.confidence)
        assertTrue("a clean device must report nothing, got ${verdict.signals}", verdict.signals.isEmpty())
    }

    @Test
    fun `a su binary sitting in a common path is Suspicious`() {
        val verdict = RootDetector.detect(Device(existing = mutableSetOf("/system/xbin/su")))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("su_binary"), verdict.signalIds())
        assertTrue(
            "the detail should name the path",
            verdict.signals
                .single()
                .detail
                .contains("/system/xbin/su"),
        )
    }

    @Test
    fun `a su that actually executes as root is Strong`() {
        val verdict = RootDetector.detect(Device(existing = mutableSetOf("/system/xbin/su"), runsAsRoot = true))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertTrue("su_executable must be among ${verdict.signalIds()}", "su_executable" in verdict.signalIds())
    }

    @Test
    fun `build tags carrying test-keys is Strong`() {
        val verdict = RootDetector.detect(Device(buildTags = "test-keys,dev-keys"))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("build_tags_test_keys"), verdict.signalIds())
    }

    @Test
    fun `a writable system partition is Strong`() {
        val verdict = RootDetector.detect(Device(writable = mutableSetOf("/system")))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("system_writable"), verdict.signalIds())
    }

    @Test
    fun `ro debuggable equal to 1 is Strong`() {
        val verdict = RootDetector.detect(Device(props = mapOf("ro.debuggable" to "1")))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("debuggable_property"), verdict.signalIds())
    }

    @Test
    fun `ro secure equal to 0 is Strong`() {
        val verdict = RootDetector.detect(Device(props = mapOf("ro.secure" to "0")))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("insecure_boot"), verdict.signalIds())
    }

    @Test
    fun `an engineering build type is only Suspicious`() {
        val verdict = RootDetector.detect(Device(buildType = "userdebug"))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("build_type_non_release"), verdict.signalIds())
    }

    @Test
    fun `a magisk path on disk is Suspicious`() {
        val verdict = RootDetector.detect(Device(existing = mutableSetOf("/data/adb/magisk")))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("magisk_path"), verdict.signalIds())
    }

    @Test
    fun `a magisk name in the mount table is Suspicious`() {
        val verdict = RootDetector.detect(Device(mounts = "/dev/block/x /system/bin/magisk ext4 rw 0 0\n"))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("magisk_mount"), verdict.signalIds())
    }

    @Test
    fun `a magisk name in our own maps is Suspicious`() {
        val verdict = RootDetector.detect(Device(maps = "7f00-7f10 r-xp 0000 08:01 1 /sbin/.magisk/x\n"))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("maps_magisk"), verdict.signalIds())
    }

    @Test
    fun `frida mapped into our own process is Strong`() {
        val verdict = RootDetector.detect(Device(maps = "7f00-7f10 r-xp 0000 08:01 1 /data/local/tmp/frida-agent.so\n"))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("maps_frida"), verdict.signalIds())
    }

    @Test
    fun `xposed mapped into our own process is Strong`() {
        val verdict =
            RootDetector.detect(
                Device(maps = "7f00-7f10 r-xp 0000 08:01 1 /system/framework/XposedBridge.jar\n"),
            )

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("maps_xposed"), verdict.signalIds())
    }

    @Test
    fun `a frida binary on disk is only Suspicious`() {
        val verdict = RootDetector.detect(Device(existing = mutableSetOf("/data/local/tmp/frida-server")))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("frida_path"), verdict.signalIds())
    }

    @Test
    fun `an xposed path on disk is only Suspicious`() {
        val verdict = RootDetector.detect(Device(existing = mutableSetOf("/system/framework/XposedBridge.jar")))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("xposed_path"), verdict.signalIds())
    }

    @Test
    fun `the maps scan is case insensitive`() {
        val verdict = RootDetector.detect(Device(maps = "7f00 r-xp /data/local/tmp/FridaGadget.so"))

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("maps_frida"), verdict.signalIds())
    }

    @Test
    fun `a prober that throws is an unreadable source, not a crash`() {
        // Every read is wrapped: a probe that fails must degrade into `probe_incomplete`, because
        // `Integrity.check` promises not to throw and an exception here would take the host's
        // whole startup path with it.
        val verdict = RootDetector.detect(Device(boom = true))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertTrue("probe_incomplete must fire, got ${verdict.signalIds()}", "probe_incomplete" in verdict.signalIds())
    }

    @Test
    fun `an unreadable property table is Suspicious, not a clean bill of health`() {
        val verdict = RootDetector.detect(Device(props = null))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertEquals(listOf("probe_incomplete"), verdict.signalIds())
        assertTrue(
            "the detail must say what could not be read",
            verdict.signals
                .single()
                .detail
                .contains("properties"),
        )
    }

    @Test
    fun `an unreadable maps file is Suspicious, not a clean bill of health`() {
        val verdict = RootDetector.detect(Device(maps = null))

        assertEquals(RootConfidence.Suspicious, verdict.confidence)
        assertTrue("probe_incomplete must fire, got ${verdict.signalIds()}", "probe_incomplete" in verdict.signalIds())
    }

    @Test
    fun `Strong wins over Suspicious`() {
        val verdict =
            RootDetector.detect(
                Device(
                    existing = mutableSetOf("/data/adb/magisk"),
                    props = mapOf("ro.debuggable" to "1"),
                ),
            )

        assertEquals(RootConfidence.Strong, verdict.confidence)
        assertEquals(listOf("magisk_path", "debuggable_property"), verdict.signalIds())
    }

    @Test
    fun `an id outside the vocabulary contributes no confidence`() {
        assertEquals(RootConfidence.None, RootDetector.confidenceOf(listOf(IntegritySignal("some_future_signal", ""))))
    }
}

internal class Device(
    override val sdkInt: Int = 34,
    override val buildTags: String? = "release-keys",
    override val buildType: String? = "user",
    val props: Map<String, String>? = emptyMap(),
    val existing: MutableSet<String> = mutableSetOf(),
    val writable: MutableSet<String> = mutableSetOf(),
    val maps: String? = "",
    val mounts: String? = "",
    val runsAsRoot: Boolean = false,
    val boom: Boolean = false,
) : SystemProber {
    override fun properties(): Map<String, String>? = guarded(props)

    override fun exists(path: String): Boolean = guarded(path in existing)

    override fun isWritable(directory: String): Boolean = guarded(directory in writable)

    override fun readProcFile(path: String): String? =
        guarded(
            when (path) {
                "/proc/self/maps" -> maps
                "/proc/self/mounts" -> mounts
                else -> null
            },
        )

    override fun runsAsRoot(command: String): Boolean = guarded(runsAsRoot)

    private fun <T> guarded(value: T): T {
        if (boom) throw IllegalStateException("prober unavailable")
        return value
    }
}

internal fun RootVerdict.signalIds(): List<String> = signals.map { it.id }
