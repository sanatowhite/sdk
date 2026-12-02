package io.sanato.appkit.auth.firebase

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The regression pin for "`cachedIdToken()` can resurrect a token after sign-out".
 *
 * The cache is filled by an asynchronous `FirebaseUser.getIdToken(false)` call, so the
 * result for one session can arrive after that session ended. Before [IdTokenCache],
 * the write was an unconditional `cachedToken = …`, so `signOut()` →
 * `onIdTokenChanged(null)` cleared the cache and the in-flight launch then wrote the
 * old (still valid for up to an hour) token straight back into it.
 *
 * Why this is tested at the cache instead of through a fake `FirebaseAuth`/`FirebaseUser`:
 * `FirebaseAuthRepository` resolves `FirebaseAuth.getInstance()` lazily inside each
 * method on purpose (see its KDoc — a fork with no `google-services.json` must be able to
 * construct and bind it), and there is no injection seam for it. Adding one would change
 * the published constructor signature, so the guard itself is extracted into
 * [IdTokenCache] and pinned here; the three call sites that use it are covered by
 * reading them (`FirebaseAuthRepository` init/signOut/currentIdToken).
 */
class IdTokenCacheTest {
    @Test
    fun `a token computed before sign-out cannot land after it`() {
        val cache = IdTokenCache()

        val epoch = cache.beginEpoch() // onIdTokenChanged(user != null)
        assertTrue(cache.storeIfEpochUnchanged(epoch, "token-for-signed-in-user"))
        assertEquals("token-for-signed-in-user", cache.peek())

        // A second fetch is in flight (epoch read before the await) when the user signs out.
        val inFlightEpoch = cache.epoch()
        cache.invalidate() // signOut() → tokenCache.invalidate() / onIdTokenChanged(null)
        assertNull(cache.peek())

        // The stale result arrives. It must be dropped, and it must NOT put the token back.
        assertFalse(cache.storeIfEpochUnchanged(inFlightEpoch, "token-for-signed-in-user"))
        assertNull(cache.peek())
    }

    @Test
    fun `a previous user's late token cannot overwrite the next user's`() {
        val cache = IdTokenCache()

        val firstUserEpoch = cache.beginEpoch()
        val secondUserEpoch = cache.beginEpoch() // a different user signs in meanwhile

        assertFalse(cache.storeIfEpochUnchanged(firstUserEpoch, "token-A"))
        assertTrue(cache.storeIfEpochUnchanged(secondUserEpoch, "token-B"))
        assertEquals("token-B", cache.peek())
    }

    @Test
    fun `writes within the same epoch still land, so the normal path is unaffected`() {
        val cache = IdTokenCache()
        val epoch = cache.beginEpoch()

        // A failed fetch clears the cache exactly like the old `runCatching { … }.getOrNull()`.
        assertTrue(cache.storeIfEpochUnchanged(epoch, null))
        assertNull(cache.peek())
        assertTrue(cache.storeIfEpochUnchanged(epoch, "refreshed-token"))
        assertEquals("refreshed-token", cache.peek())
    }
}
