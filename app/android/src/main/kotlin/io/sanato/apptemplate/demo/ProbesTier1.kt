package io.sanato.apptemplate.demo

import io.sanato.appkit.core.auth.AuthError
import io.sanato.appkit.core.auth.AuthState
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.common.UiState
import io.sanato.appkit.core.common.map
import io.sanato.appkit.core.common.onFailure
import io.sanato.appkit.core.data.DataStoreUserSettingsRepository
import io.sanato.appkit.core.data.ThemeMode
import io.sanato.appkit.core.files.DirectoryMigrator
import io.sanato.appkit.core.files.FileStore
import io.sanato.appkit.core.files.FileStoreConfig
import io.sanato.appkit.core.files.FileStoreError
import io.sanato.appkit.core.files.Migration
import io.sanato.appkit.core.files.ObjectStore
import io.sanato.appkit.core.flags.BoolFlag
import io.sanato.appkit.core.flags.FlagSource
import io.sanato.appkit.core.flags.FlagValue
import io.sanato.appkit.core.flags.Flags
import io.sanato.appkit.core.flags.FlagsConfig
import io.sanato.appkit.core.flags.InMemoryFlagCache
import io.sanato.appkit.core.flags.IntFlag
import io.sanato.appkit.core.flags.StringFlag
import io.sanato.appkit.core.i18n.DatePattern
import io.sanato.appkit.core.i18n.LanguageResolver
import io.sanato.appkit.core.i18n.LanguageTag
import io.sanato.appkit.core.i18n.LocaleFormatter
import io.sanato.appkit.core.i18n.ResolvedLanguage
import io.sanato.appkit.core.i18n.RightToLeft
import io.sanato.appkit.core.init.AppInitializer
import io.sanato.appkit.core.init.AppInitializers
import io.sanato.appkit.core.net.HttpClientFactory
import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.AnrSource
import io.sanato.appkit.core.telemetry.CompositeTelemetry
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.core.telemetry.LaunchType
import io.sanato.appkit.core.telemetry.NetworkRequestReport
import io.sanato.appkit.core.telemetry.StartupReport
import io.sanato.appkit.core.ui.theme.AppTypography
import io.sanato.appkit.core.ui.theme.DarkColorScheme
import io.sanato.appkit.core.ui.theme.LightColorScheme
import io.sanato.appkit.core.ui.theme.Spacing
import io.sanato.appkit.feature.auth.AuthSessionViewModel
import io.sanato.apptemplate.BuildConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File

/**
 * Tier 1 probes: the ten capability modules. Each one is a round trip through the module's real
 * public API and asserts on a value the module produced — never on "it did not throw".
 */
internal suspend fun DemoDeps.tier1Probes(): List<CapabilityRow> =
    listOf(
        rowOf("common", probe { probeCommon() }),
        rowOf("init", probe { probeInit() }),
        rowOf("ui", probe { probeUi() }),
        rowOf("net", probe { probeNet() }),
        rowOf("data", probe { probeData() }),
        rowOf("telemetry", probe { probeTelemetry() }),
        rowOf("auth", probe { probeAuth() }),
        rowOf("files", probe { probeFiles() }),
        rowOf("flags", probe { probeFlags() }),
        rowOf("i18n", probe { probeI18n() }),
    )

