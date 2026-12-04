package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.crypto.Ime1EphemeralKey
import io.sanato.appkit.core.im.crypto.Ime1KeySchedule
import io.sanato.appkit.core.im.crypto.Ime1Transcript
import io.sanato.appkit.core.im.crypto.InMemoryImDeviceKeyStore
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

@OptIn(ExperimentalCoroutinesApi::class)
class ImHandshakeAndSessionTest {
    private val now = 1_733_310_000_000L

    @Test
    fun `register and establish ECDH derives identical c2s and s2c keys on both sides`() =
        runTest {
            val deviceKeys = InMemoryImDeviceKeyStore.generate()
            val serverSik = InMemoryImDeviceKeyStore.generate()
            val trust = ImServerTrust.pinned("sik_1", serverSik.publicKey())
            var serverDerived: io.sanato.appkit.core.im.crypto.Ime1SessionKeys? = null
            val seenNonces = mutableListOf<String>()

            val control =
                FakeControlChannel { frame ->
                    seenNonces += frame.nonce
                    // Nonce must be RTDB-path-safe (no /, +, =).
                    assertFalse(frame.nonce.contains('/'))
                    assertFalse(frame.nonce.contains('+'))
                    assertFalse(frame.nonce.contains('='))
                    when (frame.op) {
                        ImControlOp.DeviceRegister -> {
                            val rawNonce = ImBase64.decodeUrlOrStd(frame.nonce)!!
                            val expectedTranscript =
                                Ime1Transcript.enroll(
                                    deviceId = frame.deviceId,
                                    dikPublicKey = ImBase64.decode(frame.body["dikPub"]!!)!!,
                                    rsaWrapPublicKey = ImBase64.decode(frame.body["rsaWrapPub"]!!)!!,
                                    enrollmentCode = frame.body["enrollmentCode"]!!,
                                    nonce = rawNonce,
                                    timestamp = frame.ts,
                                )
                            assertTrue(
                                io.sanato.appkit.core.im.crypto.Ime1Signature.verify(
                                    deviceKeys.publicKey(),
                                    expectedTranscript,
                                    ImBase64.decode(frame.sig)!!,
                                ),
                            )
                            val resTs = now + 50
                            val resTranscript =
                                Ime1Transcript.deviceRegistered(
                                    frame.deviceId,
                                    "u_owner",
                                    rawNonce,
                                    resTs,
                                )
                            listOf(
                                ImControlFrame
                                    .Builder(ImControlOp.DeviceRegistered, "srv", frame.nonce)
                                    .setTargetDeviceId(frame.deviceId)
                                    .setTs(resTs)
                                    .addBody("uid", "u_owner")
                                    .addBody("serverKeyId", "sik_1")
                                    .setSignature(ImBase64.encode(serverSik.sign(resTranscript)))
                                    .build(),
                            )
                        }

                        ImControlOp.SessionRequest -> {
                            val clientNonce = ImBase64.decodeUrlOrStd(frame.nonce)!!
                            val clientEphPub = ImBase64.decode(frame.body["clientEphPub"]!!)!!
                            val serverEph = Ime1EphemeralKey.generate()
                            val serverNonce = ByteArray(16) { (it + 0x50).toByte() }
                            val serverTs = now + 100
                            val expiresAt = now + 3_600_000L
                            val hostId = Ime1Transcript.hostId(serverSik.publicKey())
                            val transcript =
                                Ime1Transcript.sessionResponse(
                                    hostId = hostId,
                                    sessionId = "sess_1",
                                    dskId = 7,
                                    deviceId = frame.deviceId,
                                    serverKeyId = "sik_1",
                                    keyAgreement = "ECDH_P256",
                                    clientEphPubBase64 = ImBase64.encode(clientEphPub),
                                    serverEphPubBase64 = ImBase64.encode(serverEph.publicKey()),
                                    wrappedMasterSecretBase64 = "",
                                    clientNonceBase64 = frame.nonce,
                                    serverNonceBase64 = ImBase64.encode(serverNonce),
                                    serverTimestamp = serverTs,
                                    expiresAt = expiresAt,
                                )
                            val shared = serverEph.agree(clientEphPub)!!
                            serverDerived = Ime1KeySchedule.derive(shared, transcript, frame.deviceId, "sess_1", 7)
                            val spoofed =
                                ImControlFrame
                                    .Builder(ImControlOp.SessionResponse, "attacker", frame.nonce)
                                    .setTargetDeviceId(frame.deviceId)
                                    .addBody("hostId", hostId)
                                    .addBody("sessionId", "sess_fake")
                                    .addBody("dskId", "7")
                                    .addBody("serverKeyId", "sik_1")
                                    .addBody("keyAgreement", "ECDH_P256")
                                    .addBody("serverEphPub", ImBase64.encode(serverEph.publicKey()))
                                    .addBody("serverNonce", ImBase64.encode(serverNonce))
                                    .addBody("serverTimestamp", serverTs.toString())
                                    .addBody("expiresAt", expiresAt.toString())
                                    .setSignature(ImBase64.encode(ByteArray(64) { 1 }))
                                    .build()
                            val genuine =
                                ImControlFrame
                                    .Builder(ImControlOp.SessionResponse, "srv", frame.nonce)
                                    .setTargetDeviceId(frame.deviceId)
                                    .addBody("hostId", hostId)
                                    .addBody("sessionId", "sess_1")
                                    .addBody("dskId", "7")
                                    .addBody("serverKeyId", "sik_1")
                                    .addBody("keyAgreement", "ECDH_P256")
                                    .addBody("serverEphPub", ImBase64.encode(serverEph.publicKey()))
                                    .addBody("serverNonce", ImBase64.encode(serverNonce))
                                    .addBody("serverTimestamp", serverTs.toString())
                                    .addBody("expiresAt", expiresAt.toString())
                                    .setSignature(ImBase64.encode(serverSik.sign(transcript)))
                                    .build()
                            serverEph.destroy()
                            // Deliver a spoofed response before the genuine one: accept() must skip it.
                            listOf(spoofed, genuine)
                        }

                        else -> {
                            emptyList()
                        }
                    }
                }

            val handshake =
                ImHandshake(
                    control = control,
                    keys = deviceKeys,
                    trust = trust,
                    clock = { now },
                    // Includes bytes that produce `/` and `+` in standard Base64.
                    randomBytes = { ByteArray(it) { i -> (0xFB + i).toByte() } },
                )

            val result = handshake.register("dev_a", "ENROLL-123", "android", "1.0.0")
            assertTrue("expected success, got $result", result is AppResult.Success)
            val session = (result as AppResult.Success).data
            assertEquals(7, session.dskId)
            val derived = requireNotNull(serverDerived)
            assertArrayEquals(derived.c2s, session.keys.c2s)
            assertArrayEquals(derived.s2c, session.keys.s2c)
            assertEquals(2, seenNonces.size)
        }

