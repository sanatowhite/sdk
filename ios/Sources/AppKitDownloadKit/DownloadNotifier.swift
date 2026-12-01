import Foundation

/// The notification surface the queue drives.
///
/// Android `:downloadkit` uses a **foreground service** with a single summary notification for
/// the whole queue. iOS has no foreground service, so the equivalent is: the host owns
/// whatever `UNUserNotificationCenter` content it wants, and this protocol is the seam. The
/// default implementation is intentionally a no-op — a library that posts notifications
/// without being asked would need the notification permission on its own behalf, which it
/// cannot legitimately request.
public protocol DownloadNotifier: AnyObject {
    /// Called at most a few times a second — implementations must not add their own throttling.
    func notifyProgress(_ summary: DownloadSummary)
    /// The transfer set was paused by the system (background time expired). Distinct from
    /// `notifyProgress` because nothing may depend on a still-visible notification.
    func notifyPausedBySystem()
    /// The queue is fully idle — dismiss whatever is showing.
    func clear()
}

public final class NoOpDownloadNotifier: DownloadNotifier {
    public static let shared = NoOpDownloadNotifier()
    public init() {}
    public func notifyProgress(_ summary: DownloadSummary) {}
    public func notifyPausedBySystem() {}
    public func clear() {}
}

/// Records the calls it receives — for tests and for hosts wiring their own notification
/// centre implementation.
public final class RecordingDownloadNotifier: DownloadNotifier {
    private let lock = NSLock()
    private var events: [String] = []

    public init() {}

    public func notifyProgress(_ summary: DownloadSummary) {
        lock.lock()
        events.append("progress \(summary.overallPercent)")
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
        lock.unlock()
    }

    public var recorded: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
