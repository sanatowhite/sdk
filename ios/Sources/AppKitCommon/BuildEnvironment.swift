import Foundation

/// The "is this a debug build?" question, answered at *runtime* rather than by
/// `#if DEBUG`.
///
/// Mirrors Android's `isDebuggableBuild()`: a library cannot read the consuming app's
/// compile-time `DEBUG` flag (Android can't see the host's `BuildConfig`, and a Swift
/// package's `#if DEBUG` describes how *the package* was compiled, not how the app was —
/// in a Debug configuration of the app every dependency is also Debug, so the naive
/// macro is usually right but silently wrong for a prebuilt/Release dependency graph).
/// So the runtime signal is the primary source and the compile flag is only a fallback.
public protocol BuildEnvironment {
    var isDebugBuild: Bool { get }
}

/// Default implementation: reads the real runtime signals, in priority order.
public struct RuntimeBuildEnvironment: BuildEnvironment {
    public let isDebugBuild: Bool

    public init(isDebugBuild: Bool) {
        self.isDebugBuild = isDebugBuild
    }

    /// Detects a development build from the bundle itself.
    ///
    /// 1. A `get-task-allow` entitlement (via the embedded provisioning profile, or a
    ///    simulator/xctest process) means "a debugger may attach" — the closest thing
    ///    Apple gives to Android's `FLAG_DEBUGGABLE`.
    /// 2. Otherwise fall back to the compile-time `DEBUG` flag of this module.
    ///
    /// A Mac Catalyst / macOS test host has no provisioning profile; step 1 is simply
    /// skipped there and the fallback applies.
    public static func makeCurrent(bundle: Bundle = .main) -> RuntimeBuildEnvironment {
        RuntimeBuildEnvironment(
            isDebugBuild: hasTaskAllowEntitlement(bundle: bundle) ?? compileTimeDebugFlag
        )
    }

    /// `nil` when there is no local signal at all (e.g. macOS host without a profile).
    static func hasTaskAllowEntitlement(bundle: Bundle) -> Bool? {
        // `#if DEBUG`-compiled test processes always get this variable injected.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        guard let profileURL = bundle.url(
            forResource: "embedded",
            withExtension: "mobileprovision"
        ) else {
            return nil
        }
        guard
            let data = try? Data(contentsOf: profileURL),
            let text = String(data: data, encoding: .isoLatin1)
        else {
            return nil
        }
        return text.contains("<key>get-task-allow</key>")
            && text.range(of: "<key>get-task-allow</key>\\s*<true\\s*/>", options: .regularExpression) != nil
    }

    /// The compile-time flag this *package* saw. Documented fallback only — never the
    /// primary answer (see the type's doc comment).
    static var compileTimeDebugFlag: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