private fun probeCommon(): ProbeResult {
    val failure: AppResult<Int> = AppResult.Failure(IllegalStateException("demo failure"))
    val stale = UiState(data = "cached", error = IllegalArgumentException("boom"))
    expect(!stale.isEmpty) { "a UiState holding stale data plus an error must not report isEmpty" }
    expect(stale.data == "cached") { "stale data must survive the error, got ${stale.data}" }
    expect(stale.error != null) { "the error must be kept alongside the stale data" }

    val loading = UiState.loading(previous = "cached")
    expect(loading.isLoading && loading.data == "cached") { "loading(previous) must keep previous data" }

    val empty = UiState<Int>()
    expect(empty.isEmpty) { "UiState() with no data, no loading and no error must be isEmpty" }

    val doubled = AppResult.Success(2).map { it * 2 }
    expect(doubled is AppResult.Success && doubled.data == 4) { "map over Success must transform" }
    val stillFailing = failure.map { it * 2 }
    expect(stillFailing is AppResult.Failure) { "map over Failure must stay a Failure" }
    var seen = 0
    failure.onFailure { seen++ }
    expect(seen == 1) { "onFailure must run exactly once for a Failure" }

    return pass("failure survives map(); stale UiState keeps data+error (isEmpty=false); loading() kept previous")
}

private fun DemoDeps.probeInit(): ProbeResult {
    val order = mutableListOf<String>()
    val runner =
        AppInitializers(
            eagerInitializers =
                setOf(
                    AppInitializer { order += "eager:startup-tracker" },
                    AppInitializer { order += "eager:anr-check" },
                ),
            deferredInitializers =
                setOf(
                    AppInitializer { order += "deferred:crash-reporting" },
                    AppInitializer { order += "deferred:memory-sampler" },
                ),
        )
    runner.runEager(application)
    runner.runDeferred(application)

    expect(order.size == 4) { "expected all 4 initializers to run, got ${order.size}: $order" }
    expect(order.take(2).all { it.startsWith("eager:") }) { "eager group must run first, got $order" }
    expect(order.drop(2).all { it.startsWith("deferred:") }) { "deferred group must run second, got $order" }

    // The real Hilt multibindings (:core-init-hilt), not the local demo groups.
    expect(eagerInitializers.isNotEmpty()) { "Hilt provided no @Eager AppInitializer" }
    expect(deferredInitializers.isNotEmpty()) { "Hilt provided no @Deferred AppInitializer" }

    return pass("ran $order; Hilt sets eager=${eagerInitializers.size} deferred=${deferredInitializers.size}")
}

private fun DemoDeps.probeUi(): ProbeResult {
    val spacing = Spacing()
    expect(spacing.xs.value.toInt() == 4) { "spacing.xs must be 4dp, got ${spacing.xs}" }
    expect(spacing.sm.value.toInt() == 8) { "spacing.sm must be 8dp, got ${spacing.sm}" }
    expect(spacing.md.value.toInt() == 16) { "spacing.md must be 16dp, got ${spacing.md}" }
    expect(spacing.lg.value.toInt() == 24) { "spacing.lg must be 24dp, got ${spacing.lg}" }
    expect(spacing.xl.value.toInt() == 32) { "spacing.xl must be 32dp, got ${spacing.xl}" }

    // Both schemes and the typography ramp are public now, so "follow the system dark theme" is an
    // assertion about the shipped values instead of a claim backed by a screenshot.
    val roles =
        listOf(
            "primary" to (LightColorScheme.primary to DarkColorScheme.primary),
            "secondary" to (LightColorScheme.secondary to DarkColorScheme.secondary),
            "tertiary" to (LightColorScheme.tertiary to DarkColorScheme.tertiary),
            "surface" to (LightColorScheme.surface to DarkColorScheme.surface),
        )
    val identical = roles.filter { (_, pair) -> pair.first == pair.second }.map { it.first }
    expect(identical.isEmpty()) {
        "light and dark must differ on every asserted role, but these are the same colour: $identical"
    }

    val slots =
        listOf(
            "displaySmall" to AppTypography.displaySmall.fontSize.value,
            "headlineSmall" to AppTypography.headlineSmall.fontSize.value,
            "titleMedium" to AppTypography.titleMedium.fontSize.value,
            "bodyMedium" to AppTypography.bodyMedium.fontSize.value,
            "labelSmall" to AppTypography.labelSmall.fontSize.value,
        )
    slots.forEach { (slot, size) -> expect(size > 0f) { "$slot has no font size (the ramp is empty)" } }
    expect(slots.zipWithNext().all { (larger, smaller) -> larger.second > smaller.second }) {
        "the typography ramp must descend across these slots: $slots"
    }
    expect(AppTypography.bodyMedium.lineHeight.value > 0f) {
        "bodyMedium has no line height (${AppTypography.bodyMedium.lineHeight})"
    }

    return pass(
        "spacing 4/8/16/24/32 dp; light≠dark on ${roles.joinToString("/") { it.first }}; " +
            "typography ${slots.joinToString("/") { "${it.first}=${it.second.toInt()}" }} sp; " +
            "rendered in Components=${DemoEnvironment.wasRendered(ROW_UI)}",
    )
}

