package io.sanato.appkit.core.im.crypto

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test

/**
 * Replays the committed `IME1` golden vectors through the real codec.
 *
 * If `Ime1Codec`'s byte layout or the AAD/`AAD_wrap` construction changes, the
 * sealed hex stops matching and this fails — which is the point: the same
 * fixture is also read by the iOS (`AppKitIMCryptoTests`) and server suites, so
 * a one-sided change cannot land silently (docs/im-sdk-architecture.md §5.10).
 */
class Ime1CodecFixtureTest {
    private val codec = Ime1Codec()

    @Test
    fun `text fixture round-trips and matches the sealed bytes`() = assertRoundTrip("ime1-text.json")

    @Test
    fun `empty text fixture round-trips`() = assertRoundTrip("ime1-empty-text.json")

    @Test
    fun `emoji and long utf8 fixture round-trips`() = assertRoundTrip("ime1-emoji-long.json")

    @Test
    fun `tampered aad field fails closed`() {
        val fixture = Fixtures.json("ime1-text.json")
        val sealed = fixture.getString("sealed").hexToBytes()
        val routing = fixture.routing()
        val tampered =
            Ime1Routing
                .Builder(
                    conversationId = "slack:T999:C999", // attacker rewrites the channel
                    clientMessageId = routing.clientMessageId,
                    senderUserId = routing.senderUserId,
                    clientSentAtMillis = routing.clientSentAtMillis,
                ).setSenderDeviceId(routing.senderDeviceId)
                .setContentType(routing.contentType)
                .build()

        assertFailsWith<ImCryptoError.AuthenticationFailed> {
            codec.open(
                sealed = sealed,
                routing = tampered,
                dsk = fixture.dsk(),
                direction = fixture.direction(),
                sessionId = fixture.getString("sessionId"),
                targetDeviceId = fixture.getString("targetDeviceId"),
            )
        }
    }

    @Test
    fun `swapped direction fails closed`() {
        val fixture = Fixtures.json("ime1-text.json")
        assertFailsWith<ImCryptoError.AuthenticationFailed> {
            codec.open(
                sealed = fixture.getString("sealed").hexToBytes(),
                routing = fixture.routing(),
                dsk = fixture.dsk(),
                // Same key material, wrong direction: AAD_wrap binds `direction`.
                direction = Ime1Direction.S2C,
                sessionId = fixture.getString("sessionId"),
                targetDeviceId = fixture.getString("targetDeviceId"),
            )
        }
    }

    @Test
    fun `truncated container reports the missing part instead of crashing`() {
        val fixture = Fixtures.json("ime1-truncated.json")
        val full = fixture.getString("sealed").hexToBytes()
        val cuts = fixture.getJSONArray("cuts")
        for (i in 0 until cuts.length()) {
            val cut = cuts.getJSONObject(i)
            val truncated = full.copyOfRange(0, cut.getInt("length"))
            val error =
                runCatching {
                    codec.open(
                        sealed = truncated,
                        routing = fixture.routing(),
                        dsk = fixture.dsk(),
                        direction = fixture.direction(),
                        sessionId = fixture.getString("sessionId"),
                        targetDeviceId = fixture.getString("targetDeviceId"),
                    )
                }.exceptionOrNull()
            check(error is ImCryptoError.Truncated) {
                "cut at ${cut.getInt("length")} expected Truncated, got $error"
            }
            assertEquals(cut.getString("part"), error.part)
        }
    }

    @Test
    fun `unknown algorithm id is rejected, never downgraded`() {
        val fixture = Fixtures.json("ime1-unknown-alg.json")
        val bytes = fixture.getString("sealed").hexToBytes()
        val mutations = fixture.getJSONArray("mutations")
        for (i in 0 until mutations.length()) {
            val mutation = mutations.getJSONObject(i)
            val mutated = bytes.copyOf()
            mutated[mutation.getInt("offset")] = mutation.getInt("value").toByte()
            val error = runCatching { codec.parseHeader(mutated) }.exceptionOrNull()
            check(error is ImCryptoError.UnsupportedAlgorithm) {
                "mutation $i expected UnsupportedAlgorithm, got $error"
            }
            assertEquals(mutation.getString("field"), error.field)
        }
    }

    @Test
    fun `header with compression flag is rejected`() {
        val fixture = Fixtures.json("ime1-text.json")
        val bytes = fixture.getString("sealed").hexToBytes()
        bytes[11] = (bytes[11].toInt() or Ime1Header.FLAG_COMPRESSED).toByte()
        assertFailsWith<ImCryptoError.UnsupportedFeature> { codec.parseHeader(bytes) }
    }

    @Test
    fun `header with out-of-range headerLength is rejected`() {
        val fixture = Fixtures.json("ime1-text.json")
        val bytes = fixture.getString("sealed").hexToBytes()
        // 62 was the v0.1 lower bound that allowed reading past the fixed 94-byte header.
        bytes[8] = 0
        bytes[9] = 62
        assertFailsWith<ImCryptoError.HeaderCorrupted> { codec.parseHeader(bytes) }
    }

