package io.sanato.appkit.download.engine

import io.sanato.appkit.download.DownloadError
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.HttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile

/**
 * The real transfer implementation. Correctness here is entirely about
 * getting HTTP range-resume right — see the three-way branch in
 * [executeOnce] and its KDoc for the exact rules. Every rule below exists
 * because getting it wrong doesn't fail loudly — it silently produces a
 * corrupted file that only a [DownloadError.ChecksumMismatch] (if the caller
 * even asked for one) would catch.
 *
 * ### Redirects are followed here, not by OkHttp
 *
 * The derived client runs with `followRedirects(false)` so this class can see
 * every hop, because a redirect is a resume-correctness problem, not a
 * transport detail: `Range`/`resumeFrom` describe the **initial** URL, so a hop
 * to another origin can splice a different server's bytes into a `.part` named
 * after the first one, and it hands the request's headers (an `Authorization`,
 * a signed cookie) to whoever the `Location` names. The policy is
 * same-scheme/same-host by default, plus whatever the host listed in
 * [io.sanato.appkit.download.DownloadConfig.allowedRedirectHosts]. Deriving the
 * client (rather than trusting the injected one) is deliberate: a caller that
 * passes `OkHttpClient()` with defaults must not silently get "follow anything".
 */
internal class OkHttpDownloadEngine
    @JvmOverloads
    constructor(
        client: OkHttpClient,
        /**
         * Hosts (case-insensitive, port-insensitive) whose redirects may be followed
         * even though they are not the initial URL's origin — the pre-signed-URL →
         * CDN case. Read per hop, so [io.sanato.appkit.download.DownloadConfig]'s
         * body property can be changed after construction.
         */
        private val allowedRedirectHosts: () -> Set<String> = { emptySet() },
    ) : DownloadEngine {
        private val client: OkHttpClient =
            client
                .newBuilder()
                // Shares the dispatcher/connection pool of the injected client, so this
                // costs no extra threads — it only changes who follows 3xx.
                .followRedirects(false)
                .followSslRedirects(false)
                .build()

        override suspend fun download(
            url: String,
            headers: Map<String, String>,
            destination: File,
            resume: ResumeInfo,
            onHeaders: (ResponseInfo) -> Unit,
            onProgress: (bytesDownloaded: Long) -> Unit,
        ) {
            withContext(Dispatchers.IO) {
                // A 416 means our resume assumption was wrong (server-side file
                // changed, or the offset is simply bogus) — self-heal by
                // truncating and re-issuing as a fresh, non-ranged request rather
                // than bubbling an error up and burning one of the queue's
                // limited retry attempts on a purely mechanical case. Bounded to
                // one retry: a *second* 416 on a fresh (offset-0) request is a
                // real server problem, not something restarting again will fix.
                //
                // The same self-heal is applied *before* the first request when the
                // recorded offset disagrees with the bytes actually on disk. Nothing
                // guaranteed they agreed: `resume.bytesDownloaded` comes from the
                // persisted `.meta`, which is checkpointed through a RandomAccessFile
                // with no `fd.sync()`, so a power loss / hard reboot / unsafe unmount
                // can leave the `.part` short of what the metadata claims (and the
                // `.part` can also be removed out of band). The request used to be
                // validated against the *metadata* offset while `streamBody` appended
                // at `destination.length()` — the *file* offset — so a short file got
                // the server's tail spliced in at the wrong place, and since
                // `DownloadRequest.sha256` is optional that silently corrupted file
                // was delivered as `Phase.COMPLETED`.
                val persistedOffset = resume.bytesDownloaded
                var effectiveResume =
                    if (persistedOffset > 0L && persistedOffset != destination.length()) {
                        ResumeInfo(bytesDownloaded = 0L, etag = null, lastModified = null, acceptRanges = true)
                    } else {
                        resume
                    }
                repeat(2) { attempt ->
                    val outcome = executeOnce(url, headers, destination, effectiveResume, onHeaders, onProgress)
                    if (outcome != RestartSignal) return@withContext
                    if (attempt > 0) {
                        throw DownloadError.UnexpectedResponse(416, "persisted after restarting from scratch")
                    }
                    effectiveResume =
                        ResumeInfo(bytesDownloaded = 0L, etag = null, lastModified = null, acceptRanges = true)
                }
            }
        }

        /** Sentinel return value: "the caller must retry with a from-scratch [ResumeInfo]." Not an exception — this is an expected, self-healing path, not a failure. */
        private object RestartSignal

        private suspend fun executeOnce(
            url: String,
            headers: Map<String, String>,
            destination: File,
            resume: ResumeInfo,
            onHeaders: (ResponseInfo) -> Unit,
            onProgress: (bytesDownloaded: Long) -> Unit,
        ): RestartSignal? {
            val canResume = resume.bytesDownloaded > 0 && resume.acceptRanges
            val request =
                Request
                    .Builder()
                    .url(url)
                    .apply {
                        headers.forEach { (name, value) -> addHeader(name, value) }
                        if (canResume) {
                            addHeader("Range", "bytes=${resume.bytesDownloaded}-")
                            // Without If-Range, a server whose underlying file changed between
                            // attempts will happily return a 206 for the *new* file's tail —
                            // silently splicing together bytes from two different files. One of
                            // ETag/Last-Modified is virtually always present; if neither was
                            // captured on the previous attempt there is nothing safe to send,
                            // so the Range request goes out unconditionally (the 416/200
                            // fallback paths below still keep this correct, just not resumable
                            // in that one edge case).
                            (resume.etag ?: resume.lastModified)?.let { validator -> addHeader("If-Range", validator) }
                        }
                    }.build()

            val call = client.newCall(request)
            currentCoroutineContext().job.invokeOnCompletion { cause ->
                if (cause is CancellationException) call.cancel()
            }

            val response = executeFollowingRedirects(call)

            response.use {
                when (response.code) {
                    206 -> handlePartialContent(response, resume, destination, onHeaders, onProgress)
                    200 -> handleFullContent(response, resume, destination, onHeaders, onProgress)
                    416 -> return RestartSignal
                    else -> throw DownloadError.Http(response.code)
                }
            }
            return null
        }

        private suspend fun handlePartialContent(
            response: Response,
            resume: ResumeInfo,
            destination: File,
            onHeaders: (ResponseInfo) -> Unit,
            onProgress: (bytesDownloaded: Long) -> Unit,
        ) {
            val range = response.header("Content-Range")
            val (start, total) =
                parseContentRange(range)
                    ?: throw DownloadError.UnexpectedResponse(206, "missing/malformed Content-Range: $range")
            if (start != resume.bytesDownloaded) {
                throw DownloadError.UnexpectedResponse(
                    206,
                    "Content-Range starts at $start, expected ${resume.bytesDownloaded}",
                )
            }

            val info =
                ResponseInfo(
                    totalBytes = total,
                    etag = response.header("ETag") ?: resume.etag,
                    lastModified = response.header("Last-Modified") ?: resume.lastModified,
                    acceptRanges = true,
                )
            onHeaders(info)
            streamBody(response, destination, append = true, expectedTotal = total, onProgress)
        }

        private suspend fun handleFullContent(
            response: Response,
            resume: ResumeInfo,
            destination: File,
            onHeaders: (ResponseInfo) -> Unit,
            onProgress: (bytesDownloaded: Long) -> Unit,
        ) {
            // We asked for a Range and got a plain 200 back — the server is
            // ignoring Range for this resource. Treat that as authoritative:
            // don't keep re-requesting ranges on every future attempt, just
            // accept a from-scratch redownload each time.
            val serverIgnoredRange = resume.bytesDownloaded > 0
            val acceptRangesHeader = response.header("Accept-Ranges")
            val acceptRanges =
                when {
                    serverIgnoredRange -> false
                    acceptRangesHeader == "none" -> false
                    else -> true
                }
            val total = response.header("Content-Length")?.toLongOrNull() ?: -1L

            val info =
                ResponseInfo(
                    totalBytes = total,
                    etag = response.header("ETag"),
                    lastModified = response.header("Last-Modified"),
                    acceptRanges = acceptRanges,
                )
            onHeaders(info)
            streamBody(response, destination, append = false, expectedTotal = total, onProgress)
        }

        private suspend fun streamBody(
            response: Response,
            destination: File,
            append: Boolean,
            expectedTotal: Long,
            onProgress: (bytesDownloaded: Long) -> Unit,
        ) {
            // OkHttp's Response.body is non-null by construction — even a zero-length
            // reply has an (empty) body, so there's nothing to null-check here.
            val body = response.body
            val startOffset = if (append) destination.length() else 0L

            try {
                RandomAccessFile(destination, "rw").use { file ->
                    if (!append) file.setLength(0)
                    file.seek(startOffset)

                    body.byteStream().use { input ->
                        val buffer = ByteArray(BUFFER_SIZE)
                        var written = startOffset
                        while (true) {
                            // Cheap check between chunks — the real cancellation trigger is
                            // `call.cancel()` (wired in `executeOnce`), which closes the
                            // socket and makes the blocking `input.read` below throw; this
                            // is a defensive backstop for the case a chunk boundary lands
                            // right as cancellation fires.
                            currentCoroutineContext().ensureActive()
                            // Classified as Network (not the generic Io catch below) —
                            // a dropped connection mid-stream is a retry-and-resume case,
                            // not a "this device's disk is broken" case.
                            val read =
                                try {
                                    input.read(buffer)
                                } catch (e: IOException) {
                                    throw DownloadError.Network(e)
                                }
                            if (read < 0) break
                            file.write(buffer, 0, read)
                            written += read
                            onProgress(written)
                        }
                        if (expectedTotal > 0 && written != expectedTotal) {
                            throw DownloadError.UnexpectedResponse(
                                response.code,
                                "expected $expectedTotal bytes total, got $written",
                            )
                        }
                    }
                }
            } catch (e: DownloadError) {
                throw e
            } catch (e: IOException) {
                // Anything else that reaches here is a local file-system failure:
                // opening/seeking/truncating/writing `destination` (disk full,
                // permission revoked mid-write, storage unmounted, ...).
                throw DownloadError.Io(e)
            }
        }

        /**
         * Executes [initial] and follows its redirects **only** as far as the policy
         * allows, returning the first non-3xx response (body unread) or throwing.
         *
         * Each hop is a fresh [Call] built from the previous request with only the URL
         * replaced, so the method, `Range`, `If-Range` and every caller-supplied header
         * survive — that is what makes a same-origin hop transparent to the resume
         * logic. Cross-origin hops are refused before the request is sent, so the new
         * host never sees the credentials.
         */
        private suspend fun executeFollowingRedirects(initial: Call): Response {
            var call = initial
            var request = initial.request()
            var hops = 0
            while (true) {
                val response =
                    try {
                        call.executeSuspending()
                    } catch (e: IOException) {
                        throw DownloadError.Network(e)
                    }
                if (response.code !in 300..399) return response

                val location = response.header("Location")
                if (location == null) return response // a 3xx with no target: let the caller report the status
                val target = request.url.resolve(location)
                response.close()
                if (target == null) {
                    throw DownloadError.UnexpectedResponse(response.code, "redirect to an unusable location: $location")
                }
                if (hops >= MAX_REDIRECT_HOPS) {
                    throw DownloadError.UnexpectedResponse(response.code, "too many redirects: $target")
                }
                requireFollowable(request.url, target, response.code)

                hops++
                request = request.newBuilder().url(target).build()
                call = client.newCall(request)
                currentCoroutineContext().job.invokeOnCompletion { cause ->
                    if (cause is CancellationException) call.cancel()
                }
            }
        }

        /**
         * Same scheme + same host, or an explicitly allowlisted host — never a
         * `https` → `http` downgrade.
         *
         * Ports are ignored on purpose: a different port on the same host is the same
         * credentials audience and the same bytes-provenance question as the same port
         * (and pre-signed CDN URLs routinely move only the host). The scheme is *not*
         * ignored, because following it would silently downgrade the transfer.
         *
         * Kept in sync with the iOS half's `DownloadRedirectPolicy.isSameOrigin`
         * (`AppKitDownloadKit/DownloadTransport.swift`) — same rule, and the two cannot
         * share an implementation: AppKitNet is a dependency of AppKitDownloadKit, so a
         * shared helper cannot live on this side of that edge.
         */
        private fun requireFollowable(
            from: HttpUrl,
            to: HttpUrl,
            statusCode: Int,
        ) {
            val sameOrigin =
                from.scheme.equals(to.scheme, ignoreCase = true) &&
                    from.host.equals(to.host, ignoreCase = true)
            val allowlisted = allowedRedirectHosts().any { it.equals(to.host, ignoreCase = true) }
            if (!sameOrigin && !allowlisted) {
                throw DownloadError.UnexpectedResponse(
                    statusCode,
                    "redirect to another origin ($from -> $to) was refused: the resume offset and the " +
                        "request headers belong to $from. Add ${to.host} to " +
                        "DownloadConfig.allowedRedirectHosts if this hop is legitimate (pre-signed URL -> CDN)",
                )
            }
            if (from.isHttps && !to.isHttps) {
                throw DownloadError.UnexpectedResponse(
                    statusCode,
                    "redirect from https to ${to.scheme} ($to) was refused: it would downgrade the transfer",
                )
            }
        }

        /**
         * `Call.execute()` blocks the calling thread — safe here because the
         * whole function already runs on [Dispatchers.IO] via the outer
         * `withContext`, but it must still observe cooperative cancellation
         * between chunks (see the `ensureActive()` inside [streamBody]'s read
         * loop — added at the call site, not here, since this method only
         * covers the connect+headers phase).
         */
        private suspend fun Call.executeSuspending(): Response {
            currentCoroutineContext().ensureActive()
            return execute()
        }

        private fun parseContentRange(header: String?): Pair<Long, Long>? {
            // "bytes 100-999/1000" — the denominator (not Content-Length, which
            // for a 206 is only this segment's length) is the true total size.
            val match = CONTENT_RANGE_REGEX.matchEntire(header ?: return null) ?: return null
            val (startStr, _, totalStr) = match.destructured
            return startStr.toLong() to totalStr.toLong()
        }

        private companion object {
            const val BUFFER_SIZE = 16 * 1024

            /** OkHttp's own default cap is 20; a short chain is enough for a pre-signed URL and bounds a redirect loop. */
            const val MAX_REDIRECT_HOPS = 10
            val CONTENT_RANGE_REGEX = Regex("""bytes (\d+)-(\d+)/(\d+)""")
        }
    }
