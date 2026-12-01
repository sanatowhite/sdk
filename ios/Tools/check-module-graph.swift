#!/usr/bin/env swift
//
// check-module-graph.swift — the iOS counterpart of this repo's Gradle `verifyModuleGraph`.
//
// Usage (from `ios/`):
//     swift Tools/check-module-graph.swift            # exits 0 when the graph is legal
//     swift Tools/check-module-graph.swift --verbose  # also prints the resolved edge list
//
// It reads `Package.swift` the same way SwiftPM does — by asking SwiftPM
// (`swift package dump-package`), not by regex-matching the manifest. A regex that "knows" the
// manifest's formatting is exactly the kind of check that silently passes after someone reformats
// the file.
//
// Why this exists at all: the 4-tier module graph is the whole point of this package (it is what
// makes `AppKitUI` cheap to test, `AppKitLogKit` independently liftable, and the feature modules
// removable one at a time). A rule that is only written down in a README rots on the first
// hurried commit.
import Foundation

// MARK: - Rules

/// Target existence is *not* optional: every one of these must be present, or a rename slipped
/// through without its mirror on the Android side being updated.
let requiredLibraryTargets = [
    // Tier 1 — capability
    "AppKitCommon", "AppKitInit", "AppKitUI", "AppKitNet",
    "AppKitData", "AppKitTelemetry", "AppKitAuth",
    // Tier 0 — standalone kits
    "AppKitUpdateChecker", "AppKitLogKit", "AppKitBackupKit",
    "AppKitDownloadKit", "AppKitSafeModeKit",
    // Tier 2 — standard pages
    "FeatureSettings", "FeatureFeedback", "FeatureLicenses",
    "FeatureUpdate", "FeatureAuth",
]

/// Exact allowed outgoing edges. An empty set means "zero internal dependencies, no exceptions".
///
/// This table is the machine-checked version of `README.md`'s "四层规则" section and of the
/// Android side's `verifyModuleGraph` map. Adding an edge means adding it *here* too — that is the
/// point: the review then has one place to argue about.
let allowedDependencies: [String: Set<String>] = [
    // Tier 1
    "AppKitCommon": [],
    "AppKitInit": [],
    "AppKitUI": ["AppKitCommon"],
    "AppKitNet": ["AppKitCommon"],
    "AppKitData": ["AppKitCommon"],
    "AppKitTelemetry": ["AppKitCommon", "AppKitInit"],
    "AppKitAuth": ["AppKitCommon"],

    // Tier 0 — the zero-dependency `*Kit` rule (ADR 0008 / ADR 0013).
    "AppKitUpdateChecker": [],
    "AppKitLogKit": [],
    "AppKitBackupKit": [],
    "AppKitSafeModeKit": [],
    // The single reviewed exception: `:downloadkit → :core-net` (ADR 0013), mirrored so the
    // Android↔iOS module mapping stays 1:1. Any *other* `*Kit` gaining a dependency is a failure.
    "AppKitDownloadKit": ["AppKitCommon", "AppKitNet"],

    // Tier 2 — feature modules may depend on Tier 0/1, never on each other.
    "FeatureSettings": ["AppKitCommon", "AppKitData", "AppKitUI"],
    "FeatureFeedback": ["AppKitCommon", "AppKitTelemetry", "AppKitUI"],
    "FeatureLicenses": ["AppKitUI"],
    "FeatureUpdate": ["AppKitUI", "AppKitUpdateChecker"],
    "FeatureAuth": ["AppKitAuth", "AppKitCommon", "AppKitUI"],
]

/// Named rules that must hold even if the table above is edited carelessly.
///
/// Stated as forbidden edges rather than only as an allow-list, because the failure message is
/// what a reviewer reads: "AppKitUI must not see the network stack" explains *why* in a way
/// "unexpected edge" never will.
let forbiddenDependencies: [(from: String, to: [String], why: String)] = [
    (
        from: "AppKitUI",
        to: ["AppKitNet", "AppKitData"],
        why: "a UI component library that can pull in the network/data stack slows every SwiftUI preview and screenshot test and blurs where wiring happens"
    ),
    (
        from: "AppKitUpdateChecker",
        to: ["AppKitCommon", "AppKitNet", "AppKitInit", "AppKitTelemetry"],
        why: "the update checker must stay liftable into any app on its own (ADR 0008 Tier 0)"
    ),
    (
        from: "AppKitLogKit",
        to: ["AppKitCommon", "AppKitNet", "AppKitInit", "AppKitTelemetry"],
        why: "logkit is a zero-dependency pipeline; the telemetry bridge lives in the composition root"
    ),
    (
        from: "AppKitBackupKit",
        to: ["AppKitCommon", "AppKitNet", "AppKitInit", "AppKitTelemetry"],
        why: "backupkit owns its format and orchestration; a cloud backend belongs in its own vendor-backed target"
    ),
    (
        from: "AppKitSafeModeKit",
        to: ["AppKitCommon", "AppKitNet", "AppKitInit", "AppKitTelemetry"],
        why: "safemodekit is pure state + UIKit, with nothing to inject (ADR 0015)"
    ),
]

/// Nothing in the capability/kit tiers may depend on a feature (page) module — pages are the top of
/// the graph and must remain removable one by one.
let featurePrefix = "Feature"
let baseTierPrefixes = ["AppKit"]

