package io.sanato.appkit.core.flags

/**
 * A raw flag value as it arrived from a config console or off the disk.
 *
 * Deliberately only three scalars: booleans, numbers and strings are the whole
 * vocabulary a remote-config console can express. Anything richer is the host's
 * problem to encode — an enum travels as a `FlagValue.String` holding its
 * constant name (see [EnumFlag]) — and nothing in this module parses a rule
 * expression, because that is the vendor's job.
 *
 * Instances are inert data: a value that does not decode to the type of the flag
 * reading it is discarded by [Flags.get], never coerced.
 *
 * The variant names shadow `kotlin.Int`/`kotlin.String` inside this file, which is
 * why nested declarations qualify them; consumers write `FlagValue.String("x")`
 * and never notice.
 */
sealed interface FlagValue {
    data class Bool(
        val value: Boolean,
    ) : FlagValue {
        override fun toString(): kotlin.String = "Bool($value)"
    }

    data class Int(
        val value: kotlin.Int,
    ) : FlagValue {
        override fun toString(): kotlin.String = "Int($value)"
    }

    data class String(
        val value: kotlin.String,
    ) : FlagValue {
        override fun toString(): kotlin.String = "String($value)"
    }
}
