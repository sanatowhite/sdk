package io.sanato.appkit.core.im.crypto

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Test
import java.io.File

/**
 * One-off golden-vector generator. **Ignored by default** — fixtures are
 * committed artifacts that three platforms read; regenerating them is a
 * deliberate spec change, never a side effect of running the test suite.
 *
 * Run manually:
 * ```
 * ./gradlew :core-im-crypto:test --tests '*Ime1FixtureGeneratorTest*' -PregenerateFixtures=true
 * ```
 * then review the diff under `core-im-crypto/fixtures/` before committing.
 */
class Ime1FixtureGeneratorTest {
    private val enabled =
        System.getProperty("regenerateFixtures") == "true" ||
            System.getenv("IM_REGENERATE_FIXTURES") == "true"

    private val cek = pattern(0x00, 32)
    private val contentNonce = pattern(0x10, 12)
    private val wrapNonce = pattern(0x20, 12)
    private val dsk = pattern(0xA0, 32)

    @Test
    fun generate() {
        if (!enabled) return
        val dir = locateFixturesDir()
        dir.mkdirs()

        writeTextFixture(File(dir, "ime1-text.json"), "hello 世界", Ime1ContentType.TEXT)
        writeTextFixture(File(dir, "ime1-empty-text.json"), "", Ime1ContentType.TEXT)
        writeTextFixture(
            File(dir, "ime1-emoji-long.json"),
            "🎙\uFE0F 录音 " + "a".repeat(1500) + " 结尾",
            Ime1ContentType.MARKDOWN,
        )

        val text = JSONObject(File(dir, "ime1-text.json").readText())
        val sealed = text.getString("sealed")

        val truncated =
            JSONObject(text.toString()).apply {
                put("name", "ime1-truncated")
                put(
                    "cuts",
                    JSONArray(
                        listOf(
                            JSONObject().put("length", 4).put("part", "header-prefix"),
                            JSONObject().put("length", 20).put("part", "header-prefix"),
                            JSONObject().put("length", 60).put("part", "header"),
                            JSONObject().put("length", 94 + 5).put("part", "ciphertext"),
                        ),
                    ),
                )
            }
        File(dir, "ime1-truncated.json").writeText(truncated.toString(2))

        val unknown =
            JSONObject(text.toString()).apply {
                put("name", "ime1-unknown-alg")
                put(
                    "mutations",
                    JSONArray(
                        listOf(
                            JSONObject().put("offset", 4).put("value", 2).put("field", "formatVersion"),
                            JSONObject().put("offset", 5).put("value", 9).put("field", "contentCipher"),
                            JSONObject().put("offset", 6).put("value", 9).put("field", "keyWrapCipher"),
                            JSONObject().put("offset", 7).put("value", 9).put("field", "kdf"),
                            JSONObject().put("offset", 10).put("value", 99).put("field", "contentType"),
                            JSONObject().put("offset", 16).put("value", 16).put("field", "nonceLength"),
                            JSONObject().put("offset", 17).put("value", 48).put("field", "wrappedKeyLength"),
                        ),
                    ),
                )
            }
        File(dir, "ime1-unknown-alg.json").writeText(unknown.toString(2))
        check(sealed.isNotEmpty())

        writeHkdfFixture(File(dir, "hkdf-dsk.json"))
    }

