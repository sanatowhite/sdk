import Foundation

/// Version comparison.
///
/// Android's `VersionCompare` only has to compare two `Long`s, because `versionCode` is a
/// monotonic integer there. Apple's `CFBundleVersion` is a **string** and may be `"1.2.3"`,
/// so this module needs both comparators, in this order:
///
/// 1. numeric `versionCode` when both sides have one (monotonic, unambiguous, matches the
///    Android decision exactly);
/// 2. dotted-segment comparison of `CFBundleVersion` otherwise.
///
/// Mixing the two orders is the classic iOS update-check bug — a "1.10" build reported as
/// older than "1.9" — so the fallback is a real numeric-segment comparison, never a string
/// comparison.
public enum VersionCompare {
    /// `true` when the remote release should be offered.
    public static func isNewer(
        remoteVersionCode: Int,
        currentVersionCode: Int
    ) -> Bool {
        guard remoteVersionCode > 0, currentVersionCode > 0 else { return false }
        return remoteVersionCode > currentVersionCode
    }

    /// Full comparison, preferring the numeric build number when both are usable.
    public static func isNewer(
        remote: UpdateVersion,
        current: UpdateVersion
    ) -> Bool {
        if remote.versionCode > 0, current.versionCode > 0 {
            return remote.versionCode > current.versionCode
        }
        return compareDotted(remote.versionName, current.versionName) > 0
    }

    /// Dotted-segment comparison: `"1.10.0" > "1.9.9"`, `"2.0" > "1.99.99"`, `"1.0" == "1.0.0"`.
    ///
    /// A non-numeric segment (a beta tag like `"1.0-beta"`) is compared as a string, which is
    /// why shipping a release whose `CFBundleVersion` is not purely numeric is discouraged —
    /// this function stays *predictable*, not clever.
    public static func compareDotted(_ lhs: String, _ rhs: String) -> Int {
        let left = lhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let right = rhs.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let leftSegment = index < left.count ? left[index] : "0"
            let rightSegment = index < right.count ? right[index] : "0"
            if let leftNumber = Int(leftSegment), let rightNumber = Int(rightSegment) {
                if leftNumber != rightNumber { return leftNumber < rightNumber ? -1 : 1 }
                continue
            }
            if leftSegment != rightSegment {
                return leftSegment < rightSegment ? -1 : 1
            }
        }
        return 0
    }
}

/// The pair a comparison needs.
public struct UpdateVersion: Equatable, Sendable {
    public let versionCode: Int
    public let versionName: String

    public init(versionCode: Int, versionName: String) {
        self.versionCode = versionCode
        self.versionName = versionName
    }
}