private fun DemoDeps.probeNet(): ProbeResult {
    val client = HttpClientFactory.okHttpClient()

    val okStartedAt = System.nanoTime()
    val ok = client.get("${server.baseUrl}/ok")
    val okMillis = (System.nanoTime() - okStartedAt) / 1_000_000
    expect(ok.code == 200) { "GET /ok expected 200, got ${ok.code}" }
    expect(ok.body.contains("\"ok\":true")) { "GET /ok body was '${ok.body}'" }

    val retried = client.get("${server.baseUrl}/retry")
    expect(retried.code == 200) { "GET /retry expected 200 after retries, got ${retried.code}" }
    expect(server.retryHits.get() == 3) {
        "expected 3 attempts (500, 500, 200), the server saw ${server.retryHits.get()}"
    }

    val limitedStartedAt = System.nanoTime()
    val limited = client.get("${server.baseUrl}/limited")
    val limitedMillis = (System.nanoTime() - limitedStartedAt) / 1_000_000
    expect(limited.code == 200) { "GET /limited expected 200 after the 429, got ${limited.code}" }
    expect(server.rateLimitHits.get() == 2) { "expected 2 attempts, the server saw ${server.rateLimitHits.get()}" }
    expect(limitedMillis >= 900) {
        "Retry-After: 1 must delay the retry by ~1s, but the retry came after ${limitedMillis}ms"
    }

    return pass(
        "GET /ok 200 ${ok.body} in ${okMillis}ms; /retry 200 after 3 attempts; " +
            "429 honoured Retry-After, retried after ${limitedMillis}ms",
    )
}

private suspend fun DemoDeps.probeData(): ProbeResult {
    val scope = CoroutineScope(Dispatchers.IO + SupervisorJob())
    val settingsFile = File(dir("data"), "user_settings.preferences_pb")
    val repository =
        DataStoreUserSettingsRepository(
            androidx.datastore.preferences.core.PreferenceDataStoreFactory.create(
                scope = scope,
                produceFile = { settingsFile },
            ),
        )
    try {
        repository.setThemeMode(ThemeMode.DARK)
        repository.setTelemetryEnabled(false)
        repository.setConsentVersion(3)
        val read = withTimeout(TIMEOUT_MILLIS) { repository.settings.first() }
        expect(read.themeMode == ThemeMode.DARK) { "themeMode round trip failed: ${read.themeMode}" }
        expect(!read.telemetryEnabled) { "telemetryEnabled round trip failed: ${read.telemetryEnabled}" }
        expect(read.consentVersion == 3) { "consentVersion round trip failed: ${read.consentVersion}" }

        // The Hilt-bound repository (:core-data-hilt) reads the app's own DataStore.
        val appSettings = withTimeout(TIMEOUT_MILLIS) { userSettingsRepository.settings.first() }
        expect(appSettings.consentVersion >= 0) { "reading the app's own DataStore failed" }

        val stored =
            buildJsonObject {
                put("themeMode", read.themeMode.name)
                put("dynamicColorEnabled", read.dynamicColorEnabled)
                put("notificationsEnabled", read.notificationsEnabled)
                put("telemetryEnabled", read.telemetryEnabled)
                put("consentVersion", read.consentVersion)
                put("lastSeenWhatsNewVersionCode", read.lastSeenWhatsNewVersionCode)
            }
        return pass("stored $stored; app DataStore via :core-data-hilt theme=${appSettings.themeMode}")
    } finally {
        scope.cancel()
    }
}

