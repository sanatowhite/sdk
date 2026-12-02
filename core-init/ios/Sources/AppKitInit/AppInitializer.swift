import Foundation

/// Miniature process context handed to every `AppInitializer`.
///
/// Android's `AppInitializer.init(application: Application)` gets the framework object for
/// free. iOS has no `Application` singleton, and `AppKitInit` must not depend on
/// `AppKitCommon` (so it cannot reuse `AppBuildInfo`) — so the context is defined here, on
/// its own, holding only what an initializer legitimately needs at launch time.
public struct AppLaunchContext {
    public let bundleIdentifier: String?
    /// Wall-clock start of this process, captured once in `main`.
    public let launchDate: Date
    /// Monotonic seconds since boot at launch — usable for startup-duration math without
    /// being perturbed by clock changes.
    public let launchUptime: TimeInterval

    public init(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        launchDate: Date = Date(),
        launchUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.launchDate = launchDate
        self.launchUptime = launchUptime
    }

    /// Milliseconds elapsed since launch, measured on the monotonic clock.
    public func elapsedSinceLaunchMillis(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Int64 {
        Int64(max(0, now - launchUptime) * 1000)
    }
}

/// Which pass an initializer runs in.
// `Sendable` so a conforming initializer that is itself `Sendable` (a stateless one holding only
// its dependencies) can declare this stored property. Payload-free enum: the conformance is free.
public enum InitializerGroup: Sendable {
    /// Runs synchronously while the app is still launching, before the first frame.
    /// Keep it tiny — anything that touches disk or network belongs in `.deferred`.
    case eager
    /// Runs after the first frame has been rendered (see `FirstFrame`).
    case deferred
}

/// One unit of launch work.
///
/// An initializer must **not** install its own observers, notification-centre hooks, or
/// `async` scheduling to get itself started: launch order has to be readable in one place
/// (`AppInitializers`), not reconstructed from scattered side effects. That is the same
/// rule Android's `:core-init` states for `registerActivityLifecycleCallbacks`.
public protocol AppInitializer: AnyObject {
    /// Defaults to `.deferred` — the safe choice, because defaulting to `.eager` would put
    /// every forgetful initializer on the launch-blocking path.
    var group: InitializerGroup { get }

    func initialize(_ context: AppLaunchContext)
}

extension AppInitializer {
    public var group: InitializerGroup { .deferred }
}
