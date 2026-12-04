package io.sanato.appkit.im.hilt

import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.components.SingletonComponent
import io.sanato.appkit.core.im.DefaultImClient
import io.sanato.appkit.core.im.ImClient
import io.sanato.appkit.core.im.ImClientContext
import io.sanato.appkit.core.im.ImLogger
import io.sanato.appkit.core.im.ImSealer
import io.sanato.appkit.core.im.ImSessionCoordinator
import io.sanato.appkit.core.im.ImSessionProvider
import io.sanato.appkit.core.im.ImStore
import io.sanato.appkit.core.im.ImTransport
import io.sanato.appkit.core.im.Ime1Sealer
import io.sanato.appkit.core.im.InMemoryImStore
import kotlinx.coroutines.CoroutineScope
import javax.inject.Singleton

/**
 * Hilt assembly for the IM engine (docs/im-sdk-architecture.md §9.6).
 *
 * What this module **deliberately** does not bind:
 * - **`ImTransport`** — the host picks one (`SlackTransport`, `FirebaseTransport`,
 *   a relay implementation) with a single `@Binds`. Binding one here would make
 *   every consumer of `:im-hilt` pull that transport's dependencies.
 * - **`ImClientContext`** — deviceId/userId/channel are host data, not DI knowledge.
 * - **`ImSessionProvider`** — depends on the selected transport's control channel;
 *   the host wires `ImHandshake` over it (a `MutableImSessionProvider`).
 * - **`SessionScopedStore`** — that binding lives in `:app` next to `:core-auth`,
 *   so this module never grows a three-way dependency (§9.2).
 *
 * `InMemoryImStore` is the shipped default only because it is correct-but-not-
 * persistent; a production host `@Binds` its own `LSK`-encrypted store. The
 * README says so explicitly, because "my messages vanished after restart" is a
 * real regression if a host forgets.
 */
@Module
@InstallIn(SingletonComponent::class)
public object ImModule {
    @Provides
    @Singleton
    public fun provideImStore(): ImStore = InMemoryImStore()

    @Provides
    @Singleton
    public fun provideImSealer(): ImSealer = Ime1Sealer()

    @Provides
    @Singleton
    public fun provideImLogger(): ImLogger = ImLogger.None

    @Provides
    @Singleton
    public fun provideImClient(
        transport: ImTransport,
        store: ImStore,
        sealer: ImSealer,
        sessions: ImSessionProvider,
        context: ImClientContext,
        @ImScope scope: CoroutineScope,
        logger: ImLogger,
        coordinator: ImSessionCoordinator,
    ): ImClient =
        DefaultImClient(
            context = context,
            transport = transport,
            store = store,
            sealer = sealer,
            sessions = sessions,
            scope = scope,
            logger = logger,
            coordinator = coordinator,
        )

    /**
     * Sign-out / device-revoked hook. Bind it as a `SessionScopedStore` in `:app`:
     * `SessionScopedStore { coordinator.drainAndClear() }`.
     */
    @Provides
    @Singleton
    public fun provideImSessionCoordinator(
        transport: ImTransport,
        store: ImStore,
        sessions: ImSessionProvider,
        @ImScope scope: CoroutineScope,
        logger: ImLogger,
    ): ImSessionCoordinator =
        ImSessionCoordinator(
            transport = transport,
            store = store,
            sessions = sessions,
            scope = scope,
            logger = logger,
        )
}
