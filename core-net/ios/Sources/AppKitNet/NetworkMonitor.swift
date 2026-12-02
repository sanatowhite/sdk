import Foundation

#if canImport(Network)
import Network
#endif

/// Online/offline as a stream, not a poll.
///
/// Android `:core-net`'s `NetworkMonitor.isOnline(): Flow<Boolean>` uses
/// `registerDefaultNetworkCallback` + the `VALIDATED` capability. The iOS mirror uses
/// `NWPathMonitor`, and keeps the same two properties that matter:
///
/// - it emits the **current** value immediately on subscribe (so a caller's first frame
///   doesn't render an "unknown" state);
/// - it emits only on transitions (`distinctUntilChanged`), never on every path update.
public protocol NetworkMonitor: AnyObject {
    /// Best-known current value **without subscribing**.
    ///
    /// ⚠️ Read as "what we know", not "the truth": a freshly constructed monitor has not received
    /// its first path update yet, so this returns `false` even on a perfectly connected device
    /// (observed on the simulator and on device right after launch). Android's
    /// `ConnectivityManager.registerDefaultNetworkCallback` seeds the value synchronously, so the
    /// two platforms differ here. If a decision must not treat "unknown" as "offline", subscribe to
    /// `isOnline()` first — its first element arrives within a frame or two and is the authoritative
    /// starting value.
    var currentIsOnline: Bool { get }

    /// Emits the current value, then one value per transition. The stream finishes when the
    /// task consuming it is cancelled.
    func isOnline() -> AsyncStream<Bool>
}

#if canImport(Network)
/// `NWPathMonitor`-backed implementation. `satisfied` is the closest analogue of Android's
/// `NET_CAPABILITY_VALIDATED` — it means the path is usable, not merely present.
///
/// `@unchecked Sendable`: the only mutable state is `latest`, and every read and write of it happens
/// with `lock` held (`currentIsOnline` and the `pathUpdateHandler` body). `monitorFactory` is
/// immutable and each call vends a *fresh*, stream-local `NWPathMonitor`, so no `NWPathMonitor`
/// instance is ever shared between two callers.
public final class NWPathNetworkMonitor: NetworkMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var latest = false
    private let monitorFactory: () -> NWPathMonitor

    public init(monitorFactory: @escaping () -> NWPathMonitor = { NWPathMonitor() }) {
        self.monitorFactory = monitorFactory
    }

    public var currentIsOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    public func isOnline() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = monitorFactory()
            monitor.pathUpdateHandler = { [weak self] path in
                // `.satisfied` only — `.requiresConnection` is "there is an interface but no
                // usable path", which must not be reported as online.
                let online = path.status == .satisfied
                self?.lock.lock()
                self?.latest = online
                self?.lock.unlock()
                continuation.yield(online)
            }
            monitor.start(queue: DispatchQueue(label: "io.sanato.appkit.network-monitor"))
            continuation.onTermination = { _ in
                monitor.cancel()
            }
        }
    }
}
#else
/// Fallback for a host without the `Network` framework (there is no such Apple platform in
/// practice; this exists so the module still compiles everywhere the package targets).
public final class NWPathNetworkMonitor: NetworkMonitor, Sendable {
    public init() {}

    public var currentIsOnline: Bool { true }

    public func isOnline() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            continuation.yield(true)
        }
    }
}
#endif

/// Always-online stub for tests and for hosts that already know they are connected.
public final class AlwaysOnlineNetworkMonitor: NetworkMonitor, Sendable {
    public init() {}
    public var currentIsOnline: Bool { true }

    public func isOnline() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            continuation.yield(true)
        }
    }
}
