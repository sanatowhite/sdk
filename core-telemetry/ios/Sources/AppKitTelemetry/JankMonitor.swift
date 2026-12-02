import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Where frame durations come from.
///
/// The seam that keeps `JankSampler` framework-free: the sampler owns every decision (thresholds,
/// counters, cooldown), the driver owns only "a frame just rendered, here is how long it took".
/// Two implementations ship — `DisplayLinkJankDriver` (thin, `#if canImport(UIKit)`) and
/// `ManualJankFrameDriver` (works everywhere, for tests and for hosts that drive frames
/// themselves, e.g. from SwiftUI's `TimelineView(.animation)`).
public protocol JankFrameDriver: AnyObject {
    /// Starts delivering frame durations in milliseconds. Calling it while already started is a
    /// no-op in both shipped drivers (a second `CADisplayLink` would double-count every frame).
    func start(onFrame: @escaping (Double) -> Void)
    func stop()
}

/// Frame source the host feeds by hand.
///
/// Not a test-only stub: it is also the correct driver on any platform without `UIKit`, and the
/// documented way for a host to pair the sampler with its own frame source. `deliver` is the only
/// way in, so there is exactly one path from "a frame happened" to "the sampler saw it".
/// `@unchecked Sendable`: `handler` is read and written only with `lock` held. `deliver` copies it
/// out under the lock and calls it after unlocking, so a handler that re-enters `stop()` cannot
/// self-deadlock on a non-recursive `NSLock`.
public final class ManualJankFrameDriver: JankFrameDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((Double) -> Void)?

    public init() {}

    public func start(onFrame: @escaping (Double) -> Void) {
        lock.lock()
        handler = onFrame
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handler != nil
    }

    /// Reports one frame's duration.
    public func deliver(frameDurationMillis millis: Double) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        handler?(millis)
    }
}

/// Owns "is jank collection on, and is a frame source attached".
///
/// **Default off**, and off means off: `isEnabled` starts `false`, `start()` refuses to attach a
/// driver until the host sets it to `true`, and there is no static/global registration anywhere in
/// this module. That is the iOS form of Android's "collectors never self-register" rule — the
/// composition root decides, exactly as it does for `Telemetry` backends and `AppInitializers`.
///
/// Separated from `JankSampler` rather than folded into it so the sampler stays a pure state
/// machine (no driver, no lifecycle) and so a unit test can exercise thresholds without a monitor.
/// `@unchecked Sendable`: `enabled` and `running` are only touched with `lock` held; `sampler` and
/// `driver` are `let`. The driver's own threading contract is the driver's business (see
/// `JankFrameDriver`) — this type never calls into it while holding the lock.
public final class JankMonitor: @unchecked Sendable {
    private let sampler: JankSampler
    private let driver: (any JankFrameDriver)?
    private let lock = NSLock()
    private var enabled = false
    private var running = false

    /// - Parameter driver: `nil` means "no frame source on this host". `start()` then returns
    ///   `false` instead of pretending to collect — the honest answer for a missing driver, and
    ///   the reason a non-UIKit host compiles and behaves sanely without one.
    public init(sampler: JankSampler, driver: (any JankFrameDriver)? = nil) {
        self.sampler = sampler
        self.driver = driver
    }

    /// Turning it off while running stops the driver immediately (a collection that keeps running
    /// after consent was withdrawn is a bug, not a grace period). Turning it on does **not**
    /// auto-start; call `start()`.
    public var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return enabled
        }
        set {
            lock.lock()
            let wasEnabled = enabled
            enabled = newValue
            lock.unlock()
            if wasEnabled && !newValue { stop() }
        }
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    /// - Returns: `true` only when collection actually started (enabled **and** a driver exists).
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        let canCollect = enabled && driver != nil
        running = canCollect
        lock.unlock()
        guard canCollect else { return false }
        // Re-attaching after a `stop()` must work, so this is not guarded on `running`; both
        // shipped drivers treat a second `start` as a no-op.
        driver?.start { [sampler] millis in sampler.record(frameDurationMillis: millis) }
        return true
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        guard wasRunning else { return }
        driver?.stop()
    }

    /// Reports and resets the aggregate window. Call on a screen exiting / app going to background.
    public func flush() {
        sampler.flush()
    }
}

#if canImport(UIKit)
/// `CADisplayLink` driver — the only UIKit-aware thing in this module, and deliberately dumb.
///
/// Frame *duration* is the delta between two `CADisplayLink` timestamps; the absolute timestamp of
/// the first tick is dropped because it is not a duration (reporting it would inject one enormous
/// fake frame into every `start()`).
public final class DisplayLinkJankDriver: NSObject, JankFrameDriver {
    private var link: CADisplayLink?
    private var handler: ((Double) -> Void)?
    private var lastTimestamp: CFTimeInterval?

    public override init() {
        super.init()
    }

    public func start(onFrame: @escaping (Double) -> Void) {
        guard link == nil else { return }
        handler = onFrame
        lastTimestamp = nil
        let link = CADisplayLink(target: self, selector: #selector(handleTick(_:)))
        // `.common` so the link keeps ticking while a scroll gesture is in flight on the main run
        // loop — `.default` mode drops those frames and under-reports exactly the jank a user sees.
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    public func stop() {
        link?.invalidate()
        link = nil
        handler = nil
        lastTimestamp = nil
    }

    @objc private func handleTick(_ link: CADisplayLink) {
        defer { lastTimestamp = link.timestamp }
        guard let previous = lastTimestamp else { return }
        handler?((link.timestamp - previous) * 1000)
    }
}
#endif
