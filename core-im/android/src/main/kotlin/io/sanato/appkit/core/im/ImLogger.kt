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
    /**
     * Verbose diagnostics. Has a default body so adding it did not break existing hosts: the events
     * that use it (an envelope skipped because its session was retired) are expected noise on every
     * cold start and must not be logged at a level anyone reads.
     */
    public fun debug(
        event: String,
        fields: Map<String, String> = emptyMap(),
    ) {
    }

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
