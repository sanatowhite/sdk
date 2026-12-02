import Foundation

/// A caller-supplied name that may not be turned into a filesystem path.
///
/// Only ever thrown *before* any file is touched, so catching it always means "nothing happened".
public enum BackupNameError: Error, LocalizedError, Equatable {
    case rejected(name: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .rejected(name, reason):
            return "Refusing the name '\(name)': \(reason)."
        }
    }
}

/// The one place that decides whether a name may name a file inside a directory.
///
/// Why a policy instead of "join the strings and try": every filesystem call that takes a name from
/// outside the module is a path-traversal bug waiting to happen. On this side there are two such
/// sources —
///
/// - **media names, decrypted out of the container** (`BackupRecord.mediaNames`), which were joined
///   onto the media directory with a bare `appendingPathComponent(name)`;
/// - **object names handed to `LocalFileBackupStore`**, which were joined onto the store directory
///   with no check at all — `delete("../../x")` deleted whatever was there.
///
/// ### Relationship to `AppKitFiles.KeyPolicy`
///
/// The rules are the same rules (`AppKitFiles/KeyPolicy.swift` is the audited copy, `FileStore` is
/// its single caller). They are **duplicated** rather than imported because `AppKitBackupKit` is a
/// zero-internal-dependency `*Kit` target (ADR 0017) — pulling in all of `AppKitFiles` to reuse
/// thirty lines of validation would be the wrong trade. If you change one, change the other; the
/// two must not drift.
///
/// Deliberate differences from `KeyPolicy`, both because this policy is also used for media names:
/// - a Windows drive-letter prefix (`"C:x"`) is rejected (Android's sibling policy
///   `ArchiveEntryNames` rejects it, and no host means that as a filename on Apple platforms);
/// - `KeyPolicy`'s store-specific reservations (the version marker file, the temporary suffix) are
///   not repeated here — `FileStore` keeps enforcing those itself.
///
/// Allowed on purpose: `/` as a nesting separator, and any non-control Unicode — a media name may be
/// `"语音-2024.m4a"`.
public enum BackupNamePolicy {
    /// Maximum size of one path segment, in **UTF-8 bytes** (APFS rejects anything over 255 bytes
    /// with `ENAMETOOLONG`; rejecting it here turns an opaque IO error into a typed one).
    public static let maximumSegmentBytes = 255

    /// `nil` when `name` may be used, otherwise the reason it may not.
    public static func rejectionReason(for name: String) -> String? {
        if name.isEmpty {
            return "the name is empty"
        }
        if name.unicodeScalars.contains(where: { $0.value == 0 }) {
            return "the name contains a NUL character"
        }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "the name contains an ASCII control character"
        }
        if name.contains("\\") {
            return "the name contains a backslash, which is a path separator on some platforms"
        }
        if name.hasPrefix("/") {
            return "the name starts with \"/\" — names are relative to the directory they live in"
        }
        if name.hasSuffix("/") {
            return "the name ends with \"/\" — a name names an object, not a directory"
        }
        if name.contains("//") {
            return "the name contains an empty segment"
        }
        if name.count >= 2, name[name.index(name.startIndex, offsetBy: 1)] == ":" {
            return "the name starts with a Windows drive letter"
        }
        for segment in name.split(separator: "/", omittingEmptySubsequences: false) {
            if segment == "." || segment == ".." {
                return "the name contains a \"\(segment)\" segment"
            }
            let bytes = segment.utf8.count
            if bytes > maximumSegmentBytes {
                let preview = segment.prefix(32)
                return "segment \"\(preview)…\" is \(bytes) UTF-8 bytes, over the \(maximumSegmentBytes)-byte limit"
            }
        }
        return nil
    }

    public static func isValid(_ name: String) -> Bool {
        rejectionReason(for: name) == nil
    }

    /// Resolves `name` inside `directory`; `nil` when the name is rejected **or** when the resolved
    /// location is not underneath the directory.
    ///
    /// The second half is not redundant with the string rules: it is what stops a **symlinked**
    /// subdirectory (`media/evil -> /somewhere/else`) from being used as a way out. The parent
    /// directory is resolved (symlinks followed) before the containment check, so a link cannot buy
    /// an escape the string rules missed.
    public static func resolveWithin(_ directory: URL, _ name: String) -> URL? {
        guard isValid(name) else { return nil }
        let candidate = directory.appendingPathComponent(name)
        guard isContained(candidate, in: directory) else { return nil }
        return candidate
    }

    /// Whether `candidate`'s containing directory is at or below `directory` once symlinks are
    /// resolved.
    static func isContained(_ candidate: URL, in directory: URL) -> Bool {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        if parent == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return parent.hasPrefix(prefix)
    }
}
