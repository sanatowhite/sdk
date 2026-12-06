package io.sanato.appkit.im.transport.relay

/**
 * Everything the direct transport needs. Coordinates only — the private key comes from the
 * `ImDeviceKeyStore`, never from configuration.
 *
 * @param baseURL the hub's reachable address, e.g. `https://power.example.com` or
 *   `http://100.64.0.7:7795`. Plain HTTP is acceptable because identity is the signed request and the
 *   body is sealed: TLS protects metadata, not authenticity.
 * @param conversationId `dm:<hostId>:<deviceId>` — the identity that survives a carrier switch.
 * @param hostId `upper-hex(SHA-256(SIK SPKI)[:8])`; bound into every signed transcript.
 * @param serverKeyId the `sik_*` id this client accepts for session responses.
 * @param hostPublicKeyBase64 the pinned SIK public key (SPKI DER, base64).
 */
public class RelayConfig(
    public val baseURL: String,
    public val deviceId: String,
    public val userId: String,
    public val conversationId: String,
    public val hostId: String,
    public val serverKeyId: String,
    public val hostPublicKeyBase64: String,
    /** SSE when available, polling otherwise. */
    public val preferStream: Boolean = true,
    public val pollIntervalMillis: Long = 5_000,
)
