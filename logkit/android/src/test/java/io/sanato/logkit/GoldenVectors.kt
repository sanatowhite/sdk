package io.sanato.logkit

import io.sanato.logkit.format.Envelope
import io.sanato.logkit.format.LogRecordData
import java.io.File
import java.math.BigInteger
import java.security.AlgorithmParameters
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Base64

/**
 * Cross-toolchain golden vector for the `LKF1` disk format — the **Kotlin half**.
 *
 * `:logkit` and `logkit/ios/Sources/AppKitLogKit` must write byte-compatible files: same header layout,
 * same frame layout, same record layout, same ECIES/HKDF parameters. "It looks identical" is not
 * evidence, so each half of the repo owns one committed fixture:
 *
 *  - `android-written-lkf1.logkit` — produced here by the real [LogWriter] pipeline, decoded and
 *    asserted field-by-field by `LogFormatGoldenVectorTests` on the Swift side.
 *  - `ios-written-lkf1.logkit` — produced by the Swift writer, decoded here by
 *    [GoldenVectorInteropTest] with an independent decoder (the same code path
 *    `tools/logkit-decrypt` uses).
 *
 * Both fixtures use the throwaway key pair in
 * `logkit/fixtures/golden-p256-private-key.pem` (TEST ONLY — it is not, and
 * must never become, a production recipient key).
 *
 * ## Regenerating
 *
 * `LOGKIT_GOLDEN_WRITE=1 ./gradlew :logkit:test` overwrites the Android fixture instead of
 * asserting against it; the matching Swift test has to be re-run with the same env var so both
 * sides agree again. Changing either writer without updating both fixtures is exactly the failure
 * this file exists to catch.
 */
internal object GoldenVectors {
    const val FIXTURES_DIR = "logkit/fixtures"
    const val ANDROID_FIXTURE = "android-written-lkf1.logkit"
    const val IOS_FIXTURE = "ios-written-lkf1.logkit"
    const val PRIVATE_KEY_FILE = "golden-p256-private-key.pem"

    /** SHA-256(SPKI DER)[0,4) as uint32 BE — see [BuiltInRecipientKey.KEY_ID]. */
    const val KEY_ID: Int = 0x4EFF3DDC.toInt()

    const val PROCESS_TAG = "golden"
    const val PID = 4242

    /** Android's `LogFileSet.nextFileSeq()` yields 0 for the first file in an empty directory. */
    const val FILE_SEQ = 0L
    const val CREATED_AT_WALL_MILLIS = 1_700_000_000_000L
    const val CREATED_AT_ELAPSED_NANOS = 1_000_000_000L

    /** The header metadata every golden fixture carries. `producer` differs per platform. */
    fun metadata(producer: String): Map<String, String> =
        linkedMapOf(
            "app" to "logkit-golden",
            "producer" to producer,
            "spec" to "lkf1-v1",
        )

    /**
     * The three records every golden fixture holds — deliberately including the awkward shapes a
     * naive encoder gets wrong: a multi-byte UTF-8 message, and an all-empty record (zero-length
     * tag/thread/message is legal and must still round-trip).
     *
     * Records 0 and 1 live in frame 0, record 2 in frame 1, so `frameIndex`/nonce sequencing is
     * covered too.
     */
    fun records(): List<LogRecordData> =
        listOf(
            LogRecordData(
                seq = 0,
                wallMillis = CREATED_AT_WALL_MILLIS + 1,
                elapsedNanos = 1_000L,
                threadId = 1,
                level = LogLevel.DEBUG.wireValue,
                tag = "golden",
                threadName = "main",
                message = "hello from LKF1",
            ),
            LogRecordData(
                seq = 1,
                wallMillis = CREATED_AT_WALL_MILLIS + 2,
                elapsedNanos = 2_000L,
                threadId = 17,
                level = LogLevel.WARN.wireValue,
                tag = "checkout",
                threadName = "worker-1",
                message = "unicode \u2713 \u4e2d\u6587 \u00e9moji \uD83D\uDE80",
            ),
            LogRecordData(
                seq = 2,
                wallMillis = CREATED_AT_WALL_MILLIS + 3,
                elapsedNanos = 3_000L,
                threadId = 256,
                level = LogLevel.ERROR.wireValue,
                tag = "",
                threadName = "",
                message = "",
            ),
        )

    /** Records per frame, matching what the Swift writer produces for these same records. */
    val FRAME_BOUNDARIES: List<IntRange> = listOf(0..1, 2..2)

