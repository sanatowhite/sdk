import Foundation

#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Result of asking the OS to verify the device owner.
public enum SafeModeAuthResult: Equatable {
    case succeeded
    case failed(String)
    case cancelled
    case unavailable(String)
}

/// Verifies the device owner — the iOS counterpart of Android's `BiometricPrompt` +
/// `KeyguardManager` pair.
///
/// On Apple platforms this is one API (`LAContext.evaluatePolicy`), which already falls back to
/// the passcode when biometrics are unavailable. That is why there is no `canAuthenticate` +
/// `hasDeviceCredential` distinction here: `LocalAuthentication` owns both questions.
public protocol SafeModeAuthenticator: AnyObject {
    var canAuthenticate: Bool { get }
    nonisolated(nonsending) func authenticate(reason: String) async -> SafeModeAuthResult
}

#if canImport(LocalAuthentication)
public final class LocalAuthenticationSafeModeAuthenticator: SafeModeAuthenticator {
    private let policy: LAPolicy

    public init(policy: LAPolicy = .deviceOwnerAuthentication) {
        self.policy = policy
    }

    public var canAuthenticate: Bool {
        LAContext().canEvaluatePolicy(policy, error: nil)
    }

    public func authenticate(reason: String) async -> SafeModeAuthResult {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error) else {
            return .unavailable(error?.localizedDescription ?? "device authentication unavailable")
        }
        do {
            let ok = try await context.evaluatePolicy(policy, localizedReason: reason)
            return ok ? .succeeded : .failed("device authentication failed")
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel, .userFallback:
                return .cancelled
            default:
                return .failed(laError.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
#else
/// Fallback for a host without `LocalAuthentication` — refuses rather than pretending.
public final class LocalAuthenticationSafeModeAuthenticator: SafeModeAuthenticator {
    public init() {}
    public var canAuthenticate: Bool { false }
    public func authenticate(reason: String) async -> SafeModeAuthResult {
        .unavailable("LocalAuthentication is unavailable on this platform")
    }
}
#endif

/// Always-succeeds authenticator. **For tests and simulator workflows only** — a host that ships
/// this has no lock at all.
public final class AlwaysSucceedingAuthenticator: SafeModeAuthenticator {
    public init() {}
    public var canAuthenticate: Bool { true }
    public func authenticate(reason: String) async -> SafeModeAuthResult { .succeeded }
}
