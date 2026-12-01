package io.sanato.appkit.core.flags

/**
 * Where a flag value came from, ordered by precedence in [Flags.get].
 *
 * [LocalOverride] is debug-only: it is the layer a debug screen writes and it is
 * unreachable in a release build because [FlagsConfig.debugOverridesEnabled] is
 * compiled to a constant there. It never appears in a [RefreshOutcome], because a
 * refresh only ever changes the two snapshots, never the overrides.
 */
enum class Layer {
    LocalOverride,
    Remote,
    Cache,
    Defaults,
}

/**
 * What the most recent [Flags.refresh] / [Flags.refreshIfStale] did.
 *
 * [updated] is `false` only for a call that intentionally did nothing (a throttled
 * [Flags.refreshIfStale]); a successful fetch is `true` even when the payload is
 * byte-for-byte identical, because the snapshot and [fetchedAtMillis] did move.
 *
 * [layer] is the layer that now serves the values as a whole — the highest layer
 * with any entry — and is [Layer.Defaults] for an empty snapshot, which is exactly
 * the case where every flag reads its default.
 */
data class RefreshOutcome(
    val updated: Boolean,
    val layer: Layer,
    val fetchedAtMillis: Long,
)