private fun DemoDeps.probeTelemetry(): ProbeResult {
    val recorder = RecordingTelemetry()
    val backend = CompositeTelemetry(setOf(recorder))
    expect(backend.isEnabled) { "a composite with one enabled backend must report isEnabled" }

    backend.event("demo_event", mapOf("count" to 1))
    backend.screenView("Capabilities")
    backend.startup(StartupReport(LaunchType.COLD, timeToInitialDisplayMillis = 120, timeToFullDisplayMillis = 240))
    backend.frame(FrameReport("Capabilities", totalFrames = 60, jankyFrames = 2, jankyFrameRatio = 0.033f))
    backend.networkRequest(NetworkRequestReport("/ok", "GET", 200, 12, failed = false))
    backend.crash(IllegalStateException("demo crash"), fatal = false)
    backend.anr(AnrReport(AnrSource.EXIT_INFO))

    val kinds = recorder.records.map { it.kind }
    expect(kinds.size == 7) { "expected 7 typed signals, got $kinds" }
    expect(
        kinds.toSet() == setOf("event", "screenView", "startup", "frame", "networkRequest", "crash", "anr"),
    ) { "signal kinds did not reach the backend: $kinds" }

    val reporter =
        DemoEnvironment.jankReporter ?: throw AssertionError("MainActivity did not register the jank reporter")
    reporter.setTrackingEnabled(false)
    reporter.setTrackingEnabled(true)
    reporter.onScreenChanged("demo-jank")
    reporter.flush()

    return pass("7 typed signals recorded (${kinds.size}); jank tracking toggled off/on and flushed")
}

private suspend fun DemoDeps.probeAuth(): ProbeResult {
    val fake = FakeAuthRepository()
    val sessionViewModel = AuthSessionViewModel(fake)
    val signedOutEvents = mutableListOf<String>()
    val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    val collector = scope.launch { sessionViewModel.signedOutEvents.collect { signedOutEvents += it.name } }
    try {
        expect(fake.authState.value is AuthState.Unknown) { "auth must start Unknown" }
        fake.settleSignedOut()
        // AuthState is a StateFlow: a collector that never gets a turn drops the intermediate
        // values (that is what conflation is for). Real sign-in is human-paced; the demo paces it
        // too, so the session host observes the same sequence a user would produce.
        delay(TRANSITION_MILLIS)

        val signedIn = fake.signInWithEmail("demo@example.com", "p@ssw0rd").requireSuccess("sign in")
        expect(signedIn.email == "demo@example.com") { "wrong user came back: ${signedIn.email}" }
        expect(fake.authState.value is AuthState.SignedIn) { "authState must be SignedIn after a sign in" }
        delay(TRANSITION_MILLIS)

        fake.signOut()
        delay(SETTLE_MILLIS)
        expect(signedOutEvents == listOf("UserInitiated")) {
            "AuthSessionHost must surface exactly one UserInitiated sign-out, got $signedOutEvents"
        }

        fake.failNextSignInWith = AuthError.InvalidCredentials()
        val rejected = fake.signInWithEmail("demo@example.com", "wrong").requireFailure("bad password")
        expect(rejected is AuthError.InvalidCredentials) { "expected InvalidCredentials, got $rejected" }
    } finally {
        collector.cancel()
        scope.cancel()
    }
    return pass(
        "unknown → signedOut → signingIn(Password) → signedIn → signedOut(UserInitiated); " +
            "session host saw ${signedOutEvents.size} event; bad password → InvalidCredentials",
    )
}

