import Foundation

/// Safe mode's process-global entry point.
///
/// A singleton because the state it owns genuinely is process-global — one lock, one decoy,
/// one setting (Android's `SafeMode` object makes exactly the same call). The singleton holds no
/// I/O: settings live behind `SafeModeSettingsStore`, the lock state is pure, the presenter and
/// authenticator are injected by the composition root.
///
/// **What iOS cannot do, stated once so nobody re-asks:** the launcher icon cannot be changed at
/// runtime. There is no `activity-alias` equivalent. If you need the icon itself to be a decoy,
/// that is a second app target, not a feature of this module.
@MainActor
public final class SafeMode {
    public static let shared = SafeMode()

    private let settings: any SafeModeSettingsStore
    private var lockState: SafeModeLockState
    private var presenter: (any SafeModeScenePresenter)?
    private var authenticator: (any SafeModeAuthenticator)?
    private var config: SafeModeConfig
    private var keepAlive = false

    public init(
        settings: any SafeModeSettingsStore = UserDefaultsSafeModeSettingsStore(),
        config: SafeModeConfig = .default
    ) {
        self.settings = settings
        self.config = config
        self.lockState = SafeModeLockState(graceMillis: { 0 })
    }

    /// Wires the process-global state. Call once, from the composition root, **before** the first
    /// scene is built — otherwise the first frame could show the real UI.
    public func install(
        presenter: any SafeModeScenePresenter,
        authenticator: any SafeModeAuthenticator,
        config: SafeModeConfig? = nil
    ) {
        self.presenter = presenter
        self.authenticator = authenticator
        if let config { self.config = config }
        self.lockState = SafeModeLockState(
            graceMillis: { [weak self] in self?.effectiveConfig.gracePeriodMillis ?? 0 }
        )
        if isEnabled {
            // Enabled means "locked after every cold start" — the decoy is the entry point.
            lockState.lockNow()
            presenter.showDecoy(effectiveConfig)
        }
    }

    public var effectiveConfig: SafeModeConfig {
        SafeModeConfig(
            decoyURL: config.decoyURL,
            holdDurationMillis: settings.holdDurationMillis ?? config.holdDurationMillis,
            gracePeriodMillis: settings.gracePeriodMillis ?? config.gracePeriodMillis,
            lockOnScreenOff: settings.lockOnScreenOff ?? config.lockOnScreenOff,
            keepAliveWhile: config.keepAliveWhile
        )
    }

    // MARK: - Settings

    public var isEnabled: Bool {
        get { settings.isEnabled }
        set {
            settings.isEnabled = newValue
            if newValue {
                lockState.lockNow()
                presenter?.showDecoy(effectiveConfig)
            } else {
                lockState.unlock()
                presenter?.showRealContent()
            }
        }
    }

    public var holdDurationMillis: Int {
        get { settings.holdDurationMillis ?? config.holdDurationMillis }
        set { settings.holdDurationMillis = newValue }
    }

    public var gracePeriodMillis: Int {
        get { settings.gracePeriodMillis ?? config.gracePeriodMillis }
        set { settings.gracePeriodMillis = newValue }
    }

    public var isLockOnScreenOff: Bool {
        get { settings.lockOnScreenOff ?? config.lockOnScreenOff }
        set { settings.lockOnScreenOff = newValue }
    }

    public var isLocked: Bool { lockState.isLocked }

    // MARK: - Unlock

    /// The end of a completed hold gesture: verify the device owner, then unlock.
    ///
    /// Returns `true` when the app is now unlocked. Safe mode being disabled short-circuits to
    /// `true` — callers should not have to check `isEnabled` before asking.
    @discardableResult
    public func requestUnlock(reason: String = "Unlock app") async -> Bool {
        guard isEnabled else { return true }
        guard let authenticator, authenticator.canAuthenticate else { return false }
        lockState.beginAuthentication()
        let result = await authenticator.authenticate(reason: reason)
        lockState.endAuthentication()
        switch result {
        case .succeeded:
            lockState.unlock()
            presenter?.showRealContent()
            return true
        case .failed, .cancelled, .unavailable:
            return false
        }
    }

    // MARK: - Lifecycle

    public func onSceneBackgrounded() {
        guard isEnabled else { return }
        if effectiveConfig.keepAliveWhile() {
            keepAlive = true
            lockState.postponeBackground()
            return
        }
        keepAlive = false
        if lockState.onAppBackgrounded() {
            presenter?.showDecoy(effectiveConfig)
        }
    }

    public func onSceneForegrounded() {
        guard isEnabled else { return }
        if keepAlive {
            lockState.cancelPostponedBackground()
            return
        }
        if lockState.onAppForegrounded() {
            presenter?.showDecoy(effectiveConfig)
        }
    }

    public func onSceneResumed() {
        lockState.onSceneResumed()
    }

    /// The host's keep-alive condition turned false — apply the pending lock now.
    public func onKeepAliveEnded() {
        guard isEnabled, keepAlive else { return }
        keepAlive = false
        if lockState.onKeepAliveEnded() {
            presenter?.showDecoy(effectiveConfig)
        }
    }

    public func onScreenOff() {
        guard isEnabled, isLockOnScreenOff else { return }
        if lockState.onScreenOff(lockImmediately: true) {
            presenter?.showDecoy(effectiveConfig)
        }
    }

    /// A share sheet / external player is about to take the app out of the foreground; the return
    /// trip must not be counted as "the user left".
    public func allowExternalTrip() {
        lockState.allowExternalTrip()
    }

    /// Convenience for a screenshot/app-switcher privacy overlay: hide the real content while
    /// locked even if the decoy has not been presented yet.
    public var shouldMaskRealContent: Bool { isEnabled && lockState.isLocked }

    // MARK: - Copy

    /// Ready-made explanation string for the host's settings screen.
    public var enableExplanation: String {
        let seconds = String(format: "%.1f", Double(effectiveConfig.holdDurationMillis) / 1000)
        return "When enabled, the app opens to a web page instead of your content. "
            + "Pull down and hold for \(seconds)s, then verify with your device passcode or biometrics, "
            + "to reach the real app. Leaving the app locks it again"
            + (effectiveConfig.gracePeriodMillis == 0
                ? "."
                : " after \(effectiveConfig.gracePeriodMillis / 1000)s.")
    }
}
