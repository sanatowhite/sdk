import Foundation

/// The five permissions a Plaud-style app asks for — the iOS mirror of Android `:permissionkit`'s
/// `PermissionKind`.
///
/// Each kind is named after the *capability* the user is granting, not after the framework that
/// implements it, so the same list survives an API rewrite (Photos → PHPicker, ATT → whatever
/// replaces it). The mapping from a kind to the framework call lives in `SystemPermissionGateway`
/// and nowhere else.
public enum PermissionKind: String, CaseIterable, Sendable {
    case camera
    case microphone
    case photos
    /// Local notifications (`UNUserNotificationCenter`), not push. The push *entitlement* is a
    /// build-time capability, not something a prompt can grant.
    case notifications
    /// App Tracking Transparency (`ATTrackingManager`). iOS-only: on macOS and in any build that
    /// does not link `AppTrackingTransparency` this kind reports `.unsupported`.
    case tracking

    /// The `Info.plist` key a host **must** ship for this kind, or `nil` when the kind needs none.
    ///
    /// This is here because a missing usage description is not a soft failure: iOS terminates the
    /// process the moment the app touches the protected resource (`NSCameraUsageDescription`
    /// missing → SIGABRT, crash reporter says `TCC`), and the crash only shows up on a device, in
    /// the one build configuration nobody smoke-tested. A host can therefore assert its plist is
    /// complete with `PermissionKind.missingUsageDescriptionKeys { key in ... }` during startup or
    /// in its own tests, instead of discovering it from a TestFlight crash.
    ///
    /// `notifications` is the one kind with no key: `UNUserNotificationCenter` reads no usage
    /// description. Returning `nil` (rather than inventing a plausible-looking key) is what keeps
    /// `requiredUsageDescriptionKeys` honest.
    public var usageDescriptionKey: String? {
        switch self {
        case .camera:
            return "NSCameraUsageDescription"
        case .microphone:
            return "NSMicrophoneUsageDescription"
        case .photos:
            return "NSPhotoLibraryUsageDescription"
        case .notifications:
            return nil
        case .tracking:
            return "NSUserTrackingUsageDescription"
        }
    }

    /// Every usage description key this SDK knows about, in declaration order, without duplicates.
    ///
    /// A host that ships all of these can prompt for any kind without a `TCC` termination. It is
    /// intentionally **not** a "copy this into your plist" convenience: the *string value* has to
    /// be the host's own wording, and Apple rejects copy-pasted boilerplate.
    public static var requiredUsageDescriptionKeys: [String] {
        allCases.compactMap(\.usageDescriptionKey)
    }

    /// The keys from `requiredUsageDescriptionKeys` that the given lookup cannot find.
    ///
    /// Pure and synchronous on purpose: the caller decides what "exists" means, so this works in
    /// tests, in a launch-time assertion, and against a plist that has not been written yet.
    ///
    /// ```swift
    /// let missing = PermissionKind.missingUsageDescriptionKeys { key in
    ///     Bundle.main.object(forInfoDictionaryKey: key) != nil
    /// }
    /// precondition(missing.isEmpty, "missing Info.plist usage descriptions: \(missing)")
    /// ```
    public static func missingUsageDescriptionKeys(exists: (String) -> Bool) -> [String] {
        requiredUsageDescriptionKeys.filter { !exists($0) }
    }

    /// `missingUsageDescriptionKeys(exists:)` against a bundle's `Info.plist`.
    public static func missingUsageDescriptionKeys(in bundle: Bundle = .main) -> [String] {
        missingUsageDescriptionKeys { key in
            bundle.object(forInfoDictionaryKey: key) != nil
        }
    }
}
