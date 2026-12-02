package io.sanato.appkit.core.flags

/**
 * The two failures [Flags] itself can produce. A failing [FlagSource] keeps its own
 * error type (`IOException`, a vendor SDK exception, ...) and is handed back as
 * [io.sanato.appkit.core.common.AppResult.Failure] unwrapped, so callers can match
 * on what actually went wrong instead of on a lossy wrapper.
 */
sealed class FlagsError(
    message: String,
) : Exception(message) {
    /** A refresh was attempted with no [FlagSource] at all — a wiring bug, not a network problem. */
    class NoSource : FlagsError("No FlagSource is configured; there is nothing to fetch.")

    /**
     * [Flags.setLocalOverride] and friends were called while
     * [FlagsConfig.debugOverridesEnabled] is `false`. Nothing was changed.
     */
    class LocalOverridesDisabled :
        FlagsError(
            "Local flag overrides are disabled; the override layer needs both " +
                "FlagsConfig(debugOverridesEnabled = true) and FlagsConfig(isDebugBuild = { true }).",
        )
}
