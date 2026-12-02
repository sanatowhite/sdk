package io.sanato.appkit.core.flags

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.cancellation.CancellationException

/** Cap on [Flags.diagnostics]: a debug screen never needs more than the current problems. */
private const val MAX_RECORDED_DIAGNOSTICS = 32

/**
 * The flag stack: four layers, one deterministic winner, no global mutable state.
 *
 * Precedence, highest first: debug local override (only when
 * [FlagsConfig.debugOverridesEnabled]) -> remote snapshot -> cached snapshot ->
 * [Flag.defaultValue]. The default is the floor: every path that fails — no
 * network, empty cache, a value of the wrong type, an enum name this build does
 * not know — ends there rather than throwing.
 *
 * An instance owns no coroutine scope and starts no work: nothing is fetched until
 * the host calls [refresh] or [refreshIfStale], which keeps the cold-start path and
 * the fetch schedule under the host's control (`:core-init`'s `AppInitializer` is
 * the intended driver).
 */
class Flags(
    private val sources: List<FlagSource> = emptyList(),
    private val cache: FlagCache = NoFlagCache(),
    private val config: FlagsConfig = FlagsConfig(),
    private val clock: () -> Long = System::currentTimeMillis,
) {
    /**
     * Single-source convenience. [sources] are consulted in order and the first one
     * that returns [AppResult.Success] decides the snapshot — a chain like "remote,
     * then a bundled file", not a merge, so one source always explains the values
     * you are looking at.
     */
    constructor(
        source: FlagSource,
        cache: FlagCache = NoFlagCache(),
        config: FlagsConfig = FlagsConfig(),
        clock: () -> Long = System::currentTimeMillis,
    ) : this(listOf(source), cache, config, clock)

    /**
     * Whether the local-override layer is live **right now**.
     *
     * Both halves are required: [FlagsConfig.debugOverridesEnabled] says the host wants
     * overrides, [FlagsConfig.isDebugBuild] says this binary is allowed to have them. The
     * second is not redundant — the first is one boolean a host sets in whichever source
     * set it is editing, so without the second "release builds pass false" is a code
     * review convention rather than a mechanism.
     */
    private val overridesActive: Boolean
        get() = config.debugOverridesEnabled && isDebugBuild()

    /**
     * Whether *this build* is a debug build. The local-override layer is live only while
     * this is `true` **and** [FlagsConfig.debugOverridesEnabled] is `true`.
     *
     * Why a property and not a constructor parameter: adding one would remove
     * `FlagsConfig(boolean, long)` and change `copy`'s signature, and this repository
     * enforces additive-only public API (`apiCheck`). A body property is a pure addition.
     *
     * Wire it from the build type, e.g. `flags.isDebugBuild = { BuildConfig.DEBUG }`,
     * right after construction and before the first [get]. The default is `{ false }`
     * deliberately: a host that upgrades without wiring it loses its overrides
     * **immediately in development** (loud, cheap) instead of silently keeping a remotely
     * controlled flag locally editable in production (quiet, expensive).
     */
    var isDebugBuild: () -> Boolean = { false }

    /** Serializes refreshes so a concurrent pair cannot interleave their cache writes. */
    private val mutex = Mutex()

    @Volatile
    private var remote: Map<String, FlagValue> = emptyMap()

    /**
     * The store's content *as read at the start of the latest refresh*, not as
     * written by it. That asymmetry is deliberate: it lets a malformed remote value
     * fall through to the last known-good value in the same session, instead of the
     * fresh snapshot overwriting the only copy that still decoded.
     */
    @Volatile
    private var cacheLayer: Map<String, FlagValue> = emptyMap()

    @Volatile
    private var overrides: Map<String, FlagValue> = emptyMap()

    /** When the last successful fetch finished; `null` until there is one. */
    @Volatile
    private var lastRefreshAtMillis: Long? = null

    private val effectiveValues = MutableStateFlow<Map<String, FlagValue>>(emptyMap())

    private val diagnosticEntries = MutableStateFlow<List<FlagDiagnostic>>(emptyList())

    /**
     * The layer values [get] had to discard, newest first — what a debug screen
     * renders next to the flags so "this reads the default because the console sent
     * a string" is visible instead of indistinguishable from a deliberate default.
     *
     * At most one entry per (flag, layer): a layer that starts decoding again drops
     * its entry on the next [get].
     */
    val diagnostics: StateFlow<List<FlagDiagnostic>> get() = diagnosticEntries

    /**
     * The value of [flag] under the precedence above.
     *
     * Non-suspending and allocation-light on the happy path on purpose — this is
     * the call a screen makes while composing — and it never blocks on the network:
     * whatever the last [refresh] left in memory is what it reads.
     */
    fun <T> get(flag: Flag<T>): T {
        if (overridesActive) {
            resolve(flag, Layer.LocalOverride, overrides[flag.id])?.let { return it }
        }
        resolve(flag, Layer.Remote, remote[flag.id])?.let { return it }
        resolve(flag, Layer.Cache, cacheLayer[flag.id])?.let { return it }
        return flag.defaultValue
    }

    /**
     * The effective raw values, one entry per key, top layer wins — the stream a UI
     * subscribes to in order to re-compose when a refresh or an override changes
     * something.
     *
     * It always has a value, so a subscriber gets the current map immediately,
     * including before the first refresh (an empty map: read flags through [get]
     * rather than by indexing this). Note that this map is *not* type-checked per
     * flag — the pairing of id with value type only exists on the [Flag] object, so
     * [get] is the only place that can skip a wrongly typed value. Use this stream
     * for "something changed", [get] for the value.
     */
    fun observe(): StateFlow<Map<String, FlagValue>> = effectiveValues

    /**
     * Fetches a snapshot and makes it the remote layer.
     *
     * Invariants: a failed fetch never blanks the flags — the previous remote
     * snapshot and the cached one stay in place and only the error is returned; and
     * a failed cache write does not fail the call, because the values are already
     * loaded and the store is only there for the next launch.
     */
    suspend fun refresh(): AppResult<RefreshOutcome> = mutex.withLock { refreshLocked() }

    /**
     * [refresh], unless the last successful fetch is younger than
     * [FlagsConfig.minimumRefreshIntervalMillis] — the call an app makes on every
     * foreground.
     *
     * The window is measured with the injected clock. A clock that moved backwards
     * (timezone fix, NTP correction, the user setting the date) is treated as "not
     * fresh" rather than as an eternal throttle, and a clock that has not moved at
     * all throttles a snapshot fetched at millisecond 0 exactly like any other.
     */
    suspend fun refreshIfStale(): AppResult<RefreshOutcome> =
        mutex.withLock {
            val window = config.minimumRefreshIntervalMillis
            val last = lastRefreshAtMillis
            val now = clock()
            if (window > 0 && last != null && now >= last && now - last < window) {
                AppResult.Success(RefreshOutcome(updated = false, layer = currentLayer(), fetchedAtMillis = last))
            } else {
                refreshLocked()
            }
        }

    /**
     * Pins [value] over every other layer for [id]. Debug-only: with
     * [FlagsConfig.debugOverridesEnabled] `false` this fails and changes nothing, so
     * a caller that was wired into a release build breaks loudly here instead of
     * silently shipping a knob that never applied.
     */
    fun setLocalOverride(
        id: String,
        value: FlagValue,
    ): AppResult<Unit> {
        overridesDisabledOrNull()?.let { return it }
        overrides = overrides + (id to value)
        clearDiagnostic(id, Layer.LocalOverride)
        recompute()
        return AppResult.Success(Unit)
    }

    /** Drops the override for [id], if any. Same debug-only gate as [setLocalOverride]. */
    fun clearLocalOverride(id: String): AppResult<Unit> {
        overridesDisabledOrNull()?.let { return it }
        if (!overrides.containsKey(id)) return AppResult.Success(Unit)
        overrides = overrides - id
        clearDiagnostic(id, Layer.LocalOverride)
        recompute()
        return AppResult.Success(Unit)
    }

    /** Drops every override. Same debug-only gate as [setLocalOverride]. */
    fun clearAllLocalOverrides(): AppResult<Unit> {
        overridesDisabledOrNull()?.let { return it }
        if (overrides.isEmpty()) return AppResult.Success(Unit)
        overrides = emptyMap()
        diagnosticEntries.update { entries -> entries.filterNot { it.layer == Layer.LocalOverride } }
        recompute()
        return AppResult.Success(Unit)
    }

    /**
     * The active overrides, exactly as they were set — what a debug screen renders
     * (it has no `Flag` object to decode with, so it shows the raw values).
     */
    fun describeOverrides(): Map<String, FlagValue> = overrides

    private fun overridesDisabledOrNull(): AppResult<Unit>? =
        if (overridesActive) {
            null
        } else {
            AppResult.Failure(FlagsError.LocalOverridesDisabled())
        }

    /** Must already hold [mutex]. */
    private suspend fun refreshLocked(): AppResult<RefreshOutcome> {
        loadCacheLayer()
        return when (val fetched = fetchFromSources()) {
            is AppResult.Failure -> {
                // Still publish: the cache layer may have just been read for the
                // first time, and a failed fetch is not allowed to hide it.
                recompute()
                AppResult.Failure(fetched.error)
            }

            is AppResult.Success -> {
                remote = fetched.data
                writeCache(fetched.data)
                val now = clock()
                lastRefreshAtMillis = now
                recompute()
                AppResult.Success(RefreshOutcome(updated = true, layer = currentLayer(), fetchedAtMillis = now))
            }
        }
    }

    /**
     * Adopts the store's snapshot for the cache layer, tolerating a store that
     * throws (a corrupt file is the store's problem to report as "empty", but this
     * must not turn into a failed refresh).
     *
     * An empty read never replaces a non-empty layer: without that guard, a store
     * that momentarily returns nothing would blank flags that the failed fetch was
     * supposed to leave alone.
     */
    private suspend fun loadCacheLayer() {
        val loaded =
            try {
                cache.read()
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (_: Throwable) {
                return
            }
        if (loaded.isEmpty() && cacheLayer.isNotEmpty()) return
        cacheLayer = loaded
    }

    private suspend fun fetchFromSources(): AppResult<Map<String, FlagValue>> {
        var lastError: Throwable? = null
        for (source in sources) {
            val result =
                try {
                    source.fetch()
                } catch (cancellation: CancellationException) {
                    throw cancellation
                } catch (thrown: Throwable) {
                    // A vendor SDK throwing is the same event as it returning Failure:
                    // a refresh must never hand an exception to its caller.
                    AppResult.Failure(thrown)
                }
            when (result) {
                is AppResult.Success -> return result
                is AppResult.Failure -> lastError = result.error
            }
        }
        return AppResult.Failure(lastError ?: FlagsError.NoSource())
    }

    /** Best-effort: the snapshot is already in memory, so a failed write costs the next launch, not this one. */
    private suspend fun writeCache(values: Map<String, FlagValue>) {
        try {
            cache.write(values)
        } catch (cancellation: CancellationException) {
            throw cancellation
        } catch (_: Throwable) {
            // Intentionally swallowed; see the KDoc.
        }
    }

    /**
     * Resolves one layer. Returns `null` when the layer has no value for [flag.id]
     * or when its value does not decode; the latter also records the diagnostic, so
     * the caller can keep walking down the stack.
     */
    private fun <T> resolve(
        flag: Flag<T>,
        layer: Layer,
        raw: FlagValue?,
    ): T? {
        if (raw == null) return null
        return when (val decoded = flag.decode(raw)) {
            is Decoded.Value -> {
                clearDiagnostic(flag.id, layer)
                decoded.value
            }

            Decoded.WrongType -> {
                recordDiagnostic(FlagDiagnostic(flag.id, layer, FlagDiagnosticReason.WrongType, raw))
                null
            }

            Decoded.UnknownEnumValue -> {
                recordDiagnostic(FlagDiagnostic(flag.id, layer, FlagDiagnosticReason.UnknownEnumValue, raw))
                null
            }
        }
    }

    private fun recordDiagnostic(diagnostic: FlagDiagnostic) {
        diagnosticEntries.update { entries ->
            val replaced =
                entries.filterNot { it.flagId == diagnostic.flagId && it.layer == diagnostic.layer }
            (listOf(diagnostic) + replaced).take(MAX_RECORDED_DIAGNOSTICS)
        }
    }

    private fun clearDiagnostic(
        flagId: String,
        layer: Layer,
    ) {
        val entries = diagnosticEntries.value
        if (entries.none { it.flagId == flagId && it.layer == layer }) return
        diagnosticEntries.value = entries.filterNot { it.flagId == flagId && it.layer == layer }
    }

    private fun currentLayer(): Layer =
        when {
            overridesActive && overrides.isNotEmpty() -> Layer.LocalOverride
            remote.isNotEmpty() -> Layer.Remote
            cacheLayer.isNotEmpty() -> Layer.Cache
            else -> Layer.Defaults
        }

    private fun recompute() {
        val merged =
            buildMap {
                putAll(cacheLayer)
                putAll(remote)
                if (overridesActive) putAll(overrides)
            }
        effectiveValues.value = merged
    }
}
