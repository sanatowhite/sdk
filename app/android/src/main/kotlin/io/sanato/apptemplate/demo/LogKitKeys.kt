package io.sanato.apptemplate.demo

import android.content.Context
import java.io.File
import java.security.KeyFactory
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.PKCS8EncodedKeySpec
import java.util.Base64
import java.util.zip.CRC32

/**
 * Everything the `log` row needs to go from "the SDK wrote bytes" to "the SDK read them back":
 * the recipient private key, an unrelated key to prove the wrong-key contract, and a corruptor
 * that damages exactly one frame.
 *
 * The key is **pushed by `run-android-demo.sh`**, not packaged: it is
 * `logkit/android/keys/debug-private-key.pem`, the THROWAWAY key this template deliberately commits and
 * documents as "so anyone can read the logs their dev build just produced". Shipping a private key
 * inside an APK — even this one — is the exact mistake `logkit/android/keys/README.md` tells forks to avoid,
 * so no build type contains it; the row instead reads it from the app's own external files
 * directory, where only a local script run puts it. A build without the push still proves the
 * `KEY_MISMATCH` half of the reader contract, which is why that branch exists.
 */
internal const val LOG_RECIPIENT_KEY_FILE: String = "logkit-demo-key.pem"

/** `null` means "no recipient private key was pushed into this run", not "the key is broken". */
internal fun logRecipientPrivateKeyOrNull(context: Context): PrivateKey? {
    val directory = context.getExternalFilesDir(null) ?: context.filesDir
    val keyFile = File(directory, LOG_RECIPIENT_KEY_FILE)
    if (!keyFile.isFile) return null
    return runCatching { pkcs8PrivateKey(keyFile.readText()) }.getOrNull()
}

/** An unrelated P-256 key, to assert that a wrong key is reported as `KEY_MISMATCH`. */
internal fun ephemeralEcPrivateKey(): PrivateKey =
    KeyPairGenerator
        .getInstance("EC")
        .apply { initialize(ECGenParameterSpec("secp256r1")) }
        .generateKeyPair()
        .private

/** PKCS#8 PEM → `PrivateKey`; the same 6 lines `tools/logkit-decrypt`'s `PemKeyLoader` uses. */
internal fun pkcs8PrivateKey(pem: String): PrivateKey {
    val base64 =
        pem
            .lineSequence()
            .filterNot { it.startsWith("-----") }
            .joinToString("")
            .trim()
    val der = Base64.getDecoder().decode(base64)
    return KeyFactory.getInstance("EC").generatePrivate(PKCS8EncodedKeySpec(der))
}

/** Where a frame's ciphertext starts, plus how many records that frame carries. */
internal class FrameCorruption(
    val payloadOffset: Int,
    val recordCount: Int,
)

/**
 * Flips one byte of the **second** frame's ciphertext, in place.
 *
 * Frame layout (see `logkit/format/FrameCodec`): a 40-byte header followed by `payloadLen` bytes of
 * AES-256-GCM ciphertext, and frames are independent — every frame has its own deflate stream, its
 * own nonce (file salt ‖ frameIndex) and its own tag. That independence is what makes "one damaged
 * frame costs one frame" assertable: corrupting a ciphertext byte leaves the header (and therefore
 * the frame boundary) intact, so the reader parses the frame, fails authentication on it, drops it
 * and resynchronises on the next header.
 *
 * Walking the frames rather than poking a fixed offset matters: the file header's length depends on
 * the metadata map, so a hard-coded offset would sometimes land in the header.
 */
internal fun corruptSecondFramePayload(bytes: ByteArray): FrameCorruption? {
    var offset = FILE_HEADER_MIN_BYTES
    var frameIndex = 0
    while (offset + FRAME_HEADER_BYTES <= bytes.size) {
        if (!isFrameHeaderAt(bytes, offset)) {
            offset++
            continue
        }
        val payloadLength = readIntBigEndian(bytes, offset + PAYLOAD_LEN_FIELD)
        if (frameIndex == 1 && payloadLength > 0) {
            val payloadOffset = offset + FRAME_HEADER_BYTES
            if (payloadOffset >= bytes.size) return null
            bytes[payloadOffset] = (bytes[payloadOffset].toInt() xor 0xFF).toByte()
            return FrameCorruption(payloadOffset, readIntBigEndian(bytes, offset + RECORD_COUNT_FIELD))
        }
        frameIndex++
        offset += FRAME_HEADER_BYTES + payloadLength
    }
    return null
}

/** Magic + the header's own CRC, so a stray `LKFR` inside metadata cannot be mistaken for a frame. */
private fun isFrameHeaderAt(
    bytes: ByteArray,
    offset: Int,
): Boolean {
    if (readIntBigEndian(bytes, offset) != FRAME_MAGIC) return false
    val crc = CRC32().apply { update(bytes, offset, FRAME_HEADER_BYTES - 4) }.value
    return readIntBigEndian(bytes, offset + FRAME_HEADER_BYTES - 4) == crc.toInt()
}

private fun readIntBigEndian(
    bytes: ByteArray,
    offset: Int,
): Int {
    if (offset + 4 > bytes.size) return 0
    return ((bytes[offset].toInt() and 0xFF) shl 24) or
        ((bytes[offset + 1].toInt() and 0xFF) shl 16) or
        ((bytes[offset + 2].toInt() and 0xFF) shl 8) or
        (bytes[offset + 3].toInt() and 0xFF)
}

/** "LKFR" — `FrameCodec.MAGIC`, which is `internal` to `:logkit`. */
private const val FRAME_MAGIC: Int = 0x4C4B4652
private const val FRAME_HEADER_BYTES: Int = 40
private const val RECORD_COUNT_FIELD: Int = 24
private const val PAYLOAD_LEN_FIELD: Int = 32

/** The header is 64 bytes fixed plus the metadata map, so frames never start earlier than this. */
private const val FILE_HEADER_MIN_BYTES: Int = 64
