package io.sanato.appkit.core.im

/** Which way a message travels relative to the local user. */
public enum class ImDirection {
    Incoming,
    Outgoing,
}

/** Outbox/inbox delivery state. Strictly monotonic — see `DefaultImClient`. */
public enum class ImDeliveryStatus {
    Draft,
    Sending,
    Sent,
    Delivered,
    Read,
    Failed,
}

/** Conversation shape. v1 only ever produces [Direct]. */
public enum class ImConversationKind {
    Direct,
    Group,
    Thread,
}

/**
 * Which side produced a sealed payload — mirrors `IME1.flags` bit3.
 *
 * `origin = true` means "server / external channel produced this", and the AAD
 * then binds an empty `senderDeviceId` on purpose (docs/im-server-interaction.md §3.1).
 */
public enum class ImOrigin {
    Client,
    Server,
}
