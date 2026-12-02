package io.sanato.apptemplate.demo

import android.app.Application
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.components.SingletonComponent
import io.sanato.appkit.auth.net.hilt.Authenticated
import io.sanato.appkit.core.auth.AuthRepository
import io.sanato.appkit.core.common.AppBuildInfo
import io.sanato.appkit.core.data.UserSettingsRepository
import io.sanato.appkit.core.init.AppInitializer
import io.sanato.appkit.core.init.Deferred
import io.sanato.appkit.core.init.Eager
import io.sanato.appkit.core.net.NetworkMetricsSink
import io.sanato.appkit.core.net.ws.WebSocketMetricsSink
import io.sanato.appkit.core.telemetry.RingLogBuffer
import io.sanato.appkit.core.telemetry.Telemetry
import io.sanato.appkit.core.telemetry.memory.MemorySampler
import io.sanato.appkit.download.Downloader
import okhttp3.OkHttpClient
import javax.inject.Singleton

/**
 * One graph node for the whole demo.
 *
 * It is deliberately a single object rather than one injection per screen: pulling every
 * `*-hilt`-provided type through one constructor is what makes "the binding resolves" a
 * *compile-and-startup* fact instead of a claim in a README. If any of the seven companion
 * modules stopped contributing, this class would stop being constructible and the demo would not
 * start at all.
 */
@Module
@InstallIn(SingletonComponent::class)
object DemoModule {
    @Provides
    @Singleton
    fun provideDemoDeps(
        application: Application,
        buildInfo: AppBuildInfo,
        userSettingsRepository: UserSettingsRepository,
        telemetry: Telemetry,
        ringLogBuffer: RingLogBuffer,
        memorySampler: MemorySampler,
        networkMetricsSink: NetworkMetricsSink,
        webSocketMetricsSink: WebSocketMetricsSink,
        downloader: Downloader,
        authRepository: AuthRepository,
        @Authenticated authenticatedClient: OkHttpClient,
        @Eager eagerInitializers: Set<@JvmSuppressWildcards AppInitializer>,
        @Deferred deferredInitializers: Set<@JvmSuppressWildcards AppInitializer>,
    ): DemoDeps =
        DemoDeps(
            application = application,
            buildInfo = buildInfo,
            userSettingsRepository = userSettingsRepository,
            telemetry = telemetry,
            ringLogBuffer = ringLogBuffer,
            memorySampler = memorySampler,
            networkMetricsSink = networkMetricsSink,
            webSocketMetricsSink = webSocketMetricsSink,
            downloader = downloader,
            authRepository = authRepository,
            authenticatedClient = authenticatedClient,
            eagerInitializers = eagerInitializers,
            deferredInitializers = deferredInitializers,
        )
}
