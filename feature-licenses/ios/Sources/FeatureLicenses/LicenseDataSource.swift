import Foundation

/// Where a build's third-party attributions come from.
///
/// Android's `:feature-licenses` delegates this to the AboutLibraries Gradle plugin, which emits an
/// offline `R.raw.aboutlibraries` at build time. There is no SwiftPM equivalent, so the seam exists here
/// and the host fills it — but the module no longer *requires* the host to hand a raw array to the view.
///
/// The minimum viable wiring is one line, and doing nothing is valid:
///
/// ```swift
/// // nothing to attribute (or you'll wire it later):
/// LicensesScreen()
///
/// // a literal list:
/// LicensesScreen(entries: StaticLicenseDataSource(entries: [
///     LicenseEntry(name: "AppKit", licenseName: "MIT"),
/// ]).allEntries())
///
/// // async source (a generated JSON file, a bundled manifest):
/// LicensesScreen(entries: await LicenseCatalog.load(from: MyBundledDataSource()))
/// ```
/// `Sendable` because a source is a process-wide, shared "what does this build owe" answer: the
/// screen reads it from a SwiftUI `task`, and the host may hold the same instance elsewhere.
public protocol LicenseDataSource: AnyObject, Sendable {
    /// Every attribution this build owes. Order is irrelevant — `LicenseCatalog.grouped` sorts and
    /// de-duplicates, so a source that emits the same library twice cannot produce a broken page.
    func licenseEntries() async -> [LicenseEntry]
}

/// The default: nothing to attribute. A package that depends on nothing declares nothing, and a
/// licenses page that renders "no third-party components" is honest.
public final class EmptyLicenseDataSource: LicenseDataSource, Sendable {
    public static let shared = EmptyLicenseDataSource()

    public init() {}

    public func licenseEntries() async -> [LicenseEntry] { [] }
}

/// A fixed list, which is what most hosts actually have (a generated manifest read at launch, or a
/// hand-written one). `Sendable` by construction: the only stored property is an immutable array of
/// an already-`Sendable` entry type, so "refresh by replacing the instance" is still the model.
public final class StaticLicenseDataSource: LicenseDataSource, Sendable {
    private let entries: [LicenseEntry]

    public init(entries: [LicenseEntry]) {
        self.entries = entries
    }

    /// Synchronous accessor for hosts that already hold the list and would rather not `await` it.
    public func allEntries() -> [LicenseEntry] { entries }

    public func licenseEntries() async -> [LicenseEntry] { entries }
}
