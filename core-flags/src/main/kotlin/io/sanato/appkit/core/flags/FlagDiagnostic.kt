package io.sanato.appkit.core.flags

/** Why a layer's raw value could not be used for a flag. */
enum class FlagDiagnosticReason {
    /** The raw value's [FlagValue] variant is not the flag's value type (a String for a [BoolFlag], ...). */
    WrongType,

    /**
     * The raw value is a string but names no constant of the [EnumFlag]'s type —
     * typically a server that knows a newer (or older) build of the app.
     */
    UnknownEnumValue,
}

/**
 * A layer value that was discarded while resolving one flag.
 *
 * This is the difference between "the flag fell back to a lower layer" and "the
 * flag fell back silently": [Flags.get] never coerces and never throws, so without
 * this record a mistyped console entry would look exactly like a deliberate
 * default. Expect one entry per (flag, layer) — re-reading the same bad value
 * replaces its entry instead of piling up, and a layer that starts decoding
 * correctly drops its entry again. Render `"${flagId} (${layer}): ${reason} $rawValue"`
 * on a debug screen.
 */
data class FlagDiagnostic(
    val flagId: String,
    val layer: Layer,
    val reason: FlagDiagnosticReason,
    val rawValue: FlagValue,
)