    @Test
    fun `establish supports RSA-OAEP fallback and rejects algorithm downgrade`() =
        runTest {
            val deviceKeys = InMemoryImDeviceKeyStore.generate()
            val serverSik = InMemoryImDeviceKeyStore.generate()
            val trust = ImServerTrust.pinned("sik_1", serverSik.publicKey())
            val masterSecret = ByteArray(32) { (it + 1).toByte() }
            var serverKeys: io.sanato.appkit.core.im.crypto.Ime1SessionKeys? = null

            val control =
                FakeControlChannel { frame ->
                    val clientNonce = ImBase64.decodeUrlOrStd(frame.nonce)!!
                    val wrapped = InMemoryImDeviceKeyStore.wrapRsa(deviceKeys.rsaWrapPublicKey(), masterSecret)
                    val serverNonce = ByteArray(16) { 9 }
                    val serverTs = now + 10
                    val expiresAt = now + 3_600_000L
                    val hostId = Ime1Transcript.hostId(serverSik.publicKey())
                    val transcript =
                        Ime1Transcript.sessionResponse(
                            hostId = hostId,
                            sessionId = "sess_rsa",
                            dskId = 2,
                            deviceId = frame.deviceId,
                            serverKeyId = "sik_1",
                            keyAgreement = "RSA_OAEP_SHA256",
                            clientEphPubBase64 = "",
                            serverEphPubBase64 = "",
                            wrappedMasterSecretBase64 = ImBase64.encode(wrapped),
                            clientNonceBase64 = frame.nonce,
                            serverNonceBase64 = ImBase64.encode(serverNonce),
                            serverTimestamp = serverTs,
                            expiresAt = expiresAt,
                        )
                    serverKeys = Ime1KeySchedule.derive(masterSecret, transcript, frame.deviceId, "sess_rsa", 2)
                    listOf(
                        ImControlFrame
                            .Builder(ImControlOp.SessionResponse, "srv", frame.nonce)
                            .setTargetDeviceId(frame.deviceId)
                            .addBody("hostId", hostId)
                            .addBody("sessionId", "sess_rsa")
                            .addBody("dskId", "2")
                            .addBody("serverKeyId", "sik_1")
                            .addBody("keyAgreement", "RSA_OAEP_SHA256")
                            .addBody("wrappedMasterSecret", ImBase64.encode(wrapped))
                            .addBody("serverNonce", ImBase64.encode(serverNonce))
                            .addBody("serverTimestamp", serverTs.toString())
                            .addBody("expiresAt", expiresAt.toString())
                            .setSignature(ImBase64.encode(serverSik.sign(transcript)))
                            .build(),
                    )
                }

            val handshake = ImHandshake(control = control, keys = deviceKeys, trust = trust, clock = { now })

            // Requesting ECDH while server answers RSA_OAEP_SHA256 must fail closed (no downgrade).
            val downgraded = handshake.establish("dev_a", previousDskId = 1, useRsaFallback = false)
            assertTrue(downgraded is AppResult.Failure)

            // Explicitly requesting RSA_OAEP_SHA256 succeeds and derives matching keys.
            val rsaSession = handshake.establish("dev_a", previousDskId = 1, useRsaFallback = true)
            assertTrue("expected RSA success, got $rsaSession", rsaSession is AppResult.Success)
            val session = (rsaSession as AppResult.Success).data
            val expected = requireNotNull(serverKeys)
            assertArrayEquals(expected.c2s, session.keys.c2s)
            assertArrayEquals(expected.s2c, session.keys.s2c)
        }

