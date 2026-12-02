import Foundation

/// The only three words a row may use — identical on Android.
///
/// No synonyms ("OK", "Success", "Error") are allowed: `scripts/compare-demo-matrix.sh` diffs the
/// two platforms' JSON by this string, and a synonym on one side would read as "row only present
/// on the other side".
enum CapabilityStatus: String, Codable, CaseIterable {
    case pass = "PASS"
    case fail = "FAIL"
    case skipped = "SKIPPED"

    /// Severity order used when summarising: FAIL first, then SKIPPED, then PASS.
    var severity: Int {
        switch self {
        case .fail: return 0
        case .skipped: return 1
        case .pass: return 2
        }
    }
}

/// One row of the capability matrix: the id is the *contract* (the Android mirror uses the same
/// string), the module names are what the row actually exercises on each platform.
struct CapabilityRow: Identifiable, Equatable {
    enum Tier: String, CaseIterable, Identifiable {
        case tier1 = "Tier 1 — capability"
        case tier0 = "Tier 0 — standalone kits"
        case tier2 = "Tier 2 — screens"
        case tier3 = "Tier 3 — bridges"
        case tool = "Tooling"

        var id: String { rawValue }
    }

    let id: String
    let module: String
    let androidModule: String
    let tier: Tier
    var status: CapabilityStatus = .skipped
    var detail: String = "not run yet"
    var facts: [String] = []

    /// The catalogue. Order inside each tier follows `ios/Docs/README.md`, which follows the
    /// module graph — the Android mirror is expected to produce the same order.
    static let catalogue: [CapabilityRow] = [
        // Tier 1 — capability
        CapabilityRow(id: "common", module: "AppKitCommon", androidModule: ":core-common", tier: .tier1),
        CapabilityRow(id: "init", module: "AppKitInit", androidModule: ":core-init", tier: .tier1),
        CapabilityRow(id: "ui", module: "AppKitUI", androidModule: ":core-ui", tier: .tier1),
        CapabilityRow(id: "net", module: "AppKitNet", androidModule: ":core-net", tier: .tier1),
        CapabilityRow(id: "data", module: "AppKitData", androidModule: ":core-data", tier: .tier1),
        CapabilityRow(id: "telemetry", module: "AppKitTelemetry", androidModule: ":core-telemetry", tier: .tier1),
        CapabilityRow(id: "auth", module: "AppKitAuth", androidModule: ":core-auth", tier: .tier1),
        CapabilityRow(id: "files", module: "AppKitFiles", androidModule: ":core-files", tier: .tier1),
        CapabilityRow(id: "flags", module: "AppKitFlags", androidModule: ":core-flags", tier: .tier1),
        CapabilityRow(id: "i18n", module: "AppKitI18n", androidModule: ":core-i18n", tier: .tier1),
        // Tier 0 — standalone kits
        CapabilityRow(id: "update", module: "AppKitUpdateChecker", androidModule: ":updatechecker", tier: .tier0),
        CapabilityRow(id: "log", module: "AppKitLogKit", androidModule: ":logkit", tier: .tier0),
        CapabilityRow(id: "backup", module: "AppKitBackupKit", androidModule: ":backupkit", tier: .tier0),
        CapabilityRow(id: "download", module: "AppKitDownloadKit", androidModule: ":downloadkit", tier: .tier0),
        CapabilityRow(id: "safemode", module: "AppKitSafeModeKit", androidModule: ":safemodekit", tier: .tier0),
        CapabilityRow(id: "permission", module: "AppKitPermissionKit", androidModule: ":permissionkit", tier: .tier0),
        CapabilityRow(id: "integrity", module: "AppKitIntegrity", androidModule: ":integritykit", tier: .tier0),
        // Tier 2 — screens
        CapabilityRow(id: "feature-settings", module: "FeatureSettings", androidModule: ":feature-settings", tier: .tier2),
        CapabilityRow(id: "feature-feedback", module: "FeatureFeedback", androidModule: ":feature-feedback", tier: .tier2),
        CapabilityRow(id: "feature-licenses", module: "FeatureLicenses", androidModule: ":feature-licenses", tier: .tier2),
        CapabilityRow(id: "feature-update", module: "FeatureUpdate", androidModule: ":feature-update", tier: .tier2),
        CapabilityRow(id: "feature-auth", module: "FeatureAuth", androidModule: ":feature-auth", tier: .tier2),
        // Tier 3 — bridges
        CapabilityRow(id: "bridge-auth-net", module: "AppKitAuthNetBridge", androidModule: ":auth-net-hilt", tier: .tier3),
        CapabilityRow(id: "bridge-net-telemetry", module: "AppKitNetTelemetryBridge", androidModule: ":net-telemetry-hilt", tier: .tier3),
        // Tooling
        CapabilityRow(id: "tool-logkit-decrypt", module: "LogKitDecrypt", androidModule: "tools/logkit-decrypt", tier: .tool),
    ]
}

/// What one check produced. `facts` never leaves the app (the JSON schema has exactly five
/// fields per row) — it is what the expanded row shows, so the screenshot carries the actual
/// values and not only a verdict.
struct CapabilityOutcome {
    var status: CapabilityStatus
    var detail: String
    var facts: [String] = []

    static func pass(_ detail: String, _ facts: [String] = []) -> CapabilityOutcome {
        CapabilityOutcome(status: .pass, detail: detail, facts: facts)
    }

    static func fail(_ detail: String, _ facts: [String] = []) -> CapabilityOutcome {
        CapabilityOutcome(status: .fail, detail: detail, facts: facts)
    }

    /// A skip is only legal with a stated reason, and the reason goes into `detail` — the JSON
    /// has three statuses, not four, so "why" lives in the detail string.
    static func skipped(_ reason: String, _ facts: [String] = []) -> CapabilityOutcome {
        CapabilityOutcome(status: .skipped, detail: reason, facts: facts)
    }
}

/// The cross-platform artifact. Schema is fixed by the demo contract shared with the Android
/// mirror — do not add fields without changing both sides.
struct MatrixDocument: Codable {
    struct Row: Codable {
        let id: String
        let module: String
        let androidModule: String
        let status: String
        let detail: String
    }

    let platform: String
    let generatedAt: String
    let rows: [Row]

    init(rows: [CapabilityRow], generatedAt: Date = Date()) {
        platform = "ios"
        self.generatedAt = Self.iso8601.string(from: generatedAt)
        self.rows = rows.map {
            Row(
                id: $0.id,
                module: $0.module,
                androidModule: $0.androidModule,
                status: $0.status.rawValue,
                detail: $0.detail
            )
        }
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }
}
