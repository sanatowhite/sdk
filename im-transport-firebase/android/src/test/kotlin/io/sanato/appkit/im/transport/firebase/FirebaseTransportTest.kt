package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
import io.sanato.appkit.core.im.ImControlCodec
import io.sanato.appkit.core.im.ImControlFrame
import io.sanato.appkit.core.im.ImControlOp
import io.sanato.appkit.core.im.ImEnvelope
import io.sanato.appkit.core.im.ImEnvelopeCodec
import io.sanato.appkit.core.im.ImError
import io.sanato.appkit.core.im.ImOrigin
import io.sanato.appkit.core.im.ImTransportState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class FirebaseTransportTest {
    private val config =
        FirebaseTransportConfig
            .Builder(databaseUrl = "https://demo.firebaseio.com", uid = "u_owner", deviceId = "dev_a")
            .build()

    @Test
    fun `send writes to the c2s path keyed by clientMessageId`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val transport = FirebaseTransport(config, tokens(), driver, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_1"))
            assertTrue(result is AppResult.Success)
            assertEquals(listOf("c2s/u_owner/cli_1"), driver.puts.map { it.first })
            val decoded = ImEnvelopeCodec.decode(driver.puts.single().second)!!
            assertEquals("cli_1", decoded.clientMessageId)
            assertEquals(EnvelopeDirection.C2S, decoded.direction)
        }

    @Test
    fun `send treats PERMISSION_DENIED on c2s retry as idempotently accepted`() =
        runTest {
            val driver = FakeFirebaseDriver()
            driver.putResults += AppResult.Failure(ImError.Protocol(RtdbRestDriver.PERMISSION_DENIED_CODE, "c2s"))
            val transport = FirebaseTransport(config, tokens(), driver, backgroundScope)

            val result = transport.send(c2sEnvelope("cli_dup"))
            assertTrue("duplicate cmid PERMISSION_DENIED must succeed idempotently", result is AppResult.Success)
        }

    @Test
    fun `send rejects envelopes whose base64 sealed exceeds RTDB 64KiB rule`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val transport = FirebaseTransport(config, tokens(), driver, backgroundScope)

            val oversized = c2sEnvelope("cli_big", sealed = ByteArray(50_000))
            val result = transport.send(oversized)
            assertTrue(result is AppResult.Failure)
            assertTrue((result as AppResult.Failure).error is ImError.ContentTooLarge)
            assertEquals(0, driver.puts.size)
        }

    @Test
    fun `ack writes bare monotonic JSON number matching rtdb-rules isNumber constraint`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val transport = FirebaseTransport(config, tokens(), driver, backgroundScope)

            transport.ack("fb:owner:main", 5)
            transport.ack("fb:owner:main", 4)
            transport.ack("fb:owner:main", 6)

            assertEquals(2, driver.puts.size)
            assertEquals("cursors/u_owner/dev_a", driver.puts.last().first)
            assertEquals("6", driver.puts.last().second)
        }

    @Test
    fun `stream emits only this device's s2c envelopes`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val scope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = FirebaseTransport(config, tokens(), driver, scope)
            val received = mutableListOf<ImEnvelope>()
            scope.launch { transport.incoming.collect { received += it } }

            transport.connect()
            driver.emit(node("000000000001", s2cEnvelope("srv_1", "dev_a")))
            driver.emit(node("000000000002", s2cEnvelope("srv_2", "dev_other")))
            driver.emit(node("000000000003", c2sEnvelope("mine")))
            transport.close()
            scope.cancel()

            assertEquals(ImTransportState.Idle, transport.state.value)
            assertEquals(listOf("srv_1"), received.map { it.clientMessageId })
        }

    @Test
    fun `stream reconnects after network error, passes padded startAfter, and restores Connected`() =
        runTest {
            val driver = FakeFirebaseDriver()
            var observeCalls = 0
            driver.observeFactory = { _, startAfter ->
                observeCalls++
                if (observeCalls == 1) {
                    flow { throw ImError.Network(RuntimeException("drop")) }
                } else {
                    flow {
                        assertEquals("000000000005", startAfter)
                        emit(node("000000000006", s2cEnvelope("srv_after_reconnect", "dev_a")))
                    }
                }
            }
            val scope = CoroutineScope(SupervisorJob() + UnconfinedTestDispatcher(testScheduler))
            val transport = FirebaseTransport(config, tokens(), driver, scope)
            transport.ack("fb:owner:main", 5)

            val received = mutableListOf<ImEnvelope>()
            scope.launch { transport.incoming.collect { received += it } }

            transport.connect()
            assertTrue(transport.state.value is ImTransportState.Reconnecting)

            advanceTimeBy(2_500L)
            runCurrent()

            assertEquals(listOf("srv_after_reconnect"), received.map { it.clientMessageId })
            transport.close()
            scope.cancel()
        }

    @Test
    fun `sending an s2c envelope is rejected`() =
        runTest {
            val transport = FirebaseTransport(config, tokens(), FakeFirebaseDriver(), backgroundScope)
            val result = transport.send(s2cEnvelope("srv_1", "dev_a"))
            assertTrue(result is AppResult.Failure)
            assertEquals("WRONG_DIRECTION", ((result as AppResult.Failure).error as ImError.Protocol).code)
        }

    @Test
    fun `control channel correlates nonce, filters unaccepted frames, and never deletes read-only handshake_res`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val channel = FirebaseControlChannel(config, driver, pollIntervalMillis = 1L)
            val request = ImControlFrame.Builder(ImControlOp.DeviceRegister, "dev_a", "n1_urlSafe").setTs(1L).build()

            driver.readResponses +=
                ImControlCodec.encode(
                    ImControlFrame
                        .Builder(ImControlOp.DeviceRegistered, "attacker", "n1_urlSafe")
                        .setBody(mapOf("uid" to "fake", "serverKeyId" to "sik_1"))
                        .setSignature("bad")
                        .build(),
                )
            driver.readResponses +=
                ImControlCodec.encode(
                    ImControlFrame
                        .Builder(ImControlOp.DeviceRegistered, "srv", "n1_urlSafe")
                        .setBody(mapOf("uid" to "u_owner", "serverKeyId" to "sik_1"))
                        .setSignature("good")
                        .build(),
                )

            val response = channel.request(request, timeoutMillis = 100L) { it.sig == "good" }
            assertTrue(response is AppResult.Success)
            assertEquals("u_owner", (response as AppResult.Success).data.body["uid"])
            assertEquals(listOf("handshake_req/u_owner/n1_urlSafe"), driver.puts.map { it.first })
            assertEquals("handshake_res is write:false in rtdb-rules", emptyList<String>(), driver.deletes)
        }

    @Test
    fun `control channel rejects nonces with RTDB-illegal slash character`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val channel = FirebaseControlChannel(config, driver, pollIntervalMillis = 1L)
            val bad = ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "ab/cd==").build()

            val result = channel.request(bad, timeoutMillis = 10L)
            assertTrue(result is AppResult.Failure)
            assertEquals("INVALID_RTDB_KEY", ((result as AppResult.Failure).error as ImError.Protocol).code)
            assertEquals(0, driver.puts.size)
        }

    @Test
    fun `control channel times out instead of hanging`() =
        runTest {
            val channel = FirebaseControlChannel(config, FakeFirebaseDriver(), pollIntervalMillis = 1L)
            val result =
                channel.request(
                    ImControlFrame.Builder(ImControlOp.SessionRequest, "dev_a", "n1").build(),
                    timeoutMillis = 5L,
                )
            assertTrue(result is AppResult.Failure)
            assertEquals("CONTROL_TIMEOUT", ((result as AppResult.Failure).error as ImError.Protocol).code)
        }

    // ── fixtures ──────────────────────────────────────────────────────

    private fun node(
        seq: String,
        envelope: ImEnvelope,
    ): FirebaseNode =
        FirebaseNode
            .Builder("s2c/u_owner/dev_a/$seq", ImEnvelopeCodec.encode(envelope))
            .build()

    private fun tokens(): FirebaseIdTokenProvider = FirebaseIdTokenProvider { AppResult.Success("id-token") }

    private fun c2sEnvelope(
        cmid: String,
        sealed: ByteArray = byteArrayOf(1, 2, 3),
    ): ImEnvelope =
        ImEnvelope
            .Builder("fb:owner:main", cmid, sealed)
            .setDirection(EnvelopeDirection.C2S)
            .setFrom("owner", "dev_a")
            .setOrigin(ImOrigin.Client)
            .setClientSentAtMillis(1L)
            .setContentType("text")
            .build()

    private fun s2cEnvelope(
        cmid: String,
        toDeviceId: String,
    ): ImEnvelope =
        ImEnvelope
            .Builder("fb:owner:main", cmid, byteArrayOf(4, 5, 6))
            .setDirection(EnvelopeDirection.S2C)
            .setId("msg_$cmid")
            .setFrom("srv", "")
            .setToDeviceId(toDeviceId)
            .setOrigin(ImOrigin.Server)
            .setClientSentAtMillis(1L)
            .setContentType("text")
            .build()
}

