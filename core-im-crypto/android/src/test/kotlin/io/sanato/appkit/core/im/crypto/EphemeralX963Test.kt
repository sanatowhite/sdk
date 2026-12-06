package io.sanato.appkit.core.im.crypto

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test

/** The wire form is a 65-byte X9.63 point; both directions must agree on it. */
class EphemeralX963Test {
    @Test
    fun `x963 point is 65 bytes starting with 0x04`() {
        val eph = Ime1EphemeralKey.generate()
        val raw = eph.publicKeyX963()
        assertEquals(65, raw.size)
        assertEquals(0x04.toByte(), raw[0])
    }

    @Test
    fun `agree accepts an x963 point`() {
        val alice = Ime1EphemeralKey.generate()
        val bob = Ime1EphemeralKey.generate()
        val aliceShared = alice.agree(bob.publicKeyX963())
        val bobShared = bob.agree(alice.publicKeyX963())
        assertNotNull("x963 peer key must be accepted", aliceShared)
        assertArrayEquals(aliceShared, bobShared)
    }
}
