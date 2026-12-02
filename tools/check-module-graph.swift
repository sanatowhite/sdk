#!/usr/bin/env swift
//
// check-module-graph.swift — the iOS counterpart of this repo's Gradle `verifyModuleGraph`.
//
// Usage (from the repository root — the package root IS the repository root):
//     swift tools/check-module-graph.swift            # exits 0 when the graph is legal
//     swift tools/check-module-graph.swift --verbose  # also prints the resolved edge list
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
    "AppKitFiles", "AppKitFlags", "AppKitI18n",
    // Tier 0 — standalone kits
    "AppKitUpdateChecker", "AppKitLogKit", "AppKitBackupKit",
    "AppKitDownloadKit", "AppKitSafeModeKit", "AppKitPermissionKit",
    "AppKitIntegrity",
    // Tier 2 — standard pages
    "FeatureSettings", "FeatureFeedback", "FeatureLicenses",
    "FeatureUpdate", "FeatureAuth",
    // Tier 3 — bridges between two Tier-1 modules
    "AppKitAuthNetBridge", "AppKitNetTelemetryBridge",
]

/// Tier 1, spelled out. A bridge may only touch targets in this set, and every tier rule below is
/// stated in terms of it — so a Tier-0 `*Kit` accidentally gaining a bridge dependency is caught
/// by the generic "nothing depends on a bridge" rule, not by a per-module allow-list entry.
let tier1Targets: Set<String> = [
    "AppKitCommon", "AppKitInit", "AppKitUI", "AppKitNet", "AppKitData",
    "AppKitTelemetry", "AppKitAuth", "AppKitFiles", "AppKitFlags", "AppKitI18n",
]

/// Tier 3 bridges: name → the two Tier-1 modules it is allowed to bridge.
///
/// This table *is* the rule. A bridge exists only because two Tier-1 modules must not depend on
/// each other, so a bridge's dependency set has to be a subset of exactly its own two sides:
///
/// - too few edges → the bridge is not actually bridging (dead glue), and the module it "bridges"
///   is really being used directly;
/// - too many edges (a third Tier-1 module, a `*Kit`, a `Feature*`) → that is a new cross-tier
///   dependency smuggled in under the word "bridge", which is how the four-tier graph rots.
///
/// Android's `auth-net-hilt` / `net-telemetry-hilt` are the same two rows; `allowedProjectDeps`
/// there enforces the same shape.
let bridgeSides: [String: Set<String>] = [
    "AppKitAuthNetBridge": ["AppKitAuth", "AppKitNet"],
    "AppKitNetTelemetryBridge": ["AppKitNet", "AppKitTelemetry"],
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
    "AppKitFiles": ["AppKitCommon"],
    "AppKitFlags": ["AppKitCommon"],
    "AppKitI18n": ["AppKitCommon"],

    // Tier 0 — the zero-dependency `*Kit` rule (ADR 0008 / ADR 0013).
    "AppKitUpdateChecker": [],
    "AppKitLogKit": [],
    "AppKitBackupKit": [],
    "AppKitSafeModeKit": [],
    "AppKitPermissionKit": [],
    "AppKitIntegrity": [],
    // The single reviewed exception: `:downloadkit → :core-net` (ADR 0013), mirrored so the
    // Android↔iOS module mapping stays 1:1. Any *other* `*Kit` gaining a dependency is a failure.
    "AppKitDownloadKit": ["AppKitCommon", "AppKitNet"],

    // Tier 2 — feature modules may depend on Tier 0/1, never on each other.
    "FeatureSettings": ["AppKitCommon", "AppKitData", "AppKitUI"],
    "FeatureFeedback": ["AppKitCommon", "AppKitTelemetry", "AppKitUI"],
    "FeatureLicenses": ["AppKitUI"],
    "FeatureUpdate": ["AppKitUI", "AppKitUpdateChecker"],
    "FeatureAuth": ["AppKitAuth", "AppKitCommon", "AppKitUI"],

    // Tier 3 — bridges. Exactly the two Tier-1 sides each one spans, nothing else (see
    // `bridgeSides` for the reasoning; the two tables must agree or the script fails).
    "AppKitAuthNetBridge": ["AppKitAuth", "AppKitNet"],
    "AppKitNetTelemetryBridge": ["AppKitNet", "AppKitTelemetry"],
]

