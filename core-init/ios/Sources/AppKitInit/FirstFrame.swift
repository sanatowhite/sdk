import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Fires once, the first time the app has actually rendered something on screen.
///
/// Android's `:core-init` `FirstFrame` hooks `ViewTreeObserver.OnDrawListener`, explicitly
/// *not* `androidx.startup` (that registers its own `ContentProvider` and pollutes the very
/// cold-start window being measured) and explicitly *not* a guessed `postDelayed` delay.
/// The iOS mirror of that reasoning: do not guess, and do not install a global that changes
/// startup cost. There is no view tree to observe from a framework module, so this type
/// exposes two honest signals and lets the host pick:
///
/// - `markRendered()` — the host calls it from wherever it knows the first frame is up
///   (SwiftUI: the root view's `.onAppear`; UIKit: `viewDidAppear` of the root controller).
/// - `observeApplicationDidBecomeActive()` — a UIKit-only convenience that subscribes to
///   `UIApplication.didBecomeActiveNotification` once. Slightly later than "first frame
///   drawn", but it needs nothing from the host's view hierarchy.
///
/// Actions registered *after* the signal has fired run immediately, so callers never need
/// to know the current phase.
/// `@unchecked Sendable` is the honest annotation here, not a shortcut around the checker:
/// every stored property is either immutable (`lock`) or only touched while `lock` is held
/// (`hasFired`, `pendingActions`). There is no second source of state, so two threads calling
/// `markRendered()` and `didFire` cannot observe a torn value. Converting this to an `actor`
/// would be worse — `markRendered()` is called from the first-frame callback, where awaiting is
/// not available.
public final class FirstFrame: @unchecked Sendable {
    public static let shared = FirstFrame()

    private let lock = NSLock()
    private var hasFired = false
    private var pendingActions: [() -> Void] = []

    public init() {}

    public var didFire: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasFired
    }

    /// Runs `action` on the first-frame signal — immediately if it already happened.
    ///
    /// - Parameter runImmediatelyIfFired: `true` (default) keeps the common
    ///   "schedule-or-run" call site free of a race; pass `false` to *drop* the action
    ///   instead when the frame has already been drawn.
    public func onFirstFrame(
        runImmediatelyIfFired: Bool = true,
        _ action: @escaping () -> Void
    ) {
        lock.lock()
        if hasFired {
            lock.unlock()
            if runImmediatelyIfFired { action() }
            return
        }
        pendingActions.append(action)
        lock.unlock()
    }

    /// Delivers the first-frame signal. Idempotent — the second and later calls do nothing.
    ///
    /// Actions are drained outside the lock so a callback that re-enters `FirstFrame`
    /// (a very easy mistake) cannot deadlock.
    public func markRendered() {
        lock.lock()
        guard !hasFired else {
            lock.unlock()
            return
        }
        hasFired = true
        let actions = pendingActions
        pendingActions.removeAll()
        lock.unlock()

        for action in actions { action() }
    }

    /// Test/host hook: forget the signal so a fresh launch can be simulated.
    public func resetForTesting() {
        lock.lock()
        hasFired = false
        pendingActions.removeAll()
        lock.unlock()
    }

    #if canImport(UIKit)
    /// Subscribes once to `UIApplication.didBecomeActiveNotification` and forwards it to
    /// `markRendered()`.
    ///
    /// Deliberately manual (the host calls this), not an auto-installing initializer — a
    /// framework that registers observers at `import` time is exactly the pollution
    /// Android's `:core-init` warns about.
    public func observeApplicationDidBecomeActive() {
        guard !didFire else { return }
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            if let token { NotificationCenter.default.removeObserver(token) }
            self?.markRendered()
        }
    }
    #endif
}
