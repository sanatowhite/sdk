package io.sanato.appkit.core.auth

import android.app.Activity
import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.time.Duration

/**
 * A **working**, in-memory [AuthRepository] — for previews, UI tests and demos.
 *
 * Before this existed, every host that wanted to render a signed-in screen had to hand-write all
 * ~16 `AuthRepository` methods (the capability-matrix demo did exactly that, and the page-layer docs
 * listed "the module has no testable implementation, its semantics live only in prose" as this
 * module's biggest gap). This class encodes those semantics instead, so a fake cannot quietly
 * disagree with the docs.
 *
 * ⚠️ **Not a production backend.** It holds accounts and tokens in memory, in plain text, and never
 * touches the keychain/`EncryptedSharedPreferences`, a network, or a real clock. Every token it hands
 * out is [idToken] verbatim and never expires. Restart the process and everything is gone. For
 * production, use `:auth-firebase` (or write your own `AuthRepository`).
 *
 * Rules it implements, matching this module's documentation (each is pinned by a test in
 * `InMemoryAuthRepositoryTest`):
 *
 * 1. The initial state is [AuthState.Unknown], **never** [AuthState.SignedOut] — the latter makes a
 *    cold-start screen flash a login form while a session would still be restoring. Passing
 *    [initialUser] starts [AuthState.SignedIn] instead; there is deliberately no way to start
 *    signed out.
 * 2. A wrong password and an unknown account both fail with [AuthError.InvalidCredentials], so the
 *    two are indistinguishable — the same neutral answer a backend with email-enumeration
 *    protection gives. An account that exists but has not confirmed its email fails with
 *    [AuthError.EmailNotVerified] (the password was *not* wrong).
 * 3. `signUp` creates the account **unconfirmed**: it signs the new user in (like Firebase) but the
 *    returned [AuthUser.isEmailVerified] is `false`, and any later `signIn` with a correct password
 *    fails with [AuthError.EmailNotVerified] until [confirmEmail] is called.
 * 4. `signOut` drains every [SessionScopedStore] **before** flipping the state to
 *    [AuthState.SignedOut], so a screen reacting to the state change already sees empty stores.
 * 5. With no session, [AuthTokenProvider.currentIdToken] returns `null` (this interface has no
 *    throwing refresh — see the note on `refreshToken` in the iOS mirror) and
 *    [AuthRepository.reloadUser]/[AuthRepository.deleteAccount]/[AuthRepository.updatePassword]/
 *    [AuthRepository.sendEmailVerification] fail with [AuthError.NotSignedIn] rather than crashing.
 * 6. [authState] is a [StateFlow]: a subscriber receives the current value first, then every
 *    transition, and a subscriber that arrives late still receives the final value.
 *
 * Everything a host needs to steer a scenario is a constructor argument: [accounts],
 * [federatedAccount], [idToken], [phoneVerificationCode] and [signInDelay] (use the last one to
 * render a "signing in…" spinner — the delay is a `delay()`, so `runTest` skips it instantly).
 *
 * @param accounts the accounts this fake knows about, matched case-insensitively by email.
 * @param federatedAccount the account Google/Apple sign-in returns. When `null`, those calls fail
 *   with [AuthError.ProviderNotEnabled] — an honest "this fake has no Google backend".
 * @param sessionStores what `signOut` must drain first. On production code that set comes from
 *   Hilt's `@IntoSet` multibinding; here it is explicit because this class is constructed by hand.
 * @param idToken returned verbatim by [AuthTokenProvider] while signed in.
 * @param phoneVerificationCode the SMS code [AuthRepository.confirmPhoneVerificationCode] accepts.
 * @param signInDelay artificial latency for [signInWithEmail]/[signUpWithEmail] and the federated
 *   flows — the seam for "slow/stuck sign-in" UI states.
 * @param initialUser starts the repository already signed in. Used by previews; never signed out.
 */