    private fun writeTextFixture(
        file: File,
        plaintext: String,
        contentType: Ime1ContentType,
    ) {
        val routing =
            Ime1Routing
                .Builder(
                    conversationId = "slack:T024BE91L:C024BE92M",
                    clientMessageId = "cli_01JABCDEFGHJKMNPQRSTVWXYZ1",
                    senderUserId = "owner",
                    clientSentAtMillis = 1_733_310_000_123L,
                ).setSenderDeviceId("dev_01JABCDEFGHJKMNPQRSTVWXYZ2")
                .setContentType(contentType)
                .setOrigin(false)
                .build()
        val random = QueueRandom(ArrayDeque(listOf(cek, contentNonce, wrapNonce)))
        val sealed =
            Ime1Codec(randomBytes = random).seal(
                plaintext = plaintext.toByteArray(Charsets.UTF_8),
                routing = routing,
                dsk = dsk,
                direction = Ime1Direction.C2S,
                sessionId = "sess_01JABCDEFGHJKMNPQRSTVWXYZ3",
                dskId = 42,
                targetDeviceId = "dev_01JABCDEFGHJKMNPQRSTVWXYZ2",
            )
        val json =
            JSONObject().apply {
                put("name", file.nameWithoutExtension)
                put("formatVersion", Ime1Header.FORMAT_VERSION)
                put("dsk", dsk.toHex())
                put("dskId", 42)
                put("sessionId", "sess_01JABCDEFGHJKMNPQRSTVWXYZ3")
                put("targetDeviceId", "dev_01JABCDEFGHJKMNPQRSTVWXYZ2")
                put("direction", Ime1Direction.C2S.name)
                put(
                    "routing",
                    JSONObject().apply {
                        put("conversationId", routing.conversationId)
                        put("clientMessageId", routing.clientMessageId)
                        put("senderUserId", routing.senderUserId)
                        put("senderDeviceId", routing.senderDeviceId)
                        put("clientSentAtMillis", routing.clientSentAtMillis)
                        put("contentType", routing.contentType.name)
                        put("origin", routing.origin)
                        put("replyToMessageId", JSONObject.NULL)
                        put("threadId", JSONObject.NULL)
                        put("editTargetMessageId", JSONObject.NULL)
                        put("editVersion", 0)
                        put("attachmentManifestHash", JSONObject.NULL)
                    },
                )
                put("plaintextUtf8", plaintext)
                put("random", JSONArray(listOf(cek.toHex(), contentNonce.toHex(), wrapNonce.toHex())))
                put("sealed", sealed.toHex())
            }
        file.writeText(json.toString(2))
    }

    private fun writeHkdfFixture(file: File) {
        // RFC 5869 Appendix A.1 — the canonical HKDF-SHA256 vector.
        val rfcIkm = "0b".repeat(22).hexToBytes()
        val rfcSalt = ByteArray(13) { it.toByte() }
        val rfcInfo = ByteArray(10) { (0xF0 + it).toByte() }
        val rfcOkm = Hkdf.deriveSha256(rfcIkm, rfcSalt, rfcInfo, 42)

        val transcript = ByteArray(77) { (it * 3).toByte() }
        val masterSecret = pattern(0x40, 32)
        val keys =
            Ime1KeySchedule.derive(
                masterSecret = masterSecret,
                transcript = transcript,
                deviceId = "dev_01JABCDEFGHJKMNPQRSTVWXYZ2",
                sessionId = "sess_01JABCDEFGHJKMNPQRSTVWXYZ3",
                dskId = 42,
            )
        val json =
            JSONObject().apply {
                put("name", "hkdf-dsk")
                put(
                    "rfc5869",
                    JSONArray(
                        listOf(
                            JSONObject().apply {
                                put("case", "A.1")
                                put("ikm", rfcIkm.toHex())
                                put("salt", rfcSalt.toHex())
                                put("info", rfcInfo.toHex())
                                put("length", 42)
                                put("okm", rfcOkm.toHex())
                            },
                        ),
                    ),
                )
                put(
                    "dsk",
                    JSONObject().apply {
                        put("masterSecret", masterSecret.toHex())
                        put("transcript", transcript.toHex())
                        put("deviceId", "dev_01JABCDEFGHJKMNPQRSTVWXYZ2")
                        put("sessionId", "sess_01JABCDEFGHJKMNPQRSTVWXYZ3")
                        put("dskId", 42)
                        put("c2s", keys.c2s.toHex())
                        put("s2c", keys.s2c.toHex())
                    },
                )
            }
        file.writeText(json.toString(2))
    }

    private fun locateFixturesDir(): File {
        var candidate: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (candidate != null) {
            if (File(candidate, "fixtures").isDirectory) return File(candidate, "fixtures")
            if (candidate.name == "core-im-crypto") return File(candidate, "fixtures")
            candidate = candidate.parentFile
        }
        error("cannot locate core-im-crypto/fixtures")
    }

    private fun pattern(
        start: Int,
        size: Int,
    ): ByteArray = ByteArray(size) { (start + it).toByte() }
}
