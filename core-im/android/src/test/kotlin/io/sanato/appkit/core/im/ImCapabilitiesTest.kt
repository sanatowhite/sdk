package io.sanato.appkit.core.im

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The capability factories are the only place where a transport's real limits
 * are encoded for the UI. A wrong number here silently produces envelopes the
 * carrier truncates or rejects, so each factory's contract is asserted.
 */
class ImCapabilitiesTest {
    @Test
    fun `feishu bot capabilities match the transport contract`() {
        val caps = ImCapabilities.feishuBot()
        // 20,000 UTF-8 plaintext bytes keeps Base64(IME1) + envelope JSON under
        // :im-transport-feishu's 30,000-char content band.
        assertEquals(20_000, caps.maxTextLength)
        assertTrue("feishu can edit its own bot messages", caps.supportsEdit)
        assertTrue("feishu can recall its own bot messages", caps.supportsDeleteForEveryone)
        // v1 only polls new messages: no edit detection, no read receipts, no reactions.
        assertFalse(caps.supportsReadReceipts)
        assertFalse(caps.supportsReactions)
        assertFalse(caps.supportsThreads)
        assertFalse(caps.supportsAttachments)
        assertFalse(caps.supportsTypingIndicator)
        assertEquals(0L, caps.maxAttachmentBytes)
    }

    @Test
    fun `slack capabilities stay at the 2200 byte plaintext ceiling`() {
        val caps = ImCapabilities.slackTransport()
        assertEquals(2_200, caps.maxTextLength)
        assertFalse(caps.supportsReadReceipts)
        assertFalse(caps.supportsReactions)
        assertFalse(caps.supportsThreads)
    }

    @Test
    fun `firebase capabilities keep the 45000 byte ceiling`() {
        val caps = ImCapabilities.firebaseRtdb()
        assertEquals(45_000, caps.maxTextLength)
        assertTrue(caps.supportsReactions)
        assertTrue(caps.supportsReadReceipts)
    }
}
