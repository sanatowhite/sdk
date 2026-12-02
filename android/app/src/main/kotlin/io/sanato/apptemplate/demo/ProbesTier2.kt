package io.sanato.apptemplate.demo

import androidx.core.content.FileProvider
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import io.sanato.appkit.core.auth.AuthError
import io.sanato.appkit.core.data.DataStoreUserSettingsRepository
import io.sanato.appkit.core.data.ThemeMode
import io.sanato.appkit.feature.auth.SignInViewModel
import io.sanato.appkit.feature.feedback.DeviceInfoProvider
import io.sanato.appkit.feature.settings.SettingsViewModel
import io.sanato.appkit.feature.update.UpdateConfig
import io.sanato.appkit.feature.update.UpdateUiState
import io.sanato.appkit.feature.update.UpdateViewModel
import io.sanato.apptemplate.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import java.io.File

/**
 * Tier 2 probes: the five `Feature*` page modules. Each one drives the page's real ViewModel /
 * real callbacks (the screens themselves are stateless, so the *screen* is proven by the
 * `Screens` tab and reported here as `rendered=`), and asserts on the state the module produced.
 */
internal suspend fun DemoDeps.tier2Probes(): List<CapabilityRow> =
    listOf(
        rowOf("feature-settings", probe { probeFeatureSettings() }),
        rowOf("feature-feedback", probe { probeFeatureFeedback() }),
        rowOf("feature-licenses", probe { probeFeatureLicenses() }),
        rowOf("feature-update", probe { probeFeatureUpdate() }),
        rowOf("feature-auth", probe { probeFeatureAuth() }),
    )

private suspend fun DemoDeps.probeFeatureSettings(): ProbeResult {
    val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    try {
        val file = File(dir("feature-settings"), "user_settings.preferences_pb")
        val repository =
            DataStoreUserSettingsRepository(
                PreferenceDataStoreFactory.create(scope = scope, produceFile = { file }),
            )
        val viewModel = SettingsViewModel(repository)

        // These are exactly the callbacks SettingsScreen hands to its rows.
        viewModel.setThemeMode(ThemeMode.DARK)
        val dark = withTimeout(TIMEOUT_MILLIS) { viewModel.uiState.first { it.themeMode == ThemeMode.DARK } }
        viewModel.setTelemetryEnabled(false)
        val optedOut = withTimeout(TIMEOUT_MILLIS) { viewModel.uiState.first { !it.telemetryEnabled } }

        expect(dark.themeMode == ThemeMode.DARK) { "theme callback did not land: ${dark.themeMode}" }
        expect(!optedOut.telemetryEnabled) { "telemetry switch did not land: ${optedOut.telemetryEnabled}" }

        return pass(
            "callbacks setThemeMode(DARK) → ${dark.themeMode}, setTelemetryEnabled(false) → " +
                "${optedOut.telemetryEnabled}; rendered in Screens=${DemoEnvironment.wasRendered("feature-settings")}",
        )
    } finally {
        scope.cancel()
    }
}

private suspend fun DemoDeps.probeFeatureFeedback(): ProbeResult {
    val snapshot = DeviceInfoProvider.snapshot(buildInfo)
    expect(snapshot.isNotBlank()) { "DeviceInfoProvider.snapshot produced nothing" }
    expect(snapshot.contains(buildInfo.versionName)) {
        "the device snapshot must carry the app version '${buildInfo.versionName}'"
    }

    // The FileProvider the feedback module contributes through manifest merge: resolving a URI
    // proves the provider is declared with the authority the module expects **and** that its
    // granted path is the module's own subdirectory. A file outside `cacheDir/feedback/` must be
    // refused — that is the whole point of narrowing the grant from `cache-path path="."`.
    // `feature-feedback` 的 `FeedbackAttachments.DIRECTORY_NAME` 是 internal；两者不一致时这条
    // 断言会直接失败，所以这里写字面量是安全的，而且失败信息指向的是真正的问题。
    val feedbackDir = File(application.cacheDir, "feedback").apply { mkdirs() }
    val attachment = File(feedbackDir, "feedback-demo.txt").apply { writeText("demo attachment") }
    val outside =
        runCatching {
            FileProvider.getUriForFile(
                application,
                "${application.packageName}.feedback.fileprovider",
                File(application.cacheDir, "not-ours.txt").apply { writeText("x") },
            )
        }
    expect(outside.isFailure) {
        "the feedback provider must not hand out URIs for files outside cacheDir/feedback/"
    }
    val uri =
        runCatching {
            FileProvider.getUriForFile(application, "${application.packageName}.feedback.fileprovider", attachment)
        }.getOrElse { throw AssertionError("the feedback FileProvider is not usable: ${it.message}") }
    expect(uri.toString().startsWith("content://")) { "FileProvider returned $uri" }

    val lines = snapshot.lines().size
    return pass(
        "device snapshot ${snapshot.length} chars/$lines lines (version ${buildInfo.versionName}); " +
            "FileProvider OK; rendered in Screens=${DemoEnvironment.wasRendered("feature-feedback")}",
    )
}

