import AppKitCommon
import Foundation

/// One migration step: "take the directory from `fromVersion` to `toVersion`".
///
/// **Steps must be idempotent.** A step that throws leaves the marker at the previous step, so the
/// next launch runs it again from the start — and a step can also run against a directory that is
/// older than its `fromVersion` (the catch-up rule in `DirectoryMigrator.run`), so it must be safe
/// to apply twice and safe to apply to "already partly migrated" data.
public struct Migration {
    /// Version the step expects to find on disk. A step runs when `fromVersion >= diskVersion`.
    public let fromVersion: Int
    /// Version written to `.version` after the step succeeds.
    public let toVersion: Int
    /// The work. Throwing stops the whole sequence and is reported as `migrationFailed`.
    public let block: (FileStore) async throws -> Void

    public init(
        fromVersion: Int,
        toVersion: Int,
        block: @escaping (FileStore) async throws -> Void
    ) {
        self.fromVersion = fromVersion
        self.toVersion = toVersion
        self.block = block
    }
}

/// Brings a store directory up to the schema version this code expects.
///
/// The state is one file: `.version` at the root, holding a plain integer. There is no journal and
/// no transaction — progress is "the marker says N", and every step is idempotent, so an interrupted
/// run is repaired by running again. That is the entire design: a real transaction log would need
/// every step to be reversible, which for "rewrite every file" means writing the data twice.
///
/// Call `run()` once at startup, from the composition root, before anything else touches the
/// directory. Concurrent runs are not serialised (there is nothing to lock without holding a lock
/// across `await`); idempotent steps make a racing pair converge, and the marker only ever moves
/// forward.
public final class DirectoryMigrator {
    public let store: FileStore
    public let steps: [Migration]

    public init(store: FileStore, steps: [Migration]) {
        self.store = store
        self.steps = steps
    }

    /// The version currently on disk. `0` for a fresh directory (no marker yet).
    public func currentVersion() async -> AppResult<Int> {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: versionFileURL.path) else { return .success(0) }
        let text: String
        do {
            text = try String(contentsOf: versionFileURL, encoding: .utf8)
        } catch {
            return .failure(FileStoreError.io(underlying: error))
        }
        // Whitespace is tolerated because this is a text file a human may have edited; anything that
        // is not a non-negative integer is corrupt state, not "version 0".
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 0 else {
            return .failure(
                FileStoreError.io(
                    underlying: CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: versionFileURL.path])
                )
            )
        }
        return .success(value)
    }

    /// Runs every pending step and returns the resulting version.
    ///
    /// Steps whose `fromVersion >= diskVersion` run in ascending `fromVersion` order, and the marker
    /// is bumped to each step's `toVersion` immediately after that step returns. A directory whose
    /// marker is **ahead** of every known step is refused with `newerSchema` — it was migrated by a
    /// build this one does not have, and "run my older steps over it" would corrupt it.
    public func run() async -> AppResult<Int> {
        let diskVersion: Int
        switch await currentVersion() {
        case let .success(version): diskVersion = version
        case let .failure(error): return .failure(error)
        }

        let highestKnown = steps.map { max($0.fromVersion, $0.toVersion) }.max() ?? 0
        if diskVersion > highestKnown {
            return .failure(FileStoreError.newerSchema(found: diskVersion, supported: highestKnown))
        }

        let ordered = steps.enumerated().sorted { lhs, rhs in
            if lhs.element.fromVersion != rhs.element.fromVersion {
                return lhs.element.fromVersion < rhs.element.fromVersion
            }
            return lhs.offset < rhs.offset
        }

        var version = diskVersion
        for entry in ordered where entry.element.fromVersion >= diskVersion {
            do {
                try await entry.element.block(store)
            } catch {
                return .failure(
                    FileStoreError.migrationFailed(step: entry.element.fromVersion, underlying: error)
                )
            }
            do {
                try writeVersion(entry.element.toVersion)
            } catch {
                // The step itself succeeded but its result is not recorded: the next run applies it
                // again, which idempotence makes harmless. Report it, because the caller must not
                // believe the directory is now at `toVersion`.
                return .failure(FileStoreError.io(underlying: error))
            }
            version = entry.element.toVersion
        }
        return .success(version)
    }

    // MARK: - Private

    private var versionFileURL: URL {
        store.config.rootDirectory.appendingPathComponent(FileStore.versionFileName)
    }

    /// Goes through `FileStore`'s atomic write for the same reason objects do: a truncated marker is
    /// worse than no marker, because `0` is a legal reading and a half-written `1` is not.
    private func writeVersion(_ version: Int) throws {
        try store.atomicWrite(Data(String(version).utf8), to: versionFileURL)
    }
}