    /**
     * Runs the **real** writer pipeline ([LogWriter], not a hand-assembled file) over the golden
     * records and returns the resulting file's bytes.
     *
     * Everything nondeterministic is injected: clock, `SecureRandom` (hence the content key, the
     * ephemeral EC key, the nonce salt and the key-wrap nonce), pid and process tag. Two runs on
     * the same JDK therefore produce identical bytes, which is what makes "the committed fixture
     * still matches the current writer" a checkable claim rather than a hope.
     */
    fun buildAndroidFixtureBytes(): ByteArray {
        val directory = File(createTempDir(), "golden")
        val queue = ManualPollQueue()
        val builder =
            LogKitConfig
                .Builder()
                .setMaxFileBytes(1L * 1024 * 1024)
                .setTotalBudgetBytes(5L * 1024 * 1024)
                .setMaxFileCount(24)
                .setFrameLingerMillis(0)
        metadata("android").forEach { (key, value) -> builder.putMetadata(key, value) }
        val config = builder.build()
        val writer =
            LogWriter(
                queue = queue,
                config = config,
                directory = FileLogDirectory(directory),
                crypto = RealCrypto(recipientPublicKeyDer(), KEY_ID, FixedSecureRandom()),
                clock = FixedClock(CREATED_AT_WALL_MILLIS, CREATED_AT_ELAPSED_NANOS),
                diagnostics = Diagnostics(),
                coordinator = NoopCoordinator,
                resolveProcessTag = { PROCESS_TAG },
                providePid = { PID },
            )

        val records = records()
        for (range in FRAME_BOUNDARIES) {
            for (index in range) queue.offer(QueueItem.Entry(records[index]))
            writer.drainAndFlushInline()
        }

        val files = directory.listFiles().orEmpty().sortedBy { it.name }
        require(files.size == 1) { "golden fixture must be exactly one file, got ${files.size}" }
        return files[0].readBytes()
    }

    /** Walks up from the module dir, so the fixture path works from `:logkit` and from a root run. */
    fun fixturesDir(): File {
        var candidate: File? = File("").absoluteFile
        while (candidate != null) {
            val dir = File(candidate, FIXTURES_DIR)
            if (dir.isDirectory) return dir
            candidate = candidate.parentFile
        }
        error("could not locate $FIXTURES_DIR from ${File("").absolutePath}")
    }

    fun fixture(name: String): File = fixturesDir().resolve(name)

    fun shouldWrite(): Boolean =
        System.getenv("LOGKIT_GOLDEN_WRITE") == "1" || System.getProperty("logkit.golden.write") == "true"

    fun loadPrivateKey(): PrivateKey = pemToPrivateKey(fixture(PRIVATE_KEY_FILE).readText(Charsets.UTF_8))

    /**
     * Re-derives the SubjectPublicKeyInfo DER from the same PEM the fixture uses. Doing it from
     * the private key (rather than shipping a second file that could drift) is the point: the
     * fixture's `keyId` and its wrapped content key are then provably about one key pair.
     */
    fun recipientPublicKeyDer(): ByteArray {
        val pkcs8 = pkcs8Of(fixture(PRIVATE_KEY_FILE).readText(Charsets.UTF_8))
        // A PKCS#8 `PrivateKeyInfo` for EC ends with the `ECPrivateKey`'s `[1] publicKey` BIT
        // STRING, whose payload is the 65-byte uncompressed point.
        val point = pkcs8.copyOfRange(pkcs8.size - 65, pkcs8.size)
        require(point[0] == 0x04.toByte()) { "PKCS#8 tail is not an uncompressed EC point" }
        val params: ECParameterSpec =
            AlgorithmParameters.getInstance("EC").let {
                it.init(ECGenParameterSpec("secp256r1"))
                it.getParameterSpec(ECParameterSpec::class.java)
            }
        val x = BigInteger(1, point.copyOfRange(1, 33))
        val y = BigInteger(1, point.copyOfRange(33, 65))
        return KeyFactory.getInstance("EC").generatePublic(ECPublicKeySpec(ECPoint(x, y), params)).encoded
    }

    private fun pkcs8Of(pem: String): ByteArray = Base64.getDecoder().decode(pemBase64(pem))

    private fun pemToPrivateKey(pem: String): PrivateKey =
        KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(pkcs8Of(pem)))

    private fun pemBase64(pem: String): String =
        pem
            .lineSequence()
            .filterNot { it.startsWith("-----") }
            .joinToString("")
            .trim()

    private fun createTempDir(): File =
        kotlin.io.path
            .createTempDirectory("logkit-golden")
            .toFile()
            .also { it.deleteOnExit() }

    /** A clock that never moves — the fixture's timestamps must be reproducible. */
    private class FixedClock(
        private val wall: Long,
        private val nanos: Long,
    ) : Clock {
        override fun wallMillis(): Long = wall

        override fun nanoTime(): Long = nanos
    }

    private object NoopCoordinator : FlushCoordinator {
        override fun pendingFlushTarget(): Long = 0L

        override fun onSynced(throughSeq: Long) = Unit

        override fun onDrained(count: Int) = Unit
    }

    /**
     * Deterministic `SecureRandom`: the same JDK produces the same file every run, so the
     * committed fixture can be re-derived and compared byte-for-byte.
     */
    internal class FixedSecureRandom(
        seed: Long = 0x4C4B465F31L,
    ) : SecureRandom() {
        private var state = seed

        private fun nextByte(): Byte {
            state = state * 6364136223846793005L + 1442695040888963407L
            return ((state ushr 33) and 0xFF).toByte()
        }

        override fun nextBytes(bytes: ByteArray) {
            for (i in bytes.indices) bytes[i] = nextByte()
        }

        /** A fixed sequence is the whole point — external entropy must not move it. */
        override fun setSeed(seed: ByteArray?) = Unit
    }

    /** Keeps [Envelope] referenced so the wrapped-key length stays pinned in one place. */
    @Suppress("unused")
    private val wrappedKeyLength: Int = Envelope.WRAPPED_KEY_LEN
}
