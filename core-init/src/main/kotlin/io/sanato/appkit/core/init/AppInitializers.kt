package io.sanato.appkit.core.init

import android.app.Application
import javax.inject.Inject

/**
 * 只用 `javax.inject.Inject` 构造器标注，不依赖 Hilt 运行时/插件（ADR 0004：
 * core-* 模块要 DI 友好但不绑死 Hilt）——不用 Hilt 的消费方可以直接
 * `AppInitializers(eagerInitializers = setOf(...), deferredInitializers = setOf(...))`
 * 手动构造。Hilt 消费方通过 `:core-init-hilt` 的 `@Multibinds` 声明 + 自己
 * 的 `@Binds @IntoSet` 绑定来注入这两个 Set。
 *
 * ⚠️ `Set<AppInitializer>` 内部的迭代顺序【没有契约保证】——Dagger 多绑定的
 * `Set` 实践中常是按 `@Binds` 声明顺序构建的 `LinkedHashSet`,但那是实现细节,
 * 重排 `@Binds` 方法可能静默改变执行顺序。目前没有任何初始化器依赖同组内的
 * 顺序,也别在不改成 `@IntoList` + 显式 index qualifier 的前提下,悄悄制造出
 * 这种依赖。
 */
class AppInitializers
    @Inject
    constructor(
        @Eager private val eagerInitializers: Set<@JvmSuppressWildcards AppInitializer>,
        @Deferred private val deferredInitializers: Set<@JvmSuppressWildcards AppInitializer>,
    ) {
        /**
         * Each initializer runs isolated: one that throws is logged and skipped, and the rest
         * still run. Startup order is already "one readable place" (see this class's KDoc);
         * what it must additionally survive is one of those entries being broken, because a
         * template ships a crash reporter and an ANR reaper that no host author wrote.
         */
        fun runEager(application: Application) {
            forEachIsolated(eagerInitializers, ::logFailure) { it.init(application) }
        }

        fun runDeferred(application: Application) {
            forEachIsolated(deferredInitializers, ::logFailure) { it.init(application) }
        }

        private fun logFailure(
            initializer: AppInitializer,
            error: Throwable,
        ) {
            // `Log` rather than the module's own logging: :core-init has zero dependencies and
            // must stay usable from `attachBaseContext`, before anything else exists.
            runCatching {
                android.util.Log.e(
                    "AppInitializers",
                    "initializer ${initializer::class.java.name} failed; continuing with the rest",
                    error,
                )
            }
        }
    }