/// Executable targets (tooling, not SDK surface) — name → its exact allowed edges.
///
/// Same reasoning as the allow-list above, with two extra rules that only make sense for an
/// executable: a tool has no test target (it is asserted by *running* it, see README's steps), and
/// **no library may depend on it** — otherwise a support tool would become a link-time dependency
/// of the SDK that ships to hosts.
let executableTargets: [String: Set<String>] = [
    // The offline decrypt CLI, mirroring `tools/logkit-decrypt` on the Android side.
    "LogKitDecrypt": ["AppKitLogKit"],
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
    (
        from: "AppKitIntegrity",
        to: ["AppKitCommon", "AppKitNet", "AppKitInit", "AppKitTelemetry"],
        why: "integrity is a self-contained signal source: it must be liftable into any app on its own, and a host decides what to do with the report"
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
    /// Path relative to the package root as SwiftPM reports it — `<module>/ios/Sources/<Target>`
    /// for a library, `<module>/ios/Tests/<Target>Tests` for a test target. Every target declares
    /// an explicit `path:` in `Package.swift`, so this is always present.
    let path: String
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(2)
}

// The package root is the repository root: `Package.swift` lives there, and this script lives in
// the shared `tools/` directory one level below it — so "up two" from the file (file → tools/ →
// repo root) is what lands on the manifest. Every doc path below is resolved from here, never from
// the current working directory.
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
        return ManifestTarget(
            name: target["name"] as? String ?? "?",
            isTest: type.contains("test"),
            dependencyNames: dependencies,
            path: target["path"] as? String ?? ""
        )
    }
}

// MARK: - Checks

let verbose = CommandLine.arguments.contains("--verbose")
var violations: [String] = []

let targets = loadTargets()
let executableNames = Set(executableTargets.keys)
let libraryTargets = targets.filter { !$0.isTest && !executableNames.contains($0.name) }
let testTargets = targets.filter { $0.isTest }
let executableManifestTargets = targets.filter { executableNames.contains($0.name) }
let byName = Dictionary(uniqueKeysWithValues: libraryTargets.map { ($0.name, $0) })

// 1. Every required target exists.
for required in requiredLibraryTargets where byName[required] == nil {
    violations.append("missing target `\(required)` — the Android↔iOS mapping table requires it")
}

