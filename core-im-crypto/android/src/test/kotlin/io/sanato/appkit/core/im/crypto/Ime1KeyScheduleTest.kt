package io.sanato.appkit.core.im.crypto

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature

/**
 * HKDF + DSK derivation against RFC 5869 and the committed `hkdf-dsk.json`.
 *
 * The `dsk` block is the one the server side mirrors: a fixed master secret +
 * fixed session-response transcript must produce the same `DSK_c2s`/`DSK_s2c`
 * on every platform. If the info labels or the length-prefix fields drift, this
 * fails (docs/im-sdk-architecture.md §5.3).
 */
class Ime1KeyScheduleTest {
    @Test
    fun `HKDF-SHA256 matches RFC 5869 A_1`() {
        val fixture = Fixtures.json("hkdf-dsk.json").getJSONArray("rfc5869")
        for (i in 0 until fixture.length()) {
            val vector = fixture.getJSONObject(i)
            val okm =
                Hkdf.deriveSha256(
                    ikm = vector.getString("ikm").hexToBytes(),
                    salt = vector.getString("salt").hexToBytes(),
                    info = vector.getString("info").hexToBytes(),
                    length = vector.getInt("length"),
                )
            assertArrayEquals(vector.getString("case"), vector.getString("okm").hexToBytes(), okm)
        }
    }

    @Test
    fun `dsk derivation matches the committed fixture`() {
        val dsk = Fixtures.json("hkdf-dsk.json").getJSONObject("dsk")
        val keys =
            Ime1KeySchedule.derive(
                masterSecret = dsk.getString("masterSecret").hexToBytes(),
                transcript = dsk.getString("transcript").hexToBytes(),
                deviceId = dsk.getString("deviceId"),
                sessionId = dsk.getString("sessionId"),
                dskId = dsk.getInt("dskId"),
            )
        assertArrayEquals(dsk.getString("c2s").hexToBytes(), keys.c2s)
        assertArrayEquals(dsk.getString("s2c").hexToBytes(), keys.s2c)
    }

    @Test
    fun `the two directions are independent keys`() {
        val dsk = Fixtures.json("hkdf-dsk.json").getJSONObject("dsk")
        val keys =
            Ime1KeySchedule.derive(
                masterSecret = dsk.getString("masterSecret").hexToBytes(),
                transcript = dsk.getString("transcript").hexToBytes(),
                deviceId = dsk.getString("deviceId"),
                sessionId = dsk.getString("sessionId"),
                dskId = dsk.getInt("dskId"),
            )
        assertNotEquals(keys.c2s.toHex(), keys.s2c.toHex())
    }

    @Test
    fun `changing dskId changes both keys`() {
        val dsk = Fixtures.json("hkdf-dsk.json").getJSONObject("dsk")
        val a =
            Ime1KeySchedule.derive(
                dsk.getString("masterSecret").hexToBytes(),
                dsk.getString("transcript").hexToBytes(),
                dsk.getString("deviceId"),
                dsk.getString("sessionId"),
                42,
            )
        val b =
            Ime1KeySchedule.derive(
                dsk.getString("masterSecret").hexToBytes(),
                dsk.getString("transcript").hexToBytes(),
                dsk.getString("deviceId"),
                dsk.getString("sessionId"),
                43,
            )
        assertNotEquals(a.c2s.toHex(), b.c2s.toHex())
        assertNotEquals(a.s2c.toHex(), b.s2c.toHex())
    }

    @Test
    fun `session response transcript covers every negotiated field`() {
        val base =
            Ime1Transcript.sessionResponse(
                hostId = "8F3A2B1C4D5E6F70",
                sessionId = "sess_1",
                dskId = 42,
                deviceId = "dev_1",
                serverKeyId = "sik_7",
                keyAgreement = "ECDH_P256",
                clientEphPubBase64 = "AQID",
                serverEphPubBase64 = "BAUG",
                wrappedMasterSecretBase64 = "",
                clientNonceBase64 = "BwcHBwcHBwcHBwcHBwcHBw==",
                serverNonceBase64 = "CAgICAgICAgICAgICAgICAg=",
                serverTimestamp = 1_733_310_000_456,
                expiresAt = 1_733_313_600_000,
            )
        val variants =
            listOf(
                base,
                base.copyWith(hostId = "0F3A2B1C4D5E6F70"),
                base.copyWith(sessionId = "sess_2"),
                base.copyWith(dskId = 43),
                base.copyWith(deviceId = "dev_2"),
                base.copyWith(serverKeyId = "sik_8"),
                base.copyWith(keyAgreement = "RSA_OAEP_SHA256"),
                base.copyWith(clientEphPubBase64 = "AQIE"),
                base.copyWith(serverEphPubBase64 = "BAUH"),
                base.copyWith(clientNonceBase64 = "CQkJCQkJCQkJCQkJCQkJCQ=="),
                base.copyWith(serverNonceBase64 = "CgoKCgoKCgoKCgoKCgoKCgo="),
                base.copyWith(serverTimestamp = 1_733_310_000_457),
                base.copyWith(expiresAt = 1_733_313_600_001),
            )
        // Every single-field change must change the signed bytes — otherwise a
        // MITM could downgrade the algorithm / shorten the expiry / swap a key
        // without invalidating the signature (docs §0.2 S2).
        variants.drop(1).forEach { variant ->
            assertNotEquals("transcript did not cover a field", base.toHex(), variant.toHex())
        }
    }

