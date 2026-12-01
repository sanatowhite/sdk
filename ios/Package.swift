// swift-tools-version:5.9
import PackageDescription

// SanatoAppKit — the iOS mirror of this repository's Android SDK module graph.
//
// The target dependency list below is NOT free-form: `Tools/check-module-graph.swift`
// parses it (via `swift package dump-package`) and fails the build when a tier rule is
// violated. Read `README.md` ("模块映射" + "四层规则") before adding an edge.
//
// Deliberate platform choice: `.macOS(.v13)` is here so the whole package compiles and
// `swift test`s on a macOS host with only Command Line Tools installed (no full Xcode,
// no simulator). Nothing in the library targets macOS as a product; every UIKit-specific
// code path is behind `#if canImport(UIKit)` with a minimal non-UIKit fallback.
let package = Package(
    name: "SanatoAppKit",
    platforms: [
        .iOS(.v16),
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
        // Tier 0 — standalone `*Kit` SDKs. Zero internal dependencies (except
        // AppKitDownloadKit, the one reviewed exception — see ADR 0013).
        .library(name: "AppKitUpdateChecker", targets: ["AppKitUpdateChecker"]),
        .library(name: "AppKitLogKit", targets: ["AppKitLogKit"]),
        .library(name: "AppKitBackupKit", targets: ["AppKitBackupKit"]),
        .library(name: "AppKitDownloadKit", targets: ["AppKitDownloadKit"]),
        .library(name: "AppKitSafeModeKit", targets: ["AppKitSafeModeKit"]),
        // Tier 2 — standard pages.
        .library(name: "FeatureSettings", targets: ["FeatureSettings"]),
        .library(name: "FeatureFeedback", targets: ["FeatureFeedback"]),
        .library(name: "FeatureLicenses", targets: ["FeatureLicenses"]),
        .library(name: "FeatureUpdate", targets: ["FeatureUpdate"]),
        .library(name: "FeatureAuth", targets: ["FeatureAuth"]),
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

        // ── Tests: one XCTest target per library target ──────────────────────
        .testTarget(name: "AppKitCommonTests", dependencies: ["AppKitCommon"]),
        .testTarget(name: "AppKitInitTests", dependencies: ["AppKitInit"]),
        .testTarget(name: "AppKitUITests", dependencies: ["AppKitUI", "AppKitCommon"]),
        .testTarget(name: "AppKitNetTests", dependencies: ["AppKitNet"]),
        .testTarget(name: "AppKitDataTests", dependencies: ["AppKitData"]),
        .testTarget(name: "AppKitTelemetryTests", dependencies: ["AppKitTelemetry"]),
        .testTarget(name: "AppKitAuthTests", dependencies: ["AppKitAuth"]),
        .testTarget(name: "AppKitUpdateCheckerTests", dependencies: ["AppKitUpdateChecker"]),
        .testTarget(name: "AppKitLogKitTests", dependencies: ["AppKitLogKit"]),
        .testTarget(name: "AppKitBackupKitTests", dependencies: ["AppKitBackupKit"]),
        .testTarget(name: "AppKitDownloadKitTests", dependencies: ["AppKitDownloadKit"]),
        .testTarget(name: "AppKitSafeModeKitTests", dependencies: ["AppKitSafeModeKit"]),
        .testTarget(name: "FeatureSettingsTests", dependencies: ["FeatureSettings", "AppKitCommon", "AppKitData"]),
        .testTarget(name: "FeatureFeedbackTests", dependencies: ["FeatureFeedback", "AppKitTelemetry"]),
        .testTarget(name: "FeatureLicensesTests", dependencies: ["FeatureLicenses"]),
        .testTarget(name: "FeatureUpdateTests", dependencies: ["FeatureUpdate", "AppKitUpdateChecker"]),
        .testTarget(name: "FeatureAuthTests", dependencies: ["FeatureAuth", "AppKitAuth"]),
    ]
)
