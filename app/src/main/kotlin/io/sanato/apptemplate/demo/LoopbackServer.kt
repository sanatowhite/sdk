package io.sanato.apptemplate.demo

import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.util.Base64
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * The demo's only HTTP peer: an in-process server bound to the loopback interface on port 0.
 *
 * Spec rule 1 says both demos are offline and deterministic, so nothing here talks to a public
 * server. `MockWebServer` would have been quicker but it is a test-only artifact (and we do not
 * add test-only dependencies to a shipping APK), so this is a ~200 line `ServerSocket` server
 * with exactly the behaviours the rows need:
 *
 * - `/ok` — a plain 200 with a JSON body.
 * - `/retry` — answers 500 the first two times, then 200, so `RetryInterceptor` really retries.
 * - `/limited` — answers 429 + `Retry-After: 1` once, then 200, so the honouring is observable
 *   (the row measures the elapsed time).
 * - `/auth` — 401 unless the caller presents the *fresh* bearer token, which is what makes the
 *   `:auth-net-hilt` bridge's "exactly one refresh, exactly one replay" assertable.
 * - `/download` — a 1 MiB body trickled in small chunks, with `Range` support, so "pause
 *   mid-flight then resume" is a real partial `206` and not a re-download from zero.
 * - `/update.json` — an update config whose `versionCode` is a parameter.
 * - `/ws` — a minimal WebSocket upgrade that sends one text frame, enough for the
 *   `:net-telemetry-hilt` row to collect a real `ws_opened` event.
 */
class LoopbackServer {
    private var socket: ServerSocket? = null

    val port: Int get() = socket?.localPort ?: -1
    val baseUrl: String get() = "http://$LOOPBACK_HOST:$port"
    val webSocketUrl: String get() = "ws://$LOOPBACK_HOST:$port/ws"

    /** How many `/retry` requests the retry interceptor actually made. */
    val retryHits = AtomicInteger()

    /** How many `/limited` requests were made; 2 means the 429 was retried. */
    val rateLimitHits = AtomicInteger()

    /** Total `/auth` requests, including the 401 that triggered the refresh. */
    val authHits = AtomicInteger()

    /** `/auth` requests that presented the fresh token — the successful replay. */
    val authorizedHits = AtomicInteger()

    /** Byte ranges requested from `/download`; 2 means the resume sent a `Range` header. */
    val downloadParts = AtomicInteger()

    /** Bytes actually written to the wire by `/download`, so a resumed download is provable. */
    val bytesServed = AtomicLong()

    /** Number of WebSocket handshakes completed. */
    val webSocketSessions = AtomicInteger()

    @Volatile
    var updateVersionCode: Long = 0L

    @Volatile
    var updateVersionName: String = "0.0.0"

    fun start(): LoopbackServer {
        val server = ServerSocket()
        server.reuseAddress = true
        server.bind(InetSocketAddress(InetAddress.getByName(LOOPBACK_HOST), 0))
        socket = server
        thread(isDaemon = true, name = "demo-loopback-accept") {
            while (!server.isClosed) {
                val client =
                    try {
                        server.accept()
                    } catch (_: IOException) {
                        break
                    }
                thread(isDaemon = true, name = "demo-loopback-conn") {
                    // A dropped connection is normal here — `pause()` cancels the caller mid-body,
                    // which surfaces as a broken pipe on this side. An uncaught throwable on a bare
                    // thread is a process-killer on Android, so every connection is fenced.
                    runCatching { serve(client) }.onFailure { runCatching { client.close() } }
                }
            }
        }
        return this
    }

    fun stop() {
        runCatching { socket?.close() }
        socket = null
    }

    private fun serve(client: Socket) {
        client.use { connection ->
            connection.soTimeout = SOCKET_TIMEOUT_MILLIS
            val input = BufferedInputStream(connection.inputStream)
            val request = readRequest(input) ?: return
            val output = connection.outputStream
            when {
                request.path.startsWith("/download") -> {
                    serveDownload(output, request)
                }

                request.path == "/ok" -> {
                    respond(output, 200, "OK", JSON_OK)
                }

                request.path == "/retry" -> {
                    serveRetry(output)
                }

                request.path == "/limited" -> {
                    serveLimited(output)
                }

                request.path == "/auth" -> {
                    serveAuth(output, request)
                }

                request.path == "/update.json" -> {
                    serveUpdate(output)
                }

                request.path == "/ws" && request.headers["upgrade"].equals("websocket", true) -> {
                    serveWebSocket(input, output, request)
                }

                else -> {
                    respond(output, 404, "Not Found", "not found".toByteArray(), "text/plain")
                }
            }
        }
    }

