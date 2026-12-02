package io.sanato.appkit.core.flags

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * The persistence half of the flag stack: the last known-good snapshot.
 *
 * `:core-flags` owns no storage of its own — it must not depend on `:core-files` or
 * on any serialization format, so the host supplies this and both halves stay
 * swappable (a `:core-files` object store in production, an in-memory map in a
 * test). Implementations should treat a corrupt or absent snapshot as "no cached
 * values" ([read] returning an empty map) rather than as an error, and must be
 * safe to call from any dispatcher: [Flags] awaits both functions from whatever
 * coroutine calls `refresh()`.
 */
interface FlagCache {
    suspend fun read(): Map<String, FlagValue>

    suspend fun write(values: Map<String, FlagValue>)
}

/**
 * The "I do not persist flags" cache: [Flags] starts from [Flag.defaultValue] on
 * every launch and every refresh replaces the whole in-memory snapshot.
 */
class NoFlagCache : FlagCache {
    override suspend fun read(): Map<String, FlagValue> = emptyMap()

    override suspend fun write(values: Map<String, FlagValue>) = Unit
}

/**
 * A cache that keeps the snapshot in memory only — the default for a host that has
 * not picked a store yet, and the starting point for tests.
 *
 * [initial] is treated exactly like a snapshot previously written by [Flags]: it is
 * read once at the start of a refresh and never mutated by [read].
 */
class InMemoryFlagCache(
    initial: Map<String, FlagValue> = emptyMap(),
) : FlagCache {
    private val mutex = Mutex()

    private var values: Map<String, FlagValue> = initial

    override suspend fun read(): Map<String, FlagValue> = mutex.withLock { values }

    override suspend fun write(values: Map<String, FlagValue>) {
        mutex.withLock { this.values = values }
    }
}
