package io.sanato.appkit.core.im.crypto

import org.json.JSONObject
import java.io.File

/**
 * Locates the committed cross-platform fixtures.
 *
 * They live at `core-im-crypto/fixtures/` (module root, *outside* the Android
 * source set) because the iOS + server test suites read the same files — a
 * fixture that only exists in a test resource jar is unusable from Swift or a
 * Kotlin/JVM gateway. See docs/im-sdk-architecture.md §5.10, §11.3.
 */
internal object Fixtures {
    private val dir: File by lazy {
        var candidate: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (candidate != null) {
            val fixtures = File(candidate, "fixtures")
            if (File(fixtures, "ime1-text.json").isFile) return@lazy fixtures
            candidate = candidate.parentFile
        }
        error("core-im-crypto/fixtures not found from user.dir=${System.getProperty("user.dir")}")
    }

    fun json(name: String): JSONObject = JSONObject(File(dir, name).readText())
}

internal fun String.hexToBytes(): ByteArray {
    require(length % 2 == 0) { "odd hex length" }
    return ByteArray(length / 2) { i -> substring(i * 2, i * 2 + 2).toInt(16).toByte() }
}

internal fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }

/** Deterministic random seam: hands out the fixture's bytes in seal() order. */
internal class QueueRandom(
    private val chunks: ArrayDeque<ByteArray>,
) : (Int) -> ByteArray {
    override fun invoke(size: Int): ByteArray {
        val chunk = chunks.removeFirstOrNull() ?: error("random stream exhausted at $size")
        check(chunk.size == size) { "expected $size random bytes, fixture has ${chunk.size}" }
        // Hand out a copy: Ime1Codec zeroises the buffers it received (the CEK),
        // so returning the fixture's own array would blank the golden vector.
        return chunk.copyOf()
    }
}
