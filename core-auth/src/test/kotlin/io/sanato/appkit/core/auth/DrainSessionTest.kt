package io.sanato.appkit.core.auth

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.coroutines.cancellation.CancellationException

/**
 * Pins [drainSession] — the one place both `AuthRepository` implementations now go through.
 *
 * It exists as a shared function for a reason found in production: `:auth-firebase`'s
 * `signOut()` did the token-cache invalidation and then stopped, so every `@IntoSet
 * SessionScopedStore` a host had registered survived the sign-out. A loop written twice is a
 * loop that can disagree with itself, so the loop moved here and these are its rules.
 */
class DrainSessionTest {
    @Test
    fun `every registered store is cleared`() =
        runTest {
            val cleared = mutableListOf<String>()
            val stores =
                listOf(
                    SessionScopedStore { cleared += "first" },
                    SessionScopedStore { cleared += "second" },
                )

            drainSession(stores)

            assertEquals(listOf("first", "second"), cleared)
        }

    @Test
    fun `a failing store does not stop the ones after it`() =
        runTest {
            val cleared = mutableListOf<String>()
            val stores =
                listOf(
                    SessionScopedStore { throw IllegalStateException("host bug") },
                    SessionScopedStore { cleared += "second" },
                )

            drainSession(stores)

            // SessionScopedStore's own doc: "a misbehaving store can't be allowed to block
            // sign-out". One host cache holding stale data is bad; a sign-out that never
            // completes and leaves every other store populated is worse.
            assertEquals(listOf("second"), cleared)
        }

    @Test
    fun `cancellation is propagated instead of being swallowed`() =
        runTest {
            val cleared = mutableListOf<String>()
            val stores =
                listOf(
                    SessionScopedStore { throw CancellationException("caller went away") },
                    SessionScopedStore { cleared += "second" },
                )

            var cancelled = false
            try {
                drainSession(stores)
            } catch (e: CancellationException) {
                cancelled = true
            }

            // A store cannot throw anything to *stop* the drain, but cancellation is not a store
            // misbehaving — it is the caller's coroutine going away, and swallowing it would break
            // structured concurrency (`runCatching { }` around a suspend call is a classic leak).
            assertTrue(cancelled)
            assertEquals(emptyList<String>(), cleared)
        }
}
