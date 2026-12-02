package io.sanato.appkit.integrity

/** The root half of an [IntegrityReport]: the signals that fired and what they add up to. */
public data class RootVerdict(
    val confidence: RootConfidence,
    val signals: List<IntegritySignal>,
)

/**
 * Turns [SystemProber] observations into a [RootVerdict]. Pure: same inputs, same output, no
 * Android API touched, no state — which is why the whole judgement is unit-tested on the JVM.
 *
 * ## Why each signal sits where it does
 *
 * The split is not "how root-looking is this" but **"could a stock retail device show this by
 * itself"**:
 *
 * - [RootConfidence.Strong] — a fact a stock, locked-down device cannot produce. Executing `su` and
 *   getting uid 0, a `/system` this process can write to, `ro.debuggable=1` / `ro.secure=0` (retail
 *   builds ship 0/1), a build signed with `test-keys` (no OEM ships a production device like that),
 *   or frida/xposed code mapped into **our own** address space (we never load those).
 * - [RootConfidence.Suspicious] — one observation a rooted device would produce, but which either
 *   has a benign explanation or is trivially hideable, so on its own it must not brand the app.
 *   A `su` binary on disk (some OEM images and dev units ship one), an `eng`/`userdebug` build (a dev
 *   device), a Magisk path or mount name (hideable by Shamiko, and absent ≠ not rooted), a stale
 *   frida/xposed artifact in `/data/local/tmp`.
 *
 * Note the asymmetry that makes this honest: a **hidden** root looks like [RootConfidence.None],
 * never like a false accusation. That is the correct direction for a signal whose consumer is an
 * analytics dashboard and not a kill switch.
 */
public object RootDetector {
    private val SU_PATHS =
        listOf(
            "/system/bin/su",
            "/system/xbin/su",
            "/system/sbin/su",
            "/sbin/su",
            "/su/bin/su",
            "/vendor/bin/su",
            "/data/local/su",
            "/data/local/bin/su",
            "/data/local/xbin/su",
        )

    private val MAGISK_PATHS =
        listOf(
            "/data/adb/magisk",
            "/data/adb/magisk.img",
            "/data/adb/modules",
            "/sbin/.magisk",
            "/debug_ramdisk/magisk",
            "/init.magisk.rc",
        )

    private val FRIDA_PATHS =
        listOf(
            "/data/local/tmp/frida-server",
            "/data/local/tmp/re.frida.server",
            "/data/local/tmp/frida-gadget.so",
        )

    private val XPOSED_PATHS =
        listOf(
            "/system/framework/XposedBridge.jar",
            "/system/lib/libxposed_art.so",
            "/system/lib64/libxposed_art.so",
            "/data/adb/lspd",
        )

    /** Every id [detect] can emit, with the confidence it contributes. Closed vocabulary. */
    private val SIGNAL_CONFIDENCE: Map<String, RootConfidence> =
        mapOf(
            // Strong: impossible on a stock, non-debuggable retail build, or code in our own process.
            "su_executable" to RootConfidence.Strong,
            "system_writable" to RootConfidence.Strong,
            "debuggable_property" to RootConfidence.Strong,
            "insecure_boot" to RootConfidence.Strong,
            "build_tags_test_keys" to RootConfidence.Strong,
            "maps_frida" to RootConfidence.Strong,
            "maps_xposed" to RootConfidence.Strong,
            // Suspicious: benign explanations open, or trivially hideable, so not a verdict alone.
            "su_binary" to RootConfidence.Suspicious,
            "magisk_path" to RootConfidence.Suspicious,
            "magisk_mount" to RootConfidence.Suspicious,
            "maps_magisk" to RootConfidence.Suspicious,
            "frida_path" to RootConfidence.Suspicious,
            "xposed_path" to RootConfidence.Suspicious,
            "build_type_non_release" to RootConfidence.Suspicious,
            // An unreadable source is not a clean bill of health (fail-closed, per the module's rules).
            PROBE_INCOMPLETE to RootConfidence.Suspicious,
        )

