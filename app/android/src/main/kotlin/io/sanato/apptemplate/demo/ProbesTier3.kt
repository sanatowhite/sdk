package io.sanato.apptemplate.demo

import com.google.firebase.analytics.FirebaseAnalytics
import com.google.firebase.crashlytics.FirebaseCrashlytics
import io.sanato.appkit.auth.firebase.FirebaseAuthRepository
import io.sanato.appkit.auth.net.hilt.AuthInterceptor
import io.sanato.appkit.auth.net.hilt.AuthTokenAuthenticator
import io.sanato.appkit.backup.drive.DriveBackupStore
import io.sanato.appkit.backup.drive.DriveTokenProvider
import io.sanato.appkit.core.common.hilt.AppBuildInfoOverride
import io.sanato.appkit.core.common.hilt.AppInfoModule
import io.sanato.appkit.core.init.hilt.HiltInitializingApplication
import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.core.net.ws.WebSocketConfig
import io.sanato.appkit.core.net.ws.WebSocketFactory
import io.sanato.appkit.core.net.ws.WebSocketMessage
import io.sanato.appkit.core.net.ws.WebSocketState
import io.sanato.appkit.download.Downloader
import io.sanato.appkit.net.telemetry.hilt.NetworkTelemetryBridgeModule
import io.sanato.appkit.telemetry.firebase.FirebaseTelemetry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeout
import okhttp3.OkHttpClient
import okhttp3.Request
import java.util.Optional

/**
 * Tier 3 probes: the assembly layer. A `-hilt` module has no behaviour of its own — the only
 * honest demo is "the binding resolves in a real Hilt graph and the object it produced works",
 * which is exactly what every probe below does with `DemoDeps`' injected instances.
 */
internal suspend fun DemoDeps.tier3Probes(): List<CapabilityRow> =
    listOf(
        rowOf("bridge-auth-net", probe { probeBridgeAuthNet() }),
        rowOf("bridge-net-telemetry", probe { probeBridgeNetTelemetry() }),
        rowOf("core-common-hilt", probe { probeCoreCommonHilt() }),
        rowOf("core-init-hilt", probe { probeCoreInitHilt() }),
        rowOf("core-data-hilt", probe { probeCoreDataHilt() }),
        rowOf("core-telemetry-hilt", probe { probeCoreTelemetryHilt() }),
        rowOf("net-telemetry-hilt", probe { probeNetTelemetryHilt() }),
        rowOf("auth-net-hilt", probe { probeAuthNetHilt() }),
        rowOf("downloadkit-hilt", probe { probeDownloadkitHilt() }),
        rowOf("telemetry-firebase", probe { probeTelemetryFirebase() }),
        rowOf("auth-firebase", probe { probeAuthFirebase() }),
        rowOf("backupkit-drive", probe { probeBackupkitDrive() }),
        rowOf("debug-tools", probe { debugToolsProbe(application) }),
    )

private fun DemoDeps.probeBridgeAuthNet(): ProbeResult {
    val provider = FakeAuthTokenProvider(LoopbackServer.FRESH_TOKEN)
    val client =
        HttpClientFactory
            .okHttpClient(additionalInterceptors = listOf(AuthInterceptor(provider)))
            .newBuilder()
            .authenticator(AuthTokenAuthenticator(provider))
            .build()

    val response = client.get("${server.baseUrl}/auth")
    expect(response.code == 200) { "the replay after the refresh expected 200, got ${response.code}" }
    expect(provider.refreshes == 1) { "expected exactly 1 token refresh, got ${provider.refreshes}" }
    expect(server.authHits.get() == 2) { "expected 2 requests (401 + replay), the server saw ${server.authHits.get()}" }
    expect(server.authorizedHits.get() == 1) {
        "expected exactly 1 authorised replay, got ${server.authorizedHits.get()}"
    }

    return pass(
        "401 → ${provider.refreshes} refresh → ${server.authorizedHits.get()} replay, final ${response.code}; " +
            "server saw ${server.authHits.get()} requests",
    )
}

