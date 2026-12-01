package io.sanato.apptemplate.demo

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File

/**
 * The comparable artifact of `docs/demo-parity.md`: one row per module, three status words,
 * written to `capability-matrix.json` so `scripts/compare-demo-matrix.sh` can diff the two
 * platforms row by row.
 *
 * `module` and `androidModule` both carry the Gradle coordinate on this side. The iOS demo puts
 * its Swift target name in `module` and the Android coordinate in `androidModule`; the compare
 * script matches `ios.androidModule` against `android.module`, so this side has to spell the
 * coordinate in `module` for that match to work.
 */
@Serializable
data class CapabilityRow(
    val id: String,
    val module: String,
    val androidModule: String,
    val status: String,
    val detail: String,
)

@Serializable
data class CapabilityMatrix(
    val platform: String = PLATFORM,
    val generatedAt: String,
    val rows: List<CapabilityRow>,
) {
    companion object {
        const val PLATFORM: String = "android"
    }
}

/** Exactly three words, uppercased, no synonyms — see the spec's status vocabulary. */
enum class CapabilityStatus(
    val label: String,
) {
    PASS("PASS"),
    FAIL("FAIL"),
    SKIPPED("SKIPPED"),
}

/**
 * Marks a row that cannot run on this build and carries its own stated reason. Thrown from a
 * probe, caught by the runner, so a skip is never a silent absence.
 */
class CapabilitySkipped(
    reason: String,
) : RuntimeException(reason)

/** Section order inside `Capabilities` is fixed by the spec: Tier 1, Tier 0, Tier 2, Tier 3, tools. */
enum class CapabilitySection(
    val title: String,
) {
    TIER_1("Tier 1 — capability"),
    TIER_0("Tier 0 — standalone kits"),
    TIER_2("Tier 2 — standard pages"),
    TIER_3("Tier 3 — assembly & vendors"),
    TOOLS("Tools"),
}

/** A probe's result before it is paired with its row identity. */
class ProbeResult(
    val status: CapabilityStatus,
    val detail: String,
)

fun pass(detail: String): ProbeResult = ProbeResult(CapabilityStatus.PASS, detail)

fun skipped(reason: String): ProbeResult = ProbeResult(CapabilityStatus.SKIPPED, reason)

fun failed(detail: String): ProbeResult = ProbeResult(CapabilityStatus.FAIL, detail)

/**
 * Writes the matrix where both the app and `run-android-demo.sh` can see it: `filesDir` (plain
 * `adb pull` needs the external one) and the app-specific external directory (pullable by adb
 * without root or `run-as`).
 */
class CapabilityMatrixWriter(
    private val filesDir: File,
    private val externalFilesDir: File?,
) {
    // `encodeDefaults = true` is not cosmetic: `platform` has a default value, and kotlinx
    // serialisation omits defaults by default, which would ship a matrix with `"platform": null`
    // and break `scripts/compare-demo-matrix.sh`'s header line.
    private val json =
        Json {
            prettyPrint = true
            encodeDefaults = true
        }

    fun write(matrix: CapabilityMatrix): List<File> {
        val text = json.encodeToString(CapabilityMatrix.serializer(), matrix)
        val targets = listOfNotNull(filesDir, externalFilesDir).map { File(it, FILE_NAME) }
        return targets.mapNotNull { target ->
            runCatching {
                target.parentFile?.mkdirs()
                val temporary = File(target.parentFile, "$FILE_NAME.tmp")
                temporary.writeText(text)
                if (!temporary.renameTo(target)) {
                    target.writeText(text)
                    temporary.delete()
                }
                target
            }.getOrNull()
        }
    }

    companion object {
        const val FILE_NAME: String = "capability-matrix.json"
    }
}