class InMemoryAuthRepository(
    accounts: List<Account> = emptyList(),
    private val federatedAccount: Account? = null,
    sessionStores: List<SessionScopedStore> = emptyList(),
    private val idToken: String = "in-memory-id-token",
    private val phoneVerificationCode: String = "123456",
    private val signInDelay: Duration = Duration.ZERO,
    initialUser: AuthUser? = null,
) : AuthRepository,
    AuthTokenProvider {
    /**
     * One account known to [InMemoryAuthRepository].
     *
     * [password] is compared verbatim; pass `""` for federated (`provider != Password`) accounts,
     * which then cannot be signed into with a password at all. [isEmailConfirmed] is the flag
     * `signUp` clears and [confirmEmail] sets — this is what [AuthError.EmailNotVerified] reports.
     */
    data class Account(
        val email: String,
        val password: String = "",
        val uid: String = email,
        val displayName: String? = null,
        val isEmailConfirmed: Boolean = true,
        /** Which provider this account signs in through — also what `availableProviders` reports. */
        val provider: AuthProvider = AuthProvider.Password,
        /** Only used by the phone flow; the fake matches accounts by it, nothing else. */
        val phoneNumber: String? = null,
    )

    private val mutex = Mutex()

    private val accountsByEmail: MutableMap<String, Account> =
        accounts.associateByTo(LinkedHashMap()) { normalize(it.email) }

    private val stores = sessionStores

    private val _authState =
        MutableStateFlow<AuthState>(initialUser?.let(AuthState::SignedIn) ?: AuthState.Unknown)

    override val authState: StateFlow<AuthState> = _authState.asStateFlow()

    /** The account behind the current session, `null` while signed out. Guarded by [mutex]. */
    private var currentAccount: Account? = null

    private var cachedToken: String? = if (initialUser != null) idToken else null

    /** `verificationId.value` → the account the SMS code will sign in. Guarded by [mutex]. */
    private val pendingPhoneVerifications = mutableMapOf<String, Account>()

    // ── Email + password ─────────────────────────────────────────────

    override suspend fun signInWithEmail(
        email: String,
        password: String,
    ): AppResult<AuthUser> {
        delay(signInDelay)
        return mutex.withLock {
            val account =
                accountsByEmail[normalize(email)]
                    ?: return@withLock AppResult.Failure(AuthError.InvalidCredentials())

            // Wrong password and "no such account" answer identically on purpose: an
            // implementation that distinguishes them leaks which emails are registered.
            if (account.password != password) {
                return@withLock AppResult.Failure(AuthError.InvalidCredentials())
            }
            if (!account.isEmailConfirmed) {
                return@withLock AppResult.Failure(AuthError.EmailNotVerified())
            }
            completeSignIn(account)
        }
    }

    override suspend fun signUpWithEmail(
        email: String,
        password: String,
    ): AppResult<AuthUser> {
        delay(signInDelay)
        return mutex.withLock {
            val key = normalize(email)
            if (accountsByEmail.containsKey(key)) {
                return@withLock AppResult.Failure(AuthError.EmailAlreadyInUse(email))
            }
            // The new account is *unconfirmed* — that is the whole point of this branch. The user
            // is signed in immediately (Firebase does the same), but `isEmailVerified` is false and
            // a later sign-in is refused until `confirmEmail`.
            val account =
                Account(
                    email = email,
                    password = password,
                    uid = "in-memory-$key",
                    isEmailConfirmed = false,
                )
            completeSignIn(account)
        }
    }

    /** Always succeeds — a backend must not reveal which emails are registered. */
    override suspend fun sendPasswordResetEmail(email: String): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun sendEmailVerification(): AppResult<Unit> =
        mutex.withLock {
            if (currentAccount == null) AppResult.Failure(AuthError.NotSignedIn()) else AppResult.Success(Unit)
        }

    override suspend fun updatePassword(newPassword: String): AppResult<Unit> =
        mutex.withLock {
            val account = currentAccount ?: return@withLock AppResult.Failure(AuthError.NotSignedIn())
            val updated = account.copy(password = newPassword)
            storeAccount(updated)
            // Keep the session's account in step, or the next `reauthenticateWithPassword` compares
            // against the password the user just replaced.
            currentAccount = updated
            AppResult.Success(Unit)
        }

    /**
     * Flips [Account.isEmailConfirmed] for [email] — the fake's stand-in for the user clicking the
     * verification link. A no-op for an unknown address. When the confirmed account owns the
     * current session, the state is re-emitted with `isEmailVerified = true`.
     */
    suspend fun confirmEmail(email: String) {
        mutex.withLock {
            val account = accountsByEmail[normalize(email)] ?: return@withLock
            val confirmed = account.copy(isEmailConfirmed = true)
            storeAccount(confirmed)
            if (currentAccount?.email?.equals(confirmed.email, ignoreCase = true) == true) {
                republishSignedIn(confirmed)
            }
        }
    }

    // ── Google / Apple ────────────────────────────────────────────────

    override suspend fun signInWithGoogle(activity: Activity): AppResult<AuthUser> =
        signInWithProvider(AuthProvider.Google)

    override suspend fun signInWithApple(activity: Activity): AppResult<AuthUser> =
        signInWithProvider(AuthProvider.Apple)

    // ── Phone SMS verification (two-step) ────────────────────────────

    override fun signInWithPhoneNumber(
        activity: Activity,
        phoneNumber: String,
        autoRetrievalTimeout: Duration,
    ): Flow<PhoneAuthEvent> = phoneAttempt(phoneNumber, PhoneVerificationId("in-memory-$phoneNumber"))

    override fun resendPhoneVerificationCode(
        activity: Activity,
        phoneNumber: String,
        previous: PhoneVerificationId,
        autoRetrievalTimeout: Duration,
    ): Flow<PhoneAuthEvent> = phoneAttempt(phoneNumber, previous)

    override suspend fun confirmPhoneVerificationCode(
        verificationId: PhoneVerificationId,
        smsCode: String,
    ): AppResult<AuthUser> =
        mutex.withLock {
            val account =
                pendingPhoneVerifications[verificationId.value]
                    ?: return@withLock AppResult.Failure(AuthError.InvalidVerificationCode())
            if (smsCode != phoneVerificationCode) {
                return@withLock AppResult.Failure(AuthError.InvalidVerificationCode())
            }
            pendingPhoneVerifications.remove(verificationId.value)
            // Owning the SMS code *is* the confirmation, so the account becomes confirmed here.
            completeSignIn(account.copy(isEmailConfirmed = true))
        }

    // ── Session lifecycle ─────────────────────────────────────────────

    /**
     * Drains [stores] **before** flipping the state — the order the [SessionScopedStore] KDoc
     * requires, and the reason a `SignedOut` observer can trust what it reads. The drain itself
     * is [drainSession], shared with `:auth-firebase`'s production implementation.
     *
     * Safe to call with no session: it still drains the stores and answers
     * `SignedOut(UserInitiated)` rather than an error, like Firebase's `signOut`.
     */
    override suspend fun signOut(): AppResult<Unit> {
        drainSession(stores)
        mutex.withLock { clearSession(AuthState.SignedOut(SignOutReason.UserInitiated)) }
        return AppResult.Success(Unit)
    }

    override suspend fun deleteAccount(): AppResult<Unit> {
        val account = mutex.withLock { currentAccount } ?: return AppResult.Failure(AuthError.NotSignedIn())
        drainSession(stores)
        mutex.withLock {
            accountsByEmail.remove(normalize(account.email))
            clearSession(AuthState.SignedOut(SignOutReason.AccountDeleted))
        }
        return AppResult.Success(Unit)
    }

    override suspend fun reauthenticateWithPassword(password: String): AppResult<Unit> =
        mutex.withLock {
            val account = currentAccount ?: return@withLock AppResult.Failure(AuthError.NotSignedIn())
            if (account.password != password) {
                return@withLock AppResult.Failure(AuthError.InvalidCredentials())
            }
            AppResult.Success(Unit)
        }

    override suspend fun reloadUser(): AppResult<AuthUser> =
        mutex.withLock {
            val account = currentAccount ?: return@withLock AppResult.Failure(AuthError.NotSignedIn())
            val fresh = accountsByEmail[normalize(account.email)] ?: account
            republishSignedIn(fresh)
            AppResult.Success(fresh.toAuthUser())
        }

    override suspend fun availableProviders(): Set<AuthProvider> {
        val federated = mutex.withLock { federatedAccount }
        return setOf(AuthProvider.Password) + listOfNotNull(federated?.provider)
    }

    // ── AuthTokenProvider ────────────────────────────────────────────

    /** `null` while signed out — this interface reports "no token", it has no error channel. */
    override suspend fun currentIdToken(forceRefresh: Boolean): String? = mutex.withLock { cachedToken }

    override fun cachedIdToken(): String? = cachedToken

    override suspend fun invalidateToken() {
        mutex.withLock { cachedToken = if (currentAccount != null) idToken else null }
    }

    // ── Internals (every one of these assumes [mutex] is held) ─────────

    private suspend fun signInWithProvider(provider: AuthProvider): AppResult<AuthUser> {
        delay(signInDelay)
        return mutex.withLock {
            val account = federatedAccount
            if (account == null || account.provider != provider) {
                return@withLock AppResult.Failure(AuthError.ProviderNotEnabled(provider))
            }
            if (!account.isEmailConfirmed) {
                return@withLock AppResult.Failure(AuthError.EmailNotVerified())
            }
            completeSignIn(account)
        }
    }

    private fun phoneAttempt(
        phoneNumber: String,
        verificationId: PhoneVerificationId,
    ): Flow<PhoneAuthEvent> =
        flow {
            val account =
                mutex.withLock {
                    accountsByEmail.values.firstOrNull { it.phoneNumber == phoneNumber }?.also {
                        pendingPhoneVerifications[verificationId.value] = it
                    }
                }
            // A malformed/unregistered number is reported through this flow, not as an exception —
            // PhoneAuthEvent.Failed is the terminal event of the only non-AppResult entry point.
            if (account == null) {
                emit(PhoneAuthEvent.Failed(AuthError.InvalidPhoneNumber()))
            } else {
                emit(PhoneAuthEvent.CodeSent(verificationId))
            }
        }

    private fun completeSignIn(account: Account): AppResult<AuthUser> {
        storeAccount(account)
        currentAccount = account
        cachedToken = idToken
        val user = account.toAuthUser()
        _authState.value = AuthState.SignedIn(user)
        return AppResult.Success(user)
    }

    private fun republishSignedIn(account: Account) {
        currentAccount = account
        _authState.value = AuthState.SignedIn(account.toAuthUser())
    }

    private fun clearSession(newState: AuthState) {
        currentAccount = null
        cachedToken = null
        _authState.value = newState
    }

    private fun storeAccount(account: Account) {
        accountsByEmail[normalize(account.email)] = account
    }

    private fun Account.toAuthUser(): AuthUser =
        AuthUser(
            uid = uid,
            email = email,
            displayName = displayName,
            photoUrl = null,
            phoneNumber = phoneNumber,
            // A phone account has no email to verify; its SMS code was the proof instead.
            isEmailVerified = isEmailConfirmed && provider != AuthProvider.Phone,
            isAnonymous = false,
            providers = setOf(provider),
            createdAtMillis = null,
            lastSignInAtMillis = null,
        )

    private companion object {
        fun normalize(email: String): String = email.trim().lowercase()
    }
}
