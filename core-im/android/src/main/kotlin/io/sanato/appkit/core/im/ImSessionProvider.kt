package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Supplies the current [ImSession] and is the **only** place allowed to trigger a
 * re-handshake.
 *
 * The engine calls [session] before every seal and [sessionForDskId] before
 * opening an inbound envelope, so a rotation or a re-handshake is picked up
 * without the engine knowing why it happened. [invalidate] is the sign-out /
 * device-revoked hook: it must destroy `DSK` and the `LSK` alias (cryptographic
 * erase), not just null out a reference (docs/im-sdk-architecture.md §5.8.4, §9.2).
 */
public interface ImSessionProvider {
    public suspend fun session(forceRefresh: Boolean = false): AppResult<ImSession>

    /**
     * Resolves the session for a specific [dskId] found in an inbound `IME1`
     * header, allowing envelopes encrypted under the previous DSK to decrypt
     * cleanly during the rotation grace window (§5.8.1).
     */
    public suspend fun sessionForDskId(dskId: Int): AppResult<ImSession> = session(forceRefresh = false)

    public suspend fun invalidate()
}

/**
 * Dual-slot cache (active + rotation grace slot) around a loader, serialised by
 * a [Mutex] so concurrent callers share a single handshake (singleflight) and
 * an in-flight seal/open never hits a zeroized key (docs/im-sdk-architecture.md
 * §5.8.1).
 */
public class MutableImSessionProvider(
    private val loader: suspend (forceRefresh: Boolean) -> AppResult<ImSession>,
    private val clock: () -> Long = System::currentTimeMillis,
) : ImSessionProvider {
    private var graceWindowMillis: Long = DEFAULT_GRACE_WINDOW_MILLIS

    public constructor(
        loader: suspend (forceRefresh: Boolean) -> AppResult<ImSession>,
        clock: () -> Long = System::currentTimeMillis,
        graceWindowMillis: Long,
    ) : this(loader, clock) {
        this.graceWindowMillis = graceWindowMillis
    }

    private val mutex = Mutex()
    private var active: ImSession? = null
    private var previous: ImSession? = null
    private var previousRetireAtMillis: Long = 0L

    override suspend fun session(forceRefresh: Boolean): AppResult<ImSession> =
        mutex.withLock {
            val now = clock()
            evictExpiredPrevious(now)
            val current = active
            if (!forceRefresh && current != null && !current.isExpired(now)) {
                return@withLock AppResult.Success(current)
            }
            when (val result = loader(forceRefresh)) {
                is AppResult.Success -> {
                    val fresh = result.data
                    if (current != null && current !== fresh) {
                        val retired = previous
                        previous = current
                        previousRetireAtMillis = now + graceWindowMillis
                        if (retired != null && retired !== current && retired !== fresh) {
                            retired.zeroize()
                        }
                    }
                    active = fresh
                    result
                }

                is AppResult.Failure -> {
                    result
                }
            }
        }

    override suspend fun sessionForDskId(dskId: Int): AppResult<ImSession> {
        mutex.withLock {
            val now = clock()
            evictExpiredPrevious(now)
            active?.takeIf { it.dskId == dskId }?.let { return AppResult.Success(it) }
            previous?.takeIf { it.dskId == dskId && now < previousRetireAtMillis }?.let {
                return AppResult.Success(it)
            }
        }
        return session(forceRefresh = false)
    }

    override suspend fun invalidate() {
        mutex.withLock {
            val oldActive = active
            val oldPrev = previous
            active = null
            previous = null
            previousRetireAtMillis = 0L
            oldActive?.zeroize()
            if (oldPrev !== oldActive) oldPrev?.zeroize()
        }
    }

    private fun evictExpiredPrevious(now: Long) {
        val oldPrev = previous ?: return
        if (now >= previousRetireAtMillis) {
            previous = null
            previousRetireAtMillis = 0L
            if (oldPrev !== active) oldPrev.zeroize()
        }
    }

    public companion object {
        /** §5.8.1: retain the previous DSK for >= 10 minutes so in-flight envelopes still decrypt. */
        public const val DEFAULT_GRACE_WINDOW_MILLIS: Long = 10 * 60 * 1000L
    }
}
