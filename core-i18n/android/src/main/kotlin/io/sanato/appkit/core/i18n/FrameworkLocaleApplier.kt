package io.sanato.appkit.core.i18n

import android.app.LocaleManager
import android.content.Context
import android.os.Build
import android.os.LocaleList
import androidx.annotation.RequiresApi
import io.sanato.appkit.core.common.AppResult
import kotlin.coroutines.cancellation.CancellationException

/**
 * Applies a language through the API 33 framework [LocaleManager] — the non-AppCompat
 * implementation, for a host that does not ship AppCompat (this module must not depend
 * on it, see `README.md`).
 *
 * Below API 33 it reports [LanguageApplierError.UnsupportedApi] instead of pretending to
 * have worked: `LocaleManager` simply does not exist there, and the pre-33 path is
 * `AppCompatDelegate` (a host-side example, since AppCompat is not a dependency here).
 *
 * Host prerequisites for the framework call, neither of which this class can supply:
 * a `res/xml/locale_config.xml` referenced from the manifest's
 * `android:localeConfig`, listing every shipped tag, and an Activity that tolerates the
 * recreation the system performs. A locale outside that list makes the platform reject
 * the call, which surfaces here as [LanguageApplierError.PlatformRejected].
 */
class FrameworkLocaleApplier(
    context: Context,
) : LanguageApplier {
    // The application context: the service is process-wide, and holding an Activity here
    // would leak it for as long as the preference object lives.
    private val appContext: Context = context.applicationContext ?: context

    override suspend fun apply(tag: LanguageTag?): AppResult<Unit> {
        if (Build.VERSION.SDK_INT < MIN_API_LEVEL) {
            return AppResult.Failure(LanguageApplierError.UnsupportedApi(MIN_API_LEVEL))
        }
        return FrameworkLocale.apply(appContext, tag)
    }

    /**
     * The API-33 code lives in its own nested object so no verification of this class on
     * an API 24–32 device ever has to resolve [android.app.LocaleManager]: the reference
     * is only touched after the `SDK_INT` guard above.
     */
    @RequiresApi(MIN_API_LEVEL)
    private object FrameworkLocale {
        fun apply(
            context: Context,
            tag: LanguageTag?,
        ): AppResult<Unit> =
            try {
                val manager = context.getSystemService(LocaleManager::class.java)
                if (manager == null) {
                    AppResult.Failure(LanguageApplierError.UnsupportedApi(MIN_API_LEVEL))
                } else {
                    // An empty list is the framework's "follow the system", not "keep the
                    // current app locale" — that is the whole point of the null branch.
                    manager.applicationLocales =
                        if (tag == null) {
                            LocaleList.getEmptyLocaleList()
                        } else {
                            LocaleList.forLanguageTags(tag.toString())
                        }
                    AppResult.Success(Unit)
                }
            } catch (cancellation: CancellationException) {
                throw cancellation
            } catch (rejected: Exception) {
                AppResult.Failure(LanguageApplierError.PlatformRejected(rejected))
            }
    }

    companion object {
        /** `Build.VERSION_CODES.TIRAMISU`: the first release with `android.app.LocaleManager`. */
        const val MIN_API_LEVEL: Int = 33
    }
}
