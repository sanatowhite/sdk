package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult
import java.io.IOException

/** Unwraps a success or fails the test with the real error instead of a cast exception. */
fun <T> AppResult<T>.requireSuccess(): T =
    when (this) {
        is AppResult.Success -> data
        is AppResult.Failure -> throw AssertionError("expected Success, got Failure: ${error.message}", error)
    }

/** Unwraps the failure, failing the test when the call unexpectedly succeeded. */
fun AppResult<*>.requireFailure(): Throwable =
    when (this) {
        is AppResult.Success -> throw AssertionError("expected Failure, got Success: $data")
        is AppResult.Failure -> error
    }

/**
 * Store double: records every write, and can be told to throw on write (a full disk) or
 * to throw on read (a corrupt preference file) — the two failure shapes the facade has
 * to distinguish.
 */
class RecordingLanguageStore(
    var stored: String? = null,
    var failOnWrite: Boolean = false,
    var failOnRead: Boolean = false,
) : LanguageStore {
    val writes: MutableList<String?> = mutableListOf()

    override suspend fun readOverride(): String? {
        if (failOnRead) throw IOException("corrupt preference file")
        return stored
    }

    override suspend fun writeOverride(tag: String?) {
        if (failOnWrite) throw IOException("disk full")
        writes += tag
        stored = tag
    }
}

/** Applier double: records every applied tag (including `null`) and returns a settable result. */
class RecordingLanguageApplier(
    var result: AppResult<Unit> = AppResult.Success(Unit),
) : LanguageApplier {
    val applied: MutableList<LanguageTag?> = mutableListOf()

    override suspend fun apply(tag: LanguageTag?): AppResult<Unit> {
        applied += tag
        return result
    }
}

fun tag(raw: String): LanguageTag = LanguageTag.parse(raw).requireSuccess()
