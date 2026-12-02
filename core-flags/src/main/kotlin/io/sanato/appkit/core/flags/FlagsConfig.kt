package io.sanato.appkit.core.flags

/**
 * @param debugOverridesEnabled turns the local-override layer on. Release builds
 *   pass `false` (the default) — and, more importantly, simply do not bind the
 *   debug screen that calls [Flags.setLocalOverride] at all, so a shipped app has
 *   no code path that could enable it.
 *
 *   This boolean alone is **not** the gate: it is one value a host sets in whichever
 *   source set it happens to be editing, so "release builds pass false" used to be a
 *   review convention rather than a mechanism. The layer is live only while this is
 *   `true` **and** [Flags.isDebugBuild] answers `true`; see that property for why it
 *   is not a constructor parameter here (adding one would break `FlagsConfig`'s and
 *   `copy`'s binary signature, which this repository forbids).
 * @param minimumRefreshIntervalMillis the window [Flags.refreshIfStale] respects:
 *   a snapshot fetched less than this long ago is reused instead of hitting the
 *   source again. `0` (the default) means "always refresh".
 */
data class FlagsConfig(
    val debugOverridesEnabled: Boolean = false,
    val minimumRefreshIntervalMillis: Long = 0,
)
