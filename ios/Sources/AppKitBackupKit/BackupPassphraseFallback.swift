import Foundation

public enum BackupPassphraseError: Error, LocalizedError {
    /// No candidate was supplied at all. Android guards the same case with `require(...)`: an
    /// empty list is a caller bug, not a "wrong passphrase", and must not be reported as one.
    case noCandidates

    public var errorDescription: String? {
        switch self {
        case .noCandidates:
            return "Unsealing needs at least one passphrase candidate."
        }
    }
}

public struct PassphraseFallbackOutcome {
    public let header: ManifestHeader
    public let records: [BackupRecord]
    /// How many candidates were actually tried (1...cap).
    public let attempts: Int
    /// 0-based position of the candidate that opened the container.
    public let succeededAtIndex: Int

    public init(
        header: ManifestHeader,
        records: [BackupRecord],
        attempts: Int,
        succeededAtIndex: Int
    ) {
        self.header = header
        self.records = records
        self.attempts = attempts
        self.succeededAtIndex = succeededAtIndex
    }
}

/// Ordered multi-passphrase unsealing: "try the current passphrase, then the ones this device
/// used to use".
///
/// Mirrors Android `BackupCodec.unseal(sealed, plain, passphrases: List<PassphraseProvider>)`:
/// candidates are tried **in order**, and only one specific failure means "try the next one".
///
/// ### Which failures continue, and which abort
///
/// | error | meaning | behaviour |
/// |---|---|---|
/// | `BackupFormatError.wrongPassphrase` | the AEAD tag did not verify with this key | **next candidate** |
/// | `BackupFormatError.badMagic` | not an `SBKI` container at all | abort immediately |
/// | `BackupFormatError.unsupportedVersion` | written by a newer format version | abort immediately |
/// | `BackupFormatError.corruptPayload` | truncated header, or tag verified but the JSON did not parse | abort immediately |
/// | anything else (IO, host error) | not a passphrase problem | abort immediately |
///
/// The abort rules are the whole point: a container that is structurally broken would otherwise
/// burn every candidate (each one is a full HKDF + AES-GCM open over the payload) and then report
/// "wrong passphrase", which is exactly the wrong thing to tell a user whose file is damaged.
///
/// One honest limitation, inherited from the container: `SBKI` uses AES-GCM, so a corrupted
/// ciphertext and a wrong passphrase are the same observed failure — the tag is a single check.
/// The container deliberately reports the actionable one (`.wrongPassphrase`), which means a
/// damaged container does consume candidates up to the cap. That is why there is a cap at all:
/// it bounds the wasted KDF work to `maxAttempts`, and it is why nothing here may loop.
///
/// ### Order stability
///
/// The candidate list is the caller's order, with the *primary* (sealing) passphrase first and
/// duplicates dropped by object identity, keeping the first occurrence. There is no sorting, no
/// set iteration and no "try the most likely first" heuristic: the same inputs must produce the
/// same attempt sequence on every run, or a user's passphrase history becomes a lottery.
public enum BackupPassphraseFallback {
    /// Four attempts is the shipped default: enough for "current + a couple of rekeys", small
    /// enough that a wrong-passphrase diagnosis stays interactive.
    public static let defaultMaxAttempts = 4

    /// Pure classification — the only place the "continue or abort" decision is made.
    public static func shouldTryNextCandidate(after error: any Error) -> Bool {
        guard let formatError = error as? BackupFormatError else { return false }
        if case .wrongPassphrase = formatError { return true }
        return false
    }

    /// Builds the ordered candidate list: `primary` first, then `history` in its given order,
    /// duplicates removed by identity, truncated to `maxAttempts`.
    public static func orderedCandidates(
        primary: any PassphraseProvider,
        history: [any PassphraseProvider],
        maxAttempts: Int = defaultMaxAttempts
    ) -> [any PassphraseProvider] {
        var result: [any PassphraseProvider] = []
        for candidate in [primary] + history {
            guard !result.contains(where: { $0 === candidate }) else { continue }
            result.append(candidate)
            if result.count >= max(1, maxAttempts) { break }
        }
        return result
    }

    /// Tries each candidate in order until one opens the container.
    ///
    /// - Parameter maxAttempts: hard cap on candidates tried. `<= 0` means "no cap" — but the
    ///   list itself still bounds it, so this can never loop.
    /// - Throws: `.noCandidates` for an empty list; otherwise the **last** error the candidates
    ///   produced (Android rethrows its last `AuthenticationFailed`), or the first non-passphrase
    ///   error, immediately.
    public static func unseal(
        _ data: Data,
        candidates: [any PassphraseProvider],
        maxAttempts: Int = defaultMaxAttempts,
        open: (Data) throws -> (header: ManifestHeader, records: [BackupRecord])
    ) async throws -> PassphraseFallbackOutcome {
        guard !candidates.isEmpty else { throw BackupPassphraseError.noCandidates }
        let cap = maxAttempts <= 0 ? candidates.count : min(maxAttempts, candidates.count)

        var lastPassphraseError: (any Error)?
        for (index, provider) in candidates.prefix(cap).enumerated() {
            let secret = try await provider.passphrase()
            do {
                let opened = try open(secret)
                return PassphraseFallbackOutcome(
                    header: opened.header,
                    records: opened.records,
                    attempts: index + 1,
                    succeededAtIndex: index
                )
            } catch {
                guard shouldTryNextCandidate(after: error) else { throw error }
                lastPassphraseError = error
            }
        }
        // Every candidate was tried and every one failed the same way. Rethrow the container's
        // own error so the caller keeps the wording users already see.
        throw lastPassphraseError ?? BackupPassphraseError.noCandidates
    }

    /// Convenience over the module's container: `open` is `BackupContainer.unseal`.
    public static func unseal(
        _ data: Data,
        candidates: [any PassphraseProvider],
        maxAttempts: Int = defaultMaxAttempts
    ) async throws -> PassphraseFallbackOutcome {
        try await unseal(data, candidates: candidates, maxAttempts: maxAttempts) { secret in
            try BackupContainer.unseal(data, passphrase: secret)
        }
    }
}
