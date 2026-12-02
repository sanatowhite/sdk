// swift-tools-version:5.9
import PackageDescription

// The demo app. Deliberately a **separate package** from the SDK package at the repository root:
//
//  - it is not part of the SDK, so it must not appear in the root `Package.swift` (the graph script
//    there would have to allow an app target that pulls in every feature module at once, and that
//    edge list is exactly what the SDK is trying to stay free of);
//  - depending on `../..` by path is enough to consume the real library targets, so the demo exercises
//    shipped code rather than a copy.
//
// Every published product is listed below on purpose: the demo's job is to prove that *all* of them
// can be consumed by a host, so a module that cannot be imported here is a finding, not an
// inconvenience to route around.
//
// Build + run: see `docs/ios-architecture.md`'s "跑一下 demo" section and `run-demo.sh` next to this file.
let package = Package(
    name: "SanatoDemo",
    platforms: [.iOS("27.0")],
    dependencies: [
        // The identity of a path dependency defaults to the directory name of the package root
        // ("restructure-by-module" here, "sdk" in the real checkout), so name it explicitly —
        // otherwise every `.product(package:)` below has to hard-code a directory name.
        // `../..` because this package lives at `demo/ios/` and the SDK's manifest is at the
        // repository root.
        .package(name: "SanatoAppKit", path: "../.."),
    ],
    targets: [
        .executableTarget(
            name: "SanatoDemo",
            dependencies: [
                // Tier 1 — capability
                .product(name: "AppKitCommon", package: "SanatoAppKit"),
                .product(name: "AppKitInit", package: "SanatoAppKit"),
                .product(name: "AppKitUI", package: "SanatoAppKit"),
                .product(name: "AppKitNet", package: "SanatoAppKit"),
                .product(name: "AppKitData", package: "SanatoAppKit"),
                .product(name: "AppKitTelemetry", package: "SanatoAppKit"),
                .product(name: "AppKitAuth", package: "SanatoAppKit"),
                .product(name: "AppKitFiles", package: "SanatoAppKit"),
                .product(name: "AppKitFlags", package: "SanatoAppKit"),
                .product(name: "AppKitI18n", package: "SanatoAppKit"),
                // Tier 0 — standalone kits
                .product(name: "AppKitUpdateChecker", package: "SanatoAppKit"),
                .product(name: "AppKitLogKit", package: "SanatoAppKit"),
                .product(name: "AppKitBackupKit", package: "SanatoAppKit"),
                .product(name: "AppKitDownloadKit", package: "SanatoAppKit"),
                .product(name: "AppKitSafeModeKit", package: "SanatoAppKit"),
                .product(name: "AppKitPermissionKit", package: "SanatoAppKit"),
                .product(name: "AppKitIntegrity", package: "SanatoAppKit"),
                // Tier 2 — screens
                .product(name: "FeatureSettings", package: "SanatoAppKit"),
                .product(name: "FeatureFeedback", package: "SanatoAppKit"),
                .product(name: "FeatureLicenses", package: "SanatoAppKit"),
                .product(name: "FeatureUpdate", package: "SanatoAppKit"),
                .product(name: "FeatureAuth", package: "SanatoAppKit"),
                // Tier 3 — bridges (only a host's composition root may import these)
                .product(name: "AppKitAuthNetBridge", package: "SanatoAppKit"),
                .product(name: "AppKitNetTelemetryBridge", package: "SanatoAppKit"),
            ]
        ),
    ]
)
