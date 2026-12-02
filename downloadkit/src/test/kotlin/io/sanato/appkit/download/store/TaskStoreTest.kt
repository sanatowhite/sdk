package io.sanato.appkit.download.store

import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.download.DownloadError
import io.sanato.appkit.download.taskIdFor
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class TaskStoreTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var store: TaskStore
    private lateinit var downloadDir: File

    @Before
    fun setUp() {
        downloadDir = tempFolder.newFolder("downloads")
        store = TaskStore(downloadDir)
    }

    /** Same JSON the store uses, so a hand-written sidecar is byte-compatible with a real one. */
    private val json = HttpClientFactory.defaultJson

    /**
     * Writes a sidecar the way anything that can write into the directory could:
     * chosen file name, chosen JSON. Every "restore must not trust this" test
     * starts here.
     */
    private fun writeRawMeta(
        fileName: String,
        meta: TaskMetadata,
    ) {
        File(downloadDir, fileName).writeText(json.encodeToString(meta))
    }

    /** What `Downloader.enqueue` would derive for this label — see `HashUtils.kt`'s `taskIdFor`. */
    private fun idFor(label: String) = taskIdFor(url = "https://example.com/$label.zip", fileName = "$label.zip")

    private fun sampleMeta(label: String = "task1") =
        TaskMetadata(
            id = idFor(label),
            url = "https://example.com/$label.zip",
            fileName = "$label.zip",
            destDir = downloadDir.absolutePath,
            bytesDownloaded = 512L,
            totalBytes = 1024L,
            etag = "\"abc123\"",
            state = PersistedState.PAUSED,
        )

    @Test
    fun `save then load round-trips every field`() {
        val meta = sampleMeta()

        store.save(meta)
        val loaded = store.load(meta.id)

        assertEquals(meta, loaded)
    }

    @Test
    fun `load returns null when no meta file exists`() {
        assertNull(store.load("nonexistent"))
    }

    @Test
    fun `save overwrites a previous checkpoint for the same id`() {
        store.save(sampleMeta().copy(bytesDownloaded = 100L))
        store.save(sampleMeta().copy(bytesDownloaded = 900L))

        assertEquals(900L, store.load(idFor("task1"))?.bytesDownloaded)
    }

    @Test
    fun `loadAll returns every persisted task`() {
        store.save(sampleMeta("task1"))
        store.save(sampleMeta("task2"))
        store.save(sampleMeta("task3"))

        val ids = store.loadAll().map { it.id }.toSet()

        assertEquals(setOf("task1", "task2", "task3").map(::idFor).toSet(), ids)
    }

    @Test
    fun `loadAll is empty for a freshly created store`() {
        assertTrue(store.loadAll().isEmpty())
    }

    @Test
    fun `delete removes both the meta and part files`() {
        val meta = sampleMeta()
        store.save(meta)
        store.partFile(meta.id).writeBytes(ByteArray(10))

        store.delete(meta.id)

        assertFalse(store.metaFile(meta.id).exists())
        assertFalse(store.partFile(meta.id).exists())
        assertNull(store.load(meta.id))
    }

    // ── Restore must not trust the directory's contents ──────────────
    //
    // Anything that can write into `downloadDir` (in practice: any app with
    // WRITE_EXTERNAL_STORAGE, when a host points the directory at external
    // storage) could otherwise drop a sidecar that the next launch executes
    // with no user interaction at all.

    @Test
    fun `loadAll ignores a sidecar whose file name does not match its id`() {
        writeRawMeta("evil.meta", sampleMeta())

        assertTrue("a sidecar that is not `<id>.meta` must never be restored", store.loadAll().isEmpty())
    }

    @Test
    fun `loadAll never restores a queued task as queued`() {
        store.save(sampleMeta().copy(state = PersistedState.QUEUED))

        // QUEUED only means something in memory: on disk it must not survive a
        // restart, because "queued on disk" is exactly what made a planted
        // sidecar start a transfer by itself.
        assertEquals(PersistedState.PAUSED, store.loadAll().single().state)
    }

    @Test
    fun `loadAll ignores a sidecar that points its destination outside the download directory`() {
        val outside = tempFolder.newFolder("private").absolutePath
        val planted = sampleMeta().copy(destDir = outside, fileName = "app.db")
        writeRawMeta("${planted.id}.meta", planted)

        assertTrue("a restored task may not write outside the module's own directory", store.loadAll().isEmpty())
    }

    @Test
    fun `loadAll ignores a sidecar whose id is not the one its url and file name derive`() {
        val planted = sampleMeta().copy(id = "f".repeat(16))
        writeRawMeta("${planted.id}.meta", planted)

        assertTrue(store.loadAll().isEmpty())
    }

    @Test
    fun `loadAll ignores a sidecar that carries no usable id`() {
        val planted = sampleMeta().copy(id = "")
        writeRawMeta(".meta", planted)

        assertTrue(store.loadAll().isEmpty())
    }

    @Test
    fun `loadAll keeps a task whose destination is the download directory itself`() {
        store.save(sampleMeta())

        assertEquals(listOf(idFor("task1")), store.loadAll().map { it.id })
    }

    // ── The file name is a path fragment, so it needs a policy ────────

    @Test
    fun `destinationFile refuses a file name that escapes the download directory`() {
        for (escape in listOf("../../../databases/app.db", "sub/dir.bin", "..\\win.ini", "..", ".", "")) {
            try {
                val file = store.destinationFile(destDir = null, fileName = escape)
                fail("`$escape` resolved to $file instead of being refused")
            } catch (expected: IllegalArgumentException) {
                // the only acceptable outcome
            }
        }
    }

    @Test
    fun `destinationFile still accepts a plain file name`() {
        assertEquals(File(downloadDir, "movie.mp4"), store.destinationFile(destDir = null, fileName = "movie.mp4"))
    }

    @Test
    fun `destinationFile falls back to the store's own downloadDir when destDir is null`() {
        val file = store.destinationFile(destDir = null, fileName = "movie.mp4")

        assertEquals("movie.mp4", file.name)
        assertEquals(tempFolder.root.resolve("downloads"), file.parentFile)
    }

    @Test
    fun `destinationFile honors an explicit destDir override`() {
        val override = tempFolder.newFolder("elsewhere")

        val file = store.destinationFile(destDir = override, fileName = "movie.mp4")

        assertEquals(override, file.parentFile)
    }

    // ── Credential headers and external storage ──────────────────────

    @Test
    fun `an external-storage store does not write credential headers`() {
        val redacting = TaskStore(downloadDir, redactCredentialHeaders = true)
        val meta =
            sampleMeta().copy(
                headers =
                    mapOf(
                        "Authorization" to "Bearer secret",
                        "cookie" to "session=secret",
                        "Proxy-Authorization" to "Basic secret",
                        "Set-Cookie" to "session=secret",
                        "X-Trace-Id" to "abc",
                    ),
            )

        redacting.save(meta)
        val persisted = redacting.load(meta.id)!!

        // Header names are case-insensitive, so the policy has to be too — the
        // four entries above are deliberately spelled differently.
        assertEquals(mapOf("X-Trace-Id" to "abc"), persisted.headers)
        assertTrue("the restored task must know it cannot be resumed", persisted.credentialsStripped)
    }

    @Test
    fun `an internal-storage store keeps every header`() {
        val meta = sampleMeta().copy(headers = mapOf("Authorization" to "Bearer secret"))

        store.save(meta)
        val persisted = store.load(meta.id)!!

        assertEquals(mapOf("Authorization" to "Bearer secret"), persisted.headers)
        assertFalse(persisted.credentialsStripped)
    }

    @Test
    fun `a store with nothing to strip does not claim the credentials are gone`() {
        val redacting = TaskStore(downloadDir, redactCredentialHeaders = true)
        val meta = sampleMeta().copy(headers = mapOf("X-Trace-Id" to "abc"))

        redacting.save(meta)

        assertFalse(redacting.load(meta.id)!!.credentialsStripped)
    }

    @Test
    fun `loadAll ignores a sidecar whose file name is not a plain file name`() {
        val planted = sampleMeta().copy(fileName = "../app.db")
        writeRawMeta("${planted.id}.meta", planted)

        assertTrue(store.loadAll().isEmpty())
    }

    // ── Publishing is one rename, never "delete then write" ──────────

    @Test
    fun `publish replaces an existing destination in one step`() {
        val part = store.partFile(idFor("task1")).apply { writeText("NEW") }
        val target = File(downloadDir, "movie.mp4").apply { writeText("OLD") }

        val published = store.publish(part, destDir = null, fileName = "movie.mp4")

        assertEquals(target, published)
        assertEquals("NEW", target.readText())
        assertFalse("the `.part` must not survive a successful publish", part.exists())
        assertEquals(
            "no temp files may be left behind",
            setOf("movie.mp4"),
            downloadDir.list()!!.toSet().minus("${idFor("task1")}.meta"),
        )
    }

    @Test
    fun `publish keeps the previous file when the transferred bytes are not readable`() {
        val part = store.partFile(idFor("task1")).apply { mkdirs() }
        val target = File(downloadDir, "movie.mp4").apply { writeText("OLD") }

        try {
            store.publish(part, destDir = null, fileName = "movie.mp4")
            fail("a `.part` that is not a file must not be published as one")
        } catch (expected: DownloadError) {
            assertEquals(DownloadError.Io::class.java, expected::class.java)
        }

        assertEquals("an interrupted publish may not destroy the good copy", "OLD", target.readText())
    }

    @Test
    fun `publish across directories leaves no temp file and keeps the old copy on failure`() {
        val target = tempFolder.newFolder("dest")
        val old = File(target, "movie.mp4").apply { writeText("OLD") }
        val part = store.partFile(idFor("task1")).apply { mkdirs() }

        try {
            store.publish(part, destDir = target, fileName = "movie.mp4")
            fail("expected the publish to fail")
        } catch (expected: DownloadError) {
            // expected
        }

        assertEquals("OLD", old.readText())
        assertEquals("a failed publish must clean up its temp file", listOf("movie.mp4"), target.list()!!.toList())
    }

    @Test
    fun `publish creates the destination directory when the caller asked for one`() {
        val part = store.partFile(idFor("task1")).apply { writeText("NEW") }
        val nested = File(tempFolder.newFolder("dest"), "a/b")

        val published = store.publish(part, destDir = nested, fileName = "movie.mp4")

        assertEquals(File(nested, "movie.mp4"), published)
        assertEquals("NEW", published.readText())
    }
}
