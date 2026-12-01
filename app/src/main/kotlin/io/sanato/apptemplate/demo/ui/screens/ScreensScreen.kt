package io.sanato.apptemplate.demo.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.sanato.appkit.core.auth.AuthProvider
import io.sanato.appkit.core.data.ThemeMode
import io.sanato.appkit.feature.auth.SignInScreen
import io.sanato.appkit.feature.feedback.FeedbackScreen
import io.sanato.appkit.feature.licenses.LicensesScreen
import io.sanato.appkit.feature.settings.SettingsPageConfig
import io.sanato.appkit.feature.settings.SettingsScreen
import io.sanato.appkit.feature.settings.StandardPagesContent
import io.sanato.appkit.feature.update.UpdateDialog
import io.sanato.apptemplate.R
import io.sanato.apptemplate.demo.DemoEnvironment
import io.sanato.apptemplate.demo.ui.Mono
import java.io.File

/** Every callback the five `Feature*` screens can fire, wired to the demo's recorder. */
class ScreensActions(
    val onThemeModeChange: (ThemeMode) -> Unit = {},
    val onDynamicColorChange: (Boolean) -> Unit = {},
    val onTelemetryChange: (Boolean) -> Unit = {},
    val onNotificationsChange: (Boolean) -> Unit = {},
    val onNavigate: (String) -> Unit = {},
    val onCheckForUpdates: () -> Unit = {},
    val onFeedbackTextChange: (String) -> Unit = {},
    val onIncludeScreenshotChange: (Boolean) -> Unit = {},
    val onIncludeLogsChange: (Boolean) -> Unit = {},
    val onSendFeedback: () -> Unit = {},
    val onEmailChange: (String) -> Unit = {},
    val onPasswordChange: (String) -> Unit = {},
    val onTogglePasswordVisible: () -> Unit = {},
    val onSubmitEmailPassword: () -> Unit = {},
    val onProviderClick: (AuthProvider) -> Unit = {},
    val onSignInLink: (String) -> Unit = {},
    val onUpdateDownload: () -> Unit = {},
    val onUpdateInstall: (File) -> Unit = {},
    val onUpdateDismiss: () -> Unit = {},
    val onUpdateSkip: () -> Unit = {},
)

/**
 * The five real `Feature*` pages, rendered with demo data. Each one is the module's actual
 * stateless screen (no copies, no look-alikes), and the callback log at the top is the proof that
 * a tap reached the host — which is exactly what the `feature-*` rows assert.
 */
@Composable
fun ScreensScreen(
    state: ScreensUiState,
    actions: ScreensActions,
    padding: PaddingValues,
    modifier: Modifier = Modifier,
) {
    LaunchedEffect(Unit) {
        SCREEN_IDS.forEach(DemoEnvironment::markRendered)
    }
    LazyColumn(
        modifier = modifier.fillMaxWidth().padding(padding),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item {
            Text("Callback log", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
            if (state.callbacks.isEmpty()) {
                Mono("no callback fired yet — tap inside any screen below")
            } else {
                state.callbacks.forEach { Mono("• $it", maxLines = 2) }
            }
        }

        item {
            ScreenCard("SettingsScreen (:feature-settings)") {
                SettingsScreen(
                    themeMode = state.themeMode,
                    dynamicColorEnabled = state.dynamicColorEnabled,
                    telemetryEnabled = state.telemetryEnabled,
                    notificationsEnabled = state.notificationsEnabled,
                    config = SettingsPageConfig(),
                    content =
                        StandardPagesContent(
                            privacyPolicyRawRes = R.raw.privacy_policy,
                            termsOfServiceRawRes = R.raw.terms_of_service,
                            changelogRawRes = R.raw.changelog,
                        ),
                    onNavigateBack = { actions.onNavigate("Settings back") },
                    onThemeModeChange = actions.onThemeModeChange,
                    onDynamicColorChange = actions.onDynamicColorChange,
                    onTelemetryChange = actions.onTelemetryChange,
                    onNotificationsChange = actions.onNotificationsChange,
                    onNavigateToAbout = { actions.onNavigate("About") },
                    onNavigateToPrivacyPolicy = { actions.onNavigate("Privacy policy") },
                    onNavigateToTermsOfService = { actions.onNavigate("Terms of service") },
                    onNavigateToFeedback = { actions.onNavigate("Feedback") },
                    onCheckForUpdates = actions.onCheckForUpdates,
                    onNavigateToAccount = { actions.onNavigate("Account") },
                    accountSubtitle = "demo@example.com",
                )
            }
        }

        item {
            ScreenCard("SignInScreen (:feature-auth)") {
                SignInScreen(
                    email = state.email,
                    password = state.password,
                    passwordVisible = state.passwordVisible,
                    providers = listOf(AuthProvider.Password, AuthProvider.Google, AuthProvider.Phone),
                    submitEnabled = state.email.isNotBlank() && state.password.isNotBlank(),
                    inProgress = state.inProgress,
                    errorMessage = state.authError,
                    onEmailChange = actions.onEmailChange,
                    onPasswordChange = actions.onPasswordChange,
                    onTogglePasswordVisible = actions.onTogglePasswordVisible,
                    onSubmitEmailPassword = actions.onSubmitEmailPassword,
                    onProviderClick = actions.onProviderClick,
                    onNavigateToSignUp = { actions.onSignInLink("onNavigateToSignUp") },
                    onNavigateToForgotPassword = { actions.onSignInLink("onNavigateToForgotPassword") },
                    onNavigateToPhone = { actions.onSignInLink("onNavigateToPhone") },
                )
            }
        }

        item {
            ScreenCard("UpdateDialog (:feature-update)") {
                Box(modifier = Modifier.height(360.dp)) {
                    UpdateDialog(
                        state = state.updateState,
                        onDownload = { actions.onUpdateDownload() },
                        onInstall = actions.onUpdateInstall,
                        onDismiss = actions.onUpdateDismiss,
                        onSkip = { actions.onUpdateSkip() },
                    )
                }
            }
        }

        item {
            ScreenCard("FeedbackScreen (:feature-feedback)") {
                FeedbackScreen(
                    description = state.feedbackText,
                    includeScreenshot = state.includeScreenshot,
                    includeLogs = state.includeLogs,
                    onDescriptionChange = actions.onFeedbackTextChange,
                    onIncludeScreenshotChange = actions.onIncludeScreenshotChange,
                    onIncludeLogsChange = actions.onIncludeLogsChange,
                    onSend = actions.onSendFeedback,
                    onNavigateBack = { actions.onNavigate("Feedback back") },
                )
            }
        }

        item {
            ScreenCard("LicensesScreen (:feature-licenses)") {
                LicensesScreen(
                    librariesRawRes = R.raw.aboutlibraries,
                    onNavigateBack = { actions.onNavigate("Licenses back") },
                )
            }
        }
    }
}

@Composable
private fun ScreenCard(
    title: String,
    content: @Composable () -> Unit,
) {
    Column {
        Text(
            text = title,
            style = MaterialTheme.typography.labelLarge,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.padding(bottom = 4.dp),
        )
        Card(modifier = Modifier.fillMaxWidth()) {
            Box(modifier = Modifier.fillMaxWidth().height(SCREEN_HEIGHT)) { content() }
        }
    }
}

private val SCREEN_HEIGHT = 460.dp

/** The rendered-flag ids the `feature-*` rows report. */
internal val SCREEN_IDS: List<String> =
    listOf("feature-settings", "feature-auth", "feature-update", "feature-feedback", "feature-licenses")
