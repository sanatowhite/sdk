package io.sanato.apptemplate.demo.ui.screens

import androidx.lifecycle.ViewModel
import dagger.hilt.android.lifecycle.HiltViewModel
import io.sanato.appkit.core.auth.AuthProvider
import io.sanato.appkit.core.data.ThemeMode
import io.sanato.appkit.feature.update.UpdateUiState
import io.sanato.updatechecker.UpdateInfo
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import javax.inject.Inject

/** Demo values for the five real `Feature*` pages, plus the callback log the spec asks for. */
data class ScreensUiState(
    val callbacks: List<String> = emptyList(),
    val themeMode: ThemeMode = ThemeMode.SYSTEM,
    val dynamicColorEnabled: Boolean = true,
    val telemetryEnabled: Boolean = true,
    val notificationsEnabled: Boolean = true,
    val feedbackText: String = "",
    val includeScreenshot: Boolean = false,
    val includeLogs: Boolean = false,
    val email: String = "demo@example.com",
    val password: String = "",
    val passwordVisible: Boolean = false,
    val inProgress: AuthProvider? = null,
    val authError: String? = null,
    val updateState: UpdateUiState = UpdateUiState.Available(DEMO_UPDATE_INFO),
)

internal val DEMO_UPDATE_INFO: UpdateInfo =
    UpdateInfo(
        versionCode = 100,
        versionName = "9.9.9",
        apkUrl = "http://127.0.0.1/download/app.apk",
        sha256 = "0".repeat(64),
        releaseNotes = "Demo release notes rendered by the real UpdateDialog.",
        force = false,
    )

/**
 * The `Screens` tab is a host: it holds demo values for the five stateless `Feature*` screens and
 * records every callback they fire, so "the screen rendered and its callback was called" is
 * visible on screen and not only asserted in a capability row.
 */
@HiltViewModel
class ScreensViewModel
    @Inject
    constructor() : ViewModel() {
        private val mutableState = MutableStateFlow(ScreensUiState())
        val state: StateFlow<ScreensUiState> = mutableState.asStateFlow()

        private fun record(call: String) {
            mutableState.update { current ->
                current.copy(callbacks = (current.callbacks + call).takeLast(CALLBACK_LOG_SIZE))
            }
        }

        fun onThemeModeChange(mode: ThemeMode) {
            record("SettingsScreen.onThemeModeChange($mode)")
            mutableState.update { it.copy(themeMode = mode) }
        }

        fun onDynamicColorChange(enabled: Boolean) {
            record("SettingsScreen.onDynamicColorChange($enabled)")
            mutableState.update { it.copy(dynamicColorEnabled = enabled) }
        }

        fun onTelemetryChange(enabled: Boolean) {
            record("SettingsScreen.onTelemetryChange($enabled)")
            mutableState.update { it.copy(telemetryEnabled = enabled) }
        }

        fun onNotificationsChange(enabled: Boolean) {
            record("SettingsScreen.onNotificationsChange($enabled)")
            mutableState.update { it.copy(notificationsEnabled = enabled) }
        }

        fun onNavigate(name: String) {
            record("navigate → $name")
        }

        fun onCheckForUpdates() {
            record("onCheckForUpdates()")
        }

        fun onFeedbackTextChange(text: String) {
            mutableState.update { it.copy(feedbackText = text) }
        }

        fun onIncludeScreenshotChange(include: Boolean) {
            record("FeedbackScreen.onIncludeScreenshotChange($include)")
            mutableState.update { it.copy(includeScreenshot = include) }
        }

        fun onIncludeLogsChange(include: Boolean) {
            record("FeedbackScreen.onIncludeLogsChange($include)")
            mutableState.update { it.copy(includeLogs = include) }
        }

        fun onSendFeedback() {
            record(
                "FeedbackScreen.onSend(description=${state.value.feedbackText.length} chars, " +
                    "screenshot=${state.value.includeScreenshot}, logs=${state.value.includeLogs})",
            )
        }

        fun onEmailChange(email: String) {
            mutableState.update { it.copy(email = email) }
        }

        fun onPasswordChange(password: String) {
            mutableState.update { it.copy(password = password) }
        }

        fun onTogglePasswordVisible() {
            record("SignInScreen.onTogglePasswordVisible()")
            mutableState.update { it.copy(passwordVisible = !it.passwordVisible) }
        }

        fun onSubmitEmailPassword() {
            record("SignInScreen.onSubmitEmailPassword(${state.value.email})")
            mutableState.update { it.copy(inProgress = AuthProvider.Password, authError = null) }
        }

        fun onProviderClick(provider: AuthProvider) {
            record("SignInScreen.onProviderClick($provider)")
        }

        fun onSignInLink(name: String) {
            record("SignInScreen.$name")
        }

        fun onUpdateDownload() {
            record("UpdateDialog.onDownload(${DEMO_UPDATE_INFO.versionName})")
        }

        fun onUpdateSkip() {
            record("UpdateDialog.onSkip(${DEMO_UPDATE_INFO.versionName})")
        }

        fun onUpdateDismiss() {
            record("UpdateDialog.onDismiss()")
        }

        private companion object {
            const val CALLBACK_LOG_SIZE = 8
        }
    }