    private fun serveRetry(output: OutputStream) {
        val hits = retryHits.incrementAndGet()
        if (hits <= 2) {
            respond(output, 500, "Internal Server Error", "flaky".toByteArray(), "text/plain")
        } else {
            respond(output, 200, "OK", "{\"retried\":true}".toByteArray())
        }
    }

    private fun serveLimited(output: OutputStream) {
        val hits = rateLimitHits.incrementAndGet()
        if (hits == 1) {
            respond(
                output,
                429,
                "Too Many Requests",
                "slow down".toByteArray(),
                "text/plain",
                extraHeaders = mapOf("Retry-After" to "1"),
            )
        } else {
            respond(output, 200, "OK", "{\"limited\":true}".toByteArray())
        }
    }

    private fun serveAuth(
        output: OutputStream,
        request: HttpRequest,
    ) {
        authHits.incrementAndGet()
        val presentation = request.headers["authorization"].orEmpty()
        if (presentation == "$BEARER$FRESH_TOKEN") {
            authorizedHits.incrementAndGet()
            respond(output, 200, "OK", "{\"authorized\":true}".toByteArray())
        } else {
            respond(output, 401, "Unauthorized", "unauthorized".toByteArray(), "text/plain")
        }
    }

    private fun serveUpdate(output: OutputStream) {
        val body =
            """
            {"versionCode":$updateVersionCode,"versionName":"$updateVersionName",
            "apkUrl":"$baseUrl/download/app.apk","sha256":"$DEMO_SHA256",
            "force":false,"releaseNotes":"Loopback release notes"}
            """.trimIndent().toByteArray()
        respond(output, 200, "OK", body)
    }

    private fun serveDownload(
        output: OutputStream,
        request: HttpRequest,
    ) {
        downloadParts.incrementAndGet()
        val rangeStart = parseRangeStart(request.headers["range"])
        val payload = PAYLOAD
        if (rangeStart == null) {
            val headers =
                mapOf(
                    "Accept-Ranges" to "bytes",
                    "ETag" to "\"demo-v1\"",
                    "Content-Length" to payload.size.toString(),
                )
            writeHead(output, 200, "OK", headers)
            trickle(output, payload, 0)
        } else {
            if (rangeStart >= payload.size) {
                respond(
                    output,
                    416,
                    "Range Not Satisfiable",
                    ByteArray(0),
                    "text/plain",
                    mapOf("Content-Range" to "bytes */${payload.size}"),
                )
                return
            }
            val headers =
                mapOf(
                    "Accept-Ranges" to "bytes",
                    "ETag" to "\"demo-v1\"",
                    "Content-Range" to "bytes $rangeStart-${payload.size - 1}/${payload.size}",
                    "Content-Length" to (payload.size - rangeStart).toString(),
                )
            writeHead(output, 206, "Partial Content", headers)
            trickle(output, payload, rangeStart)
        }
    }

    private fun trickle(
        output: OutputStream,
        payload: ByteArray,
        from: Int,
    ) {
        var offset = from
        while (offset < payload.size) {
            val length = minOf(TRICKLE_CHUNK_BYTES, payload.size - offset)
            output.write(payload, offset, length)
            output.flush()
            bytesServed.addAndGet(length.toLong())
            offset += length
            Thread.sleep(TRICKLE_DELAY_MILLIS)
        }
    }

    private fun serveWebSocket(
        input: InputStream,
        output: OutputStream,
        request: HttpRequest,
    ) {
        val key = request.headers["sec-websocket-key"] ?: return
        val accept =
            Base64.getEncoder().encodeToString(
                MessageDigest
                    .getInstance("SHA-1")
                    .digest("$key$WS_MAGIC".toByteArray(Charsets.US_ASCII)),
            )
        val head =
            buildString {
                append("HTTP/1.1 101 Switching Protocols\r\n")
                append("Upgrade: websocket\r\n")
                append("Connection: Upgrade\r\n")
                append("Sec-WebSocket-Accept: $accept\r\n\r\n")
            }
        output.write(head.toByteArray(Charsets.US_ASCII))
        writeWebSocketTextFrame(output, """{"hello":"demo","seq":1}""")
        output.flush()
        webSocketSessions.incrementAndGet()
        // Drain whatever the client sends (it masks and we do not care) until it closes, so the
        // client's own close handshake is not blocked on a full receive buffer.
        val buffer = ByteArray(4096)
        while (input.read(buffer) >= 0) {
            // discard
        }
    }

