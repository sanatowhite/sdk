package io.sanato.appkit.download.engine

import io.sanato.appkit.download.DownloadError
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Headers.Companion.headersOf
import okhttp3.OkHttpClient
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * End-to-end HTTP correctness tests against a real [MockWebServer] — the
 * whole reason `:downloadkit` depends on `:core-net`'s OkHttp instead of a
 * hand-rolled `HttpURLConnection` client is that range-resume correctness is
 * hard enough to get right that it needs exactly this kind of test.
 */
class OkHttpDownloadEngineTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var server: MockWebServer

    /** A second origin ("the CDN") on the same machine but under a different host string. */
    private lateinit var cdn: MockWebServer
    private lateinit var engine: DownloadEngine

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        cdn = MockWebServer()
        cdn.start()
        engine = OkHttpDownloadEngine(OkHttpClient())
    }

    @After
    fun tearDown() {
        server.close()
        cdn.close()
    }

    private fun freshResume() = ResumeInfo(bytesDownloaded = 0L, etag = null, lastModified = null, acceptRanges = true)

    /** Runs the engine to completion (or throws) and returns every [ResponseInfo] it reported via `onHeaders`. */
    private fun download(
        destination: File,
        resume: ResumeInfo,
        progress: MutableList<Long> = mutableListOf(),
    ): List<ResponseInfo> = downloadFrom(server.url("/file").toString(), destination, resume, progress)

    /** Same, but with an explicit initial URL — the redirect tests need one host string the server did not choose for us. */
    private fun downloadFrom(
        url: String,
        destination: File,
        resume: ResumeInfo,
        progress: MutableList<Long> = mutableListOf(),
    ): List<ResponseInfo> {
        val collectedHeaders = mutableListOf<ResponseInfo>()
        runBlocking {
            engine.download(
                url = url,
                headers = emptyMap(),
                destination = destination,
                resume = resume,
                onHeaders = { collectedHeaders += it },
                onProgress = { progress += it },
            )
        }
        return collectedHeaders
    }

    @Test
    fun `fresh 200 download writes the full body and reports totals`() {
        val body = "0123456789"
        server.enqueue(MockResponse(code = 200, headers = headersOf("ETag", "\"v1\""), body = body))
        val destination = tempFolder.newFile("out.bin")
        val progress = mutableListOf<Long>()

        val headersSeen = download(destination, freshResume(), progress)

        assertEquals(body, destination.readText())
        assertEquals(1, headersSeen.size)
        assertEquals(10L, headersSeen[0].totalBytes)
        assertEquals("\"v1\"", headersSeen[0].etag)
        assertTrue(headersSeen[0].acceptRanges)
        assertEquals(listOf(10L), progress)
    }

    @Test
    fun `Accept-Ranges none on a fresh download is reported as non-resumable`() {
        server.enqueue(MockResponse(code = 200, headers = headersOf("Accept-Ranges", "none"), body = "hello"))
        val destination = tempFolder.newFile("out.bin")

        val headersSeen = download(destination, freshResume())

        assertFalse(headersSeen[0].acceptRanges)
    }

    @Test
    fun `206 resume appends to the existing partial file at the correct offset`() {
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("01234")
        server.enqueue(
            MockResponse(
                code = 206,
                headers = headersOf("Content-Range", "bytes 5-9/10", "ETag", "\"v1\""),
                body = "56789",
            ),
        )

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = "\"v1\"", lastModified = null, acceptRanges = true)
        val headersSeen = download(destination, resume)

        assertEquals("0123456789", destination.readText())
        assertEquals(10L, headersSeen[0].totalBytes)

        val sentRequest = server.takeRequest()
        assertEquals("bytes=5-", sentRequest.headers["Range"])
        assertEquals("\"v1\"", sentRequest.headers["If-Range"])
    }

    @Test
    fun `server ignoring Range and returning 200 truncates and restarts from scratch`() {
        val destination = tempFolder.newFile("out.bin")
        // 18 bytes, and the metadata below must agree with it: the engine now treats a
        // mismatch between `bytesDownloaded` and the file length as "restart from zero",
        // which would bypass the 200-ignoring-Range branch this test is about.
        destination.writeText("stale-partial-data")
        val fullBody = "brand-new-full-body"
        server.enqueue(MockResponse(code = 200, body = fullBody))

        val resume = ResumeInfo(bytesDownloaded = 18L, etag = "\"old\"", lastModified = null, acceptRanges = true)
        val headersSeen = download(destination, resume)

        assertEquals(fullBody, destination.readText())
        assertEquals("the request must have carried a Range header", "bytes=18-", server.takeRequest().headers["Range"])
        assertFalse(
            "a 200 in response to a Range request must mark the task non-resumable",
            headersSeen[0].acceptRanges,
        )
    }

    @Test
    fun `416 triggers exactly one from-scratch retry which then succeeds`() {
        server.enqueue(MockResponse(code = 416))
        server.enqueue(MockResponse(code = 200, body = "fresh-copy"))
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("garbage-offset-was-wrong")

        val resume = ResumeInfo(bytesDownloaded = 24L, etag = "\"v1\"", lastModified = null, acceptRanges = true)
        download(destination, resume)

        assertEquals("fresh-copy", destination.readText())
        assertEquals(2, server.requestCount)
        server.takeRequest() // the first (416'd) attempt
        val retryRequest = server.takeRequest() // the from-scratch retry
        assertNull("the retry must be a plain request, not another Range attempt", retryRequest.headers["Range"])
    }

    @Test
    fun `a second consecutive 416 is a non-retryable error`() {
        server.enqueue(MockResponse(code = 416))
        server.enqueue(MockResponse(code = 416))
        val destination = tempFolder.newFile("out.bin")

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = null, lastModified = null, acceptRanges = true)
        val error =
            assertThrows(DownloadError.UnexpectedResponse::class.java) {
                download(destination, resume)
            }
        assertEquals(416, error.httpCode)
    }

    @Test
    fun `mismatched Content-Range start throws UnexpectedResponse`() {
        server.enqueue(MockResponse(code = 206, headers = headersOf("Content-Range", "bytes 3-9/10"), body = "789"))
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("01234")

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = "\"v1\"", lastModified = null, acceptRanges = true)
        assertThrows(DownloadError.UnexpectedResponse::class.java) {
            download(destination, resume)
        }
    }

    @Test
    fun `malformed Content-Range throws UnexpectedResponse`() {
        server.enqueue(MockResponse(code = 206, headers = headersOf("Content-Range", "not-a-range"), body = "x"))
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("01234")

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = null, lastModified = null, acceptRanges = true)
        assertThrows(DownloadError.UnexpectedResponse::class.java) {
            download(destination, resume)
        }
    }

    @Test
    fun `HTTP error status is surfaced as DownloadError Http`() {
        server.enqueue(MockResponse(code = 500))
        val destination = tempFolder.newFile("out.bin")

        val error =
            assertThrows(DownloadError.Http::class.java) {
                download(destination, freshResume())
            }
        assertEquals(500, error.code)
    }

    @Test
    fun `a task with acceptRanges false never sends a Range header even with existing bytes`() {
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("01234")
        server.enqueue(MockResponse(code = 200, body = "0123456789"))

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = "\"v1\"", lastModified = null, acceptRanges = false)
        download(destination, resume)

        assertNull(server.takeRequest().headers["Range"])
        assertEquals("0123456789", destination.readText())
    }

    /**
     * Regression: the resume offset used to be validated against the *metadata*
     * (`resume.bytesDownloaded`) while the body was appended at
     * `destination.length()`. A `.part` shorter than the recorded offset — power
     * loss before the checkpoint's bytes hit the disk, or a `.part` trimmed out of
     * band — therefore got the server's tail spliced in at the wrong position,
     * producing a silently corrupt file (and `sha256` is optional, so nothing
     * caught it).
     */
    @Test
    fun `a partial file shorter than the recorded offset restarts from zero instead of appending`() {
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("012") // 3 bytes on disk, metadata claims 5
        val fullBody = "0123456789"
        server.enqueue(MockResponse(code = 200, headers = headersOf("ETag", "\"v1\""), body = fullBody))

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = "\"v1\"", lastModified = null, acceptRanges = true)
        download(destination, resume)

        val sentRequest = server.takeRequest()
        assertNull("a mismatched .part must not be resumed with a Range header", sentRequest.headers["Range"])
        assertEquals(fullBody, destination.readText())
    }

    /** Same self-heal for a `.part` that is *longer* than the recorded offset. */
    @Test
    fun `a partial file longer than the recorded offset restarts from zero`() {
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("0123456789abcdef") // 16 bytes on disk, metadata claims 5
        server.enqueue(MockResponse(code = 200, body = "fresh"))

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = "\"v1\"", lastModified = null, acceptRanges = true)
        download(destination, resume)

        assertNull(server.takeRequest().headers["Range"])
        assertEquals("fresh", destination.readText())
    }

    // ---------------------------------------------------------------------
    // Redirect policy
    //
    // `resumeFrom` / `Range` are computed against the **initial** URL, so a
    // silent hop to another origin would splice bytes from a different server
    // into a `.part` named after the first one — and hand that server the
    // request's credentials. OkHttp's default is "follow anything", so the
    // engine derives a no-redirect client and applies the policy itself.
    // ---------------------------------------------------------------------

    /** A 302 to another host must fail loudly rather than transfer someone else's bytes. */
    @Test
    fun `a redirect to a different host is refused by default and no bytes are written`() {
        val destination = tempFolder.newFile("out.bin")
        server.enqueue(
            MockResponse(
                code = 302,
                headers = headersOf("Location", "http://localhost:${cdn.port}/forged"),
            ),
        )

        val error =
            assertThrows(DownloadError.UnexpectedResponse::class.java) {
                downloadFrom("http://127.0.0.1:${server.port}/file", destination, freshResume())
            }

        assertEquals(302, error.httpCode)
        assertTrue(
            "the message has to say what to configure, not just that something went wrong: ${error.message}",
            error.message!!.contains("allowedRedirectHosts"),
        )
        assertEquals("the other origin must never be contacted", 0, cdn.requestCount)
        assertEquals("nothing may be appended to the .part", "", destination.readText())
    }

    /** A same-host redirect (a moved file, a path rewrite) is followed. */
    @Test
    fun `a same-origin redirect is followed and keeps the Range request intact`() {
        val destination = tempFolder.newFile("out.bin")
        destination.writeText("01234")
        server.enqueue(MockResponse(code = 302, headers = headersOf("Location", server.url("/moved").toString())))
        server.enqueue(
            MockResponse(
                code = 206,
                headers = headersOf("Content-Range", "bytes 5-9/10"),
                body = "56789",
            ),
        )

        val resume = ResumeInfo(bytesDownloaded = 5L, etag = null, lastModified = null, acceptRanges = true)
        download(destination, resume)

        assertEquals("0123456789", destination.readText())
        server.takeRequest() // the 302'd request
        val hop = server.takeRequest()
        assertEquals("/moved", hop.url.encodedPath)
        assertEquals(
            "the resume offset is a property of the transfer, not of the hop",
            "bytes=5-",
            hop.headers["Range"],
        )
    }

    /**
     * The legitimate cross-origin case: a pre-signed URL that 302s to a storage
     * CDN. The host opts that host in explicitly, per config.
     */
    @Test
    fun `a redirect to an explicitly allowlisted host is followed`() {
        val destination = tempFolder.newFile("out.bin")
        server.enqueue(
            MockResponse(
                code = 302,
                headers = headersOf("Location", "http://localhost:${cdn.port}/signed"),
            ),
        )
        cdn.enqueue(MockResponse(code = 200, body = "cdn-bytes"))
        val permissive = OkHttpDownloadEngine(OkHttpClient(), allowedRedirectHosts = { setOf("localhost") })

        val collected = mutableListOf<ResponseInfo>()
        runBlocking {
            permissive.download(
                url = "http://127.0.0.1:${server.port}/file",
                headers = emptyMap(),
                destination = destination,
                resume = freshResume(),
                onHeaders = { collected += it },
                onProgress = {},
            )
        }

        assertEquals("cdn-bytes", destination.readText())
        assertEquals(1, cdn.requestCount)
        assertEquals(9L, collected.single().totalBytes)
    }

    /** An allowlist entry for one host must not admit another. */
    @Test
    fun `an allowlist entry for one host does not admit a different one`() {
        val destination = tempFolder.newFile("out.bin")
        server.enqueue(
            MockResponse(
                code = 302,
                headers = headersOf("Location", "http://localhost:${cdn.port}/forged"),
            ),
        )
        val wrongEntry = OkHttpDownloadEngine(OkHttpClient(), allowedRedirectHosts = { setOf("cdn.example.com") })

        assertThrows(DownloadError.UnexpectedResponse::class.java) {
            runBlocking {
                wrongEntry.download(
                    url = "http://127.0.0.1:${server.port}/file",
                    headers = emptyMap(),
                    destination = destination,
                    resume = freshResume(),
                    onHeaders = {},
                    onProgress = {},
                )
            }
        }
        assertEquals(0, cdn.requestCount)
    }
}