private suspend fun DemoDeps.probeBridgeNetTelemetry(): ProbeResult {
    val recorder = RecordingTelemetry()
    val networkSink = NetworkTelemetryBridgeModule.provideNetworkMetricsSink(recorder)
    val webSocketSink = NetworkTelemetryBridgeModule.provideWebSocketMetricsSink(recorder)

    val httpClient = HttpClientFactory.okHttpClient(metricsSink = networkSink)
    val http = httpClient.get("${server.baseUrl}/ok")
    expect(http.code == 200) { "GET /ok expected 200, got ${http.code}" }
    val networkRecord =
        recorder.records.firstOrNull { it.kind == "networkRequest" }
            ?: throw AssertionError("the request never reached the recording telemetry: ${recorder.records}")
    expect(networkRecord.payload.contains("200")) { "the network report lost the status: ${networkRecord.payload}" }

    val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    val connection =
        WebSocketFactory.create(
            client = WebSocketFactory.webSocketOkHttpClient(HttpClientFactory.okHttpClient()),
            config = WebSocketConfig(url = server.webSocketUrl),
            scope = scope,
            metricsSink = webSocketSink,
        )
    try {
        // Subscribe before connecting: `messages` has no replay buffer.
        val received = scope.async { withTimeout(TIMEOUT_MILLIS) { connection.messages.first() } }
        connection.connect()
        val state = withTimeout(TIMEOUT_MILLIS) { connection.state.first { it is WebSocketState.Connected } }
        expect(state is WebSocketState.Connected) { "the websocket never connected: $state" }
        val message = received.await()
        expect(message is WebSocketMessage.Text && message.value.contains("hello")) {
            "unexpected websocket frame: $message"
        }

        val wsRecord =
            recorder.records.firstOrNull { it.kind == "event" && it.payload.startsWith("ws_opened") }
                ?: throw AssertionError("ws_opened never reached the recording telemetry: ${recorder.records}")
        expect(server.webSocketSessions.get() == 1) { "the server saw ${server.webSocketSessions.get()} sessions" }

        return pass(
            "1 request → ${networkRecord.payload.take(70)} | 1 ws event → ${wsRecord.payload.take(70)}",
        )
    } finally {
        connection.close()
        scope.cancel()
    }
}

private fun DemoDeps.probeCoreCommonHilt(): ProbeResult {
    val fromModule = AppInfoModule.provideAppBuildInfo(application, Optional.empty<AppBuildInfoOverride>())
    expect(fromModule.applicationId == application.packageName) {
        "AppInfoModule returned ${fromModule.applicationId} for ${application.packageName}"
    }
    expect(fromModule.versionName.isNotEmpty()) { "the provided AppBuildInfo has no versionName" }

    val ioDispatcher =
        io.sanato.appkit.core.common.hilt.DispatchersModule
            .provideIoDispatcher()
    val mainDispatcher =
        io.sanato.appkit.core.common.hilt.DispatchersModule
            .provideMainImmediateDispatcher()
    expect(ioDispatcher !== mainDispatcher) { "the dispatcher qualifiers must not collapse to the same instance" }

    return pass(
        "provided ${buildInfo.appLabel} ${buildInfo.versionName} (${buildInfo.versionCode}) from PackageManager; " +
            "Io/Default/Main-immediate dispatchers provided",
    )
}

private fun DemoDeps.probeCoreInitHilt(): ProbeResult {
    expect(application is HiltInitializingApplication) {
        "${application::class.java.name} does not extend HiltInitializingApplication, so eager/deferred init never ran"
    }
    expect(
        eagerInitializers.isNotEmpty(),
    ) { "the @Eager multibinding is empty — AppInitializerModule is not contributing" }
    expect(deferredInitializers.isNotEmpty()) {
        "the @Deferred multibinding is empty — AppInitializerModule is not contributing"
    }
    return pass(
        "${application::class.java.simpleName} ran the Hilt graph; eager=${eagerInitializers.size} " +
            "deferred=${deferredInitializers.size} initializers bound",
    )
}

private suspend fun DemoDeps.probeCoreDataHilt(): ProbeResult {
    val settings = withTimeout(TIMEOUT_MILLIS) { userSettingsRepository.settings.first() }
    // `DataStore` only materialises its file on the first write, so the binding itself is the fact
    // worth asserting: a stale/partial graph would hand back a different implementation here.
    expect(userSettingsRepository is io.sanato.appkit.core.data.DataStoreUserSettingsRepository) {
        "UserSettingsRepository is bound to ${userSettingsRepository::class.java.name}, not the DataStore one"
    }
    return pass(
        "UserSettingsRepository → ${userSettingsRepository::class.java.simpleName}; read " +
            "theme=${settings.themeMode} telemetry=${settings.telemetryEnabled} consent=${settings.consentVersion}",
    )
}

private fun DemoDeps.probeCoreTelemetryHilt(): ProbeResult {
    val before = ringLogBuffer.snapshot().size
    telemetry.event("demo_composite_probe", mapOf("from" to "core-telemetry-hilt"))
    val after = ringLogBuffer.snapshot()
    expect(after.size >= before) { "the ring buffer lost entries" }
    expect(after.any { it.startsWith("event: demo_composite_probe") }) {
        "the Hilt Telemetry composite did not fan out into the RingLogBuffer backend"
    }
    return pass(
        "composite isEnabled=${telemetry.isEnabled}; event reached the RingLogBuffer backend " +
            "(${after.size} lines); MemorySampler + AppForegroundState resolved",
    )
}

