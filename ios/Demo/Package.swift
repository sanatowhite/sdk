// swift-tools-version:5.9
import PackageDescription

// The demo app. Deliberately a **separate package** from `ios/`:
//
//  - it is not part of the SDK, so it must not appear in `ios/Package.swift` (the graph script
//    there would have to allow an app target that pulls in every feature module at once, and that
//    edge list is exactly what the SDK is trying to stay free of);
//  - depending on `..` by path is enough to consume the real library targets, so the demo exercises
//    shipped code rather than a copy.
//
// Build + run: see `ios/README.md`'s "跑一下 demo" section.
let package = Package(
    name: "SanatoDemo",
    platforms: [.iOS("27.0")],
    dependencies: [
        // The identity of a path dependency defaults to the directory name ("ios"), so name it
        // explicitly — otherwise every `.product(package:)` below has to say "ios".
        .package(name: "SanatoAppKit", path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "SanatoDemo",
            dependencies: [
                .product(name: "AppKitCommon", package: "SanatoAppKit"),
                .product(name: "AppKitUI", package: "SanatoAppKit"),
                .product(name: "AppKitData", package: "SanatoAppKit"),
                .product(name: "AppKitNet", package: "SanatoAppKit"),
                .product(name: "AppKitTelemetry", package: "SanatoAppKit"),
                .product(name: "AppKitLogKit", package: "SanatoAppKit"),
                .product(name: "AppKitBackupKit", package: "SanatoAppKit"),
                .product(name: "AppKitDownloadKit", package: "SanatoAppKit"),
                .product(name: "AppKitUpdateChecker", package: "SanatoAppKit"),
                .product(name: "FeatureSettings", package: "SanatoAppKit"),
                .product(name: "FeatureAuth", package: "SanatoAppKit"),
                .product(name: "FeatureLicenses", package: "SanatoAppKit"),
            ]
        ),
    ]
)
