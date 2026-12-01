import AppKitCommon
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Builds the `FeedbackMail` value from a draft.
///
/// Pure on purpose: the subject/body composition is the part a support engineer reads, and it is the
/// part that silently rots (a version stamp that stops being included, a device line that drifts out of
/// sync with the Android one). Both platforms emit the same four lines — app, git SHA, device, OS —
/// because a bug report from either store should be answerable without asking the user anything.
public enum FeedbackMailBuilder {
    public static func mail(
        draft: FeedbackDraft,
        buildInfo: AppBuildInfo,
        recipient: String,
        attachments: [FeedbackAttachment] = [],
        device: String = DeviceInfoProvider.currentDeviceDescription,
        os: String = DeviceInfoProvider.currentOSDescription
    ) -> FeedbackMail {
        FeedbackMail(
            recipient: recipient,
            subject: subject(buildInfo: buildInfo),
            body: body(draft: draft, buildInfo: buildInfo, device: device, os: os),
            // Attachments only travel with the message while the user opted in — the draft already owns
            // that decision, and a caller that ignores it would ship logs nobody agreed to send.
            attachments: draft.includeDiagnostics ? attachments : []
        )
    }

    public static func subject(buildInfo: AppBuildInfo) -> String {
        let name = buildInfo.appName.isEmpty ? buildInfo.bundleIdentifier : buildInfo.appName
        let sha = buildInfo.gitSHA.isEmpty ? "unknown" : buildInfo.gitSHA
        return "Feedback — \(name) \(buildInfo.versionName) (\(sha))"
    }

    public static func body(
        draft: FeedbackDraft,
        buildInfo: AppBuildInfo,
        device: String = DeviceInfoProvider.currentDeviceDescription,
        os: String = DeviceInfoProvider.currentOSDescription
    ) -> String {
        // `payload` (not `message`) so the body respects the same length clamp the character counter
        // showed the user.
        draft.payload + "\n\n" + DeviceInfoProvider.snapshot(buildInfo: buildInfo, device: device, os: os)
    }
}

/// The environment lines appended to every feedback mail.
public enum DeviceInfoProvider {
    public static func snapshot(
        buildInfo: AppBuildInfo,
        device: String = currentDeviceDescription,
        os: String = currentOSDescription
    ) -> String {
        [
            "App: \(buildInfo.bundleIdentifier) \(buildInfo.versionName) (\(buildInfo.buildNumber))",
            "Git SHA: \(buildInfo.gitSHA.isEmpty ? "unknown" : buildInfo.gitSHA)",
            "Device: \(device)",
            "OS: \(os)",
        ].joined(separator: "\n")
    }

    /// `"iPhone"`/`"iPad"`/`"Mac"`-ish. Read through `#if canImport(UIKit)` so this file stays compilable
    /// on a macOS host, where `UIDevice` does not exist.
    public static var currentDeviceDescription: String {
        #if canImport(UIKit)
        return UIDevice.current.model
        #elseif canImport(AppKit)
        return "Mac"
        #else
        return "unknown"
        #endif
    }

    /// `"Version 27.0 (Build 24A1)"` — the exact string a support engineer needs, from `ProcessInfo`
    /// rather than a hand-rolled lookup.
    public static var currentOSDescription: String {
        ProcessInfo.processInfo.operatingSystemVersionString
    }
}
