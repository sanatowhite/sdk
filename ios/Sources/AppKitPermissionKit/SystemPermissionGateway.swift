import Foundation

#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(Photos)
import Photos
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The real gateway: the one place in this package that talks to AVFoundation, Photos,
/// UserNotifications and App Tracking Transparency.
///
/// Every platform import sits behind `#if canImport(...)`, so the whole package still builds on a
/// macOS host (`swift build` / `swift test`), where the pieces a platform does not have report
/// `.unsupported` instead of failing to compile. `.tracking` is the concrete example: ATT exists on
/// iOS only.
///
/// The framework calls themselves are **not** unit-tested — they cannot be, on a host that has no
/// camera, no photo library and no ATT prompt. What *is* tested is every pure decision this type
/// makes (`canAskAgain(for:)`, `afterPrompt(_:)`); the framework mapping is covered by the
/// simulator recipe in `ios/Docs/modules/AppKitPermissionKit.md`.
public final class SystemPermissionGateway: PermissionGateway {
    public init() {}

    // MARK: - PermissionGateway

    public func status(_ kind: PermissionKind) async -> PermissionStatus {
        switch kind {
        case .camera:
            return Self.cameraStatus()
        case .microphone:
            return Self.microphoneStatus()
        case .photos:
            return Self.photosStatus()
        case .notifications:
            return await Self.notificationStatus()
        case .tracking:
            return Self.trackingStatus()
        }
    }

    public func request(_ kind: PermissionKind) async -> PermissionStatus {
        let answered: PermissionStatus
        switch kind {
        case .camera:
            answered = await Self.requestCamera()
        case .microphone:
            answered = await Self.requestMicrophone()
        case .photos:
            answered = await Self.requestPhotos()
        case .notifications:
            answered = await Self.requestNotifications()
        case .tracking:
            answered = await Self.requestTracking()
        }
        return Self.afterPrompt(answered)
    }

    public func canAskAgain(_ kind: PermissionKind) async -> Bool {
        Self.canAskAgain(for: await status(kind))
    }

    public func openSettings() async -> Bool {
        #if canImport(UIKit)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // `UIApplication.shared.open` is main-actor isolated; the continuation is resumed from
            // the completion handler, so the gateway itself stays usable from any task.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UIApplication.shared.open(url, options: [:]) { opened in
                        continuation.resume(returning: opened)
                    }
                }
            }
        }
        #elseif canImport(AppKit)
        // macOS has no per-app privacy deep link, only the Privacy pane. Kept rather than returning
        // `false` so a macOS host (and the Demo) at least lands somewhere useful.
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") else {
            return false
        }
        return NSWorkspace.shared.open(url)
        #else
        return false
        #endif
    }

    // MARK: - Pure policy (tested on macOS)

    /// Whether a system prompt can still be shown for this status.
    ///
    /// On iOS the answer is exactly `status == .notDetermined`: once a prompt has been answered —
    /// granted *or* denied — the OS will not present it again for that install. This is precisely
    /// the gap that has no Android equivalent (`shouldShowRequestPermissionRationale` can say
    /// "askable denial"); see the module doc's Android-difference table. A gateway that tracks its
    /// own pre-prompt state can return `true` for a denial and unlock
    /// `PermissionAction.showRationaleThenRequest`.
    public static func canAskAgain(for status: PermissionStatus) -> Bool {
        status == .notDetermined
    }

    /// The status to report after the prompt was answered.
    ///
    /// A `denied` **answer** is permanent on iOS: the user will not be asked again for this install,
    /// so reporting a plain `.denied` would invite the host to retry a prompt that can never appear.
    /// `.deniedPermanently` makes `ensure` return `.permanentlyDenied` and the host offer Settings.
    ///
    /// Everything else is passed through — `.limited` in particular, which is the whole point of
    /// not collapsing Photos' "selected photos" into a grant.
    public static func afterPrompt(_ status: PermissionStatus) -> PermissionStatus {
        status == .denied ? .deniedPermanently : status
    }

    // MARK: - Camera / microphone (AVFoundation)

    static func cameraStatus() -> PermissionStatus {
        #if canImport(AVFoundation)
        return map(AVCaptureDevice.authorizationStatus(for: .video))
        #else
        return .unsupported
        #endif
    }

    static func microphoneStatus() -> PermissionStatus {
        #if canImport(AVFoundation)
        return map(AVCaptureDevice.authorizationStatus(for: .audio))
        #else
        return .unsupported
        #endif
    }

    static func requestCamera() async -> PermissionStatus {
        #if canImport(AVFoundation)
        _ = await AVCaptureDevice.requestAccess(for: .video)
        // Re-read instead of trusting the Bool: the Bool cannot express `.restricted`.
        return cameraStatus()
        #else
        return .unsupported
        #endif
    }

    static func requestMicrophone() async -> PermissionStatus {
        #if canImport(AVFoundation)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        return microphoneStatus()
        #else
        return .unsupported
        #endif
    }

    #if canImport(AVFoundation)
    static func map(_ status: AVAuthorizationStatus) -> PermissionStatus {
        switch status {
        case .authorized:
            return .granted
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }
    #endif

    // MARK: - Photos (Photos)

    static func photosStatus() -> PermissionStatus {
        #if canImport(Photos)
        return map(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        #else
        return .unsupported
        #endif
    }

    static func requestPhotos() async -> PermissionStatus {
        #if canImport(Photos)
        return map(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
        #else
        return .unsupported
        #endif
    }

    #if canImport(Photos)
    static func map(_ status: PHAuthorizationStatus) -> PermissionStatus {
        switch status {
        case .authorized:
            return .granted
        case .limited:
            // Never collapse this into `.granted`: `.limited` means the host may only touch the
            // assets the user hand-picked, and a host that thinks otherwise shows an empty library.
            return .limited
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }
    #endif

    // MARK: - Notifications (UserNotifications)

    static func notificationStatus() async -> PermissionStatus {
        #if canImport(UserNotifications)
        return map(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
        #else
        return .unsupported
        #endif
    }

    static func requestNotifications() async -> PermissionStatus {
        #if canImport(UserNotifications)
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        // Read the settings back instead of using the Bool: a *provisional* grant answers `true`
        // while meaning "quiet notifications", which is `.limited`, and only the settings say so.
        return map(await center.notificationSettings().authorizationStatus)
        #else
        return .unsupported
        #endif
    }

    #if canImport(UserNotifications)
    static func map(_ status: UNAuthorizationStatus) -> PermissionStatus {
        switch status {
        case .authorized:
            return .granted
        case .provisional, .ephemeral:
            // Delivered quietly / limited to this session: allowed, but not a full grant.
            return .limited
        case .denied:
            return .denied
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }
    #endif

    // MARK: - App Tracking Transparency (iOS only)

    static func trackingStatus() -> PermissionStatus {
        #if canImport(AppTrackingTransparency)
        return map(ATTrackingManager.trackingAuthorizationStatus)
        #else
        // No ATT on this platform: there is nothing to grant, so nothing may be prompted.
        return .unsupported
        #endif
    }

    static func requestTracking() async -> PermissionStatus {
        #if canImport(AppTrackingTransparency)
        return map(await ATTrackingManager.requestTrackingAuthorization())
        #else
        return .unsupported
        #endif
    }

    #if canImport(AppTrackingTransparency)
    static func map(_ status: ATTrackingManager.AuthorizationStatus) -> PermissionStatus {
        switch status {
        case .authorized:
            return .granted
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .notDetermined:
            return .notDetermined
        @unknown default:
            return .denied
        }
    }
    #endif
}