    public fun detect(prober: SystemProber): RootVerdict {
        val signals = mutableListOf<IntegritySignal>()
        val unreadable = mutableListOf<String>()

        fun exists(path: String): Boolean = runCatching { prober.exists(path) }.getOrDefault(false)

        fun isWritable(directory: String): Boolean = runCatching { prober.isWritable(directory) }.getOrDefault(false)

        fun runsAsRoot(command: String): Boolean = runCatching { prober.runsAsRoot(command) }.getOrDefault(false)

        fun read(path: String): String? = runCatching { prober.readProcFile(path) }.getOrNull()

        val properties = runCatching { prober.properties() }.getOrNull()
        if (properties == null) unreadable += "properties"

        fun property(name: String): String? = properties?.get(name)?.trim()?.ifEmpty { null }

        SU_PATHS.firstOrNull(::exists)?.let { signals += IntegritySignal("su_binary", "found $it") }
        if (runsAsRoot(SU_COMMAND)) {
            signals += IntegritySignal("su_executable", "`$SU_COMMAND` returned uid 0")
        }

        MAGISK_PATHS.firstOrNull(::exists)?.let { signals += IntegritySignal("magisk_path", "found $it") }
        FRIDA_PATHS.firstOrNull(::exists)?.let { signals += IntegritySignal("frida_path", "found $it") }
        XPOSED_PATHS.firstOrNull(::exists)?.let { signals += IntegritySignal("xposed_path", "found $it") }

        val mounts = read(MOUNTS)
        if (mounts == null) {
            unreadable += MOUNTS
        } else if (mounts.contains(MAGISK, ignoreCase = true)) {
            signals += IntegritySignal("magisk_mount", "$MOUNTS mentions magisk")
        }

        val maps = read(MAPS)
        if (maps == null) {
            unreadable += MAPS
        } else {
            // One pass, three needles: this file is tens of thousands of lines.
            val mapped =
                maps
                    .lineSequence()
                    .map { it.lowercase() }
                    .filter { line -> NEEDLES.any { line.contains(it) } }
                    .flatMap { line -> NEEDLES.asSequence().filter { line.contains(it) } }
                    .toSet()
            if (FRIDA in mapped) signals += IntegritySignal("maps_frida", "$MAPS mentions frida")
            if (XPOSED in mapped) signals += IntegritySignal("maps_xposed", "$MAPS mentions xposed")
            if (MAGISK in mapped) signals += IntegritySignal("maps_magisk", "$MAPS mentions magisk")
        }

        if (prober.buildTags?.contains(TEST_KEYS, ignoreCase = true) == true) {
            signals += IntegritySignal("build_tags_test_keys", "Build.TAGS=${prober.buildTags}")
        }
        val buildType = prober.buildType?.lowercase()
        if (buildType != null && buildType in NON_RELEASE_BUILD_TYPES) {
            signals += IntegritySignal("build_type_non_release", "Build.TYPE=$buildType")
        }

        if (SYSTEM_PARTITIONS.any(::isWritable)) {
            signals += IntegritySignal("system_writable", "/system is writable by this process")
        }
        if (property(DEBUGGABLE_PROPERTY) == "1") {
            signals += IntegritySignal("debuggable_property", "$DEBUGGABLE_PROPERTY=1")
        }
        if (property(SECURE_PROPERTY) == "0") {
            signals += IntegritySignal("insecure_boot", "$SECURE_PROPERTY=0")
        }

        if (unreadable.isNotEmpty()) {
            signals += IntegritySignal(PROBE_INCOMPLETE, "could not read ${unreadable.joinToString(" ")}")
        }

        return RootVerdict(confidence = confidenceOf(signals), signals = signals)
    }

    /**
     * The rule with no judgement in it: [RootConfidence.Strong] if any signal is Strong, else
     * [RootConfidence.Suspicious] if any is Suspicious, else [RootConfidence.None].
     *
     * An id that is not in the vocabulary contributes nothing — a future producer adding a signal
     * must add it to the table in the same change, and until it does, the signal cannot silently
     * raise a confidence nobody reviewed.
     */
    public fun confidenceOf(signals: List<IntegritySignal>): RootConfidence {
        val contributions = signals.mapNotNull { SIGNAL_CONFIDENCE[it.id] }
        return when {
            contributions.contains(RootConfidence.Strong) -> RootConfidence.Strong
            contributions.contains(RootConfidence.Suspicious) -> RootConfidence.Suspicious
            else -> RootConfidence.None
        }
    }

    /** Stable id: this is the one that reaches telemetry, so it must never gain a suffix. */
    internal const val PROBE_INCOMPLETE: String = "probe_incomplete"

    private const val SU_COMMAND = "su -c id"
    private const val MAPS = "/proc/self/maps"
    private const val MOUNTS = "/proc/self/mounts"
    private const val MAGISK = "magisk"
    private const val FRIDA = "frida"
    private const val XPOSED = "xposed"
    private const val TEST_KEYS = "test-keys"
    private const val DEBUGGABLE_PROPERTY = "ro.debuggable"
    private const val SECURE_PROPERTY = "ro.secure"
    private val NEEDLES = listOf(FRIDA, XPOSED, MAGISK)
    private val NON_RELEASE_BUILD_TYPES = setOf("userdebug", "eng")
    private val SYSTEM_PARTITIONS = listOf("/system", "/system/bin", "/system/xbin")
}
