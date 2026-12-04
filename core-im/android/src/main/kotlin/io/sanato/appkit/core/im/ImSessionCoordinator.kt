package io.sanato.appkit.core.im

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Serialises sign-out / device-revoked teardown (docs/im-sdk-architecture.md §9.2).
 *
 * The order is the whole point — a previous revision cleared the store while
 * requests were still in flight, and a late response wrote user A's message into
 * user B's freshly-cleared database:
 *
 * ```
 * 1. epoch++                  // invalidates every in-flight callback
 * 2. transport.close() + cancelAndJoin() of the engine's children
 * 3. session zeroise (DSK) + delete the LSK alias
 * 4. store.clear()
 * ```
 *
 * A second `drainAndClear()` while one is running waits for the first (Mutex), so
 * two rapid account switches cannot interleave.
 *
 * ⚠️ [scope] must be the **IM-only** app scope (the `@ImScope` binding), never the
 * host's global scope: cancelling its children is intentionally blunt, and on a
 * global scope it would cancel unrelated app work.
 *
 * The host registers it as a `:core-auth` `SessionScopedStore` in `:app`; this
 * module deliberately does not depend on `:core-auth` (§9.2 — avoiding the
 * three-way bridge).
 */
public class ImSessionCoordinator(
    private val transport: ImTransport,
    private val store: ImStore,
    private val sessions: ImSessionProvider,
    private val scope: CoroutineScope,
    private val logger: ImLogger = ImLogger.None,
) {
    private var onDestroyLocalKey: (suspend () -> Unit)? = null

    public constructor(
        transport: ImTransport,
        store: ImStore,
        sessions: ImSessionProvider,
        scope: CoroutineScope,
        logger: ImLogger = ImLogger.None,
        onDestroyLocalKey: (suspend () -> Unit)?,
    ) : this(transport, store, sessions, scope, logger) {
        this.onDestroyLocalKey = onDestroyLocalKey
    }

    private val mutex = Mutex()

    @Volatile
    public var epoch: Long = 0L
        private set

    public suspend fun drainAndClear() {
        mutex.withLock {
            epoch++
            try {
                transport.close()
                // Wait for every engine child to finish so no in-flight handler
                // can write to the store after store.clear() below.
                val children =
                    scope.coroutineContext[Job]
                        ?.children
                        ?.toList()
                        .orEmpty()
                children.forEach { it.cancelAndJoin() }
            } finally {
                // Even if teardown throws, the local secret material must go.
                sessions.invalidate()
                onDestroyLocalKey?.invoke()
                store.clear()
            }
            logger.info("im_session_drained", mapOf("epoch" to epoch.toString()))
        }
    }
}