    @Test
    fun `trailing garbage bytes after tag are rejected`() {
        val fixture = Fixtures.json("ime1-text.json")
        val bytes = fixture.getString("sealed").hexToBytes() + byteArrayOf(0x00)
        assertFailsWith<ImCryptoError.HeaderCorrupted> { codec.parseHeader(bytes) }
    }

    @Test
    fun `reserved flags bits 4 to 7 are rejected`() {
        val fixture = Fixtures.json("ime1-text.json")
        val bytes = fixture.getString("sealed").hexToBytes()
        bytes[11] = (bytes[11].toInt() or 0x10).toByte()
        assertFailsWith<ImCryptoError.UnsupportedFeature> { codec.parseHeader(bytes) }
    }

    @Test
    fun `extended header within 4096 bytes still opens cleanly`() {
        val fixture = Fixtures.json("ime1-text.json")
        val bytes = fixture.getString("sealed").hexToBytes()
        val extra = ByteArray(8) { 0x5A }
        val extendedHeaderLen = Ime1Header.HEADER_LENGTH + extra.size
        val extended =
            bytes.copyOfRange(0, Ime1Header.HEADER_LENGTH) +
                extra +
                bytes.copyOfRange(Ime1Header.HEADER_LENGTH, bytes.size)
        extended[8] = (extendedHeaderLen ushr 8 and 0xFF).toByte()
        extended[9] = (extendedHeaderLen and 0xFF).toByte()

        val tightCodec = Ime1Codec(maxEnvelopeBytes = fixture.getString("plaintextUtf8").toByteArray().size)
        val opened =
            tightCodec.open(
                sealed = extended,
                routing = fixture.routing(),
                dsk = fixture.dsk(),
                direction = fixture.direction(),
                sessionId = fixture.getString("sessionId"),
                targetDeviceId = fixture.getString("targetDeviceId"),
            )
        assertArrayEquals(fixture.getString("plaintextUtf8").toByteArray(), opened)
    }

    private fun assertRoundTrip(name: String) {
        val fixture = Fixtures.json(name)
        val plaintext = fixture.getString("plaintextUtf8").toByteArray(Charsets.UTF_8)
        val random = QueueRandom(ArrayDeque(fixture.randomChunks()))
        val routing = fixture.routing()
        val direction = fixture.direction()
        val dsk = fixture.dsk()
        val dskId = fixture.getInt("dskId")
        val sessionId = fixture.getString("sessionId")
        val targetDeviceId = fixture.getString("targetDeviceId")

        val sealed =
            Ime1Codec(randomBytes = random).seal(
                plaintext = plaintext,
                routing = routing,
                dsk = dsk,
                direction = direction,
                sessionId = sessionId,
                dskId = dskId,
                targetDeviceId = targetDeviceId,
            )

        assertEquals(name, fixture.getString("sealed"), sealed.toHex())

        val opened =
            codec.open(
                sealed = sealed,
                routing = routing,
                dsk = dsk,
                direction = direction,
                sessionId = sessionId,
                targetDeviceId = targetDeviceId,
            )
        assertArrayEquals(plaintext, opened)
    }

    private fun JSONObject.routing(): Ime1Routing {
        val r = getJSONObject("routing")
        val builder =
            Ime1Routing
                .Builder(
                    conversationId = r.getString("conversationId"),
                    clientMessageId = r.getString("clientMessageId"),
                    senderUserId = r.getString("senderUserId"),
                    clientSentAtMillis = r.getLong("clientSentAtMillis"),
                ).setSenderDeviceId(r.getString("senderDeviceId"))
                .setContentType(Ime1ContentType.valueOf(r.getString("contentType")))
                .setOrigin(r.getBoolean("origin"))
                .setReplyToMessageId(r.optStringOrNull("replyToMessageId"))
                .setThreadId(r.optStringOrNull("threadId"))
                .setEditTargetMessageId(r.optStringOrNull("editTargetMessageId"))
                .setEditVersion(r.optInt("editVersion"))
                .setAttachmentManifestHash(r.optStringOrNull("attachmentManifestHash"))
        return builder.build()
    }

    private fun JSONObject.dsk(): ByteArray = getString("dsk").hexToBytes()

    private fun JSONObject.direction(): Ime1Direction = Ime1Direction.valueOf(getString("direction"))

    private fun JSONObject.randomChunks(): List<ByteArray> {
        val array = getJSONArray("random")
        return List(array.length()) { i -> array.getString(i).hexToBytes() }
    }

    private fun JSONObject.optStringOrNull(key: String): String? =
        if (isNull(key)) null else optString(key).takeIf { it.isNotEmpty() }

    private inline fun <reified T : Throwable> assertFailsWith(block: () -> Unit) {
        try {
            block()
            fail("expected ${T::class.java.simpleName}")
        } catch (e: Throwable) {
            if (e !is T) throw AssertionError("expected ${T::class.java.simpleName}, got $e", e)
        }
    }
}