private suspend fun DemoDeps.probeFiles(): ProbeResult {
    val root = dir("files")
    val store = FileStore(FileStoreConfig(rootDirectory = root))

    store.write("notes/a.txt", "hello".toByteArray()).requireSuccess("write notes/a.txt")
    val read = store.read("notes/a.txt").requireSuccess("read notes/a.txt")
    expect(read.decodeToString() == "hello") { "read back '${read.decodeToString()}'" }
    val listed = store.list("notes/").requireSuccess("list notes/")
    expect(listed.size == 1) { "list(notes/) returned ${listed.size} objects" }

    File(root, "notes/orphan.txt.tmp").writeText("stale temporary")
    val purged = store.purgeStaleTemporaries().requireSuccess("purgeStaleTemporaries")
    expect(purged == 1) { "purgeStaleTemporaries removed $purged files, expected 1" }

    val escape = store.write("../escape.txt", "nope".toByteArray()).requireFailure("'../escape.txt'")
    expect(escape is FileStoreError.InvalidKey) { "expected InvalidKey, got $escape" }

    val versioned = ObjectStore.create<DemoPrefs>(store, schemaVersion = 2, migrate = ::migrateDemoPrefs)
    store.write("prefs.json", """{"v":1,"data":{"theme":"dark"}}""".toByteArray()).requireSuccess("seed v1 prefs")
    val migrated = versioned.read("prefs.json").requireSuccess("ObjectStore read")
    expect(migrated == DemoPrefs(theme = "dark", bold = true)) { "v1→v2 migration produced $migrated" }

    val migrationVersion = DirectoryMigrator(root, listOf(Migration(0, 1) { })).run().requireSuccess("migrator")
    expect(migrationVersion == 1) { "DirectoryMigrator run() returned $migrationVersion" }

    return pass(
        "write/read 'hello'; list(notes/)=1; purged 1 temporary; '../escape' → InvalidKey; " +
            "ObjectStore v1→v2 → $migrated; DirectoryMigrator → v$migrationVersion",
    )
}

@Serializable
internal data class DemoPrefs(
    val theme: String,
    val bold: Boolean = false,
)

private fun migrateDemoPrefs(
    fromVersion: Int,
    data: String,
): String? = if (fromVersion == 1) data.dropLast(1) + ""","bold":true}""" else null

private suspend fun DemoDeps.probeFlags(): ProbeResult {
    val remoteFlag = IntFlag("demo.remote", defaultValue = 7, description = "served by the fake remote source")
    val cacheFlag = StringFlag("demo.cache", defaultValue = "from-defaults")
    val overrideFlag = BoolFlag("demo.override", defaultValue = false)
    val defaultFlag = IntFlag("demo.default", defaultValue = 7)
    val mismatched = BoolFlag("demo.remote", defaultValue = false)

    val flags =
        Flags(
            sources =
                listOf(
                    FlagSource {
                        AppResult.Success(
                            mapOf(
                                "demo.remote" to FlagValue.Int(42),
                                "demo.mismatched" to FlagValue.String("not-a-bool"),
                            ),
                        )
                    },
                ),
            cache = InMemoryFlagCache(mapOf("demo.cache" to FlagValue.String("from-cache"))),
            config = FlagsConfig(debugOverridesEnabled = true),
            clock = { FIXED_MILLIS },
        )

    // The override layer needs *both* halves of the gate. This APK is a debug build, so the
    // build-type half is satisfiable here — without it the override assertions below fail, which
    // is the gate doing its job.
    flags.isDebugBuild = { BuildConfig.DEBUG }

    val outcome = flags.refresh().requireSuccess("refresh")
    expect(outcome.updated) { "a fetch must report updated=true" }
    expect(outcome.fetchedAtMillis == FIXED_MILLIS) { "the injected clock was ignored: ${outcome.fetchedAtMillis}" }
    expect(outcome.layer == io.sanato.appkit.core.flags.Layer.Remote) { "winning layer was ${outcome.layer}" }

    flags.setLocalOverride("demo.override", FlagValue.Bool(true)).requireSuccess("setLocalOverride")

    expect(flags.get(remoteFlag) == 42) { "remote layer lost: ${flags.get(remoteFlag)}" }
    expect(flags.get(cacheFlag) == "from-cache") { "cache layer lost: ${flags.get(cacheFlag)}" }
    expect(flags.get(overrideFlag)) { "local override lost: ${flags.get(overrideFlag)}" }
    expect(flags.get(defaultFlag) == 7) { "default layer lost: ${flags.get(defaultFlag)}" }

    expect(!flags.get(mismatched)) { "a String value for a BoolFlag must fall through to the default" }
    val diagnostics = flags.diagnostics.value
    expect(diagnostics.isNotEmpty()) { "a wrong-typed value must record a diagnostic" }
    val diagnostic = diagnostics.first()

    return pass(
        "remote=42 cache=from-cache override=true default=7; layer=${outcome.layer}; " +
            "diagnostic ${diagnostic.flagId}@${diagnostic.layer}=${diagnostic.reason}",
    )
}

