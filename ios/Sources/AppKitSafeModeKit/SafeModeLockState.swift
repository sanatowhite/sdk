import Foundation

/// The lock state machine. **Pure logic, injected clock.**
///
/// A direct port of Android `safemodekit`'s `SafeModeLockState`, because the rules it encodes
/// are platform-independent and getting them subtly wrong is a privacy bug:
///
/// - locked is the initial state, so a cold start always shows the decoy;
/// - leaving the foreground with a grace period of `0` locks immediately; with a grace period,
///   only the departure time is remembered and the lock is decided on return;
/// - an "external trip" (share sheet, external player) is allowed **once**: it must actually
///   leave the foreground within `tripArmMillis`, and it is honoured for at most
///   `max(tripMaxMillis, grace)`;
/// - an in-progress device-owner authentication is not a background event;
/// - a keep-alive (host says "don't lock yet") postpones the decision instead of cancelling it.
///
/// Being injectable-clock pure logic is what makes the whole matrix unit-testable — the Android
/// version is `internal` for the same reason.
public final class SafeModeLockState {
    public static let tripMaxMillis = 10 * 60 * 1000
    public static let tripArmMillis = 5_000

    private let graceMillis: () -> Int
    private let now: () -> Int

    public private(set) var isLocked = true
    private var tripStartedAt: Int?
    private var backgroundedAt: Int?
    private var authenticating = false

    /// - Parameters:
    ///   - graceMillis: read on every decision, so a settings change takes effect immediately.
    ///   - now: monotonic milliseconds. Production passes `ProcessInfo.processInfo.systemUptime * 1000`.
    public init(
        graceMillis: @escaping () -> Int = { 0 },
        now: @escaping () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1000) }
    ) {
        self.graceMillis = graceMillis
        self.now = now
    }

    public func unlock() {
        isLocked = false
        backgroundedAt = nil
    }

    public func allowExternalTrip() {
        guard !isLocked else { return }
        tripStartedAt = now()
    }

    public func beginAuthentication() {
        authenticating = true
    }

    public func endAuthentication() {
        authenticating = false
    }

    /// - Returns: `true` when this call locked the app (the caller must dismiss the real UI).
    public func onAppBackgrounded() -> Bool {
        // An authenticating background is the system credential sheet; the user may sit on the
        // sheet for minutes, so the trip-arm window must not apply here.
        if authenticating { return false }
        if let start = tripStartedAt, now() - start <= Self.tripArmMillis { return false }
        tripStartedAt = nil
        if isLocked { return false }
        if graceMillis() > 0 {
            backgroundedAt = now()
            return false
        }
        isLocked = true
        return true
    }

    public func onAppForegrounded() -> Bool {
        let grace = graceMillis()
        let tripStart = tripStartedAt
        let leftAt = backgroundedAt
        tripStartedAt = nil
        backgroundedAt = nil
        guard !isLocked else { return false }

        let expired: Bool
        if let tripStart {
            expired = now() - tripStart > max(Self.tripMaxMillis, grace)
        } else if let leftAt {
            expired = now() - leftAt >= grace
        } else {
            expired = false
        }
        if expired { isLocked = true }
        return expired
    }

    public func onSceneResumed() {
        tripStartedAt = nil
    }

    /// Keep-alive: "we are not in the foreground any more, but do not lock yet".
    public func postponeBackground() {
        guard !isLocked else { return }
        tripStartedAt = nil
        backgroundedAt = now()
    }

    /// Came back to the foreground during keep-alive — the departure never happened.
    public func cancelPostponedBackground() {
        backgroundedAt = nil
    }

    /// Keep-alive ended (video finished/paused). Applies the grace-period rule.
    public func onKeepAliveEnded() -> Bool {
        guard !isLocked else { return false }
        guard let leftAt = backgroundedAt else { return false }
        let grace = graceMillis()
        if grace > 0, now() - leftAt < grace { return false }
        backgroundedAt = nil
        isLocked = true
        return true
    }

    public func onScreenOff(lockImmediately: Bool = true) -> Bool {
        lockImmediately ? lockNow() : false
    }

    /// Locks unconditionally. Invalidates an external trip, a grace period and an in-flight
    /// authentication.
    @discardableResult
    public func lockNow() -> Bool {
        tripStartedAt = nil
        backgroundedAt = nil
        authenticating = false
        let changed = !isLocked
        isLocked = true
        return changed
    }
}

/// The hidden "pull down and hold" gesture, as pure arithmetic.
///
/// Android `safemodekit`'s `HoldToUnlockDetector` works on touch events; here the detector takes
/// timestamps so the gesture can be driven by a `LongPressGesture` in SwiftUI, a
/// `UILongPressGestureRecognizer` in UIKit, or a unit test.
public struct HoldToUnlockDetector {
    public let requiredMillis: Int
    private var startedAt: Int?

    public init(requiredMillis: Int = SafeModeDefaults.holdDurationMillis) {
        self.requiredMillis = max(0, requiredMillis)
    }

    /// Begins the gesture. Returns `false` if a gesture is already in progress.
    @discardableResult
    public mutating func begin(at millis: Int) -> Bool {
        guard startedAt == nil else { return false }
        startedAt = millis
        return true
    }

    /// - Returns: `true` when the hold has lasted long enough; the gesture then completes and the
    ///   detector resets (one unlock per gesture).
    public mutating func update(at millis: Int) -> Bool {
        guard let startedAt else { return false }
        guard millis - startedAt >= requiredMillis else { return false }
        self.startedAt = nil
        return true
    }

    /// Gesture ended/cancelled before completing.
    public mutating func cancel() {
        startedAt = nil
    }

    /// Progress `0...1`, for drawing a fill indicator.
    public func progress(at millis: Int) -> Double {
        guard let startedAt, requiredMillis > 0 else {
            return startedAt != nil && requiredMillis == 0 ? 1 : 0
        }
        return min(1, max(0, Double(millis - startedAt) / Double(requiredMillis)))
    }
}
