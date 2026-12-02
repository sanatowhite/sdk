import Foundation

/// What the app should do next about one permission. Produced only by the pure state machine
/// `PermissionDecision`; executed only by `PermissionCoordinator`.
///
/// The four cases exist because the four situations need *different UI*, and conflating any two of
/// them is the bug this module prevents:
///
/// | action | means | host shows |
/// |---|---|---|
/// | `.request` | the OS will present its dialog right now | the prompt, nothing else |
/// | `.showRationaleThenRequest` | the OS will present its dialog, but this is a re-ask | explain why first, then prompt |
/// | `.openSettings` | the dialog will **never** appear again | a "go to Settings" explainer + button |
/// | `.doNothing` | nothing to do (already granted, or not actionable) | nothing |
public enum PermissionAction: String, CaseIterable, Sendable {
    case request
    case showRationaleThenRequest
    case openSettings
    case doNothing
}
