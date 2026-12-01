package io.sanato.appkit.core.i18n

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * Persistence half of the language setting — host-injected, exactly like `:core-flags`
 * injects its `FlagCache`.
 *
 * This module intentionally owns no storage: reading the language preference must not
 * drag `:core-files`, DataStore or a serialization format into every consumer. A host
 * wires its own (DataStore, SharedPreferences, a `:core-files` object store) and this
 * module never learns which.
 *
 * The stored value is the *override only* — `null` means "follow the system", and a
 * stored tag that this build no longer supports is not an error: the resolver ignores it
 * and the next [LanguagePreference.setOverride] overwrites it.
 */
interface LanguageStore {
    /** The persisted override, canonicalized as written, or `null` for "follow the system". */
    suspend fun readOverride(): String?

    /** Persists [tag], or clears the override when `null`. */
    suspend fun writeOverride(tag: String?)
}

/**
 * A store that remembers nothing: every launch starts on "follow the system".
 *
 * The default, so a host that has not picked a store still gets correct resolution
 * within a session; the cost is that the user's pick is forgotten at the next launch.
 */
class NoLanguageStore : LanguageStore {
    override suspend fun readOverride(): String? = null

    override suspend fun writeOverride(tag: String?) = Unit
}

/**
 * In-memory store — the starting point for tests and for a host that wants the pick to
 * survive rotation but not a restart.
 *
 * [stored] is exposed read-only so a test can assert what reached persistence without
 * subclassing anything.
 */
class InMemoryLanguageStore(
    initial: String? = null,
) : LanguageStore {
    private val mutex = Mutex()

    @Volatile
    private var tag: String? = initial

    val stored: String? get() = tag

    override suspend fun readOverride(): String? = mutex.withLock { tag }

    override suspend fun writeOverride(tag: String?) {
        mutex.withLock { this.tag = tag }
    }
}
