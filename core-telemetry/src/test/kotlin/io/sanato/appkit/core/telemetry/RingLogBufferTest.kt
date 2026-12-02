package io.sanato.appkit.core.telemetry

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `RingLogBuffer` is the store behind the feedback mail's "attach recent logs" attachment, so
 * anything that lands in it has effectively been shipped to a human. That makes "keys and types
 * only, never values" a privacy invariant rather than a formatting preference — a host that logs
 * an auth call with `mapOf("authorization" to "Bearer …")` must not turn the feedback attachment
 * into a credential.
 */
class RingLogBufferTest {
    @Test
    fun `event params are recorded as keys and types, never as values`() {
        val buffer = RingLogBuffer()

        buffer.event(
            "checkout",
            mapOf(
                "session_token" to "tok_live_9f3ab",
                "item_count" to 42L,
                "is_retry" to false,
            ),
        )

        val line = buffer.snapshot().single()
        assertTrue("keys must survive: $line", line.contains("session_token"))
        assertTrue("types must survive: $line", line.contains("String"))
        assertTrue("types must survive: $line", line.contains("Long"))
        assertTrue("types must survive: $line", line.contains("Boolean"))
        assertFalse("string value leaked: $line", line.contains("tok_live_9f3ab"))
        assertFalse("numeric value leaked: $line", line.contains("42"))
        assertFalse("boolean value leaked: $line", line.contains("=false"))
    }

    @Test
    fun `event without params still reads as a complete line`() {
        val buffer = RingLogBuffer()

        buffer.event("app_open")

        assertEquals("event: app_open {}", buffer.snapshot().single())
    }

    @Test
    fun `crash records the exception type but not its message`() {
        val buffer = RingLogBuffer()

        buffer.crash(IllegalStateException("Bearer tok_live_9f3ab was rejected"), fatal = true)

        val line = buffer.snapshot().single()
        assertTrue("exception type must survive: $line", line.contains("IllegalStateException"))
        assertTrue("fatal flag must survive: $line", line.contains("fatal=true"))
        assertFalse("exception message leaked: $line", line.contains("tok_live_9f3ab"))
    }

    @Test
    fun `snapshot keeps only the most recent capacity lines`() {
        val buffer = RingLogBuffer(capacity = 3)

        repeat(5) { buffer.screenView("screen-$it") }

        assertEquals(
            listOf("screenView: screen-2", "screenView: screen-3", "screenView: screen-4"),
            buffer.snapshot(),
        )
    }
}
