package io.sanato.appkit.core.im.crypto

/**
 * Which side produced the CEK wrap. Independent keys per direction are what
 * make AES-GCM nonce reuse and reflection attacks structurally impossible
 * (docs/im-sdk-architecture.md §5.3, review finding S1).
 *
 * `wireValue` is what goes into `AAD_wrap.direction`.
 */
public enum class Ime1Direction(
    public val wireValue: Int,
) {
    /** Client → server; wraps with `DSK_c2s`. */
    C2S(1),

    /** Server → client; wraps with `DSK_s2c`. */
    S2C(2),
}
