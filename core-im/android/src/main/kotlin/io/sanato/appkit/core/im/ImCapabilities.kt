package io.sanato.appkit.core.im

/**
 * What a transport/channel can actually do. The **client never hardcodes a
 * vendor**, it renders from this matrix (docs/im-sdk-architecture.md §4.3).
 *
 * Numbers and booleans here drift with vendor API changes, so the production
 * source of truth is `GET /v1/config` / the control channel. [slackTransport] is
 * only the bootstrap default for the personal Slack-pipeline mode — it is a
 * local value, not a vendor capability claim from the server.
 */
public class ImCapabilities private constructor(
    public val supportsEdit: Boolean,
    public val supportsDeleteForEveryone: Boolean,
    public val supportsThreads: Boolean,
    public val supportsReactions: Boolean,
    public val supportsReadReceipts: Boolean,
    public val supportsTypingIndicator: Boolean,
    public val supportsAttachments: Boolean,
    public val supportsMarkdown: Boolean,
    public val supportsMentions: Boolean,
    public val supportsQuotedReply: Boolean,
    public val requiresTemplateOutsideWindow: Boolean,
    public val maxTextLength: Int,
    public val maxAttachmentBytes: Long,
    public val allowedMimeTypes: Set<String>,
) {
    public class Builder {
        private var supportsEdit: Boolean = false
        private var supportsDeleteForEveryone: Boolean = false
        private var supportsThreads: Boolean = false
        private var supportsReactions: Boolean = false
        private var supportsReadReceipts: Boolean = false
        private var supportsTypingIndicator: Boolean = false
        private var supportsAttachments: Boolean = false
        private var supportsMarkdown: Boolean = false
        private var supportsMentions: Boolean = false
        private var supportsQuotedReply: Boolean = false
        private var requiresTemplateOutsideWindow: Boolean = false
        private var maxTextLength: Int = 3500
        private var maxAttachmentBytes: Long = 0L
        private var allowedMimeTypes: Set<String> = emptySet()

        public fun setSupportsEdit(value: Boolean): Builder = apply { supportsEdit = value }

        public fun setSupportsDeleteForEveryone(value: Boolean): Builder = apply { supportsDeleteForEveryone = value }

        public fun setSupportsThreads(value: Boolean): Builder = apply { supportsThreads = value }

        public fun setSupportsReactions(value: Boolean): Builder = apply { supportsReactions = value }

        public fun setSupportsReadReceipts(value: Boolean): Builder = apply { supportsReadReceipts = value }

        public fun setSupportsTypingIndicator(value: Boolean): Builder = apply { supportsTypingIndicator = value }

        public fun setSupportsAttachments(value: Boolean): Builder = apply { supportsAttachments = value }

        public fun setSupportsMarkdown(value: Boolean): Builder = apply { supportsMarkdown = value }

        public fun setSupportsMentions(value: Boolean): Builder = apply { supportsMentions = value }

        public fun setSupportsQuotedReply(value: Boolean): Builder = apply { supportsQuotedReply = value }

        public fun setRequiresTemplateOutsideWindow(value: Boolean): Builder =
            apply { requiresTemplateOutsideWindow = value }

        public fun setMaxTextLength(value: Int): Builder = apply { maxTextLength = value }

        public fun setMaxAttachmentBytes(value: Long): Builder = apply { maxAttachmentBytes = value }

        public fun setAllowedMimeTypes(value: Set<String>): Builder = apply { allowedMimeTypes = value }

        public fun build(): ImCapabilities =
            ImCapabilities(
                supportsEdit = supportsEdit,
                supportsDeleteForEveryone = supportsDeleteForEveryone,
                supportsThreads = supportsThreads,
                supportsReactions = supportsReactions,
                supportsReadReceipts = supportsReadReceipts,
                supportsTypingIndicator = supportsTypingIndicator,
                supportsAttachments = supportsAttachments,
                supportsMarkdown = supportsMarkdown,
                supportsMentions = supportsMentions,
                supportsQuotedReply = supportsQuotedReply,
                requiresTemplateOutsideWindow = requiresTemplateOutsideWindow,
                maxTextLength = maxTextLength,
                maxAttachmentBytes = maxAttachmentBytes,
                allowedMimeTypes = allowedMimeTypes,
            )
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ImCapabilities) return false
        return supportsEdit == other.supportsEdit &&
            supportsDeleteForEveryone == other.supportsDeleteForEveryone &&
            supportsThreads == other.supportsThreads &&
            supportsReactions == other.supportsReactions &&
            supportsReadReceipts == other.supportsReadReceipts &&
            supportsTypingIndicator == other.supportsTypingIndicator &&
            supportsAttachments == other.supportsAttachments &&
            supportsMarkdown == other.supportsMarkdown &&
            supportsMentions == other.supportsMentions &&
            supportsQuotedReply == other.supportsQuotedReply &&
            requiresTemplateOutsideWindow == other.requiresTemplateOutsideWindow &&
            maxTextLength == other.maxTextLength &&
            maxAttachmentBytes == other.maxAttachmentBytes &&
            allowedMimeTypes == other.allowedMimeTypes
    }

    override fun hashCode(): Int {
        var result = supportsEdit.hashCode()
        result = 31 * result + supportsDeleteForEveryone.hashCode()
        result = 31 * result + supportsThreads.hashCode()
        result = 31 * result + supportsReactions.hashCode()
        result = 31 * result + supportsReadReceipts.hashCode()
        result = 31 * result + supportsTypingIndicator.hashCode()
        result = 31 * result + supportsAttachments.hashCode()
        result = 31 * result + supportsMarkdown.hashCode()
        result = 31 * result + maxTextLength
        return result
    }

    override fun toString(): String =
        "ImCapabilities(edit=$supportsEdit, delete=$supportsDeleteForEveryone, threads=$supportsThreads, " +
            "reactions=$supportsReactions, read=$supportsReadReceipts, attachments=$supportsAttachments, " +
            "markdown=$supportsMarkdown, maxText=$maxTextLength)"

    public companion object {
        /**
         * Bootstrap default for the **personal Slack pipeline** mode
         * (docs/im-sdk-architecture.md §8.6 E): editing/deleting own bot
         * messages works, threads/reactions exist on Slack but are Phase 3,
         * there is no bot read receipt, and 2,200 UTF-8 bytes of plaintext
         * keeps the outer envelope JSON + Base64(`IME1`) safely under Slack's
         * 3,500-char ceiling (Slack truncates/splits above ~4,000).
         */
        public fun slackTransport(): ImCapabilities =
            Builder()
                .setSupportsEdit(true)
                .setSupportsDeleteForEveryone(true)
                .setSupportsThreads(false)
                .setSupportsReactions(false)
                .setSupportsReadReceipts(false)
                .setSupportsTypingIndicator(false)
                .setSupportsAttachments(false)
                .setSupportsMarkdown(false)
                .setSupportsMentions(false)
                .setSupportsQuotedReply(false)
                .setRequiresTemplateOutsideWindow(false)
                .setMaxTextLength(2200)
                .setMaxAttachmentBytes(0L)
                .build()

        /**
         * Bootstrap default for the **personal Feishu (Lark) bot pipeline** mode
         * (docs/im-sdk-architecture.md §7.5): a self-built app bot can edit and
         * recall its own messages, but v1 only polls *new* messages, so edit
         * detection / read receipts / reactions stay off. 20,000 UTF-8 plaintext
         * bytes keeps the outer envelope JSON + Base64(`IME1`) safely under the
         * transport's 30,000-char content band.
         */
        public fun feishuBot(): ImCapabilities =
            Builder()
                .setSupportsEdit(true)
                .setSupportsDeleteForEveryone(true)
                .setSupportsThreads(false)
                .setSupportsReactions(false)
                .setSupportsReadReceipts(false)
                .setSupportsTypingIndicator(false)
                .setSupportsAttachments(false)
                .setSupportsMarkdown(false)
                .setSupportsMentions(false)
                .setSupportsQuotedReply(false)
                .setRequiresTemplateOutsideWindow(false)
                .setMaxTextLength(20_000)
                .setMaxAttachmentBytes(0L)
                .build()

        /**
         * Bootstrap default for the Firebase RTDB transport (millisecond
         * realtime; 45,000 UTF-8 plaintext bytes keeps Base64(`IME1`) under
         * the 65,536-char Security Rules cap).
         */
        public fun firebaseRtdb(): ImCapabilities =
            Builder()
                .setSupportsEdit(true)
                .setSupportsDeleteForEveryone(true)
                .setSupportsThreads(false)
                .setSupportsReactions(true)
                .setSupportsReadReceipts(true)
                .setSupportsTypingIndicator(true)
                .setSupportsAttachments(false)
                .setSupportsMarkdown(true)
                .setSupportsMentions(false)
                .setSupportsQuotedReply(true)
                .setRequiresTemplateOutsideWindow(false)
                .setMaxTextLength(45_000)
                .setMaxAttachmentBytes(0L)
                .build()
    }
}
