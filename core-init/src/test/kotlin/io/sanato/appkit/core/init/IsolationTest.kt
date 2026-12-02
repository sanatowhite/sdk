package io.sanato.appkit.core.init

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * `runEager`/`runDeferred` drive initializers that the host does not own — a telemetry
 * backend, an ANR reaper, whatever a `-hilt` module contributed. One of them throwing used
 * to abort the whole loop, so every initializer after it silently never ran and the app
 * died on the next line that expected it to be there. On a template that ships a crash
 * reporter, "the crash reporter's own initializer threw" is the exact case that must not
 * take the app down.
 */
class IsolationTest {
    @Test
    fun aThrowingInitializerDoesNotStopTheOnesAfterIt() {
        val ran = mutableListOf<String>()
        val failures = mutableListOf<String>()

        forEachIsolated(
            items = listOf("first", "explodes", "third"),
            onError = { item, _ -> failures += item },
        ) { item ->
            ran += item
            if (item == "explodes") error("boom")
        }

        assertEquals(
            "every initializer must be attempted even when an earlier one throws",
            listOf("first", "explodes", "third"),
            ran,
        )
        assertEquals(listOf("explodes"), failures)
    }

    @Test
    fun theFailureIsReportedWithItsOwnThrowable() {
        var reported: Throwable? = null
        forEachIsolated(items = listOf(1), onError = { _, error -> reported = error }) {
            throw IllegalStateException("specific")
        }
        assertTrue(reported is IllegalStateException)
        assertEquals("specific", reported?.message)
    }

    @Test
    fun anErrorIsIsolatedToo() {
        // `Error` (StackOverflowError from a runaway ANR-trace parse, OutOfMemoryError from a
        // buffer) is not an `Exception`; catching only the latter would leave the hole open.
        val ran = mutableListOf<Int>()
        forEachIsolated(items = listOf(1, 2), onError = { _, _ -> }) { item ->
            ran += item
            if (item == 1) throw StackOverflowError("nested too deep")
        }
        assertEquals(listOf(1, 2), ran)
    }
}
