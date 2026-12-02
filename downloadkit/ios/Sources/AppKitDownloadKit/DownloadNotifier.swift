import Foundation

/// The notification surface the queue drives.
///
/// Android `:downloadkit` uses a **foreground service** with a single summary notification for
/// the whole queue. iOS has no foreground service, so the equivalent is: the host owns
/// whatever `UNUserNotificationCenter` content it wants, and this protocol is the seam. The
/// default implementation is intentionally a no-op — a library that posts notifications
/// without being asked would need the notification permission on its own behalf, which it
/// cannot legitimately request.
/// `Sendable` because a notifier is stored by the `Downloader` actor and called from whichever
/// isolation context the transfer runs on. Both implementations this module ships already are
/// (`NoOpDownloadNotifier: Sendable`, `RecordingDownloadNotifier: @unchecked Sendable`); a host
/// implementation must be too — which is the honest requirement, since it is going to be called
/// off the main actor.
public protocol DownloadNotifier: AnyObject, Sendable {
    /// Called at most a few times a second — implementations must not add their own throttling.
    func notifyProgress(_ summary: DownloadSummary)
    /// The transfer set was paused by the system (background time expired). Distinct from
    /// `notifyProgress` because nothing may depend on a still-visible notification.
    func notifyPausedBySystem()
    /// The queue is fully idle — dismiss whatever is showing.
    func clear()
}

/// Genuinely `Sendable`: no stored properties, so there is no shared mutable state for the
/// `static let shared` global to expose.
public final class NoOpDownloadNotifier: DownloadNotifier, Sendable {
    public static let shared = NoOpDownloadNotifier()
    public init() {}
    public func notifyProgress(_ summary: DownloadSummary) {}
    public func notifyPausedBySystem() {}
    public func clear() {}
}

/// Records the calls it receives — for tests and for hosts wiring their own notification
/// centre implementation.
///
/// `@unchecked Sendable`: every stored property (`events`, `progressSummaries`, `clears`) is
/// read and written only between `lock.lock()`/`unlock()`, including in the `recorded` snapshot.
public final class RecordingDownloadNotifier: DownloadNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var progressSummaries: [DownloadSummary] = []
    private var clears = 0

    public init() {}

    public func notifyProgress(_ summary: DownloadSummary) {
        lock.lock()
        events.append("progress \(summary.overallPercent)")
        progressSummaries.append(summary)
        lock.unlock()
    }

    public func notifyPausedBySystem() {
        lock.lock()
        events.append("paused")
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        events.append("clear")
        clears += 1
        lock.unlock()
    }

    public var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    /// Every summary handed to `notifyProgress`, in order. The queue is expected to have merged
    /// duplicates already, so no two neighbours here should ever be equal.
    public var summaries: [DownloadSummary] {
        lock.lock()
        defer { lock.unlock() }
        return progressSummaries
    }

    public var clearCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return clears
    }
}