    @Test
    fun `session provider is singleflight and retains previous dskId during grace window`() =
        runTest {
            val loads = AtomicInteger(0)
            var currentNow = now
            val provider =
                MutableImSessionProvider(
                    loader = {
                        val id = loads.incrementAndGet()
                        delay(20)
                        AppResult.Success(testKeys("dev_a", dskId = id))
                    },
                    clock = { currentNow },
                    graceWindowMillis = 60_000L,
                )

            // 8 concurrent callers share a single handshake.
            val concurrent = (1..8).map { async { provider.session() } }.awaitAll()
            assertEquals(1, loads.get())
            assertTrue(concurrent.all { (it as AppResult.Success).data.dskId == 1 })

            // Force refresh rotates to dskId=2 while keeping dskId=1 usable (not zeroized!).
            val rotated = (provider.session(forceRefresh = true) as AppResult.Success).data
            assertEquals(2, rotated.dskId)
            val prev = (provider.sessionForDskId(1) as AppResult.Success).data
            assertEquals(1, prev.dskId)
            assertTrue("previous key must not be zeroized during grace window", prev.keys.s2c.any { it.toInt() != 0 })

            // After grace window expires, dskId=1 is zeroized and evicted.
            currentNow += 60_001L
            val afterGrace = (provider.sessionForDskId(1) as AppResult.Success).data
            assertEquals(2, afterGrace.dskId)
            assertTrue("expired previous key must be zeroized", prev.keys.s2c.all { it.toInt() == 0 })
        }

    @Test
    fun `session coordinator cancels and joins children, wipes LSK, and clears store`() =
        runTest {
            val imScope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val childStarted = CompletableDeferred<Unit>()
            val childFinished = CompletableDeferred<Unit>()
            val store = InMemoryImStore()
            val transport = FakeImTransport()
            val session = testKeys("dev_a", dskId = 1)
            val provider = MutableImSessionProvider({ AppResult.Success(session) })
            provider.session()
            var lskDestroyed = false

            imScope.launch {
                try {
                    childStarted.complete(Unit)
                    delay(10_000L)
                } finally {
                    childFinished.complete(Unit)
                }
            }
            childStarted.await()

            val coordinator =
                ImSessionCoordinator(
                    transport = transport,
                    store = store,
                    sessions = provider,
                    scope = imScope,
                    onDestroyLocalKey = { lskDestroyed = true },
                )

            coordinator.drainAndClear()

            assertEquals(1L, coordinator.epoch)
            assertTrue("drainAndClear must wait for children to finish", childFinished.isCompleted)
            assertTrue("drainAndClear must destroy local key", lskDestroyed)
            assertTrue("DSK must be zeroized", session.keys.c2s.all { it.toInt() == 0 })
        }

