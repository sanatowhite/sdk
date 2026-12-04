package io.sanato.appkit.core.im

import io.sanato.appkit.core.im.crypto.ImCryptoError
import io.sanato.appkit.core.im.crypto.Ime1Codec
import io.sanato.appkit.core.im.crypto.Ime1Direction
import io.sanato.appkit.core.im.crypto.Ime1Routing

/**
 * Seals/opens the message body. Exists as a seam so `DefaultImClient` never
 * imports a crypto type and so tests can use an identity sealer
 * (docs/im-sdk-architecture.md §2.2).
 *
 * The default implementation is [Ime1Sealer]. A host should not replace it in
 * production: `IME1` is the cross-platform format contract.
 */
public interface ImSealer {
    /**
     * @return the `IME1` container, ready to be base64'd into an [ImEnvelope].
     * @throws ImError.Crypto on any crypto failure.
     */
    public fun seal(
        plaintext: ByteArray,
        routing: Ime1Routing,
        session: ImSession,
        direction: Ime1Direction,
    ): ByteArray

    /** @throws ImError.Crypto on any authentication/format failure — never returns tampered bytes. */
    public fun open(
        sealed: ByteArray,
        routing: Ime1Routing,
        session: ImSession,
        direction: Ime1Direction,
    ): ByteArray
}

/** [ImSealer] backed by the frozen `IME1` container. */
public class Ime1Sealer(
    private val codec: Ime1Codec = Ime1Codec(),
) : ImSealer {
    override fun seal(
        plaintext: ByteArray,
        routing: Ime1Routing,
        session: ImSession,
        direction: Ime1Direction,
    ): ByteArray =
        try {
            codec.seal(
                plaintext = plaintext,
                routing = routing,
                dsk = if (direction == Ime1Direction.C2S) session.keys.c2s else session.keys.s2c,
                direction = direction,
                sessionId = session.sessionId,
                dskId = session.dskId,
                // The device this session belongs to is the wrap target in both
                // directions: it is the sender for c2s and the recipient for s2c.
                targetDeviceId = session.deviceId,
            )
        } catch (e: ImCryptoError) {
            throw ImError.Crypto(e.message ?: "seal failed", e)
        }

    override fun open(
        sealed: ByteArray,
        routing: Ime1Routing,
        session: ImSession,
        direction: Ime1Direction,
    ): ByteArray =
        try {
            codec.open(
                sealed = sealed,
                routing = routing,
                dsk = if (direction == Ime1Direction.C2S) session.keys.c2s else session.keys.s2c,
                direction = direction,
                sessionId = session.sessionId,
                targetDeviceId = session.deviceId,
            )
        } catch (e: ImCryptoError) {
            throw ImError.Crypto(e.message ?: "open failed", e)
        }
}
