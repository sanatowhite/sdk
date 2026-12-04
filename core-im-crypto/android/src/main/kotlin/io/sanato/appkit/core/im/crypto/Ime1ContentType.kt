package io.sanato.appkit.core.im.crypto

/**
 * Wire ids for `IME1.header.contentType` (byte 10 of the sealed container).
 *
 * New content types are added by registering a new id — that does **not** bump
 * `formatVersion` (see docs/im-sdk-architecture.md §5.4). Anything this build
 * does not know is rejected with [ImCryptoError.UnsupportedAlgorithm]; the
 * `:core-im` layer is the one that maps an *unknown but decryptable* payload to
 * `ImContent.Unsupported` (the id itself must still be understood here,
 * otherwise the AAD cannot be rebuilt).
 */
public enum class Ime1ContentType(
    public val wireValue: Int,
) {
    TEXT(1),
    MARKDOWN(2),
    MEDIA_MANIFEST(3),
    FILE_MANIFEST(4),
    CARD_JSON(5),
    RECEIPT(6),
    SYSTEM(7),
    ;

    /** The `kind` string used in the outer wire JSON (docs/im-server-interaction.md §3.1). */
    public val wireName: String
        get() =
            when (this) {
                TEXT -> "text"
                MARKDOWN -> "markdown"
                MEDIA_MANIFEST -> "media-manifest"
                FILE_MANIFEST -> "file-manifest"
                CARD_JSON -> "card-json"
                RECEIPT -> "receipt"
                SYSTEM -> "system"
            }

    public companion object {
        /** @return `null` for an unknown id — callers must fail closed, never guess. */
        public fun fromWire(value: Int): Ime1ContentType? = entries.firstOrNull { it.wireValue == value }

        /** Outer-JSON `kind` -> enum. Unknown kinds are rejected by the gateway (§6.3). */
        public fun fromWireName(value: String?): Ime1ContentType? = entries.firstOrNull { it.wireName == value }
    }
}
