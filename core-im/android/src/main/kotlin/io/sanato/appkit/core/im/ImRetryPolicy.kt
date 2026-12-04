package io.sanato.appkit.core.im

/**
 * Outbox retry policy. Mirrors `docs/im-sdk-architecture.md` §6.7:
 * exponential backoff with jitter, capped, and only for retryable errors.
 *
 * `4xx` non-retryable failures never reach the backoff loop (the engine calls
 * [ImStore.markFailed] immediately), so a bad payload cannot spin forever.
 */
public class ImRetryPolicy private constructor(
    public val maxAttempts: Int,
    public val initialDelayMillis: Long,
    public val maxDelayMillis: Long,
    public val jitterRatio: Double,
    public val idlePollMillis: Long,
) {
    public class Builder {
        private var maxAttempts: Int = 5
        private var initialDelayMillis: Long = 1_000L
        private var maxDelayMillis: Long = 60_000L
        private var jitterRatio: Double = 0.2
        private var idlePollMillis: Long = 2_000L

        public fun setMaxAttempts(value: Int): Builder = apply { maxAttempts = value }

        public fun setInitialDelayMillis(value: Long): Builder = apply { initialDelayMillis = value }

        public fun setMaxDelayMillis(value: Long): Builder = apply { maxDelayMillis = value }

        public fun setJitterRatio(value: Double): Builder = apply { jitterRatio = value }

        public fun setIdlePollMillis(value: Long): Builder = apply { idlePollMillis = value }

        public fun build(): ImRetryPolicy {
            require(maxAttempts >= 1) { "maxAttempts must be >= 1" }
            require(initialDelayMillis >= 0) { "initialDelayMillis must not be negative" }
            require(maxDelayMillis >= initialDelayMillis) { "maxDelayMillis must be >= initialDelayMillis" }
            require(jitterRatio in 0.0..1.0) { "jitterRatio must be in [0,1]" }
            require(idlePollMillis >= 0) { "idlePollMillis must not be negative" }
            return ImRetryPolicy(maxAttempts, initialDelayMillis, maxDelayMillis, jitterRatio, idlePollMillis)
        }
    }

    /** Delay before attempt number [attempt] (1-based). Jitter is deterministic per attempt so tests can assert it. */
    public fun delayFor(attempt: Int): Long {
        require(attempt >= 1) { "attempt must be >= 1" }
        var delay = initialDelayMillis
        repeat(attempt - 1) {
            delay = (delay * 2).coerceAtMost(maxDelayMillis)
        }
        val jitter = (delay * jitterRatio * ((attempt * 37) % 10) / 10.0).toLong()
        return (delay + jitter).coerceAtMost(maxDelayMillis)
    }

    public companion object {
        public fun default(): ImRetryPolicy = Builder().build()
    }
}
