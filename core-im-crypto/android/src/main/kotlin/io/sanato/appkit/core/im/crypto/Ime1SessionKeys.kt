package io.sanato.appkit.core.im.crypto

/**
 * The two per-session keys handed to `IME1`.
 *
 * Both are 32 bytes and live in memory only (docs/im-sdk-architecture.md §5.3):
 * a process restart drops them and the next cold start re-handshakes. Never
 * persist these, never log them, never let them leave the process boundary.
 */
public class Ime1SessionKeys internal constructor(
    public val c2s: ByteArray,
    public val s2c: ByteArray,
) {
    init {
        require(c2s.size == 32) { "DSK_c2s must be 32 bytes" }
        require(s2c.size == 32) { "DSK_s2c must be 32 bytes" }
    }

    /** Best-effort zeroisation for the sign-out path. */
    public fun zeroize() {
        c2s.fill(0)
        s2c.fill(0)
    }

    override fun toString(): String = "Ime1SessionKeys(c2s=***, s2c=***)"
}
