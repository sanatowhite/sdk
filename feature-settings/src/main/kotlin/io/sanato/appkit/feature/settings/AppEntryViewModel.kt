package io.sanato.appkit.feature.settings

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.appkit.core.data.UserSettingsRepository
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException
import javax.inject.Inject

private const val SPLASH_TIMEOUT_MILLIS = 1_500L

/**
 * 决定消费方的 `NavHost` 该不该先走 [ConsentRoute]。带 [SPLASH_TIMEOUT_MILLIS]
 * 超时——DataStore 读取异常/卡住不应该让启动画面永久挂住;超时时保守地要求
 * 走一遍同意页(合规优先于体验)。
 *
 * 只暴露一个布尔信号,不是具体的 `startDestination`——"未同意时该去哪个非同意
 * 页"是消费方自己的路由图决定的,消费方在自己的入口 Composable 里写:
 *
 * ```
 * val consentRequired by appEntryViewModel.consentRequired.collectAsStateWithLifecycle()
 * consentRequired?.let { needsConsent ->
 *     AppNavHost(startDestination = if (needsConsent) ConsentRoute else Home)
 * }
 * ```
 */
@HiltViewModel
class AppEntryViewModel
    @Inject
    constructor(
        userSettingsRepository: UserSettingsRepository,
    ) : ViewModel() {
        /** `null` = 还不知道(等待中);`true` = 需要走同意页;`false` = 不需要。 */
        val consentRequired: StateFlow<Boolean?> =
            flow {
                // `withTimeoutOrNull` only absorbs its own timeout. A DataStore read
                // failure (`ReadException`/`CorruptionException` are both `IOException`
                // — a corrupt `user_settings.preferences_pb` or a disk error; there is no
                // `ReplaceFileCorruptionHandler` installed) used to escape this flow
                // instead: `stateIn`'s sharing coroutine failed, `viewModelScope` has no
                // `CoroutineExceptionHandler`, so it reached `Thread.uncaughtExceptionHandler`
                // -> `CrashRecorder` -> a process crash on *every* launch, with no
                // self-healing path — the exact opposite of what the KDoc above promises.
                // A failed read is the same "we don't know the answer" case as a stuck
                // read, so it takes the same compliance-first default: show consent.
                val settings =
                    try {
                        withTimeoutOrNull(SPLASH_TIMEOUT_MILLIS) { userSettingsRepository.settings.first() }
                    } catch (e: IOException) {
                        null
                    }
                emit(settings == null || settings.consentVersion < CURRENT_CONSENT_VERSION)
            }.stateIn(viewModelScope, SharingStarted.Eagerly, null)
    }