// 2. No target outside the mapping table sneaked in.
for target in libraryTargets where !requiredLibraryTargets.contains(target.name) {
    violations.append("unexpected library target `\(target.name)` — add it to docs/ios-architecture.md's mapping table and to this script, or remove it")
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

// 6. Tier 3 bridges. Three rules, each with its own sentence so a failure reads as an argument
//    rather than as "unexpected edge".
//
//    (a) A bridge spans exactly its own two Tier-1 sides, both of which must be Tier 1.
//    (b) Nothing **inside** the package may depend on a bridge — only the host's composition
//        root does. This is the rule that makes Tier 1 stay reusable: the moment `AppKitNet`
//        depends on `AppKitAuthNetBridge`, `AppKitNet` transitively depends on `AppKitAuth`, and
//        "the network stack without auth" stops existing.
//    (c) Pages (`Feature*`) never depend on a bridge: pages receive protocols, the composition
//        root decides which bridge fills them.
for (bridge, sides) in bridgeSides.sorted(by: { $0.key < $1.key }) {
    guard let target = byName[bridge] else { continue }  // covered by rule 1

    if let allowed = allowedDependencies[bridge], Set(allowed) != sides {
        violations.append("bridge table drift: `\(bridge)` is listed as [\(sides.sorted().joined(separator: ", "))] in `bridgeSides` but as [\(allowed.sorted().joined(separator: ", "))] in `allowedDependencies` (keep the two in sync)")
    }

    let declared = Set(target.dependencyNames.filter { name in libraryTargets.contains { $0.name == name } })
    for extra in declared.subtracting(sides).sorted() {
        violations.append("illegal bridge edge: \(bridge) → \(extra) — a bridge may only span its own two Tier-1 sides (\(sides.sorted().joined(separator: ", "))); a third edge is a cross-tier dependency smuggled in under the name \"bridge\"")
    }
    for missing in sides.subtracting(declared).sorted() {
        violations.append("missing bridge edge: \(bridge) → \(missing) — a bridge that does not depend on both of its sides is not bridging anything")
    }
    for side in sides where !tier1Targets.contains(side) {
        violations.append("bad bridge side: \(bridge) → \(side) — bridges only ever join two Tier-1 modules, so both sides must be Tier 1")
    }

    for consumer in libraryTargets where consumer.name != bridge
        && consumer.dependencyNames.contains(bridge) {
        violations.append("forbidden edge: \(consumer.name) → \(bridge) — only the host's composition root may use a Tier-3 bridge. A package-internal consumer would give \(consumer.name) a transitive dependency on \(sides.sorted().joined(separator: " + ")), which is exactly the cross-Tier-1 edge the bridge exists to avoid. Move the wiring to the composition root instead.")
    }
}

// 7. Executable targets: exact edges, and nothing may depend on them.
for (name, allowed) in executableTargets.sorted(by: { $0.key < $1.key }) {
    guard let target = executableManifestTargets.first(where: { $0.name == name }) else {
        violations.append("missing executable target `\(name)` — it is listed in `executableTargets` but absent from Package.swift")
        continue
    }
    let declared = Set(target.dependencyNames.filter { dependency in libraryTargets.contains { $0.name == dependency } })
    for edge in declared.subtracting(allowed).sorted() {
        violations.append("illegal edge: \(name) → \(edge) (a tool may only touch what it is listed with: \(allowed.sorted().joined(separator: ", ")))")
    }
    for missing in allowed.subtracting(declared).sorted() {
        violations.append("missing edge: \(name) → \(missing) is listed as allowed but not declared in Package.swift (keep both in sync)")
    }
    for library in libraryTargets where library.dependencyNames.contains(name) {
        violations.append("forbidden edge: \(library.name) → \(name) — an executable tool must never become a link-time dependency of the SDK")
    }
}

// 8. Every library target and executable tool must have a module doc, and every module doc must
// belong to a real target.
//
// This is the one rule that keeps the module-first layout from silently rotting: the docs are the
// AI entry point for this package, so "I added a target and forgot to document it" is
// indistinguishable from "I documented it and the doc is now lying". The Android half has the same
// rule written down as a convention (a per-module `CLAUDE.md` + README) but no mechanical check;
// here it is cheap, so it is enforced.
//
// Where the doc lives follows the layout, not the package: each module owns its own platform
// directory, so a library target's doc is `<module>/ios/README.md` and an executable tool's is
// `<module>/ios/tools/<Target>.md` (a tool is not a module — it shares its module's directory with
// the library it decodes, and needs its own file rather than overwriting that README).
//
// The module directory is derived from the target's own `path:` in the manifest, so there is no
// second copy of the target→module mapping to drift. Every path is resolved from this file, not
// from the current working directory, so the script works no matter where it is invoked from.
func moduleDirectory(of target: ManifestTarget) -> String? {
    // "<module>/ios/(Sources|Tests)/<Name>" — dump-package reports it relative to the package root.
    let components = target.path.split(separator: "/").map(String.init)
    guard components.count == 4, components[1] == "ios" else { return nil }
    return components[0]
}

func relativeDocPath(for target: ManifestTarget) -> String? {
    guard let module = moduleDirectory(of: target) else { return nil }
    return target.isTest || libraryTargets.contains(where: { $0.name == target.name })
        ? "\(module)/ios/README.md"
        : "\(module)/ios/tools/\(target.name).md"
}

func exists(_ relativePath: String) -> Bool {
    FileManager.default.fileExists(atPath: packageDirectory.appendingPathComponent(relativePath).path)
}

var documentedTargets: [String: String] = [:]
for target in libraryTargets + executableManifestTargets {
    guard let doc = relativeDocPath(for: target) else {
        violations.append("target `\(target.name)` has no `<module>/ios/...` path in Package.swift — every target must declare an explicit `path:` under its module directory (got '\(target.path)')")
        continue
    }
    documentedTargets[target.name] = doc
    if !exists(doc) {
        let what = executableNames.contains(target.name) ? "executable tools need a doc too (arguments, exit codes, and what the tool may not be depended on by)" : "every library target must have one (docs/ios-index.md routes to it, so without it the target is undocumented for both humans and AI)"
        violations.append("missing module doc: `\(doc)` — \(what)")
    }
}

// ...and the reverse: a module directory that carries an `ios/README.md` (or `ios/tools/*.md`) but
// owns no target means a target was renamed/removed and its doc was left behind.
let topLevelEntries = (try? FileManager.default.contentsOfDirectory(atPath: packageDirectory.path)) ?? []
let modulesWithTargets = Set((libraryTargets + executableManifestTargets).compactMap(moduleDirectory(of:)))
// Directories that own an `ios/README.md` but are deliberately not package modules: `demo/` is a
// separate SPM package that consumes this one by path (the "host's eye view"), and registering it
// here would be exactly the mistake that makes the SDK graph allow an app target.
let nonModuleDirectories: Set<String> = ["demo"]
for entry in topLevelEntries.sorted() where !nonModuleDirectories.contains(entry) {
    let modulePath = packageDirectory.appendingPathComponent(entry, isDirectory: true)
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: modulePath.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
    let moduleReadme = "\(entry)/ios/README.md"
    guard exists(moduleReadme) else { continue }
    if !modulesWithTargets.contains(entry) {
        violations.append("stale module doc: `\(moduleReadme)` sits in a module directory that owns no target — either the target was renamed/removed without updating its doc, or the doc was written from a template and never wired up")
    }
    let toolsPath = modulePath.appendingPathComponent("ios/tools", isDirectory: true)
    let toolDocs = (try? FileManager.default.contentsOfDirectory(atPath: toolsPath.path))?.filter { $0.hasSuffix(".md") } ?? []
    for toolDoc in toolDocs where !executableNames.contains(String(toolDoc.dropLast(3))) {
        violations.append("stale tool doc: `\(entry)/ios/tools/\(toolDoc)` has no matching executable target in Package.swift")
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
    let tools = executableManifestTargets.isEmpty ? "" : ", \(executableManifestTargets.count) executable tool(s)"
    print("✓ module graph OK — \(libraryTargets.count) library targets, \(testTargets.count) test targets\(tools), no illegal edges")
    exit(0)
}

print("✗ module graph violations (\(violations.count)):")
for violation in violations {
    print("  - \(violation)")
}
exit(1)
