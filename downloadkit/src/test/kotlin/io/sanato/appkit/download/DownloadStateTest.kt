package io.sanato.appkit.download

import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File

/**
 * `progress` semantics are a public contract shared by three states (see
 * `DownloadState.kt`): the fraction on disk, and `-1f` whenever the total size
 * is unknown. These tests exist so the three can never drift apart — a host
 * draws a progress bar off `progress` without caring which state it is in.
 */
class DownloadStateTest {
    private val file = File("unused.bin")

    @Test
    fun `Paused progress is the downloaded fraction`() {
        assertEquals(0.5f, DownloadState.Paused(bytesDownloaded = 50, totalBytes = 100).progress, 0f)
        assertEquals(0.25f, DownloadState.Paused(bytesDownloaded = 5, totalBytes = 20).progress, 0f)
    }

    @Test
    fun `Paused progress is unknown without a total size`() {
        assertEquals(-1f, DownloadState.Paused(bytesDownloaded = 50, totalBytes = -1).progress, 0f)
        assertEquals(-1f, DownloadState.Paused(bytesDownloaded = 50, totalBytes = 0).progress, 0f)
        assertEquals(-1f, DownloadState.Paused(bytesDownloaded = 0, totalBytes = -1).progress, 0f)
    }

    @Test
    fun `Completed progress is one once the size is known`() {
        assertEquals(1f, DownloadState.Completed(file, totalBytes = 100).progress, 0f)
        assertEquals(1f, DownloadState.Completed(file, totalBytes = 1).progress, 0f)
    }

    @Test
    fun `Completed progress is unknown without a total size`() {
        assertEquals(-1f, DownloadState.Completed(file, totalBytes = -1).progress, 0f)
        assertEquals(-1f, DownloadState.Completed(file, totalBytes = 0).progress, 0f)
    }

    @Test
    fun `Running keeps the same semantics Paused and Completed now share`() {
        assertEquals(0.5f, DownloadState.Running(bytesDownloaded = 50, totalBytes = 100).progress, 0f)
        assertEquals(-1f, DownloadState.Running(bytesDownloaded = 50, totalBytes = -1).progress, 0f)
        assertEquals(-1f, DownloadState.Running(bytesDownloaded = 50, totalBytes = 0).progress, 0f)
    }
}
