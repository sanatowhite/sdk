package io.sanato.appkit.core.flags

/**
 * One flag, declared by the host as a `val` in an object of its own.
 *
 * A flag is a *declaration*, not a lookup key: id and value type live together on
 * one object the host owns, and that object is passed to [Flags.get] explicitly.
 * There is no central registry and no enum of ids, because flags carry different
 * value types and a registry would have to erase them all to `Any`. The payoff is
 * that a mistyped id is a compile error at the declaration site instead of a
 * silent fall-through to the default at runtime.
 *
 * [defaultValue] is the floor of the stack: it is what a fresh install with no
 * network and an empty cache reads, so it must be a value the app is correct with,
 * never a placeholder meaning "unknown".
 */
sealed class Flag<T>(
    val id: String,
    val defaultValue: T,
    val description: String,
) {
    /**
     * Maps a raw layer value onto this flag's type without ever throwing.
     *
     * Returning [Decoded.WrongType] or [Decoded.UnknownEnumValue] rather than
     * `null` is what lets [Flags.get] report *why* a layer was skipped, keeping
     * "the console sent a string for a boolean" distinguishable from "the console
     * sent a name no enum constant has".
     */
    internal abstract fun decode(value: FlagValue): Decoded<T>
}

/**
 * Outcome of [Flag.decode]: either a usable value, or the reason the raw value had
 * to be discarded.
 */
internal sealed interface Decoded<out T> {
    class Value<T>(
        val value: T,
    ) : Decoded<T>

    data object WrongType : Decoded<Nothing>

    data object UnknownEnumValue : Decoded<Nothing>
}

/** A flag whose value is a [Boolean]. */
class BoolFlag(
    id: String,
    defaultValue: Boolean,
    description: String = "",
) : Flag<Boolean>(id, defaultValue, description) {
    internal override fun decode(value: FlagValue): Decoded<Boolean> =
        when (value) {
            is FlagValue.Bool -> Decoded.Value(value.value)
            else -> Decoded.WrongType
        }
}

/** A flag whose value is an [Int]. */
class IntFlag(
    id: String,
    defaultValue: Int,
    description: String = "",
) : Flag<Int>(id, defaultValue, description) {
    internal override fun decode(value: FlagValue): Decoded<Int> =
        when (value) {
            is FlagValue.Int -> Decoded.Value(value.value)
            else -> Decoded.WrongType
        }
}

/** A flag whose value is a [String]. */
class StringFlag(
    id: String,
    defaultValue: String,
    description: String = "",
) : Flag<String>(id, defaultValue, description) {
    internal override fun decode(value: FlagValue): Decoded<String> =
        when (value) {
            is FlagValue.String -> Decoded.Value(value.value)
            else -> Decoded.WrongType
        }
}

/**
 * A flag whose value is one constant of [E], encoded on the wire as its [Enum.name].
 *
 * An unknown name (the console still knows a constant this app build has since
 * renamed or dropped) resolves to [defaultValue] instead of throwing: a flag is a
 * remote knob, and a remote knob must never be able to crash a launch. The skip is
 * reported through [Flags.diagnostics] so it is visible rather than silent.
 */
class EnumFlag<E : Enum<E>>(
    id: String,
    defaultValue: E,
    description: String = "",
) : Flag<E>(id, defaultValue, description) {
    private val constants: List<E> =
        defaultValue.declaringJavaClass.enumConstants
            ?.toList()
            .orEmpty()

    internal override fun decode(value: FlagValue): Decoded<E> {
        val raw = value as? FlagValue.String ?: return Decoded.WrongType
        val match = constants.firstOrNull { it.name == raw.value } ?: return Decoded.UnknownEnumValue
        return Decoded.Value(match)
    }
}