private fun DemoDeps.probeFeatureLicenses(): ProbeResult {
    val text =
        context.resources
            .openRawResource(R.raw.aboutlibraries)
            .bufferedReader()
            .use { it.readText() }
    expect(text.isNotBlank()) { "R.raw.aboutlibraries is empty — the aboutlibraries plugin did not run" }
    val root = Json.parseToJsonElement(text).jsonObject
    val libraries = root["libraries"]?.jsonArray?.size ?: root.size
    expect(libraries > 0) { "the generated license list has no libraries" }
    return pass(
        "$libraries libraries in R.raw.aboutlibraries (${text.length} chars, offlineMode); " +
            "rendered in Screens=${DemoEnvironment.wasRendered("feature-licenses")}",
    )
}

private suspend fun DemoDeps.probeFeatureUpdate(): ProbeResult {
    server.updateVersionCode = buildInfo.versionCode + 3
    server.updateVersionName = "99.1.0"
    val viewModel = UpdateViewModel(application, UpdateConfig(configUrl = "${server.baseUrl}/update.json"))
    viewModel.checkForUpdate()
    val state =
        withTimeout(TIMEOUT_MILLIS) {
            viewModel.uiState.first { it !is UpdateUiState.Idle && it !is UpdateUiState.Checking }
        }
    val available =
        when (state) {
            is UpdateUiState.Available -> state.info
            else -> throw AssertionError("expected Available, got $state")
        }
    expect(available.versionName == "99.1.0") { "expected 99.1.0, got ${available.versionName}" }

    viewModel.skipVersion(available)
    expect(viewModel.uiState.value is UpdateUiState.Idle) {
        "skipVersion must dismiss the dialog, state was ${viewModel.uiState.value}"
    }
    return pass(
        "UpdateViewModel → Available ${available.versionName} (code ${available.versionCode}); " +
            "skip → ${viewModel.uiState.value}; rendered in Screens=${DemoEnvironment.wasRendered("feature-update")}",
    )
}

private suspend fun DemoDeps.probeFeatureAuth(): ProbeResult {
    val fake = FakeAuthRepository()
    fake.settleSignedOut()
    val viewModel = SignInViewModel(fake)
    viewModel.onEmailChange("demo@example.com")
    viewModel.onPasswordChange("p@ssw0rd")
    expect(viewModel.uiState.value.submitEnabled) { "the form must be submittable once both fields are filled" }

    var signedInEvents = 0
    val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    val collector = scope.launch { viewModel.events.collect { signedInEvents++ } }
    try {
        viewModel.signInWithEmailPassword()
        withTimeout(TIMEOUT_MILLIS) {
            while (signedInEvents == 0) delay(POLL_MILLIS)
        }
        expect(signedInEvents == 1) { "expected exactly one SignedIn event, got $signedInEvents" }
        expect(viewModel.uiState.value.inProgress == null) { "inProgress must clear after a sign in" }

        fake.failNextSignInWith = AuthError.InvalidCredentials()
        viewModel.signInWithEmailPassword()
        val withError = withTimeout(TIMEOUT_MILLIS) { viewModel.uiState.first { it.error != null } }
        expect(
            withError.error is AuthError.InvalidCredentials,
        ) { "expected InvalidCredentials, got ${withError.error}" }
    } finally {
        collector.cancel()
        scope.cancel()
    }
    return pass(
        "SignInViewModel: submit enabled → SignedIn event; bad password → " +
            "${(viewModel.uiState.value.error as? AuthError)?.message}; " +
            "rendered in Screens=${DemoEnvironment.wasRendered("feature-auth")}",
    )
}

private const val POLL_MILLIS = 25L
