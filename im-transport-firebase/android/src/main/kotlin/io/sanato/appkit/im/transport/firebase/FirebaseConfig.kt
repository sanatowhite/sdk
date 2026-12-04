package io.sanato.appkit.im.transport.firebase

import io.sanato.appkit.core.common.AppResult

/**
 * Supplies a Firebase **ID token** (not an API key, not a service account).
 *
 * The token is what makes `request.auth.uid` non-null in the Security Rules, and
 * the uid is what isolates `/c2s/{uid}` from `/s2c/{uid}` for every other user.
 * A service account must never appear on the device — that is the whole reason
 * this transport can be a production path while a baked-in `xoxb-` cannot
 * (docs/im-sdk-architecture.md §7.6.5, §10.1).
 *
 * Wiring: adapt `:auth-firebase`'s `AuthTokenProvider`; the transport does not
 * depend on Firebase Auth so the host can also supply a token from any other
 * identity provider.
 */
public fun interface FirebaseIdTokenProvider {
    public suspend fun token(): AppResult<String>
}

/**
 * Where this carrier reads and writes. Everything is relative to one RTDB
 * database URL; the uid/device scoping lives in [FirebaseTransportConfig].
 *
 * A regional database (`https://<db>.<region>.firebasedatabase.app`) must be used
 * for anything outside `us-central1`; the location is fixed at creation time and
 * cannot be changed later (§7.6.5 地域只能建库时选).
 */
public class FirebaseTransportConfig private constructor(
    public val databaseUrl: String,
    public val uid: String,
    public val deviceId: String,
) {
    public class Builder(
        private val databaseUrl: String,
        private val uid: String,
        private val deviceId: String,
    ) {
        public fun build(): FirebaseTransportConfig {
            require(databaseUrl.startsWith("https://")) { "databaseUrl must be https://" }
            require(uid.isNotEmpty()) { "uid must not be empty" }
            require(deviceId.isNotEmpty()) { "deviceId must not be empty" }
            return FirebaseTransportConfig(databaseUrl.trimEnd('/'), uid, deviceId)
        }
    }

    public val c2sRoot: String get() = "/c2s/$uid"
    public val s2cRoot: String get() = "/s2c/$uid/$deviceId"
    public val cursorPath: String get() = "/cursors/$uid/$deviceId"
    public val handshakeReqRoot: String get() = "/handshake_req/$uid"
    public val handshakeResRoot: String get() = "/handshake_res/$uid"

    override fun toString(): String = "FirebaseTransportConfig(db=$databaseUrl, device=$deviceId)"
}
