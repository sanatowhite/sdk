package io.sanato.appkit.core.im.crypto

import org.junit.Test

class DebugFixtureTest {
    @Test
    fun debug() {
        val f = Fixtures.json("ime1-text.json")
        val r = f.getJSONObject("routing")
        val routing =
            Ime1Routing
                .Builder(
                    conversationId = r.getString("conversationId"),
                    clientMessageId = r.getString("clientMessageId"),
                    senderUserId = r.getString("senderUserId"),
                    clientSentAtMillis = r.getLong("clientSentAtMillis"),
                ).setSenderDeviceId(r.getString("senderDeviceId"))
                .setContentType(Ime1ContentType.valueOf(r.getString("contentType")))
                .setOrigin(r.getBoolean("origin"))
                .build()
        val chunks = f.getJSONArray("random")
        val random = QueueRandom(ArrayDeque(List(chunks.length()) { chunks.getString(it).hexToBytes() }))
        val sealed =
            Ime1Codec(randomBytes = random).seal(
                plaintext = f.getString("plaintextUtf8").toByteArray(),
                routing = routing,
                dsk = f.getString("dsk").hexToBytes(),
                direction = Ime1Direction.C2S,
                sessionId = f.getString("sessionId"),
                dskId = f.getInt("dskId"),
                targetDeviceId = f.getString("targetDeviceId"),
            )
        val expected = f.getString("sealed").hexToBytes()
        println("len computed=${sealed.size} expected=${expected.size}")
        println("dsk=${f.getString("dsk")}")
        println(
            "sessionId='${f.getString(
                "sessionId",
            )}' target='${f.getString("targetDeviceId")}' dskId=${f.getInt("dskId")}",
        )
        println("routing=${f.getJSONObject("routing")}")
        println(
            "wrapAad=${Ime1Aad.wrap(
                42,
                Ime1Direction.C2S,
                f.getString("targetDeviceId"),
                f.getString("sessionId"),
                routing.conversationId,
                routing.clientMessageId,
            ).toHex()}",
        )
        val firstDiff = (0 until minOf(sealed.size, expected.size)).firstOrNull { sealed[it] != expected[it] }
        println("firstDiff=$firstDiff computed=${sealed.toHex()} expected=${expected.toHex()}")
    }
}