private fun probeI18n(): ProbeResult {
    val resolver = LanguageResolver(supported = listOf("en", "zh-Hans", "ar"), defaultTag = "en")
    val systemPreferences = listOf("fr-CA", "zh-Hans-CN")

    val degraded = resolver.resolve(systemPreferences, override = null)
    expect(degraded.source == ResolvedLanguage.Source.SystemDegraded) {
        "fr-CA then zh-Hans-CN should degrade to zh-Hans, got ${degraded.source}"
    }
    expect(degraded.tag.toString() == "zh-Hans") { "expected zh-Hans, got ${degraded.tag}" }

    val exact = resolver.resolve(systemPreferences, override = "ar")
    expect(exact.source == ResolvedLanguage.Source.UserOverride) {
        "an explicit override must win, got ${exact.source}"
    }

    val fallback = resolver.fallbackChain(systemPreferences, override = null)
    expect(fallback == listOf("fr-CA", "zh-Hans-CN", "en")) { "fallback chain was $fallback" }

    val arabic = LanguageTag.parse("ar").requireSuccess("parse ar")
    expect(RightToLeft.isRightToLeft(arabic)) { "ar must be RTL" }
    val english = LanguageTag.parse("en").requireSuccess("parse en")
    expect(!RightToLeft.isRightToLeft(english)) { "en must be LTR" }

    val number = LocaleFormatter.formatDecimal(1_234_567.891, english)
    expect(number == "1,234,567.891") { "en decimal formatting produced '$number'" }
    val date = LocaleFormatter.formatDate(FIXED_EPOCH_MILLIS, english, DatePattern.LongDate)
    expect(date.contains("2023")) { "the long date must stay in 2023 in every time zone, got '$date'" }

    return pass(
        "system[fr-CA,zh-Hans-CN] → ${degraded.tag} (${degraded.source}); chain ${fallback.joinToString("→")}; " +
            "ar RTL=true; en '$date' / $number",
    )
}

internal const val TIMEOUT_MILLIS: Long = 15_000
internal const val SETTLE_MILLIS: Long = 150
internal const val TRANSITION_MILLIS: Long = 120
internal const val FIXED_MILLIS: Long = 1_700_000_000_000L
internal const val FIXED_EPOCH_MILLIS: Long = 1_700_000_000_000L

/** The rendered-flag id of the Components tab, used by the `ui` row. */
internal const val ROW_UI: String = "ui"

internal class HttpResponse(
    val code: Int,
    val body: String,
)

internal fun OkHttpClient.get(url: String): HttpResponse =
    newCall(Request.Builder().url(url).build()).execute().use { response ->
        HttpResponse(code = response.code, body = response.body.string())
    }
