package io.sanato.appkit.core.im

import io.sanato.appkit.core.common.AppResult

/**
 * Supplies the current [ImSession] and is the **only** place allowed to trigger a
 * re-handshake.
 *
 * The engine calls [session] before every seal and every open, so a rotation or
 * a re-handshake is picked up without the engine knowing why it happened.
 * [invalidate] is the sign-out / device-revoked hook: it must destroy `DSK` and
 * the `LSK` alias (cryptographic erase), not just null out a reference
 * (docs/im-sdk-architecture.md §5.8.4, §9.2).
 */
public interface ImSessionProvider {
    public suspend fun session(forceRefresh: Boolean = false): AppResult<ImSession>

    public suspend fun invalidate()
}

/**
 * Single-slot cache around a loader. Correct for v1's single-device model; a
 * multi-device session needs a per-device slot, not a bigger cache.
 */
public class MutableImSessionProvider(
    private val loader: suspend (forceRefresh: Boolean) -> AppResult<ImSession>,
    private val clock: () -> Long = System::currentTimeMillis,
) : ImSessionProvider {
    private val lock = Any()
    private var cached: ImSession? = null

    override suspend fun session(forceRefresh: Boolean): AppResult<ImSession> {
        val current = synchronized(lock) { cached }
        if (!forceRefresh && current != null && !current.isExpired(clock())) {
            return AppResult.Success(current)
        }
        return when (val result = loader(forceRefresh)) {
            is AppResult.Success -> {
                val fresh = result.data
                val old =
                    synchronized(lock) {
                        val previous = cached
                        cached = fresh
                        previous
                    }
                if (old != null && old !== fresh) old.zeroize()
                result
            }

            is AppResult.Failure -> {
                result
            }
        }
    }

    override suspend fun invalidate() {
        val old =
            synchronized(lock) {
                val previous = cached
                cached = null
                previous
            }
        old?.zeroize()
    }
}
