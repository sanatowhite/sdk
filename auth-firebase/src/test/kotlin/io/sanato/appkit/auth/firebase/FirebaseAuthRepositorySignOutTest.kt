package io.sanato.appkit.auth.firebase

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.google.android.gms.tasks.Tasks
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseUser
import com.google.firebase.auth.GetTokenResult
import io.mockk.every
import io.mockk.mockk
import io.mockk.mockkStatic
import io.mockk.unmockkStatic
import io.sanato.appkit.core.auth.SessionScopedStore
import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The regression pin for "signing out of Firebase leaves every host cache alive".
 *
 * `:core-auth`'s [SessionScopedStore] KDoc states the contract — `signOut` must drain every
 * registered store **before** flipping the state to `SignedOut`. `InMemoryAuthRepository`
 * honours it, and this module's `@Multibinds Set<SessionScopedStore>` made the graph compile
 * but was never injected into anything, so the one *production* implementation silently skipped
 * the whole step: user A signs out, A's cached repositories/sockets survive, and user B reads
 * A's data.
 *
 * `FirebaseAuth` is resolved through the `FirebaseAuth.getInstance()` static deliberately (see
 * [FirebaseAuthRepository]'s KDoc — a fork with no `google-services.json` must be able to
 * construct and bind this class), so there is no injection seam for it. `mockkStatic` is the
 * only way to drive that path without a real Firebase project; that is why this test — and not
 * the rest of the module's tests — swaps a static out.
 */
@RunWith(AndroidJUnit4::class)
class FirebaseAuthRepositorySignOutTest {
    private lateinit var context: Context
    private lateinit var auth: FirebaseAuth
    private lateinit var scope: CoroutineScope

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        auth = mockk(relaxed = true)
        mockkStatic(FirebaseAuth::class)
        every { FirebaseAuth.getInstance() } returns auth
        scope = CoroutineScope(Job())
    }

    @After
    fun tearDown() {
        scope.coroutineContext[Job]?.cancel()
        unmockkStatic(FirebaseAuth::class)
    }

    @Test
    fun `signOut drains every registered session-scoped store`() =
        runTest {
            val cleared = mutableListOf<String>()
            val repo =
                FirebaseAuthRepository(
                    context = context,
                    googleWebClientId = null,
                    externalScope = scope,
                    sessionStores = setOf(SessionScopedStore { cleared += "cache" }),
                )

            repo.signOut()

            assertEquals(setOf("cache"), cleared.toSet())
        }

    @Test
    fun `signOut has already dropped the cached token when the stores are drained`() =
        runTest {
            every { auth.currentUser } returns signedInUser(token = "user-a-token")

            // Put a token in the cache through the public read path, so "was the cache dropped
            // first?" is a question the store itself can answer.
            var cacheWhenCleared: String? = "the store was never called"
            var repo: FirebaseAuthRepository? = null
            repo =
                FirebaseAuthRepository(
                    context = context,
                    googleWebClientId = null,
                    externalScope = scope,
                    sessionStores = setOf(SessionScopedStore { cacheWhenCleared = repo?.cachedIdToken() }),
                )
            assertEquals("user-a-token", repo.currentIdToken(forceRefresh = false))

            repo.signOut()

            // "Clear the data, then announce the sign-out": a store drained *before* the cache is
            // dropped would still be able to read the token of the user who just left.
            assertNull(cacheWhenCleared)
        }

    @Test
    fun `deleteAccount drains every registered session-scoped store`() =
        runTest {
            every { auth.currentUser } returns signedInUser(token = "user-a-token")
            val cleared = mutableListOf<String>()
            val repo =
                FirebaseAuthRepository(
                    context = context,
                    googleWebClientId = null,
                    externalScope = scope,
                    sessionStores = setOf(SessionScopedStore { cleared += "cache" }),
                )

            val result = repo.deleteAccount()

            assertTrue(result is AppResult.Success)
            assertEquals(setOf("cache"), cleared.toSet())
        }

    @Test
    fun `a store that throws cannot block the sign-out or the other stores`() =
        runTest {
            val cleared = mutableListOf<String>()
            val repo =
                FirebaseAuthRepository(
                    context = context,
                    googleWebClientId = null,
                    externalScope = scope,
                    sessionStores =
                        linkedSetOf(
                            SessionScopedStore { throw IllegalStateException("a buggy host store") },
                            SessionScopedStore { cleared += "second" },
                        ),
                )

            val result = repo.signOut()

            // [SessionScopedStore]'s KDoc: "a misbehaving store can't be allowed to block
            // sign-out". That only holds if the drain itself is defensive — otherwise one host
            // bug turns sign-out into a permanent failure and leaves the session half-torn-down.
            assertTrue(result is AppResult.Success)
            assertEquals(setOf("second"), cleared.toSet())
        }

    private fun signedInUser(token: String): FirebaseUser {
        val result = mockk<GetTokenResult>()
        every { result.token } returns token
        val user = mockk<FirebaseUser>(relaxed = true)
        every { user.getIdToken(any<Boolean>()) } returns Tasks.forResult(result)
        // A relaxed `Task` never completes, and `deleteAccount`'s `delete().await()` would hang
        // for the whole test timeout instead of reaching the drain this test is about.
        every { user.delete() } returns Tasks.forResult(null)
        return user
    }
}
