package io.sanato.appkit.core.files

import io.sanato.appkit.core.common.AppResult
import java.io.File

/**
 * Test-only assertions that turn an `AppResult` into a value or into the typed error, so a broken invariant
 * reports *which* [FileStoreError] surfaced instead of a bare ClassCastException.
 */
internal fun <T> AppResult<T>.valueOrFail(): T =
    when (this) {
        is AppResult.Success -> data
        is AppResult.Failure -> throw AssertionError("expected Success but was Failure($error)", error)
    }

internal fun <T> AppResult<T>.errorOrFail(): FileStoreError =
    when (this) {
        is AppResult.Success -> {
            throw AssertionError("expected Failure but was Success($data)")
        }

        is AppResult.Failure -> {
            error as? FileStoreError
                ?: throw AssertionError("expected a FileStoreError but was $error", error)
        }
    }

/** Every file under [root], as `/`-separated relative paths, sorted — used to assert "nothing was created". */
internal fun filesUnder(root: File): List<String> {
    val base = root.takeIf { it.exists() } ?: return emptyList()
    return base
        .walkTopDown()
        .filter { it.isFile }
        .map { it.relativeTo(base).invariantSeparatorsPath }
        .sorted()
        .toList()
}
