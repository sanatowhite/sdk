package io.sanato.appkit.core.auth

import kotlin.coroutines.cancellation.CancellationException

/**
 * Registers a piece of per-user state that must be wiped on sign-out —
 * `@Singleton` repositories, in-memory caches, an open `WebSocketConnection`
 * — anything that would otherwise leak the previous user's data into the next
 * session. Mirrors the existing `Set<Telemetry>` / `Set<AppInitializer>`
 * multibinding pattern in this repo: implementations are collected via
 * `@IntoSet`, and [AuthRepository.signOut] must invoke every registered store
 * before flipping [AuthState] to `SignedOut`.
 *
 * Use [drainSession] to honour that contract rather than a hand-written loop: the one
 * regression this module has actually shipped was `:auth-firebase` doing the loop's job in
 * `InMemoryAuthRepository` but not in the production implementation, which compiled, passed the
 * `Set<SessionScopedStore>` multibinding, and silently leaked every registered store.
 */
fun interface SessionScopedStore {
    /** Must be idempotent and must never throw — a misbehaving store can't be allowed to block sign-out. */
    suspend fun clearForSignOut()
}

/**
 * The single implementation of the sign-out half of the [SessionScopedStore] contract: clear
 * **every** store, then let the caller flip [AuthState]. Both repositories that implement
 * [AuthRepository] (`InMemoryAuthRepository` in this module and `FirebaseAuthRepository` in
 * `:auth-firebase`) call this, so the order — data first, state second — cannot drift between
 * them again.
 *
 * Call it **before** flipping the state, and after the token cache has been dropped, so a store
 * can neither observe a token belonging to the user who just left nor run after the UI has
 * already been told the session ended.
 *
 * A store that throws is contained: [SessionScopedStore]'s own contract says it "must never
 * throw", and keeping the drain running is the difference between "one host cache still holds
 * stale data" and "sign-out is impossible and the session is torn half-down". Cancellation is
 * the one exception and is rethrown — it is the caller's coroutine going away, not a store
 * misbehaving.
 */
suspend fun drainSession(stores: Iterable<SessionScopedStore>) {
    for (store in stores) {
        try {
            store.clearForSignOut()
        } catch (e: CancellationException) {
            throw e
        } catch (ignored: Throwable) {
            // Deliberately swallowed: see this function's KDoc. There is no logging dependency
            // in this module (Tier 1, zero glue), and a sign-out that reports failure because a
            // host cache's `clear()` misbehaved would be worse than the stale cache itself.
        }
    }
}
