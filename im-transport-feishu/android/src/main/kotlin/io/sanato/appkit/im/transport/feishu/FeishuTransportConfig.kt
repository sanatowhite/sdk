package io.sanato.appkit.im.transport.feishu

/**
 * Feishu (Lark) pipeline configuration.
 *
 * `messageChatId` and `controlChatId` are **different chats on purpose**:
 * control frames are plaintext signed JSON and are never written to `ImStore`,
 * while message envelopes are `IME1` ciphertext. Mixing them would make "did I
 * already process this" impossible to answer (docs/im-sdk-architecture.md
 * §5.3.1, §8.6 A).
 *
 * `selfDeviceId` is needed because a shared bot cannot tell "my message" from
 * "the server's message" via sender id — routing is by the envelope's `dir` and
 * `to_did` only (§7.5 共同规则, the same reason Slack never filters by `bot_id`).
 *
 * IDs are the Feishu `chat_id` values (`oc_…`), not `open_id`s: a `p2p` bot chat
 * and a group chat are both fine as long as the bot is a member and has sent at
 * least one message there.
 */
public class FeishuTransportConfig private constructor(
    public val messageChatId: String,
    public val controlChatId: String,
    public val selfDeviceId: String,
    public val pollIntervalMillis: Long,
    public val maxPollBackoffMillis: Long,
    public val historyLimit: Int,
    public val maxTextLength: Int,
    public val controlPollIntervalMillis: Long,
) {
    public class Builder(
        private val messageChatId: String,
        private val controlChatId: String,
        private val selfDeviceId: String,
    ) {
        private var pollIntervalMillis: Long = 5_000L
        private var maxPollBackoffMillis: Long = 30_000L
        private var historyLimit: Int = 50
        private var maxTextLength: Int = FeishuApi.MAX_TEXT_LENGTH
        private var controlPollIntervalMillis: Long = 2_000L

        /**
         * `GET /im/v1/messages` is capped at 1,000 requests/minute and 50/second
         * per app. The transport stays well under that, but anything below ~1 s
         * still burns the shared tenant quota for no benefit: a Feishu bot is a
         * 5–30 s pipe, not a realtime one (§7.5). Use `:im-transport-firebase`
         * when latency matters.
         */
        public fun setPollIntervalMillis(value: Long): Builder = apply { pollIntervalMillis = value }

        public fun setMaxPollBackoffMillis(value: Long): Builder = apply { maxPollBackoffMillis = value }

        /** `page_size` for one history page; Feishu accepts 1..50. */
        public fun setHistoryLimit(value: Int): Builder =
            apply {
                historyLimit =
                    value.coerceIn(1, FeishuApi.MAX_PAGE_SIZE)
            }

        /** Ceiling for one message payload (the envelope JSON), before Base64 overhead is added by the carrier. */
        public fun setMaxTextLength(value: Int): Builder = apply { maxTextLength = value }

        public fun setControlPollIntervalMillis(value: Long): Builder = apply { controlPollIntervalMillis = value }

        public fun build(): FeishuTransportConfig {
            require(messageChatId.isNotEmpty()) { "messageChatId must not be empty" }
            require(controlChatId.isNotEmpty()) { "controlChatId must not be empty" }
            require(controlChatId != messageChatId) {
                "control and message chats must differ (control frames are plaintext)"
            }
            require(selfDeviceId.isNotEmpty()) { "selfDeviceId must not be empty" }
            require(pollIntervalMillis >= 1_000L) {
                "pollIntervalMillis must be >= 1000: Feishu rate limits the tenant token's shared quota"
            }
            require(maxPollBackoffMillis >= pollIntervalMillis) {
                "maxPollBackoffMillis must be >= pollIntervalMillis"
            }
            require(maxTextLength in 1..FeishuApi.MAX_TEXT_LENGTH) {
                "maxTextLength must be in 1..${FeishuApi.MAX_TEXT_LENGTH}"
            }
            require(controlPollIntervalMillis >= 200L) { "controlPollIntervalMillis must be >= 200" }
            return FeishuTransportConfig(
                messageChatId = messageChatId,
                controlChatId = controlChatId,
                selfDeviceId = selfDeviceId,
                pollIntervalMillis = pollIntervalMillis,
                maxPollBackoffMillis = maxPollBackoffMillis,
                historyLimit = historyLimit,
                maxTextLength = maxTextLength,
                controlPollIntervalMillis = controlPollIntervalMillis,
            )
        }
    }

    override fun toString(): String =
        "FeishuTransportConfig(message=$messageChatId, control=$controlChatId, poll=${pollIntervalMillis}ms)"
}
