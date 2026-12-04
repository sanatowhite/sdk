package io.sanato.appkit.core.im.crypto

/**
 * Every failure raised by the `IME1` container / key-schedule layer.
 *
 * Deliberately a standalone hierarchy (not mixed into `:core-net`'s `AppError`):
 * `:core-im-crypto` has zero internal dependencies, and throwing from a
 * `public inline` function would bake these types into every consumer's
 * bytecode (ADR 0009). `:core-im` maps these to its own `ImError.Crypto`.
 *
 * The messages deliberately never include key material, nonces or plaintext —
 * only lengths, field names and algorithm ids. A crash report or `toString()`
 * must stay safe to ship to telemetry.
 */
public sealed class ImCryptoError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    /** An algorithm id outside the v1 whitelist. Never fall back — fail closed. */
    public class UnsupportedAlgorithm(
        public val field: String,
        public val value: Int,
    ) : ImCryptoError("unsupported $field=$value")

    /** A `flags` bit this version does not implement (v1: compression is bit0). */
    public class UnsupportedFeature(
        public val feature: String,
    ) : ImCryptoError("unsupported feature: $feature")

    /** The fixed header is structurally invalid (magic/lengths/range). */
    public class HeaderCorrupted(
        public val reason: String,
    ) : ImCryptoError("header corrupted: $reason")

    /** The container is shorter than the header/ciphertext/tag it declares. */
    public class Truncated(
        public val part: String,
        public val expected: Int,
        public val actual: Int,
    ) : ImCryptoError("truncated $part: expected $expected bytes, actual $actual")

    /** AES-GCM tag verification failed — the ciphertext or the AAD was tampered with. */
    public class AuthenticationFailed(
        public val part: String,
        cause: Throwable? = null,
    ) : ImCryptoError("authentication failed: $part", cause)

    /** The outer routing fields disagree with the sealed header (downgrade/splice). */
    public class AadMismatch(
        public val field: String,
        public val outer: String,
        public val sealed: String,
    ) : ImCryptoError("AAD field $field mismatch: outer=$outer sealed=$sealed")

    /** A key with the wrong size was supplied (every symmetric key here is 32 bytes). */
    public class InvalidKey(
        public val field: String,
        public val actualBytes: Int,
    ) : ImCryptoError("invalid $field: $actualBytes bytes, expected 32")

    /** The plaintext (or the declared container) exceeds the configured cap. */
    public class ContentTooLarge(
        public val actualBytes: Int,
        public val maxBytes: Int,
    ) : ImCryptoError("content too large: $actualBytes bytes, cap is $maxBytes")
}
