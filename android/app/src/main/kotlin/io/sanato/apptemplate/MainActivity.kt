package io.sanato.apptemplate

import android.content.Intent
import android.os.Bundle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.appcompat.app.AppCompatActivity
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import dagger.hilt.android.AndroidEntryPoint
import io.sanato.appkit.core.telemetry.RingLogBuffer
import io.sanato.appkit.core.telemetry.Telemetry
import io.sanato.appkit.core.telemetry.jank.ScreenJankReporter
import io.sanato.appkit.core.telemetry.memory.MemorySampler
import io.sanato.appkit.core.ui.theme.AppTemplateTheme
import io.sanato.appkit.feature.feedback.FeedbackScreenshotHost
import io.sanato.apptemplate.debug.DebugOverlay
import io.sanato.apptemplate.demo.DemoEnvironment
import io.sanato.apptemplate.demo.ui.DemoIntentExtras
import io.sanato.apptemplate.demo.ui.DemoShell
import io.sanato.apptemplate.demo.ui.DemoTab
import io.sanato.apptemplate.demo.ui.capabilities.CapabilitiesScreen
import io.sanato.apptemplate.demo.ui.capabilities.CapabilitiesViewModel
import io.sanato.apptemplate.demo.ui.components.ComponentsScreen
import io.sanato.apptemplate.demo.ui.components.ComponentsViewModel
import io.sanato.apptemplate.demo.ui.diagnostics.DiagnosticsActions
import io.sanato.apptemplate.demo.ui.diagnostics.DiagnosticsScreen
import io.sanato.apptemplate.demo.ui.diagnostics.DiagnosticsViewModel
import io.sanato.apptemplate.demo.ui.screens.ScreensActions
import io.sanato.apptemplate.demo.ui.screens.ScreensScreen
import io.sanato.apptemplate.demo.ui.screens.ScreensViewModel
import io.sanato.logkit.LogKit
import javax.inject.Inject

/**
 * The demo host.
 *
 * This activity owns exactly three things: which tab is showing, the theme value (so the whole
 * app follows one switch), and the intent handling `run-android-demo.sh` drives. Everything else
 * lives in a ViewModel, and every screen is a pure function of the state it is handed — the SDK's
 * own views stay stateless, and so do the demo's.
 *
 * Intent extras (the Android equivalent of the iOS `-demoTab` / `-demoMatrix` arguments):
 * - `demoTab=capabilities|components|screens|diagnostics`
 * - `demoRunAll=true` — run every capability probe and write `capability-matrix.json`.
 *
 * `launchMode="singleTop"` plus [onNewIntent] is what lets the script switch tabs without
 * restarting the process, so "rendered" flags recorded on one tab are still visible on another.
 */
@AndroidEntryPoint
class MainActivity : AppCompatActivity() {
    @Inject
    lateinit var telemetry: Telemetry

    @Inject
    lateinit var memorySampler: MemorySampler

    @Inject
    lateinit var ringLogBuffer: RingLogBuffer

    private val capabilitiesViewModel: CapabilitiesViewModel by viewModels()
    private val componentsViewModel: ComponentsViewModel by viewModels()
    private val screensViewModel: ScreensViewModel by viewModels()
    private val diagnosticsViewModel: DiagnosticsViewModel by viewModels()

    private lateinit var jankReporter: ScreenJankReporter
    private val currentTab = mutableStateOf(DemoTab.CAPABILITIES)

