package io.sanato.apptemplate.demo

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * The artifact contract in `docs/demo-parity.md`: `platform`, `generatedAt` and a `rows[]` where
 * every row carries `id`/`module`/`androidModule`/`status`/`detail`.
 *
 * The `platform` assertion is a real regression test, not ritual: `platform` is a data-class
 * default, and kotlinx.serialization omits defaults, so without `encodeDefaults = true` the file
 * ships `"platform": null` and `scripts/compare-demo-matrix.sh` cannot label the two sides.
 */
class CapabilityMatrixWriterTest {
    @get:Rule
    val temporaryFolder = TemporaryFolder()

    private val json = Json { prettyPrint = true }

    @Test
    fun `writes a matrix with the platform and every row`() {
        val filesDir = temporaryFolder.newFolder("files")
        val externalDir = temporaryFolder.newFolder("external")
        val writer = CapabilityMatrixWriter(filesDir = filesDir, externalFilesDir = externalDir)
        val rows =
            listOf(
                CapabilityRow("net", ":core-net", ":core-net", "PASS", "200 in 9 ms"),
                CapabilityRow("auth-firebase", ":auth-firebase", ":auth-firebase", "SKIPPED", "needs live project"),
            )

        val written = writer.write(CapabilityMatrix(generatedAt = "2026-12-01T00:00:00Z", rows = rows))

        assertEquals(2, written.size)
        listOf(File(filesDir, "capability-matrix.json"), File(externalDir, "capability-matrix.json")).forEach { file ->
            val document = json.parseToJsonElement(file.readText()).jsonObject
            assertEquals("android", document["platform"]?.jsonPrimitive?.content)
            assertEquals("2026-12-01T00:00:00Z", document["generatedAt"]?.jsonPrimitive?.content)
            val parsed = document["rows"]?.jsonArray.orEmpty()
            assertEquals(2, parsed.size)
            val first = parsed.first().jsonObject
            assertEquals("net", first["id"]?.jsonPrimitive?.content)
            assertEquals(":core-net", first["module"]?.jsonPrimitive?.content)
            assertEquals(":core-net", first["androidModule"]?.jsonPrimitive?.content)
            assertEquals("PASS", first["status"]?.jsonPrimitive?.content)
            assertEquals("200 in 9 ms", first["detail"]?.jsonPrimitive?.content)
        }
    }

    @Test
    fun `every row id in the table has a module and a section`() {
        assertEquals(ROW_MODULES.keys, ROW_SECTIONS.values.flatten().toSet())
        ROW_SECTIONS.forEach { (_, ids) ->
            ids.forEach { id -> requireNotNull(ROW_MODULES[id]) { "row '$id' has no module" } }
        }
    }
}
