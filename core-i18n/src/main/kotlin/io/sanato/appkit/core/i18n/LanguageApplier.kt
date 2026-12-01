package io.sanato.appkit.core.i18n

import io.sanato.appkit.core.common.AppResult

/**
 * The one place this module admits it cannot finish the job alone: making the platform
 * (resources, layouts, the launcher label — everything `Context` owns) switch language.
 *
 * `:core-i18n` resolves *which* tag should be active; the host decides *how* it becomes
 * active, because the how differs per app:
 *
 * - Activity-based app with AppCompat → `AppCompatDelegate.setApplicationLocales`;
 * - Activity-based app on API 33+ without AppCompat → [FrameworkLocaleApplier];
 * - Compose/anything where the host already re-reads configuration itself, or a unit
 *   test → [NoOpLanguageApplier].
 *
 * All three are in `README.md` as copy-pasteable host code. This interface exists so the
 * rest of the module stays a pure function of its inputs.
 *
 * `null` means "follow the system" — i.e. clear any app-level override the platform is
 * holding. It is not "do nothing".
 */
interface LanguageApplier {
    /**
     * Makes [tag] the platform's app locale, or clears it when `null`.
     *
     * Implementations must not throw; they report via [AppResult.Failure] so the caller
     * can decide between "show an error" and "the preference is stored, it will apply
     * next launch anyway".
     */
    suspend fun apply(tag: LanguageTag?): AppResult<Unit>
}

/**
 * An applier that does nothing and always succeeds — the default, and the honest choice
 * for a host that has not wired platform locale switching yet.
 *
 * Succeeding rather than failing is deliberate: the override is still persisted and
 * still reported by [LanguagePreference.current], so a host that resolves locales itself
 * (Compose reading `LocalConfiguration`, a server-side renderer, an instrumentation
 * harness) gets the resolution half with no platform half and no spurious error.
 */
class NoOpLanguageApplier : LanguageApplier {
    override suspend fun apply(tag: LanguageTag?): AppResult<Unit> = AppResult.Success(Unit)
}

/**
 * Why an applier could not apply a tag. Split from [LanguageError] because these are
 * *platform* answers, not input validation: the tag was fine, the device could not obey.
 */
sealed class LanguageApplierError(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    /**
     * The platform API this applier needs does not exist on this device — e.g.
     * `android.app.LocaleManager` below API 33. Reported instead of quietly doing
     * nothing, so a debug screen can show "the picker is inert on this device".
     */
    class UnsupportedApi(
        val requiredApiLevel: Int,
    ) : LanguageApplierError("Locale switching needs API $requiredApiLevel or newer")

    /** The platform rejected the call (a background activity, a locale missing from `localeConfig`, …). */
    class PlatformRejected(
        cause: Throwable,
    ) : LanguageApplierError("The platform rejected the locale change", cause)
}