    @Test
    fun `ECDSA signature verifies and tampering fails`() {
        val keyPair = KeyPairGenerator.getInstance("EC").apply { initialize(256) }.generateKeyPair()
        val data = "IM-SESSION-V2\u0000transcript".toByteArray()
        val signature =
            Signature.getInstance("SHA256withECDSA").run {
                initSign(keyPair.private)
                update(data)
                sign()
            }
        assert(Ime1Signature.verify(keyPair.public.encoded, data, signature))
        assert(!Ime1Signature.verify(keyPair.public.encoded, data + 0, signature))
        assert(!Ime1Signature.verify(byteArrayOf(1, 2, 3), data, signature))
    }

    @Test
    fun `in-memory device key store agrees keys with a peer and unwraps RSA`() {
        val alice = InMemoryImDeviceKeyStore.generate()
        val bob = InMemoryImDeviceKeyStore.generate()
        val aliceShared = alice.keyAgreement(bob.publicKey())!!
        val bobShared = bob.keyAgreement(alice.publicKey())!!
        assertArrayEquals(aliceShared, bobShared)

        val wrapped = InMemoryImDeviceKeyStore.wrapRsa(bob.rsaWrapPublicKey(), ByteArray(32) { it.toByte() })
        assertArrayEquals(ByteArray(32) { it.toByte() }, bob.unwrapRsa(wrapped))
    }

    @Test
    fun `enroll transcript binds rsaWrapPublicKey against MITM swap`() {
        val a =
            Ime1Transcript.enroll(
                deviceId = "dev_1",
                dikPublicKey = byteArrayOf(1, 2, 3),
                rsaWrapPublicKey = byteArrayOf(10, 20, 30),
                enrollmentCode = "CODE",
                nonce = ByteArray(16) { 1 },
                timestamp = 1_733_310_000_000L,
            )
        val b =
            Ime1Transcript.enroll(
                deviceId = "dev_1",
                dikPublicKey = byteArrayOf(1, 2, 3),
                rsaWrapPublicKey = byteArrayOf(10, 20, 31),
                enrollmentCode = "CODE",
                nonce = ByteArray(16) { 1 },
                timestamp = 1_733_310_000_000L,
            )
        assertNotEquals(a.toHex(), b.toHex())
    }

    @Test
    fun `destroyed ephemeral key rejects further use`() {
        val eph = Ime1EphemeralKey.generate()
        val peer = Ime1EphemeralKey.generate()
        val peerPub = peer.publicKey()
        eph.destroy()
        peer.destroy()
        assert(runCatching { eph.publicKey() }.exceptionOrNull() is IllegalStateException)
        assert(runCatching { eph.agree(peerPub) }.exceptionOrNull() is IllegalStateException)
    }

    private fun ByteArray.copyWith(
        hostId: String? = null,
        sessionId: String? = null,
        dskId: Int? = null,
        deviceId: String? = null,
        serverKeyId: String? = null,
        keyAgreement: String? = null,
        clientEphPubBase64: String? = null,
        serverEphPubBase64: String? = null,
        clientNonceBase64: String? = null,
        serverNonceBase64: String? = null,
        serverTimestamp: Long? = null,
        expiresAt: Long? = null,
    ): ByteArray =
        Ime1Transcript.sessionResponse(
            hostId = hostId ?: "8F3A2B1C4D5E6F70",
            sessionId = sessionId ?: "sess_1",
            dskId = dskId ?: 42,
            deviceId = deviceId ?: "dev_1",
            serverKeyId = serverKeyId ?: "sik_7",
            keyAgreement = keyAgreement ?: "ECDH_P256",
            clientEphPubBase64 = clientEphPubBase64 ?: "AQID",
            serverEphPubBase64 = serverEphPubBase64 ?: "BAUG",
            wrappedMasterSecretBase64 = "",
            clientNonceBase64 = clientNonceBase64 ?: "BwcHBwcHBwcHBwcHBwcHBw==",
            serverNonceBase64 = serverNonceBase64 ?: "CAgICAgICAgICAgICAgICAg=",
            serverTimestamp = serverTimestamp ?: 1_733_310_000_456,
            expiresAt = expiresAt ?: 1_733_313_600_000,
        )
}