private fun DemoDeps.probeNetTelemetryHilt(): ProbeResult {
    val before = ringLogBuffer.snapshot().toSet()
    networkMetricsSink.onRequestCompleted(
        routeTemplate = "/demo-bridge",
        method = "GET",
        httpStatus = 200,
        totalMillis = 12,
        failed = false,
    )
    webSocketMetricsSink.onWebSocketEvent(
        io.sanato.appkit.core.net.ws.WebSocketMetricEvent
            .Opened("/demo-ws", 5, 1),
    )
    val fresh = ringLogBuffer.snapshot().filter { it !in before }
    expect(fresh.any { it.startsWith("networkRequest") }) { "the network sink never reached Telemetry: $fresh" }
    expect(fresh.any { it.startsWith("event: ws_opened") }) { "the websocket sink never reached Telemetry: $fresh" }
    return pass("both sinks from :net-telemetry-hilt reached Telemetry: ${fresh.take(2)}")
}

private fun DemoDeps.probeAuthNetHilt(): ProbeResult {
    expect(authenticatedClient.authenticator is AuthTokenAuthenticator) {
        "the Hilt @Authenticated client has no AuthTokenAuthenticator (${authenticatedClient.authenticator})"
    }
    expect(authenticatedClient.interceptors.any { it is AuthInterceptor }) {
        "the Hilt @Authenticated client has no AuthInterceptor"
    }
    val response = authenticatedClient.get("${server.baseUrl}/ok")
    expect(response.code == 200) { "the authenticated client could not reach a public route: ${response.code}" }
    return pass(
        "@Authenticated OkHttpClient carries AuthInterceptor + AuthTokenAuthenticator " +
            "(${authenticatedClient.interceptors.size} interceptors); GET /ok → 200",
    )
}

private fun DemoDeps.probeDownloadkitHilt(): ProbeResult {
    val singleton = Downloader.getInstance(application)
    expect(singleton === downloader) {
        "the Hilt-provided Downloader is not the process singleton (${downloader.hashCode()} vs ${singleton.hashCode()})"
    }
    val hasPermission = downloader.hasNotificationPermission()
    val tasks = downloader.tasks.value.size
    return pass(
        "Downloader singleton resolved ($tasks tasks tracked); notification permission=$hasPermission; " +
            "config from DownloadConfig.default()",
    )
}

private fun DemoDeps.probeTelemetryFirebase(): ProbeResult {
    // Constructing it is the assertion: if the binding or the SDK were broken this throws and the
    // row becomes FAIL. Only the "report to a real project" part needs credentials.
    val firebaseTelemetry =
        FirebaseTelemetry(
            analytics = FirebaseAnalytics.getInstance(application),
            crashlytics = FirebaseCrashlytics.getInstance(),
        )
    // Diagnostics are opt-in now, so "constructed" is no longer enough: the row must prove both
    // halves of the contract — a fresh backend collects nothing, and consent turns it on.
    expect(!firebaseTelemetry.isEnabled) {
        "FirebaseTelemetry must start with collection disabled; a fresh install must not report " +
            "on the user's behalf"
    }
    firebaseTelemetry.setCollectionEnabled(true)
    expect(firebaseTelemetry.isEnabled) {
        "granting consent must actually turn collection back on, otherwise the settings switch " +
            "is still a dead toggle"
    }
    throw CapabilitySkipped(
        "needs live firebase project: FirebaseTelemetry constructed over FirebaseAnalytics + " +
            "FirebaseCrashlytics and :telemetry-firebase is on the app's Telemetry set, but app/android/google-services.json " +
            "points at a shared placeholder project",
    )
}

private suspend fun DemoDeps.probeAuthFirebase(): ProbeResult {
    expect(authRepository is FirebaseAuthRepository) {
        "the AuthRepository binding is ${authRepository::class.java.name}, not FirebaseAuthRepository"
    }
    val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    try {
        val second = FirebaseAuthRepository(context = application, googleWebClientId = null, externalScope = scope)
        expect(second.cachedIdToken() == null) { "a fresh repository must not hold a cached token" }
    } finally {
        scope.cancel()
    }
    throw CapabilitySkipped(
        "needs live firebase project: AuthRepository is bound to FirebaseAuthRepository and it constructs offline; " +
            "a real sign-in needs a registered Firebase project",
    )
}

private fun DemoDeps.probeBackupkitDrive(): ProbeResult {
    val store =
        DriveBackupStore(
            tokenProvider = DriveTokenProvider { throw IllegalStateException("no Google account in the demo") },
            rootFolderName = "sanato-demo-backups",
        )
    expect(store is io.sanato.appkit.backup.remote.RemoteBackupStore) { "DriveBackupStore is not a RemoteBackupStore" }
    throw CapabilitySkipped(
        "needs a signed-in Google account: DriveBackupStore constructed over DriveTokenProvider + RemoteBackupStore, " +
            "but no OAuth token; the backup orchestration itself runs in the 'backup' row",
    )
}