// MARK: - Manifest loading

struct ManifestTarget {
    let name: String
    let isTest: Bool
    let dependencyNames: [String]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(2)
}

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
let packageDirectory = scriptURL.deletingLastPathComponent().deletingLastPathComponent()

func loadTargets() -> [ManifestTarget] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", "package", "dump-package"]
    process.currentDirectoryURL = packageDirectory
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr

    do {
        try process.run()
    } catch {
        fail("could not run `swift package dump-package`: \(error.localizedDescription)")
    }
    process.waitUntilExit()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    guard process.terminationStatus == 0 else {
        let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        fail("`swift package dump-package` failed:\n\(message)")
    }
    // Tolerate leading warnings on stdout by starting at the first brace.
    guard let start = output.firstIndex(of: UInt8(ascii: "{")) else {
        fail("`swift package dump-package` produced no JSON")
    }
    let json = output[start...]
    guard
        let root = try? JSONSerialization.jsonObject(with: Data(json)) as? [String: Any],
        let rawTargets = root["targets"] as? [[String: Any]]
    else {
        fail("could not parse Package.swift as JSON")
    }

    return rawTargets.map { target in
        let type = target["type"] as? String ?? "regular"
        let dependencies = (target["dependencies"] as? [[String: Any]] ?? []).compactMap { dependency -> String? in
            if let byName = dependency["byName"] as? [Any], let name = byName.first as? String {
                return name
            }
            if let targetRef = dependency["target"] as? [Any], let name = targetRef.first as? String {
                return name
            }
            if let productRef = dependency["product"] as? [Any], let name = productRef.first as? String {
                return name
            }
            return nil
        }
        return ManifestTarget(name: target["name"] as? String ?? "?", isTest: type.contains("test"), dependencyNames: dependencies)
    }
}

// MARK: - Checks

let verbose = CommandLine.arguments.contains("--verbose")
var violations: [String] = []

let targets = loadTargets()
let libraryTargets = targets.filter { !$0.isTest }
let testTargets = targets.filter { $0.isTest }
let byName = Dictionary(uniqueKeysWithValues: libraryTargets.map { ($0.name, $0) })

// 1. Every required target exists.
for required in requiredLibraryTargets where byName[required] == nil {
    violations.append("missing target `\(required)` — the Android↔iOS mapping table requires it")
}

// 2. No target outside the mapping table sneaked in.
for target in libraryTargets where !requiredLibraryTargets.contains(target.name) {
    violations.append("unexpected library target `\(target.name)` — add it to README.md's mapping table and to this script, or remove it")
}

// 3. Exact allowed edges.
for target in libraryTargets {
    guard let allowed = allowedDependencies[target.name] else { continue }
    let declared = Set(target.dependencyNames.filter { name in libraryTargets.contains { $0.name == name } })
    for edge in declared.subtracting(allowed).sorted() {
        violations.append("illegal edge: \(target.name) → \(edge) (allowed: \(allowed.isEmpty ? "none" : allowed.sorted().joined(separator: ", ")))")
    }
    for missing in allowed.subtracting(declared).sorted() {
        violations.append("missing edge: \(target.name) → \(missing) is listed as allowed but not declared in Package.swift (keep both in sync)")
    }
    for unknown in declared.intersection(allowed).sorted() where byName[unknown] == nil {
        violations.append("edge \(target.name) → \(unknown) points at a non-existent target")
    }
}

// 4. Named rules (checked independently of the allow-list, for readable messages).
for rule in forbiddenDependencies {
    guard let target = byName[rule.from] else { continue }
    for forbidden in rule.to where target.dependencyNames.contains(forbidden) {
        violations.append("forbidden edge: \(rule.from) → \(forbidden) — \(rule.why)")
    }
}

for target in libraryTargets where baseTierPrefixes.contains(where: { target.name.hasPrefix($0) }) {
    for dependency in target.dependencyNames where dependency.hasPrefix(featurePrefix) {
        violations.append("forbidden edge: \(target.name) → \(dependency) — a base-tier module must never depend on a page module (pages are the top of the graph and must stay removable)")
    }
}

// 5. One XCTest target per library target. The rule is "every module proves its own core
//    behaviour"; a target with no tests is a module nobody can safely change.
for target in libraryTargets {
    let expectedTestName = "\(target.name)Tests"
    if !testTargets.contains(where: { $0.name == expectedTestName }) {
        violations.append("missing test target `\(expectedTestName)` — every module ships at least one XCTest")
        continue
    }
    if let testTarget = testTargets.first(where: { $0.name == expectedTestName }),
       !testTarget.dependencyNames.contains(target.name) {
        violations.append("test target `\(expectedTestName)` does not depend on `\(target.name)`")
    }
}

// MARK: - Report

if verbose {
    for target in libraryTargets.sorted(by: { $0.name < $1.name }) {
        let edges = target.dependencyNames.isEmpty ? "—" : target.dependencyNames.joined(separator: ", ")
        print("  \(target.name) → \(edges)")
    }
}

if violations.isEmpty {
    print("✓ module graph OK — \(libraryTargets.count) library targets, \(testTargets.count) test targets, no illegal edges")
    exit(0)
}

print("✗ module graph violations (\(violations.count)):")
for violation in violations {
    print("  - \(violation)")
}
exit(1)
