package io.sanato.appkit.im.hilt

import javax.inject.Qualifier

/**
 * Qualifier for the app-wide `CoroutineScope` the IM engine runs on.
 *
 * The host binds it once (`@Provides @Singleton @ImScope fun scope() =
 * CoroutineScope(SupervisorJob() + Dispatchers.Default)`). The engine never
 * accepts a scope parameter in its public API, so the lifetime is decided here —
 * an app-scoped scope, never a `viewModelScope` (a long-lived outbox must not die
 * with one screen; docs/im-sdk-architecture.md §4.6).
 */
@Qualifier
@Retention(AnnotationRetention.RUNTIME)
public annotation class ImScope
