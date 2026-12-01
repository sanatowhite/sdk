package io.sanato.appkit.core.flags

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.delay
import java.io.IOException

/**
 * A [FlagSource] whose answer the test rewrites between calls, and which counts how
 * often it was asked. [onFetch] is `suspend` so a test can park a refresh in the
 * middle of its fetch and let a second one race it.
 */
internal class FakeFlagSource(
    var onFetch: suspend () -> AppResult<Map<String, FlagValue>> = { AppResult.Success(emptyMap()) },
) : FlagSource {
    var calls = 0
        private set

    /**
     * The highest number of fetches this source ever had in flight at once. `1` means
     * callers serialized (which is what [Flags]' mutex promises); a higher number
     * means two refreshes raced past it.
     */
    var maxConcurrentFetches = 0
        private set

    private var inFlight = 0

    /** Makes the source return [values] on every call. */
    fun alwaysReturn(values: Map<String, FlagValue>) {
        onFetch = { AppResult.Success(values) }
    }

    /** Makes the source fail with [error] on every call. */
    fun alwaysFail(error: Throwable = IOException("offline")) {
        onFetch = { AppResult.Failure(error) }
    }

    override suspend fun fetch(): AppResult<Map<String, FlagValue>> {
        calls++
        inFlight++
        maxConcurrentFetches = maxOf(maxConcurrentFetches, inFlight)
        try {
            return onFetch()
        } finally {
            inFlight--
        }
    }
}

/**
 * A [FlagCache] that records every write.
 *
 * [persistWrites] `false` models a store that keeps serving its original snapshot
 * (so a test can set up "remote and cache disagree" without the refresh
 * overwriting the cached copy); `true` is a normal store.
 */
internal class RecordingFlagCache(
    initial: Map<String, FlagValue> = emptyMap(),
    var persistWrites: Boolean = true,
) : FlagCache {
    val writes = mutableListOf<Map<String, FlagValue>>()

    /** What [read] currently returns; mutable so a test can change the store mid-flight. */
    var stored: Map<String, FlagValue> = initial

    var readFailure: Throwable? = null
    var writeFailure: Throwable? = null

    override suspend fun read(): Map<String, FlagValue> {
        readFailure?.let { throw it }
        return stored
    }

    override suspend fun write(values: Map<String, FlagValue>) {
        writeFailure?.let { throw it }
        delay(1) // a real store suspends; keep that so concurrent refreshes can interleave
        writes += values
        if (persistWrites) stored = values
    }
}

/** A clock a test moves by hand; [Flags] takes it as `clock::now`. */
internal class FakeClock(
    var now: Long = 0L,
) {
    fun advanceBy(millis: Long) {
        now += millis
    }
}

/** Unwraps a success, failing the test with the underlying error instead of a cast exception. */
internal fun <T> AppResult<T>.requireSuccess(): T =
    when (this) {
        is AppResult.Success -> data
        is AppResult.Failure -> throw AssertionError("expected AppResult.Success but got Failure($error)", error)
    }

/** Unwraps the error of a failure, failing the test if the call unexpectedly succeeded. */
internal fun AppResult<*>.requireFailure(): Throwable =
    when (this) {
        is AppResult.Failure -> error
        is AppResult.Success -> throw AssertionError("expected AppResult.Failure but got Success($data)")
    }
