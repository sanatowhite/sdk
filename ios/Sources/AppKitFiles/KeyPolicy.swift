import Foundation

/// The single place that decides whether a key may name an object.
///
/// Why a policy instead of "just build the URL and try": every filesystem call that takes a
/// caller-supplied path is a path-traversal bug waiting to happen (`"../escape"`, `"/etc/x"`,
/// `"a\\..\\b"` on platforms where `\` is a separator). If the check lives in one pure function,
/// there is exactly one thing to audit and exactly one thing to test — and `FileStore` cannot
/// forget to call it, because resolving a key *is* calling it.
///
/// Allowed on purpose: `/` as a nesting separator, and any non-control Unicode (keys are opaque
/// host strings; a CJK or emoji key must work, and it does — it is just a filename).
public enum KeyPolicy {
    /// Maximum size of one key segment.
    ///
    /// Measured in **UTF-8 bytes**, not characters: this limit exists to keep the key from being
    /// rejected by the filesystem (`ENAMETOOLONG`, 255 bytes on APFS), and rejecting it here is the
    /// difference between a typed `.invalidKey` and an opaque `.io(POSIXError)` from three layers
    /// down. For pure-ASCII keys the two measures coincide, so "longer than 255 characters is
    /// rejected" holds either way.
    public static let maximumSegmentBytes = 255

    /// `nil` when `key` may be used, otherwise the reason it may not.
    ///
    /// `temporarySuffix` must be the store's configured suffix (see
    /// `FileStoreConfig.temporarySuffix`): a key that ends with it would be indistinguishable from
    /// an in-flight temp file, so `list` would hide a real object and `purgeStaleTemporaries` would
    /// delete it.
    public static func rejectionReason(
        for key: String,
        temporarySuffix: String = FileStoreConfig.defaultTemporarySuffix
    ) -> String? {
        if key.isEmpty {
            return "the key is empty"
        }
        if key.unicodeScalars.contains(where: { $0.value == 0 }) {
            return "the key contains a NUL character"
        }
        if key.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "the key contains an ASCII control character"
        }
        if key.contains("\\") {
            return "the key contains a backslash, which is a path separator on some platforms"
        }
        if key.hasPrefix("/") {
            return "the key starts with \"/\" — keys are relative to the store root"
        }
        if key.hasSuffix("/") {
            return "the key ends with \"/\" — a key names an object, not a directory"
        }
        if key.contains("//") {
            return "the key contains an empty segment"
        }
        for segment in key.split(separator: "/", omittingEmptySubsequences: false) {
            if segment == "." || segment == ".." {
                return "the key contains a \"\(segment)\" segment"
            }
            let bytes = segment.utf8.count
            if bytes > maximumSegmentBytes {
                let preview = segment.prefix(32)
                return "segment \"\(preview)…\" is \(bytes) UTF-8 bytes, over the \(maximumSegmentBytes)-byte limit"
            }
        }
        if !temporarySuffix.isEmpty, key.hasSuffix(temporarySuffix) {
            return "the key ends with the temporary suffix \"\(temporarySuffix)\", reserved for in-flight writes"
        }
        if key == FileStore.versionFileName {
            return "the key \"\(FileStore.versionFileName)\" is reserved for the directory migration marker"
        }
        return nil
    }

    public static func isValid(
        _ key: String,
        temporarySuffix: String = FileStoreConfig.defaultTemporarySuffix
    ) -> Bool {
        rejectionReason(for: key, temporarySuffix: temporarySuffix) == nil
    }
}
