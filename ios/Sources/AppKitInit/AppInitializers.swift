import Foundation

/// Drives the two launch passes.
///
/// ⚠️ **There is no ordering contract inside a group.** Android's `:core-init` makes the
/// same statement about Dagger multibindings: the set is *incidentally* a `LinkedHashSet`
/// in declaration order, and reordering `@Binds` methods silently changes execution order.
/// Here the arrays preserve insertion order, but nothing may depend on it — if a piece of
/// work genuinely needs to run before another, express that with an explicit sequence
/// number and sort in the composition root, do not lean on array position.
///
/// A composition root (see `ios/Examples/Composition`) owns exactly one instance and calls
/// `runEager` from `App.init` and `runDeferred` from `FirstFrame`.
public struct AppInitializers {
    private let eagerInitializers: [any AppInitializer]
    private let deferredInitializers: [any AppInitializer]

    /// Explicit two-array form — the one to use when the caller already knows the split
    /// (mirrors Android's manual `AppInitializers(eagerInitializers, deferredInitializers)`).
    public init(
        eager: [any AppInitializer],
        deferred: [any AppInitializer]
    ) {
        self.eagerInitializers = eager
        self.deferredInitializers = deferred
    }

    /// Buckets a flat list by each initializer's own `group`, preserving array order.
    public init(all initializers: [any AppInitializer]) {
        self.eagerInitializers = initializers.filter { $0.group == .eager }
        self.deferredInitializers = initializers.filter { $0.group == .deferred }
    }

    public var eagerCount: Int { eagerInitializers.count }
    public var deferredCount: Int { deferredInitializers.count }

    /// Synchronous, launch-blocking pass.
    public func runEager(_ context: AppLaunchContext = AppLaunchContext()) {
        for initializer in eagerInitializers {
            initializer.initialize(context)
        }
    }

    /// Post-first-frame pass.
    public func runDeferred(_ context: AppLaunchContext = AppLaunchContext()) {
        for initializer in deferredInitializers {
            initializer.initialize(context)
        }
    }

    /// Convenience: schedule `runDeferred` for the first rendered frame.
    ///
    /// The `FirstFrame` instance is passed in rather than reached for statically so a host
    /// that already owns one (and has perhaps already fired it) keeps a single source of
    /// truth.
    public func runDeferredAfterFirstFrame(
        _ firstFrame: FirstFrame = .shared,
        context: AppLaunchContext = AppLaunchContext()
    ) {
        firstFrame.onFirstFrame { [self] in
            runDeferred(context)
        }
    }
}
