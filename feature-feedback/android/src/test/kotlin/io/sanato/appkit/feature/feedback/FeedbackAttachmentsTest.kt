package io.sanato.appkit.feature.feedback

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * Attachment handling is deliberately split out of [FeedbackViewModel]: the ViewModel needs an
 * `Application` (to raise the `ACTION_SEND` chooser), these rules do not — a directory, two file
 * names and a delete. Keeping them here is what makes "the files live in the narrowed
 * `FileProvider` directory" and "a previous attempt's leftovers do not accumulate" assertable at
 * all.
 */
class FeedbackAttachmentsTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun `attachments are written into the feedback subdirectory`() {
        val cacheDir = tempFolder.newFolder("cache")

        val logs = FeedbackAttachments.writeText(cacheDir, FeedbackAttachments.LOGS_FILE_NAME, "line")

        assertEquals(File(cacheDir, "feedback"), logs.parentFile)
        assertEquals("line", logs.readText())
    }

    @Test
    fun `stale attachments from a previous attempt are deleted`() {
        val cacheDir = tempFolder.newFolder("cache")
        val staleLogs = FeedbackAttachments.writeText(cacheDir, FeedbackAttachments.LOGS_FILE_NAME, "old")
        val staleScreenshot = FeedbackAttachments.file(cacheDir, FeedbackAttachments.SCREENSHOT_FILE_NAME)
        staleScreenshot.writeText("old")

        FeedbackAttachments.deleteStale(cacheDir)

        assertFalse("stale logs must not be re-sent", staleLogs.exists())
        assertFalse("stale screenshot must not be re-sent", staleScreenshot.exists())
    }

    @Test
    fun `deleting stale attachments leaves the rest of the cache directory alone`() {
        val cacheDir = tempFolder.newFolder("cache")
        // Something unrelated the app (or a library) put in cacheDir. The old `path="."` grant
        // exposed this too, so it is exactly what must not be swept away.
        val unrelated = File(cacheDir, "http-cache-entry").apply { writeText("keep me") }
        FeedbackAttachments.writeText(cacheDir, FeedbackAttachments.LOGS_FILE_NAME, "old")

        FeedbackAttachments.deleteStale(cacheDir)

        assertTrue("unrelated cache entries must survive", unrelated.exists())
    }

    @Test
    fun `prepare cleans the previous attempt and writes only what was requested`() {
        val cacheDir = tempFolder.newFolder("cache")
        val staleLogs = FeedbackAttachments.writeText(cacheDir, FeedbackAttachments.LOGS_FILE_NAME, "old")

        val files = FeedbackAttachments.prepare(cacheDir, screenshot = null, logs = null)

        assertTrue("nothing was requested, so nothing is attached", files.isEmpty())
        assertFalse("a previous attempt's logs must not be re-sent", staleLogs.exists())
    }

    @Test
    fun `prepare writes the requested attachments in a stable order`() {
        val cacheDir = tempFolder.newFolder("cache")

        val files =
            FeedbackAttachments.prepare(
                cacheDir = cacheDir,
                screenshot = { out -> out.write(byteArrayOf(1, 2, 3)) },
                logs = listOf("line-1", "line-2"),
            )

        assertEquals(
            listOf(FeedbackAttachments.SCREENSHOT_FILE_NAME, FeedbackAttachments.LOGS_FILE_NAME),
            files.map { it.name },
        )
        assertEquals("line-1\nline-2", files.last().readText())
    }

    @Test
    fun `attachment defaults are opt-in`() {
        val defaults = FeedbackAttachmentChoice()

        assertFalse("a screenshot is third-party content, so it is not attached by default", defaults.includeScreenshot)
        assertFalse("logs are diagnostics, so they are not attached by default", defaults.includeLogs)
    }
}