    @Test
    fun `a session response bound to another host is rejected`() =
        runTest {
            val deviceKeys = InMemoryImDeviceKeyStore.generate()
            val serverSik = InMemoryImDeviceKeyStore.generate()
            val trust = ImServerTrust.pinned("sik_1", serverSik.publicKey())
            val otherHost = "0000000000000000"
            assertNotEquals(trust.hostId, otherHost)

            val control =
                FakeControlChannel { frame ->
                    when (frame.op) {
                        ImControlOp.SessionRequest -> {
                            val serverEph = Ime1EphemeralKey.generate()
                            val serverNonce = ByteArray(16) { 0x20 }
                            val serverEphWire = ImBase64.encode(serverEph.publicKey())
                            val serverNonceWire = ImBase64.encode(serverNonce)
                            val serverTs = now + 10
                            val expiresAt = now + 3_600_000L
                            // A genuine SIK signature, but over a transcript bound to
                            // a *different* hub. Accepting it would let a signature
                            // captured on another Power host replay here.
                            val transcript =
                                Ime1Transcript.sessionResponse(
                                    hostId = otherHost,
                                    sessionId = "sess_other",
                                    dskId = 9,
                                    deviceId = frame.deviceId,
                                    serverKeyId = "sik_1",
                                    keyAgreement = "ECDH_P256",
                                    clientEphPubBase64 = frame.body["clientEphPub"].orEmpty(),
                                    serverEphPubBase64 = serverEphWire,
                                    wrappedMasterSecretBase64 = "",
                                    clientNonceBase64 = frame.nonce,
                                    serverNonceBase64 = serverNonceWire,
                                    serverTimestamp = serverTs,
                                    expiresAt = expiresAt,
                                )
                            serverEph.destroy()
                            listOf(
                                ImControlFrame
                                    .Builder(ImControlOp.SessionResponse, "srv", frame.nonce)
                                    .setTargetDeviceId(frame.deviceId)
                                    .addBody("hostId", otherHost)
                                    .addBody("sessionId", "sess_other")
                                    .addBody("dskId", "9")
                                    .addBody("serverKeyId", "sik_1")
                                    .addBody("keyAgreement", "ECDH_P256")
                                    .addBody("serverEphPub", serverEphWire)
                                    .addBody("serverNonce", serverNonceWire)
                                    .addBody("serverTimestamp", serverTs.toString())
                                    .addBody("expiresAt", expiresAt.toString())
                                    .setSignature(ImBase64.encode(serverSik.sign(transcript)))
                                    .build(),
                            )
                        }

                        else -> {
                            emptyList()
                        }
                    }
                }

            val handshake =
                ImHandshake(
                    control = control,
                    keys = deviceKeys,
                    trust = trust,
                    clock = { now },
                    randomBytes = { ByteArray(it) { i -> (0x11 + i).toByte() } },
                )

            val result = handshake.establish("dev_a", previousDskId = 0)
            assertTrue("expected a failure, got $result", result is AppResult.Failure)
            // The accept predicate drops the cross-host frame before it can complete
            // the handshake, so the caller times out instead of deriving keys.
            assertEquals("CONTROL_TIMEOUT", ((result as AppResult.Failure).error as ImError.Protocol).code)
        }
}

private class FakeControlChannel(
    private val responder: (ImControlFrame) -> List<ImControlFrame>,
) : ImControlChannel {
    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
    ): AppResult<ImControlFrame> = request(frame, timeoutMillis) { true }

    override suspend fun request(
        frame: ImControlFrame,
        timeoutMillis: Long,
        accept: (ImControlFrame) -> Boolean,
    ): AppResult<ImControlFrame> {
        val candidates = responder(frame)
        val matched = candidates.firstOrNull(accept)
        return if (matched != null) {
            AppResult.Success(matched)
        } else {
            AppResult.Failure(ImError.Protocol("CONTROL_TIMEOUT", frame.op.wireValue))
        }
    }
}
