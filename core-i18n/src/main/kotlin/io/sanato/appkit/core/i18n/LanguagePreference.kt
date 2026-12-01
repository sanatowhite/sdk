package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.cancellation.CancellationException

/**
 * The facade a screen talks to: the active [ResolvedLanguage], the write path, and the
 * two host-injected seams ([LanguageStore], [LanguageApplier]).
 *
 * It owns no coroutine scope and starts no work — nothing is read until [load] or
 * [setOverride] is called, which keeps the cold-start path (and the question "did we
 * read the OS before the first frame?") under the host's control.
 *
 * **The store is the truth.** After a successful [setOverride], the persisted override is
 * what [load] will return next launch, so [current] reflects the *stored* preference even
 * when [LanguageApplier] then fails: rolling `current` back to the old tag would make it
 * disagree with what is on disk, and the failure is still reported to the caller to
 * surface (the usual outcome is "applies on next launch" instead of "applies now").
 */
class LanguagePreference(
    private val resolver: LanguageResolver,
    private val store: LanguageStore = NoLanguageStore(),
    private val applier: LanguageApplier = NoOpLanguageApplier(),
    /**
     * How the host reports the OS's ordered language preferences — e.g.
     * `LocaleList.getDefault().toLanguageTags().split(',')`, or `LocaleManager` on API 33.
     *
     * Injected rather than read here for the same reason [LanguageStore] is: this module
     * is pure logic, so a test (and a preview/screenshot harness) must never read the real
     * device. Defaults to "the OS has no opinion", which resolves to the app default.
     */
    private val observeSystemPreferences: () -> List<String> = { emptyList() },
) {
    /** Serializes [load]/[setOverride] so an override cannot be half-applied or interleaved. */
    private val mutex = Mutex()

    /**
     * Starts at [LanguageResolver]'s `AppDefault` — the only value derivable before any
     * suspend call — and is corrected by the first [load]. A UI can therefore collect it
     * from the first frame without a loading branch.
     */
    private val state = MutableStateFlow(resolver.resolve(emptyList(), null))

    /** The active language and why it won. Always an exact member of [LanguageResolver.supportedTags]. */
    val current: StateFlow<ResolvedLanguage> get() = state

    /**
     * Reads the stored override, resolves it against the OS preferences, publishes the
     * result and returns it.
     *
     * A store that *throws* is treated as "no override" rather than as a failure: a
     * corrupt or absent preference must leave the app in the system language, not fail
     * the caller. A store that returns a tag this build no longer supports hits the same
     * path — the resolver ignores it.
     */
    suspend fun load(): ResolvedLanguage =
        mutex.withLock {
            val resolved = resolve(readStoredOverride())
            state.value = resolved
            resolved
        }

    /**
     * Sets ([tag]) or clears (`null` = follow the system) the user's language.
     *
     * Order, and what each step guarantees:
     *
     * 1. **Validate.** [tag] must parse and be one of [LanguageResolver.supportedTags]
     *    exactly — otherwise [LanguageError.InvalidTag] / [LanguageError.UnsupportedLanguage]
     *    and *nothing changes* (no write, no apply, no emission).
     * 2. **Persist.** A [LanguageStore] that throws yields [LanguageError.StoreWriteFailed]
     *    and again nothing changes.
     * 3. **Publish.** [current] becomes the newly resolved language (see the class KDoc
     *    on why this is not rolled back if step 4 fails).
     * 4. **Apply.** [LanguageApplier] is handed the override as chosen (`null` for
     *    "follow the system"), and its result is returned as-is.
     */
    suspend fun setOverride(tag: String?): AppResult<Unit> =
        mutex.withLock {
            val normalized =
                if (tag == null) {
                    null
                } else {
                    when (val parsed = LanguageTag.parse(tag)) {
                        is AppResult.Failure -> {
                            return@withLock parsed
                        }

                        is AppResult.Success -> {
                            if (!resolver.isSupported(parsed.data)) {
                                return@withLock AppResult.Failure(LanguageError.UnsupportedLanguage(tag))
                            } else {
                                parsed.data
                            }
                        }
                    }
                }

            try {
                store.writeOverride(normalized?.toString())
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (thrown: Throwable) {
                return@withLock AppResult.Failure(LanguageError.StoreWriteFailed(tag, thrown))
            }

            state.value = resolve(normalized)
            applier.apply(normalized)
        }

    /** [LanguageResolver.resolve] over the live OS preferences; a throwing host callback reads as "no preferences". */
    private fun resolve(override: LanguageTag?): ResolvedLanguage =
        resolver.resolve(LanguageCandidate(systemPreferences = systemPreferences(), override = override?.toString()))

    private fun systemPreferences(): List<String> =
        try {
            observeSystemPreferences()
        } catch (_: Throwable) {
            // A host callback that throws is a host bug, but the app must still render in
            // *some* language: fall through to the app default instead of crashing a frame.
            emptyList()
        }

    private suspend fun readStoredOverride(): LanguageTag? {
        val raw =
            try {
                store.readOverride()
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (_: Throwable) {
                return null
            }
        return when (val parsed = LanguageTag.parse(raw ?: return null)) {
            is AppResult.Success -> parsed.data
            is AppResult.Failure -> null
        }
    }
}
