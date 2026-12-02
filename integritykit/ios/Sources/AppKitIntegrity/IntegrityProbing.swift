import Foundation

/// The only seam between this module and the operating system.
///
/// Every method reads one fact and answers `false`/`nil` when it cannot be sure — **nothing here can
/// throw, hang, or prompt the user**, because the caller is usually a launch-time self-check. The
/// production implementation is `SystemIntegrityProber`; tests and demos inject a fake so the whole
/// decision table runs on a macOS host without a device.
///
/// `nil`/`false` means "could not read", which downstream becomes `.unknown` or "no signal". It never
/// means "definitely clean": the sandbox answering "this path does not exist" is indistinguishable
/// from the path genuinely not existing.
public protocol IntegrityProbing: Sendable {
    /// Whether a path exists as seen from this process.
    func fileExists(_ path: String) -> Bool

    /// Whether this process may create a file inside `path`.
    ///
    /// Implementations must probe by *trying* (create + delete one throwaway file), not by inspecting
    /// permission bits: the sandbox's denial is not visible in POSIX modes.
    func canWrite(toPath path: String) -> Bool

    /// Whether some installed app answers this URL scheme.
    ///
    /// On iOS this only answers for schemes declared in `LSApplicationQueriesSchemes`; see the
    /// module doc's coverage gaps.
    func canOpen(urlScheme scheme: String) -> Bool

    /// The Mach-O images currently loaded into this process.
    func loadedImagePaths() -> [String]

    /// Whether `fork()` reported success. Off-device (simulator/macOS) this is always `false`.
    func forkSucceeds() -> Bool

    /// Whether the running binary carries `get-task-allow`.
    func isDebuggable() -> Bool

    /// The running binary's signing identity, or `nil` when it cannot be read.
    func signingFacts() -> SigningFacts?
}
