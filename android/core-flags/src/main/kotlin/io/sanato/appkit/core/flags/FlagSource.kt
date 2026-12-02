package io.sanato.appkit.core.flags

import io.sanato.appkit.core.common.AppResult

/**
 * The remote half of the flag stack: whatever produces the current snapshot
 * (Firebase Remote Config, GrowthBook, your own endpoint).
 *
 * Implementations return [AppResult.Failure] for "could not fetch" — the caller
 * keeps the previously known values, so a network blip never blanks the app's
 * flags. [Flags] additionally survives an implementation that *throws* instead
 * (it treats the throw as a failure), because a third-party SDK's exception type
 * is not something the caller can be made responsible for; returning the failure
 * explicitly still gives a better diagnostic.
 */
fun interface FlagSource {
    suspend fun fetch(): AppResult<Map<String, FlagValue>>
}