internal class FakeFirebaseDriver : FirebaseRelayDriver {
    val puts = mutableListOf<Pair<String, String>>()
    val putResults = ArrayDeque<AppResult<Unit>>()
    val deletes = mutableListOf<String>()
    val readResponses = ArrayDeque<String?>()
    var observeFactory: ((String, String?) -> Flow<FirebaseNode>)? = null
    private val stream = MutableSharedFlow<FirebaseNode>(extraBufferCapacity = 64)

    override suspend fun put(
        relativePath: String,
        json: String,
    ): AppResult<Unit> {
        puts += relativePath to json
        return putResults.removeFirstOrNull() ?: AppResult.Success(Unit)
    }

    override suspend fun read(relativePath: String): AppResult<String?> =
        AppResult.Success(readResponses.removeFirstOrNull())

    override suspend fun delete(relativePath: String): AppResult<Unit> {
        deletes += relativePath
        return AppResult.Success(Unit)
    }

    override fun observe(relativePath: String): Flow<FirebaseNode> = observe(relativePath, null)

    override fun observe(
        relativePath: String,
        startAfterKey: String?,
    ): Flow<FirebaseNode> = observeFactory?.invoke(relativePath, startAfterKey) ?: stream

    override suspend fun close() = Unit

    suspend fun emit(node: FirebaseNode) {
        stream.emit(node)
    }
}
