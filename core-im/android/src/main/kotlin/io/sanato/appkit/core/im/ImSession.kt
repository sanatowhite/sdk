package io.sanato.appkit.core.im

import io.sanato.appkit.core.im.crypto.Ime1SessionKeys

/**
 * An established device session: which device, which `dskId`, and the two
 * direction keys.
 *
 * Lifetime (docs/im-sdk-architecture.md §5.3, §5.8.1): 24 h / 2^20 messages /
 * token refresh, whichever comes first. It is memory-only — a cold start always
 * re-handshakes. When it is replaced, the old keys may stay usable for ≥ 10
 * minutes so in-flight envelopes still decrypt.
 */
public class ImSession internal constructor(
    public val deviceId: String,
    public val sessionId: String,
    public val dskId: Int,
    public val serverKeyId: String,
    public val expiresAtMillis: Long,
    public val keys: Ime1SessionKeys,
) {
    public fun isExpired(
        nowMillis: Long,
        skewMillis: Long = DEFAULT_SKEW_MILLIS,
    ): Boolean = nowMillis >= expiresAtMillis - skewMillis

    /** Cryptographic erase — call it before dropping the last reference. */
    public fun zeroize() {
        keys.zeroize()
    }

    override fun toString(): String =
        "ImSession(deviceId=$deviceId, sessionId=$sessionId, dskId=$dskId, expiresAt=$expiresAtMillis)"

    public companion object {
        /** Clock-skew allowance (§5.8.4: the client must not trust its own clock blindly). */
        public const val DEFAULT_SKEW_MILLIS: Long = 60_000L
    }
}

/**
 * Which server identity key [ImServerTrust] should use, and the pinned bytes for it.
 *
 * v1 pins one SIK public key compiled into the app (or injected by the host),
 * which is what makes a malicious TLS terminator unable to swap keys
 * (docs/im-sdk-architecture.md §0.2 S3). The Root-signed `Signed Keyset` with a
 * monotonic `version` is the Phase 3 upgrade path; [additionalKeys] exists so a
 * rotation overlap can be shipped without an API change.
 */
public class ImServerTrust private constructor(
    public val currentKeyId: String,
    /**
     * The hub identity bound into every V2 transcript:
     * `upper-hex(SHA-256(SIK SPKI DER)[:8])`. Derived from the **pinned** key, so
     * the client cannot be tricked into using a `hostId` that does not match the
     * key it verifies with (docs/im-sdk-architecture.md §5.3.1).
     */
    public val hostId: String,
    private val keys: Map<String, ByteArray>,
) {
    /** Constant-time-ish lookup; a missing key id fails closed. */
    public fun publicKeyFor(keyId: String): ByteArray? = keys[keyId]

    public fun verify(
        keyId: String,
        data: ByteArray,
        signature: ByteArray,
    ): Boolean {
        val key = keys[keyId] ?: return false
        return io.sanato.appkit.core.im.crypto.Ime1Signature
            .verify(key, data, signature)
    }

    public class Builder(
        private val keyId: String,
        private val publicKeySpki: ByteArray,
    ) {
        private val extra = LinkedHashMap<String, ByteArray>()

        public fun addKey(
            keyId: String,
            publicKeySpki: ByteArray,
        ): Builder = apply { extra[keyId] = publicKeySpki }

        public fun build(): ImServerTrust {
            require(keyId.isNotEmpty()) { "currentKeyId must not be empty" }
            require(publicKeySpki.isNotEmpty()) { "SIK public key must not be empty" }
            return ImServerTrust(
                currentKeyId = keyId,
                hostId =
                    io.sanato.appkit.core.im.crypto.Ime1Transcript
                        .hostId(publicKeySpki),
                keys = LinkedHashMap(extra).apply { put(keyId, publicKeySpki) },
            )
        }
    }

    override fun toString(): String = "ImServerTrust(host=$hostId, current=$currentKeyId, keys=${keys.keys})"

    public companion object {
        public fun pinned(
            serverKeyId: String,
            publicKeySpki: ByteArray,
        ): ImServerTrust = Builder(serverKeyId, publicKeySpki).build()
    }
}
