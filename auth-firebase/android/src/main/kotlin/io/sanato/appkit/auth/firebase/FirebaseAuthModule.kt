package io.sanato.appkit.auth.firebase

import android.app.Application
import android.content.Context
import dagger.BindsOptionalOf
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.android.qualifiers.ApplicationContext
import dagger.hilt.components.SingletonComponent
import dagger.multibindings.Multibinds
import io.sanato.appkit.core.auth.AuthRepository
import io.sanato.appkit.core.auth.AuthTokenProvider
import io.sanato.appkit.core.auth.SessionScopedStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.util.Optional
import javax.inject.Qualifier
import javax.inject.Singleton

/**
 * Optional override for the Google Sign-In web client id. Consumers can't be
 * relied on to have a real `google-services.json` (the template ships a
 * placeholder with an empty `oauth_client` array — see `TEMPLATE.md`), so
 * this module resolves the id at runtime by name from `:app`'s resources
 * rather than referencing `R.string.default_web_client_id` directly (a
 * library module can't see `:app`'s generated `R` class anyway). A consumer
 * who wants to supply it a different way can bind this instead.
 */
fun interface GoogleWebClientIdOverride {
    fun get(): String
}

@Module
@InstallIn(SingletonComponent::class)
abstract class FirebaseAuthBindsModule {
    @BindsOptionalOf
    abstract fun googleWebClientIdOverride(): GoogleWebClientIdOverride

    /**
     * Without this, an app that doesn't register any `@IntoSet SessionScopedStore`
     * binding fails to compile with Dagger's "cannot create an implementation
     * of an interface with type parameters" / empty-multibinding error — the
     * same failure mode already hit by `Set<Telemetry>`/`Set<AppInitializer>`
     * elsewhere in this repo.
     *
     * It is not *only* a compile-time placeholder: [FirebaseAuthModule.provideFirebaseAuthRepository]
     * takes this exact set, and `FirebaseAuthRepository` drains it on sign-out/account-deletion.
     * The declaration existing while nothing consumed it is precisely how "registered but never
     * cleared" used to pass silently.
     */
    @Multibinds
    abstract fun sessionScopedStores(): Set<SessionScopedStore>
}

@Qualifier
@Retention(AnnotationRetention.BINARY)
internal annotation class AuthExternalScope

@Module
@InstallIn(SingletonComponent::class)
object FirebaseAuthModule {
    @Provides
    @Singleton
    @AuthExternalScope
    fun provideAuthExternalScope(): CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    /**
     * Reads `default_web_client_id` by resource name rather than by
     * generated `R` reference — see [GoogleWebClientIdOverride]'s KDoc. Not
     * found (id == 0, i.e. no real `google-services.json` yet) → `null`,
     * which makes [io.sanato.appkit.core.auth.AuthRepository.signInWithGoogle]
     * return `ProviderNotEnabled` instead of crashing.
     */
    @Provides
    @Singleton
    fun provideGoogleWebClientId(
        application: Application,
        override: Optional<GoogleWebClientIdOverride>,
    ): String? =
        override
            .map { it.get() }
            .orElseGet {
                val id = application.resources.getIdentifier("default_web_client_id", "string", application.packageName)
                if (id != 0) application.getString(id) else null
            }

    // No `@JvmOverloads` here: on a `@Provides` it emits one JVM method per arity and every
    // overload keeps the annotation, so Dagger sees duplicate bindings for the same type
    // (`:app`'s Hilt graph fails to compile). Consumers do not call these by hand.
    @Provides
    @Singleton
    fun provideFirebaseAuthRepository(
        @ApplicationContext context: Context,
        googleWebClientId: String?,
        @AuthExternalScope scope: CoroutineScope,
        // The `@Multibinds` set declared in [FirebaseAuthBindsModule]. Injecting it *here* is what
        // makes the contract real: for a while the declaration existed only so Dagger would not
        // complain about an empty multibinding, nothing consumed it, and sign-out therefore
        // drained nothing a host had registered.
        //
        // Defaulted so Kotlin callers keep the three-argument form. It is *not*
        // `@JvmOverloads`: on a `@Provides` that emits one JVM method per arity and every
        // overload keeps the annotation, which Dagger reads as duplicate bindings for
        // `FirebaseAuthRepository` (`:app`'s Hilt graph fails to compile). The JVM-level
        // three-argument form is therefore gone from the published API — no consumer calls a
        // Hilt provider by hand, and `FirebaseAuthRepository`'s own constructor keeps its old
        // arity via `@JvmOverloads`.
        // `@JvmSuppressWildcards` matters: without it Kotlin maps this to
        // `Set<? extends SessionScopedStore>` and Dagger cannot match it against the
        // `@Multibinds Set<SessionScopedStore>` declaration (MissingBinding). Same
        // pattern as `:core-telemetry-hilt`'s `Set<Telemetry>`.
        sessionScopedStores: Set<@JvmSuppressWildcards SessionScopedStore> = emptySet(),
    ): FirebaseAuthRepository =
        FirebaseAuthRepository(
            context = context,
            googleWebClientId = googleWebClientId,
            externalScope = scope,
            sessionStores = sessionScopedStores,
        )

    /**
     * The three-argument JVM form, kept only for binary compatibility (1.5.0 shipped it).
     *
     * `@Deprecated(HIDDEN)` rather than a plain overload: the method stays in the bytecode so a
     * consumer compiled against the old artifact still links, but no Kotlin caller can reach it,
     * and it is **not** `@Provides` — so Dagger is unaffected. Do not add a body that does
     * anything other than delegate.
     */
    @Deprecated(
        "The session-store set is now injected; this overload exists only for binary compatibility.",
        level = DeprecationLevel.HIDDEN,
    )
    fun provideFirebaseAuthRepository(
        @ApplicationContext context: Context,
        googleWebClientId: String?,
        @AuthExternalScope scope: CoroutineScope,
    ): FirebaseAuthRepository = provideFirebaseAuthRepository(context, googleWebClientId, scope, emptySet())

    @Provides
    @Singleton
    fun provideAuthRepository(impl: FirebaseAuthRepository): AuthRepository = impl

    @Provides
    @Singleton
    fun provideAuthTokenProvider(impl: FirebaseAuthRepository): AuthTokenProvider = impl
}
