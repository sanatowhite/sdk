package io.sanato.appkit.im.transport.slack

/**
 * Slack pipeline configuration.
 *
 * `messageChannelId` and `controlChannelId` are **different channels on purpose**:
 * control frames are plaintext signed JSON and are never written to `ImStore`,
 * while message envelopes are `IME1` ciphertext. Mixing them would make "did I
 * already process this" impossible to answer (docs/im-sdk-architecture.md §5.3.1, §8.6 A).
 *
 * `selfDeviceId` is needed because a shared bot cannot tell "my message" from
 * "the server's message" via `bot_id` — routing is by the envelope's `dir` and
 * `to_did` only (§7.3.3 共同规则).
 */
public class SlackTransportConfig private constructor(
    public val messageChannelId: String,
    public val controlChannelId: String,
    public val selfDeviceId: String,
    public val pollIntervalMillis: Long,
    public val maxPollBackoffMillis: Long,
    public val historyLimit: Int,
    public val maxTextLength: Int,
    public val controlPollIntervalMillis: Long,
) {
    public class Builder(
        private val messageChannelId: String,
        private val controlChannelId: String,
        private val selfDeviceId: String,
    ) {
        private var pollIntervalMillis: Long = 5_000L
        private var maxPollBackoffMillis: Long = 30_000L
        private var historyLimit: Int = 100
        private var maxTextLength: Int = SlackApi.MAX_TEXT_LENGTH
        private var controlPollIntervalMillis: Long = 2_000L

        /**
         * Slack tightened `conversations.history` for non-Marketplace apps to as
         * low as 1 request/minute; anything below ~5 s will get the whole workspace
         * rate limited. Do not lower this "to make it feel snappier" — use the
         * Firebase transport when realtime matters (§7.3.1).
         */
        public fun setPollIntervalMillis(value: Long): Builder = apply { pollIntervalMillis = value }

        public fun setMaxPollBackoffMillis(value: Long): Builder = apply { maxPollBackoffMillis = value }

        public fun setHistoryLimit(value: Int): Builder = apply { historyLimit = value.coerceIn(1, 200) }

        /** Ceiling for one Slack `chat.postMessage` payload; the envelope JSON must fit under it. */
        public fun setMaxTextLength(value: Int): Builder = apply { maxTextLength = value }

        public fun setControlPollIntervalMillis(value: Long): Builder = apply { controlPollIntervalMillis = value }

        public fun build(): SlackTransportConfig {
            require(messageChannelId.isNotEmpty()) { "messageChannelId must not be empty" }
            require(controlChannelId.isNotEmpty()) { "controlChannelId must not be empty" }
            require(controlChannelId != messageChannelId) {
                "control and message channels must differ (control frames are plaintext)"
            }
            require(selfDeviceId.isNotEmpty()) { "selfDeviceId must not be empty" }
            require(pollIntervalMillis >= 1_000L) {
                "pollIntervalMillis must be >= 1000: Slack rate limits history aggressively"
            }
            require(maxPollBackoffMillis >= pollIntervalMillis) {
                "maxPollBackoffMillis must be >= pollIntervalMillis"
            }
            require(maxTextLength in 1..SlackApi.MAX_TEXT_LENGTH) {
                "maxTextLength must be in 1..${SlackApi.MAX_TEXT_LENGTH}"
            }
            require(controlPollIntervalMillis >= 200L) { "controlPollIntervalMillis must be >= 200" }
            return SlackTransportConfig(
                messageChannelId = messageChannelId,
                controlChannelId = controlChannelId,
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
        "SlackTransportConfig(message=$messageChannelId, control=$controlChannelId, poll=${pollIntervalMillis}ms)"
}
