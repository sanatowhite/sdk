import AppKitUI
import SwiftUI

/// One attributed library.
public struct LicenseEntry: Identifiable, Equatable, Sendable {
    public let name: String
    public let version: String?
    public let licenseName: String
    public let url: String?

    public var id: String { "\(name)@\(version ?? "-")" }

    public init(name: String, version: String? = nil, licenseName: String, url: String? = nil) {
        self.name = name
        self.version = version
        self.licenseName = licenseName
        self.url = url
    }
}

public enum LicenseCatalog {
    /// Groups by license name, sorted A→Z, and de-duplicates.
    ///
    /// The data source on Android is the AboutLibraries Gradle plugin's offline output; iOS has no
    /// equivalent, so the host supplies the list (see `ios/README.md`'s differences list). What is
    /// worth testing — and what this function is — is the ordering/dedupe rule, because a license
    /// page that reorders between launches looks broken and no screenshot test catches it.
    public static func grouped(_ entries: [LicenseEntry]) -> [(license: String, entries: [LicenseEntry])] {
        var seen = Set<String>()
        var buckets: [String: [LicenseEntry]] = [:]
        for entry in entries {
            guard seen.insert(entry.id).inserted else { continue }
            buckets[entry.licenseName, default: []].append(entry)
        }
        return buckets
            .map { (license: $0.key, entries: $0.value.sorted { $0.name.lowercased() < $1.name.lowercased() }) }
            .sorted { $0.license.lowercased() < $1.license.lowercased() }
    }
}

/// Open-source license list.
///
/// Depends on `AppKitUI` only — the same minimal dependency set as Android's `:feature-licenses`,
/// which is why it is the one feature module a consumer can take alone.
public struct LicensesScreen: View {
    @Environment(\.appTheme) private var theme

    private let entries: [LicenseEntry]

    public init(entries: [LicenseEntry]) {
        self.entries = entries
    }

    public var body: some View {
        List {
            ForEach(LicenseCatalog.grouped(entries), id: \.license) { group in
                Section(group.license) {
                    ForEach(group.entries) { entry in
                        VStack(alignment: .leading, spacing: AppSpacing.xxs.value) {
                            Text(entry.name)
                            if let version = entry.version {
                                Text(version)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let urlString = entry.url, let url = URL(string: urlString) {
                                Link(urlString, destination: url)
                                    .font(.footnote)
                            }
                        }
                    }
                }
            }
        }
        .background(theme.surface)
        .navigationTitle("Open-source licenses")
    }
}