    private fun writeWebSocketTextFrame(
        output: OutputStream,
        text: String,
    ) {
        val payload = text.toByteArray(Charsets.UTF_8)
        output.write(0x81)
        when {
            payload.size < 126 -> {
                output.write(payload.size)
            }

            payload.size < 65536 -> {
                output.write(126)
                output.write(payload.size shr 8 and 0xFF)
                output.write(payload.size and 0xFF)
            }

            else -> {
                return
            }
        }
        output.write(payload)
    }

    private fun respond(
        output: OutputStream,
        code: Int,
        reason: String,
        body: ByteArray,
        contentType: String = "application/json",
        extraHeaders: Map<String, String> = emptyMap(),
    ) {
        val headers =
            buildMap {
                put("Content-Type", contentType)
                put("Content-Length", body.size.toString())
                putAll(extraHeaders)
            }
        writeHead(output, code, reason, headers)
        output.write(body)
        output.flush()
    }

    private fun writeHead(
        output: OutputStream,
        code: Int,
        reason: String,
        headers: Map<String, String>,
    ) {
        val head =
            buildString {
                append("HTTP/1.1 $code $reason\r\n")
                headers.forEach { (name, value) -> append("$name: $value\r\n") }
                append("Connection: close\r\n\r\n")
            }
        output.write(head.toByteArray(Charsets.US_ASCII))
        output.flush()
    }

    private fun readRequest(input: InputStream): HttpRequest? {
        val requestLine = readLine(input) ?: return null
        val parts = requestLine.split(' ')
        if (parts.size < 2) return null
        val headers = LinkedHashMap<String, String>()
        while (true) {
            val line = readLine(input) ?: break
            if (line.isEmpty()) break
            val separator = line.indexOf(':')
            if (separator <= 0) continue
            headers[line.substring(0, separator).trim().lowercase()] = line.substring(separator + 1).trim()
        }
        return HttpRequest(method = parts[0], path = parts[1].substringBefore('?'), headers = headers)
    }

    private fun readLine(input: InputStream): String? {
        val builder = StringBuilder()
        while (true) {
            val next = input.read()
            if (next < 0) return if (builder.isEmpty()) null else builder.toString()
            if (next == '\n'.code) return builder.toString().trimEnd('\r')
            builder.append(next.toChar())
        }
    }

    private fun parseRangeStart(header: String?): Int? {
        val match = RANGE_PATTERN.matchEntire(header?.trim() ?: return null) ?: return null
        return match.groupValues[1].toIntOrNull()
    }

    private class HttpRequest(
        val method: String,
        val path: String,
        val headers: Map<String, String>,
    )

    companion object {
        /** 1 MiB — small enough to finish in a second, big enough for a percent to mean something. */
        const val PAYLOAD_BYTES: Int = 1024 * 1024

        /**
         * Bound and dialled as a literal IPv4 address on purpose: `InetAddress.getLoopbackAddress()`
         * can pick `::1`, and OkHttp resolves the literal `127.0.0.1` as IPv4 — a v6-only bind then
         * answers `ECONNREFUSED` to every request.
         */
        const val LOOPBACK_HOST: String = "127.0.0.1"

        const val FRESH_TOKEN: String = "fresh-token"
        const val STALE_TOKEN: String = "stale-token"
        const val BEARER: String = "Bearer "

        private const val SOCKET_TIMEOUT_MILLIS = 20_000
        private const val TRICKLE_CHUNK_BYTES = 64 * 1024
        private const val TRICKLE_DELAY_MILLIS = 20L
        private const val WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        private const val DEMO_SHA256 =
            "0000000000000000000000000000000000000000000000000000000000000000"
        private val RANGE_PATTERN = Regex("""bytes=(\d+)-.*""")
        private val JSON_OK = "{\"ok\":true}".toByteArray()

        /** Deterministic payload: byte *i* is `i % 251`, so a resumed offset is checkable. */
        private val PAYLOAD: ByteArray =
            ByteArray(PAYLOAD_BYTES) { index -> (index % 251).toByte() }
    }
}
