package io.sanato.appkit.backup.archive

import io.sanato.appkit.backup.format.BackupFormatException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * [ArchiveReader] 的 manifest 读取上限。
 *
 * 媒体字节本来就有 `MAX_INFLATED_BYTES` 兜着,但 manifest 之前是用无界的
 * `readText()` 读的、而且它是 zip 的第一个 entry——deflate 压缩比做到 1000:1 以上是
 * 平常事,一个被构造过的包于是能在 `restore()`/`auditRemote()` 里先把进程读死。
 */
class ArchiveReaderTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun writeZip(
        file: File,
        manifest: ByteArray,
        extraEntries: List<Pair<String, ByteArray>> = emptyList(),
    ) {
        ZipOutputStream(file.outputStream()).use { zos ->
            zos.putNextEntry(ZipEntry(ArchiveBuilder.MANIFEST_ENTRY))
            zos.write(manifest)
            zos.closeEntry()
            extraEntries.forEach { (name, bytes) ->
                zos.putNextEntry(ZipEntry(name))
                zos.write(bytes)
                zos.closeEntry()
            }
        }
    }

    private fun validManifest(): String =
        """
        {"manifestVersion":1,"producer":"test","payloadSchema":"$SCHEMA","payloadSchemaVersion":1,
         "createdAt":5000,"recordCount":0,"mediaNames":[],"records":[]}
        """.trimIndent()

    /** 高度可压缩的"manifest":解压后超过上限,实际字节只有几十 KiB。 */
    private fun zipBombManifest(): ByteArray =
        ByteArray(ArchiveReader.MAX_MANIFEST_INFLATED_BYTES + 1) { 'A'.code.toByte() }

    @Test
    fun `peekManifest rejects a manifest that inflates past the cap instead of reading it all`() {
        val zip = tmp.newFile("bomb.zip")
        writeZip(zip, zipBombManifest())
        assertTrue("the crafted manifest should stay tiny on disk", zip.length() < 1024 * 1024)

        try {
            ArchiveReader.peekManifest(zip, SCHEMA)
            fail("expected BackupFormatException.ManifestTooLarge")
        } catch (e: BackupFormatException.ManifestTooLarge) {
            assertEquals(ArchiveReader.MAX_MANIFEST_INFLATED_BYTES, e.limitBytes)
        }
    }

    @Test
    fun `extract rejects the same oversized manifest`() {
        val zip = tmp.newFile("bomb.zip")
        writeZip(zip, zipBombManifest(), extraEntries = listOf("media/a.bin" to ByteArray(16) { 1 }))

        try {
            ArchiveReader.extract(zip, tmp.newFolder("media"), SCHEMA)
            fail("expected BackupFormatException.ManifestTooLarge")
        } catch (e: BackupFormatException.ManifestTooLarge) {
            assertEquals(ArchiveReader.MAX_MANIFEST_INFLATED_BYTES, e.limitBytes)
        }
    }

    /** 加上限不能顺带把正常包弄坏——有界读取必须和原来的 `readText()` 等价。 */
    @Test
    fun `a normal manifest still parses and media still comes out`() {
        val zip = tmp.newFile("ok.zip")
        writeZip(zip, validManifest().toByteArray(), extraEntries = listOf("media/a.bin" to ByteArray(16) { 7 }))

        assertEquals(SCHEMA, ArchiveReader.peekManifest(zip, SCHEMA).header.payloadSchema)

        val mediaDir = tmp.newFolder("media")
        val result = ArchiveReader.extract(zip, mediaDir, SCHEMA)
        assertEquals(SCHEMA, result.manifest.header.payloadSchema)
        assertEquals(setOf("a.bin"), result.extractedMedia.keys)
    }

    private companion object {
        const val SCHEMA = "io.sanato.test.schema"
    }
}
