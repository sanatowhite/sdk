package io.sanato.appkit.integrity

/**
 * What the running app's signing certificate turned out to be, compared with the set the host
 * declared as *its own*.
 *
 * [Unknown] is a first-class answer on purpose: "I could not read the signature" is neither a
 * pass nor a failure, and code that collapses it into either is the bug this module exists to
 * avoid. The direction of trust is `Match` only when the comparison actually happened.
 */
public sealed interface SignatureState {
    /**
     * The certificate(s) the running binary is signed with are exactly the expected set. On a
     * v3-rotated install this is also reached when the expected set is part of the app's signing
     * lineage — see [SignatureInspector] for why equality alone is not enough.
     */
    public data object Match : SignatureState

    /**
     * The running binary is signed with something else. [actual] and [expected] are lowercase-hex
     * SHA-256 digests of the certificate DER, so both sides of a report are greppable and
     * comparable in telemetry.
     */
    public data class Mismatch(
        val actual: Set<String>,
        val expected: Set<String>,
    ) : SignatureState

    /**
     * The check could not be completed. [reason] is a short, stable, human-readable explanation
     * (it is not derived from a user value; it is safe to send to telemetry).
     */
    public data class Unknown(
        val reason: String,
    ) : SignatureState
}
