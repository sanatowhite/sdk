package io.sanato.appkit.core.init

/**
 * Runs [block] for every item, isolating failures.
 *
 * Deliberately typed over `(T) -> Unit` rather than over [AppInitializer]: the rule worth
 * testing is "one failure must not skip the rest", and keeping it parameterized means that
 * rule can be pinned by a plain JVM test instead of a Robolectric one.
 *
 * Catches [Throwable], not just [Exception]. The realistic failures here are a
 * `StackOverflowError` from a runaway ANR-trace parse and an `OutOfMemoryError` from a
 * buffer sized by a header field — catching only `Exception` would leave exactly the
 * interesting cases able to abort startup.
 */
internal inline fun <T> forEachIsolated(
    items: Collection<T>,
    onError: (item: T, error: Throwable) -> Unit,
    block: (T) -> Unit,
) {
    items.forEach { item ->
        try {
            block(item)
        } catch (error: Throwable) {
            onError(item, error)
        }
    }
}
