package io.sanato.appkit.core.auth

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private const val EMAIL = "a@b.com"
private const val PASSWORD = "hunter2"

/**
 * Pins the semantics [InMemoryAuthRepository] advertises — this class is the module's only
 * executable statement of them, so each rule gets its own test (one rule per test, so flipping a
 * single decision reddens exactly one of them).
 */
class InMemoryAuthRepositoryTest {
    // ── Rule 1: cold start ───────────────────────────────────────────

    @Test
    fun `initial state is Unknown so a cold start does not flash a login screen`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))

            assertEquals(AuthState.Unknown, repo.authState.value)
        }

    @Test
    fun `initialUser starts signed in and never passes through SignedOut`() =
        runTest {
            val user = userWith(EMAIL)
            val repo = InMemoryAuthRepository(initialUser = user)

            assertEquals(AuthState.SignedIn(user), repo.authState.value)
        }

    // ── Rule 2: credential failures are neutral ──────────────────────

    @Test
    fun `signing in with the right password becomes SignedIn`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))

            val result = repo.signInWithEmail(EMAIL, PASSWORD)

            assertTrue(result is AppResult.Success)
            val state = repo.authState.value
            assertTrue(state is AuthState.SignedIn)
            assertEquals(EMAIL, (state as AuthState.SignedIn).user.email)
        }

    @Test
    fun `a wrong password reports InvalidCredentials`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))

            val error = failureOf(repo.signInWithEmail(EMAIL, "not-the-password"))

            assertTrue(error is AuthError.InvalidCredentials)
        }

    @Test
    fun `an unknown account reports InvalidCredentials too, so the two are indistinguishable`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))

            val wrongPassword = failureOf(repo.signInWithEmail(EMAIL, "not-the-password"))
            val unknownAccount = failureOf(repo.signInWithEmail("nobody@b.com", PASSWORD))

            assertEquals(wrongPassword.message, unknownAccount.message)
        }

    // ── Rule 3: signUp leaves the account unconfirmed ────────────────

    @Test
    fun `signUp leaves the account unconfirmed`() =
        runTest {
            val repo = InMemoryAuthRepository()

            val signedUp = repo.signUpWithEmail(EMAIL, PASSWORD)

            val user = (signedUp as AppResult.Success).data
            assertEquals(false, user.isEmailVerified)
        }

    @Test
    fun `signing in before confirming reports EmailNotVerified, not InvalidCredentials`() =
        runTest {
            val repo = InMemoryAuthRepository()
            repo.signUpWithEmail(EMAIL, PASSWORD)
            repo.signOut()

            val error = failureOf(repo.signInWithEmail(EMAIL, PASSWORD))

            // The password was right — reporting a credential failure would send the user off to
            // retype a working password instead of clicking the verification link.
            assertTrue(error is AuthError.EmailNotVerified)
        }

    @Test
    fun `confirming the email lets the account sign in`() =
        runTest {
            val repo = InMemoryAuthRepository()
            repo.signUpWithEmail(EMAIL, PASSWORD)
            repo.signOut()

            repo.confirmEmail(EMAIL)

            assertTrue(repo.signInWithEmail(EMAIL, PASSWORD) is AppResult.Success)
        }

    // ── Rule 4: drain stores, then flip ──────────────────────────────

    @Test
    fun `signOut drains session-scoped stores before flipping the state`() =
        runTest {
            var stateWhenCleared: AuthState? = null
            lateinit var repo: InMemoryAuthRepository
            val store = SessionScopedStore { stateWhenCleared = repo.authState.value }
            repo = InMemoryAuthRepository(accounts = listOf(account()), sessionStores = listOf(store))
            repo.signInWithEmail(EMAIL, PASSWORD)

            repo.signOut()

            // A screen reacting to the state change must already see empty stores — so the clear
            // has to happen while the state is still SignedIn, not after.
            assertTrue(stateWhenCleared is AuthState.SignedIn)
            assertEquals(AuthState.SignedOut(SignOutReason.UserInitiated), repo.authState.value)
        }

    // ── Rule 5: no session is a result, not a crash ──────────────────

    @Test
    fun `token access reports no token while there is no session`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()), idToken = "t-1")

            assertNull(repo.currentIdToken(forceRefresh = true))
            assertNull(repo.cachedIdToken())

            repo.signInWithEmail(EMAIL, PASSWORD)

            assertEquals("t-1", repo.currentIdToken(forceRefresh = true))
            assertEquals("t-1", repo.cachedIdToken())
        }

    @Test
    fun `changing the password also changes what reauthentication compares against`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))
            repo.signInWithEmail(EMAIL, PASSWORD)

            repo.updatePassword("new-password")

            // The session's own account has to follow the change, or reauthentication compares
            // against the password the user just replaced.
            assertTrue(repo.reauthenticateWithPassword("new-password") is AppResult.Success)
            assertTrue(failureOf(repo.reauthenticateWithPassword(PASSWORD)) is AuthError.InvalidCredentials)
        }

    @Test
    fun `session-only operations report NotSignedIn instead of throwing`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))

            assertTrue(failureOf(repo.reloadUser()) is AuthError.NotSignedIn)
            assertTrue(failureOf(repo.deleteAccount()) is AuthError.NotSignedIn)
            assertTrue(failureOf(repo.sendEmailVerification()) is AuthError.NotSignedIn)
        }

    // ── Rule 6: observable state ─────────────────────────────────────

    @Test
    fun `observing the state emits the current value first and then every change`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))
            val seen = mutableListOf<AuthState>()
            backgroundScope.launch(UnconfinedTestDispatcher(testScheduler)) {
                repo.authState.collect { seen += it }
            }

            assertEquals(listOf<AuthState>(AuthState.Unknown), seen)

            repo.signInWithEmail(EMAIL, PASSWORD)
            runCurrent()

            assertEquals(2, seen.size)
            assertTrue(seen[1] is AuthState.SignedIn)
        }

    @Test
    fun `a subscriber that arrives late still gets the final state`() =
        runTest {
            val repo = InMemoryAuthRepository(accounts = listOf(account()))
            repo.signInWithEmail(EMAIL, PASSWORD)

            val observed = repo.authState.first()

            assertTrue(observed is AuthState.SignedIn)
        }

    // ── helpers ──────────────────────────────────────────────────────

    private fun account() = InMemoryAuthRepository.Account(email = EMAIL, password = PASSWORD)

    private fun userWith(email: String) =
        AuthUser(
            uid = email,
            email = email,
            displayName = null,
            photoUrl = null,
            phoneNumber = null,
            isEmailVerified = true,
            isAnonymous = false,
            providers = setOf(AuthProvider.Password),
            createdAtMillis = null,
            lastSignInAtMillis = null,
        )

    private fun failureOf(result: AppResult<*>): Throwable = (result as AppResult.Failure).error
}
