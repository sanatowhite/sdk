package io.sanato.appkit.auth.firebase

/**
 * The write side of [FirebaseAuthRepository]'s `cachedIdToken()` cache.
 *
 * It exists because the cache is filled by an **asynchronous** `getIdToken(false)`
 * call: the result for a given Firebase session can arrive after that session is
 * already over. A plain `@Volatile var cachedToken` let that late result land
 * unconditionally, so `signOut()` → `onIdTokenChanged(null)` cleared the cache and
 * then the in-flight launch wrote the old, still-valid-for-up-to-an-hour token back —
 * and since `cachedIdToken()` is exactly what `AuthInterceptor` attaches to every
 * request, post-sign-out requests kept carrying a stale `Authorization` header.
 *
 * Every write is tagged with the epoch it was started in, and any session change
 * bumps the epoch, so a write belonging to a finished session is dropped instead of
 * resurrecting a token. Same idea as a generation counter in a cache-coherence
 * scheme; [beginEpoch]/[invalidate] are the two ways the epoch moves.
 */
internal class IdTokenCache {
    private val lock = Any()
    private var currentEpoch = 0L

    @Volatile private var token: String? = null

    /** Never blocks on the network — this is the "what do I have right now" read. */
    fun peek(): String? = token

    /** The epoch a write started *now* should be tagged with. */
    fun epoch(): Long = synchronized(lock) { currentEpoch }

    /**
     * Starts a new session epoch. Any write still in flight from an older epoch is
     * dropped, which is what keeps user A's late token from overwriting user B's.
     */
    fun beginEpoch(): Long = synchronized(lock) { ++currentEpoch }

    /** Drops the cached token *and* invalidates every in-flight write. */
    fun invalidate() {
        synchronized(lock) {
            currentEpoch++
            token = null
        }
    }

    /**
     * Stores [value] only if no [invalidate]/[beginEpoch] happened since [epoch] was
     * taken. Returns whether the write landed (tests assert on it; production callers
     * don't need to care).
     */
    fun storeIfEpochUnchanged(
        epoch: Long,
        value: String?,
    ): Boolean =
        synchronized(lock) {
            if (currentEpoch != epoch) return false
            token = value
            true
        }
}