    override fun onCreate(savedInstanceState: Bundle?) {
        // Must run before super.onCreate() so core-splashscreen can swap the starting theme.
        installSplashScreen()
        super.onCreate(savedInstanceState)

        // targetSdk 36+ cannot leave edge-to-edge; calling it unconditionally also covers 24-35.
        enableEdgeToEdge()

        jankReporter = ScreenJankReporter(window, telemetry)
        DemoEnvironment.jankReporter = jankReporter
        applyIntent(intent)

        setContent {
            val tab by currentTab
            val capabilities by capabilitiesViewModel.state.collectAsStateWithLifecycle()
            val components by componentsViewModel.state.collectAsStateWithLifecycle()
            val screens by screensViewModel.state.collectAsStateWithLifecycle()
            val diagnostics by diagnosticsViewModel.state.collectAsStateWithLifecycle()

            val systemDark = isSystemInDarkTheme()
            LaunchedEffect(Unit) { componentsViewModel.adoptSystemTheme(systemDark) }
            LaunchedEffect(tab) {
                telemetry.screenView(tab.key)
                jankReporter.onScreenChanged(tab.label)
            }

            SideEffect {
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !components.darkTheme
                    isAppearanceLightNavigationBars = !components.darkTheme
                }
            }

            AppTemplateTheme(darkTheme = components.darkTheme) {
                // Gives :feature-feedback's "attach a screenshot" its capture point.
                FeedbackScreenshotHost {
                    DemoShell(
                        tab = tab,
                        onTabSelected = { currentTab.value = it },
                        actions = {
                            if (tab == DemoTab.CAPABILITIES) {
                                TextButton(
                                    onClick = capabilitiesViewModel::runAll,
                                    enabled = !capabilities.running,
                                ) {
                                    Text(if (capabilities.running) "Running…" else "Run all")
                                }
                            }
                        },
                    ) { padding ->
                        when (tab) {
                            DemoTab.CAPABILITIES -> {
                                CapabilitiesScreen(
                                    state = capabilities,
                                    onRunAll = capabilitiesViewModel::runAll,
                                    onToggleRow = capabilitiesViewModel::toggleRow,
                                    padding = padding,
                                )
                            }

                            DemoTab.COMPONENTS -> {
                                ComponentsScreen(
                                    state = components,
                                    onToggleTheme = componentsViewModel::toggleTheme,
                                    padding = padding,
                                )
                            }

                            DemoTab.SCREENS -> {
                                ScreensScreen(
                                    state = screens,
                                    actions = screensActions(),
                                    padding = padding,
                                )
                            }

                            // The debug drawer is mounted on this tab on purpose: its floating handle
                            // is drawn on top of whatever is underneath, and the matrix table is the
                            // evidence the spec reads — a handle over it is only noise. Diagnostics is
                            // also where the log buffer the drawer inspects actually gets written.
                            DemoTab.DIAGNOSTICS -> {
                                DebugOverlay(ringLogBuffer = ringLogBuffer) {
                                    DiagnosticsScreen(
                                        state = diagnostics,
                                        viewModel = diagnosticsActions(),
                                        padding = padding,
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // The skeleton pages have no real async load, so the first frame is also "fully drawn".
            LaunchedEffect(Unit) {
                reportFullyDrawn()
                memorySampler.sampleOnColdStartComplete()
                LogKit.i("App", "TTFD reported")
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        applyIntent(intent)
    }

    override fun onPause() {
        super.onPause()
        jankReporter.flush()
    }

    private fun applyIntent(intent: Intent?) {
        if (intent == null) return
        // `MainActivity` is the LAUNCHER entry point, so it is exported by necessity and any
        // app on the device can start it with extras of its choosing. `demoRunAll` is not a
        // harmless hint: it starts a loopback HTTP server, writes into filesDir /
        // externalFilesDir, kicks off a 1 MiB download, raises a foreground-service
        // notification and rewrites safe-mode preferences. Gate it on the build type — the
        // driver script only ever runs debug builds, so nothing is lost.
        if (!BuildConfig.DEBUG) return
        currentTab.value = DemoTab.fromKey(intent.getStringExtra(DemoIntentExtras.TAB))
        if (intent.getBooleanExtra(DemoIntentExtras.RUN_ALL, false)) {
            capabilitiesViewModel.runAll()
        }
    }

    private fun screensActions(): ScreensActions =
        ScreensActions(
            onThemeModeChange = screensViewModel::onThemeModeChange,
            onDynamicColorChange = screensViewModel::onDynamicColorChange,
            onTelemetryChange = screensViewModel::onTelemetryChange,
            onNotificationsChange = screensViewModel::onNotificationsChange,
            onNavigate = screensViewModel::onNavigate,
            onCheckForUpdates = screensViewModel::onCheckForUpdates,
            onFeedbackTextChange = screensViewModel::onFeedbackTextChange,
            onIncludeScreenshotChange = screensViewModel::onIncludeScreenshotChange,
            onIncludeLogsChange = screensViewModel::onIncludeLogsChange,
            onSendFeedback = screensViewModel::onSendFeedback,
            onEmailChange = screensViewModel::onEmailChange,
            onPasswordChange = screensViewModel::onPasswordChange,
            onTogglePasswordVisible = screensViewModel::onTogglePasswordVisible,
            onSubmitEmailPassword = screensViewModel::onSubmitEmailPassword,
            onProviderClick = screensViewModel::onProviderClick,
            onSignInLink = screensViewModel::onSignInLink,
            onUpdateDownload = screensViewModel::onUpdateDownload,
            onUpdateInstall = { screensViewModel.onUpdateDismiss() },
            onUpdateDismiss = screensViewModel::onUpdateDismiss,
            onUpdateSkip = screensViewModel::onUpdateSkip,
        )

    private fun diagnosticsActions(): DiagnosticsActions =
        DiagnosticsActions(
            writeLogRecords = diagnosticsViewModel::writeLogRecords,
            scanLogStats = diagnosticsViewModel::scanLogStats,
            exportLogs = diagnosticsViewModel::exportLogs,
            emitTelemetry = diagnosticsViewModel::emitTelemetry,
            toggleJank = diagnosticsViewModel::toggleJank,
            probeNetwork = diagnosticsViewModel::probeNetwork,
            startDownload = diagnosticsViewModel::startDownload,
            pauseDownload = diagnosticsViewModel::pauseDownload,
            resumeDownload = diagnosticsViewModel::resumeDownload,
            backupNow = diagnosticsViewModel::backupNow,
            enableGracePeriod = diagnosticsViewModel::enableGracePeriod,
            refreshPermissions = diagnosticsViewModel::refreshPermissions,
        )
}
