// swift-tools-version:6.4
import PackageDescription

// SanatoAppKit — the iOS mirror of this repository's Android SDK module graph.
//
// The target dependency list below is NOT free-form: `Tools/check-module-graph.swift`
// parses it (via `swift package dump-package`) and fails the build when a tier rule is
// violated. Read `README.md` ("模块映射" + "四层规则") before adding an edge.
//
// Deliberate platform choice: the deployment target is **iOS 27.0** — this scaffold only
// supports the current iOS release, mirroring how the Android half sets `targetSdk` to the
// newest API level instead of carrying a compat matrix.
//
// `swift-tools-version:6.4` buys the modern manifest API — the typed `.iOS(.v27)` platform
// below, and targets that no longer need `path:` boilerplate — **without** forcing the Swift 6
// language mode, because `swiftLanguageModes: [.v5]` is declared explicitly at the bottom of
// this file. Those two are independent in tools 6.x; the earlier 5.9 pin was only there
// because `.v27` did not exist yet, and it tied the two together.
//
// ⚠️ Do not delete `swiftLanguageModes: [.v5]` on its own. Flipping it to `.v6` turns on
// strict concurrency for 24 library targets and 24 test targets at once, which is a real
// migration (Sendable audits, actor isolation, `nonisolated` escape hatches) and needs its
// own change — not a manifest edit.
//
// `.macOS(.v13)` is here so the whole package compiles and `swift test`s on a macOS host
// without a simulator. Nothing in the library targets macOS as a product; every UIKit-specific
// code path is behind `#if canImport(UIKit)` with a minimal non-UIKit fallback.
let package = Package(
    name: "SanatoAppKit",
    platforms: [
        .iOS(.v27),
        .macOS(.v13),
    ],
    products: [
        // Tier 1 — capability layer. Zero feature/page knowledge, zero vendor SDKs.
        .library(name: "AppKitCommon", targets: ["AppKitCommon"]),
        .library(name: "AppKitInit", targets: ["AppKitInit"]),
        .library(name: "AppKitUI", targets: ["AppKitUI"]),
        .library(name: "AppKitNet", targets: ["AppKitNet"]),
        .library(name: "AppKitData", targets: ["AppKitData"]),
        .library(name: "AppKitTelemetry", targets: ["AppKitTelemetry"]),
        .library(name: "AppKitAuth", targets: ["AppKitAuth"]),
        .library(name: "AppKitFiles", targets: ["AppKitFiles"]),
        .library(name: "AppKitFlags", targets: ["AppKitFlags"]),
        .library(name: "AppKitI18n", targets: ["AppKitI18n"]),
        // Tier 0 — standalone `*Kit` SDKs. Zero internal dependencies (except
        // AppKitDownloadKit, the one reviewed exception — see ADR 0013).
        .library(name: "AppKitUpdateChecker", targets: ["AppKitUpdateChecker"]),
        .library(name: "AppKitLogKit", targets: ["AppKitLogKit"]),
        .library(name: "AppKitBackupKit", targets: ["AppKitBackupKit"]),
        .library(name: "AppKitDownloadKit", targets: ["AppKitDownloadKit"]),
        .library(name: "AppKitSafeModeKit", targets: ["AppKitSafeModeKit"]),
        .library(name: "AppKitPermissionKit", targets: ["AppKitPermissionKit"]),
        .library(name: "AppKitIntegrity", targets: ["AppKitIntegrity"]),
        // Tier 2 — standard pages.
        .library(name: "FeatureSettings", targets: ["FeatureSettings"]),
        .library(name: "FeatureFeedback", targets: ["FeatureFeedback"]),
        .library(name: "FeatureLicenses", targets: ["FeatureLicenses"]),
        .library(name: "FeatureUpdate", targets: ["FeatureUpdate"]),
        .library(name: "FeatureAuth", targets: ["FeatureAuth"]),
        // Tier 3 — bridges between two Tier-1 modules. Vended as products because a host that
        // wants "authenticated HTTP" or "network timings in telemetry" has to import the glue
        // (Android publishes the same two as `-hilt` artifacts). Nothing inside this package
        // depends on them: the host's composition root is their only consumer.
        .library(name: "AppKitAuthNetBridge", targets: ["AppKitAuthNetBridge"]),
        .library(name: "AppKitNetTelemetryBridge", targets: ["AppKitNetTelemetryBridge"]),
        .executable(name: "logkit-decrypt", targets: ["LogKitDecrypt"]),
    ],
    targets: [
        // ── Tier 1: capability ───────────────────────────────────────────────
        .target(name: "AppKitCommon"),
        .target(name: "AppKitInit"),
        .target(name: "AppKitUI", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitNet", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitData", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitTelemetry", dependencies: ["AppKitCommon", "AppKitInit"]),
        .target(name: "AppKitAuth", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitFiles", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitFlags", dependencies: ["AppKitCommon"]),
        .target(name: "AppKitI18n", dependencies: ["AppKitCommon"]),

        // ── Tier 0: standalone kits ──────────────────────────────────────────
        .target(name: "AppKitUpdateChecker"),
        .target(name: "AppKitLogKit"),
        .target(name: "AppKitBackupKit"),
        // The single reviewed exception to "a *Kit has zero internal dependencies"
        // (ADR 0013). Mirrored here on purpose so the module mapping stays 1:1 —
        // see ios/README.md's differences section for why iOS does not strictly
        // need the edge.
        .target(name: "AppKitDownloadKit", dependencies: ["AppKitCommon", "AppKitNet"]),
        .target(name: "AppKitSafeModeKit"),
        .target(name: "AppKitPermissionKit"),
        .target(name: "AppKitIntegrity"),

        // ── Tier 2: standard pages ───────────────────────────────────────────
        .target(
            name: "FeatureSettings",
            dependencies: ["AppKitCommon", "AppKitData", "AppKitUI"]
        ),
        .target(
            name: "FeatureFeedback",
            dependencies: ["AppKitCommon", "AppKitTelemetry", "AppKitUI"]
        ),
        .target(name: "FeatureLicenses", dependencies: ["AppKitUI"]),
        .target(
            name: "FeatureUpdate",
            dependencies: ["AppKitUI", "AppKitUpdateChecker"]
        ),
        .target(
            name: "FeatureAuth",
            dependencies: ["AppKitAuth", "AppKitCommon", "AppKitUI"]
        ),

        // ── Tier 3: bridges ──────────────────────────────────────────────────
        // Each bridge knows exactly its own two Tier-1 sides and nothing else. No Tier-1 or
        // Tier-2 target may depend on one of these: that edge is what would silently make
        // `AppKitNet` (or `AppKitTelemetry`) know about auth/analytics.
        .target(
            name: "AppKitAuthNetBridge",
            dependencies: ["AppKitAuth", "AppKitNet"]
        ),
        .target(
            name: "AppKitNetTelemetryBridge",
            dependencies: ["AppKitNet", "AppKitTelemetry"]
        ),

        // ── Tooling (not part of the SDK surface) ────────────────────────────
        // The offline decrypt CLI — the iOS counterpart of `tools/logkit-decrypt`. An executable
        // target has no test target (it is asserted by actually running it, per README's steps)
        // and no library may depend on it; both rules live in check-module-graph.swift.
        .executableTarget(name: "LogKitDecrypt", dependencies: ["AppKitLogKit"]),

        // ── Tests: one XCTest target per library target ──────────────────────
        .testTarget(name: "AppKitCommonTests", dependencies: ["AppKitCommon"]),
        .testTarget(name: "AppKitInitTests", dependencies: ["AppKitInit"]),
        .testTarget(name: "AppKitUITests", dependencies: ["AppKitUI", "AppKitCommon"]),
        .testTarget(name: "AppKitNetTests", dependencies: ["AppKitNet"]),
        .testTarget(name: "AppKitDataTests", dependencies: ["AppKitData"]),
        .testTarget(name: "AppKitTelemetryTests", dependencies: ["AppKitTelemetry"]),
        .testTarget(name: "AppKitAuthTests", dependencies: ["AppKitAuth"]),
        .testTarget(name: "AppKitFilesTests", dependencies: ["AppKitFiles"]),
        .testTarget(name: "AppKitFlagsTests", dependencies: ["AppKitFlags"]),
        .testTarget(name: "AppKitI18nTests", dependencies: ["AppKitI18n"]),
        .testTarget(name: "AppKitUpdateCheckerTests", dependencies: ["AppKitUpdateChecker"]),
        .testTarget(name: "AppKitLogKitTests", dependencies: ["AppKitLogKit"]),
        .testTarget(name: "AppKitBackupKitTests", dependencies: ["AppKitBackupKit"]),
        .testTarget(name: "AppKitDownloadKitTests", dependencies: ["AppKitDownloadKit"]),
        .testTarget(name: "AppKitSafeModeKitTests", dependencies: ["AppKitSafeModeKit"]),
        .testTarget(name: "AppKitPermissionKitTests", dependencies: ["AppKitPermissionKit"]),
        .testTarget(name: "AppKitIntegrityTests", dependencies: ["AppKitIntegrity"]),
        .testTarget(name: "FeatureSettingsTests", dependencies: ["FeatureSettings", "AppKitCommon", "AppKitData"]),
        .testTarget(name: "FeatureFeedbackTests", dependencies: ["FeatureFeedback", "AppKitTelemetry"]),
        .testTarget(name: "FeatureLicensesTests", dependencies: ["FeatureLicenses"]),
        .testTarget(name: "FeatureUpdateTests", dependencies: ["FeatureUpdate", "AppKitUpdateChecker"]),
        .testTarget(name: "FeatureAuthTests", dependencies: ["FeatureAuth", "AppKitAuth"]),
        .testTarget(
            name: "AppKitAuthNetBridgeTests",
            dependencies: ["AppKitAuthNetBridge", "AppKitAuth", "AppKitNet"]
        ),
        .testTarget(
            name: "AppKitNetTelemetryBridgeTests",
            dependencies: ["AppKitNetTelemetryBridge", "AppKitNet", "AppKitTelemetry"]
        ),
    ],
    // Pinned to the Swift 5 language mode on purpose — see the comment at the top of this file.
    // Tools 6.x lets the manifest be modern while the sources stay in the semantics they were
    // written for; the strict-concurrency migration is a separate change.
    swiftLanguageModes: [.v5]
)
