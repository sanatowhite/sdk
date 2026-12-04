package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.im.EnvelopeDirection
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
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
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
            // The stored value is the opaque envelope JSON: routing is plaintext,
            // the body is sealed.
            val decoded = ImEnvelopeCodec.decode(driver.puts.single().second)!!
            assertEquals("cli_1", decoded.clientMessageId)
            assertEquals(EnvelopeDirection.C2S, decoded.direction)
        }

    @Test
    fun `ack only moves the cursor forward`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val transport = FirebaseTransport(config, tokens(), driver, backgroundScope)

            transport.ack("fb:owner:main", 5)
            transport.ack("fb:owner:main", 4)
            transport.ack("fb:owner:main", 6)

            assertEquals(2, driver.puts.size)
            assertEquals("cursors/u_owner/dev_a", driver.puts.last().first)
            assertTrue(
                driver.puts
                    .last()
                    .second
                    .contains("\"lastAckedSyncSeq\":6"),
            )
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
            driver.emit(node("1", s2cEnvelope("srv_1", "dev_a")))
            driver.emit(node("2", s2cEnvelope("srv_2", "dev_other")))
            driver.emit(node("3", c2sEnvelope("mine")))
            transport.close()
            scope.cancel()

            assertEquals(ImTransportState.Idle, transport.state.value)
            assertEquals(listOf("srv_1"), received.map { it.clientMessageId })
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
    fun `control channel correlates nonce and op`() =
        runTest {
            val driver = FakeFirebaseDriver()
            val channel = FirebaseControlChannel(config, driver, pollIntervalMillis = 1L)
            val request = ImControlFrame.Builder(ImControlOp.DeviceRegister, "dev_a", "n1").setTs(1L).build()

            driver.readResponses +=
                io.sanato.appkit.core.im.ImControlCodec.encode(
                    ImControlFrame
                        .Builder(ImControlOp.DeviceRegistered, "dev_a", "n1")
                        .setBody(mapOf("uid" to "u_owner", "serverKeyId" to "sik_1"))
                        .build(),
                )

            val response = channel.request(request, timeoutMillis = 100L)
            assertTrue(response is AppResult.Success)
            assertEquals(ImControlOp.DeviceRegistered, (response as AppResult.Success).data.op)
            assertEquals(listOf("handshake_req/u_owner/n1"), driver.puts.map { it.first })
            assertEquals(listOf("handshake_res/u_owner/n1"), driver.deletes)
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

    private fun c2sEnvelope(cmid: String): ImEnvelope =
        ImEnvelope
            .Builder("fb:owner:main", cmid, byteArrayOf(1, 2, 3))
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
    val deletes = mutableListOf<String>()
    val readResponses = ArrayDeque<String?>()
    private val stream = MutableSharedFlow<FirebaseNode>(extraBufferCapacity = 64)

    override suspend fun put(
        relativePath: String,
        json: String,
    ): AppResult<Unit> {
        puts += relativePath to json
        return AppResult.Success(Unit)
    }

    override suspend fun read(relativePath: String): AppResult<String?> =
        AppResult.Success(readResponses.removeFirstOrNull())

    override suspend fun delete(relativePath: String): AppResult<Unit> {
        deletes += relativePath
        return AppResult.Success(Unit)
    }

    override fun observe(relativePath: String): Flow<FirebaseNode> = stream

    override suspend fun close() = Unit

    suspend fun emit(node: FirebaseNode) {
        stream.emit(node)
    }
}
