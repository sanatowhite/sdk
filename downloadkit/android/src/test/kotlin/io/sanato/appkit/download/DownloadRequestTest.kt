package io.sanato.appkit.download

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test

/**
 * `fileName` is the one request field that becomes a path fragment, so it is
 * validated where the request is created — not only where it is written. A
 * request that cannot name a file inside a directory is a caller bug, and it
 * must fail at the call site rather than three layers down as a mysterious I/O
 * error (or, worse, as a successful write outside the directory).
 */
class DownloadRequestTest {
    private fun request(fileName: String) = DownloadRequest(url = "https://example.invalid/x", fileName = fileName)

    @Test
    fun `a plain file name is accepted`() {
        assertEquals("movie.mp4", request("movie.mp4").fileName)
        assertEquals("a b (1).zip", request("a b (1).zip").fileName)
        assertEquals("0f3a.tar.gz", request("0f3a.tar.gz").fileName)
    }

    @Test
    fun `a file name that is a path is refused`() {
        val escapes =
            listOf(
                "../escape.bin",
                "../../../databases/app.db",
                "sub/dir.bin",
                "/etc/passwd",
                "C:\\Windows\\win.ini",
                "..\\escape.bin",
                "..",
                ".",
                "",
                "   ",
                "nul\u0000byte.bin",
                "bell\u0007.bin",
                "newline\n.bin",
                "x".repeat(256),
            )

        for (escape in escapes) {
            try {
                val built = request(escape)
                fail("`${escape.replace("\u0000", "\\0")}` was accepted as ${built.fileName}")
            } catch (expected: IllegalArgumentException) {
                // the only acceptable outcome
            }
        }
    }
}
