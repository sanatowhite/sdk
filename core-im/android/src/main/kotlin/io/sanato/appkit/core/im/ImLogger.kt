package io.sanato.appkit.core.im

/**
 * Diagnostic sink. Defaults to [ImLogger.None]; a host that already ships
 * `:logkit` adapts it in a few lines.
 *
 * **Contract** (docs/im-sdk-architecture.md §10.2): never pass message bodies,
 * titles, user input, tokens or key material — only ids, lengths, error codes
 * and algorithm ids. The `Map` shape is deliberate: it keeps structured fields
 * from tempting a caller into concatenating a payload into an event name.
 */
public interface ImLogger {
    public fun info(
        event: String,
        fields: Map<String, String> = emptyMap(),
    )

    public fun warn(
        event: String,
        fields: Map<String, String> = emptyMap(),
    )

    public fun error(
        event: String,
        fields: Map<String, String> = emptyMap(),
    )

    public data object None : ImLogger {
        override fun info(
            event: String,
            fields: Map<String, String>,
        ) = Unit

        override fun warn(
            event: String,
            fields: Map<String, String>,
        ) = Unit

        override fun error(
            event: String,
            fields: Map<String, String>,
        ) = Unit
    }
}
