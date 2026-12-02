package io.sanato.apptemplate.demo

import android.app.Activity
import io.sanato.appkit.backup.core.BackupDataSource
import io.sanato.appkit.backup.core.BackupRecord
import io.sanato.appkit.backup.core.BackupRestoreTarget
import io.sanato.appkit.backup.core.ManifestHeader
import io.sanato.appkit.backup.core.RecordSummary
import io.sanato.appkit.backup.remote.RemoteBackupStore
import io.sanato.appkit.backup.remote.RemoteFile
import io.sanato.appkit.core.auth.AuthError
import io.sanato.appkit.core.auth.AuthProvider
import io.sanato.appkit.core.auth.AuthRepository
import io.sanato.appkit.core.auth.AuthState
import io.sanato.appkit.core.auth.AuthTokenProvider
import io.sanato.appkit.core.auth.AuthUser
import io.sanato.appkit.core.auth.PhoneAuthEvent
import io.sanato.appkit.core.auth.PhoneVerificationId
import io.sanato.appkit.core.auth.SignOutReason
import io.sanato.appkit.core.common.AppResult
import io.sanato.appkit.core.files.FileStore
import io.sanato.appkit.core.telemetry.AnrReport
import io.sanato.appkit.core.telemetry.FrameReport
import io.sanato.appkit.core.telemetry.NetworkRequestReport
import io.sanato.appkit.core.telemetry.StartupReport
import io.sanato.appkit.core.telemetry.Telemetry
import io.sanato.appkit.permissionkit.PermissionGateway
import io.sanato.appkit.permissionkit.PermissionKind
import io.sanato.appkit.permissionkit.PermissionStatus
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.flowOf
import java.io.File
import kotlin.time.Duration

// The fakes the spec asks for, all in `:app` — the demo is a host, so a fake repository lives in the
// host, never in a published module. Nothing here is a mock of production behaviour; each one exists
// because the real implementation needs credentials, a device prompt or a network.

/** Every typed signal the demo emits, kept in order so a row can assert on it. */
class RecordingTelemetry : Telemetry {
    data class Record(
        val kind: String,
        val payload: String,
    )

    private val lock = Any()
    private val entries = mutableListOf<Record>()

    val records: List<Record> get() = synchronized(lock) { entries.toList() }

    fun clear() = synchronized(lock) { entries.clear() }

    override val isEnabled: Boolean = true

    private fun record(
        kind: String,
        payload: String,
    ) = synchronized(lock) { entries += Record(kind, payload) }

    override fun event(
        name: String,
        params: Map<String, Any?>,
    ) = record("event", "$name $params")

    override fun screenView(screenName: String) = record("screenView", screenName)

    override fun startup(report: StartupReport) = record("startup", report.toString())

    override fun frame(report: FrameReport) = record("frame", report.toString())

    override fun networkRequest(report: NetworkRequestReport) = record("networkRequest", report.toString())

    override fun crash(
        throwable: Throwable,
        fatal: Boolean,
    ) = record("crash", "fatal=$fatal ${throwable.message}")

    override fun anr(report: AnrReport) = record("anr", report.toString())
}

/**
 * Drives `AuthState` through the five states the spec names. `:core-auth` models `Unknown`,
 * `SignedOut` and `SignedIn`; "signingIn" is a screen-level concern (`SignInUiState.inProgress`),
 * so the fake exposes it separately and records it in [transitions] instead of inventing a state
 * the published API does not have.
 */
class FakeAuthRepository : AuthRepository {
    private val state = MutableStateFlow<AuthState>(AuthState.Unknown)
    override val authState: StateFlow<AuthState> = state.asStateFlow()

    val transitions = mutableListOf<String>()

    @Volatile
    var inProgressProvider: AuthProvider? = null
        private set

    @Volatile
    var failNextSignInWith: AuthError? = null

    private val signedInUser =
        AuthUser(
            uid = "demo-uid",
            email = "demo@example.com",
            displayName = "Demo User",
            photoUrl = null,
            phoneNumber = null,
            isEmailVerified = true,
            isAnonymous = false,
            providers = setOf(AuthProvider.Password),
            createdAtMillis = 1_700_000_000_000L,
            lastSignInAtMillis = 1_700_000_000_000L,
        )

    private fun moveTo(next: AuthState) {
        state.value = next
        transitions += describe(next)
    }

    private fun describe(next: AuthState): String =
        when (next) {
            AuthState.Unknown -> "unknown"
            is AuthState.SignedOut -> "signedOut(${next.reason})"
            is AuthState.SignedIn -> "signedIn(${next.user.uid})"
        }

    /** `unknown → signedOut` — what a real repository does once the persisted session is checked. */
    fun settleSignedOut() = moveTo(AuthState.SignedOut(SignOutReason.NeverSignedIn))

    override suspend fun signInWithEmail(
        email: String,
        password: String,
    ): AppResult<AuthUser> {
        inProgressProvider = AuthProvider.Password
        transitions += "signingIn(Password)"
        if (email.isBlank() || password.isBlank()) {
            inProgressProvider = null
            return AppResult.Failure(AuthError.InvalidCredentials())
        }
        failNextSignInWith?.let { error ->
            failNextSignInWith = null
            inProgressProvider = null
            return AppResult.Failure(error)
        }
        inProgressProvider = null
        moveTo(AuthState.SignedIn(signedInUser))
        return AppResult.Success(signedInUser)
    }

    override suspend fun signUpWithEmail(
        email: String,
        password: String,
    ): AppResult<AuthUser> = signInWithEmail(email, password)

    override suspend fun sendPasswordResetEmail(email: String): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun sendEmailVerification(): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun updatePassword(newPassword: String): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun signInWithGoogle(activity: Activity): AppResult<AuthUser> = notWired()

    override suspend fun signInWithApple(activity: Activity): AppResult<AuthUser> = notWired()

    override fun signInWithPhoneNumber(
        activity: Activity,
        phoneNumber: String,
        autoRetrievalTimeout: Duration,
    ): Flow<PhoneAuthEvent> = flowOf(PhoneAuthEvent.CodeSent(PhoneVerificationId("demo-verification-id")))

    override fun resendPhoneVerificationCode(
        activity: Activity,
        phoneNumber: String,
        previous: PhoneVerificationId,
        autoRetrievalTimeout: Duration,
    ): Flow<PhoneAuthEvent> = flowOf(PhoneAuthEvent.CodeSent(previous))

    override suspend fun confirmPhoneVerificationCode(
        verificationId: PhoneVerificationId,
        smsCode: String,
    ): AppResult<AuthUser> = notWired()

    override suspend fun signOut(): AppResult<Unit> {
        moveTo(AuthState.SignedOut(SignOutReason.UserInitiated))
        return AppResult.Success(Unit)
    }

    override suspend fun deleteAccount(): AppResult<Unit> {
        moveTo(AuthState.SignedOut(SignOutReason.AccountDeleted))
        return AppResult.Success(Unit)
    }

    override suspend fun reauthenticateWithPassword(password: String): AppResult<Unit> = AppResult.Success(Unit)

    override suspend fun reloadUser(): AppResult<AuthUser> =
        (state.value as? AuthState.SignedIn)?.let { AppResult.Success(it.user) }
            ?: AppResult.Failure(AuthError.NotSignedIn())

    override suspend fun availableProviders(): Set<AuthProvider> = setOf(AuthProvider.Password)

    private fun notWired(): AppResult<AuthUser> = AppResult.Failure(AuthError.ProviderNotEnabled(AuthProvider.Google))
}

/**
 * Token source for the `:auth-net-hilt` row: hands out a stale token from cache, and a fresh one
 * only when asked to force a refresh — which is exactly the shape `AuthTokenAuthenticator` drives.
 */
class FakeAuthTokenProvider(
    private val freshToken: String,
) : AuthTokenProvider {
    @Volatile
    var refreshes: Int = 0
        private set

    @Volatile
    private var token: String = LoopbackServer.STALE_TOKEN

    override fun cachedIdToken(): String? = token

    override suspend fun currentIdToken(forceRefresh: Boolean): String? {
        if (forceRefresh) {
            refreshes++
            token = freshToken
        }
        return token
    }

    override suspend fun invalidateToken() {
        token = ""
    }
}

/**
 * Counts every `request()` call so the `permissions` row can prove that `OpenSettings` and
 * `DoNothing` never reach the gateway's `request`. No real prompt is ever shown.
 */
class RecordingPermissionGateway(
    @Volatile var status: PermissionStatus,
    @Volatile var askAgain: Boolean,
) : PermissionGateway {
    var requestCalls: Int = 0
        private set
    var settingsCalls: Int = 0
        private set

    fun reset() {
        requestCalls = 0
        settingsCalls = 0
    }

    override fun status(kind: PermissionKind): PermissionStatus = status

    override fun canAskAgain(kind: PermissionKind): Boolean = askAgain

    override suspend fun request(kind: PermissionKind): PermissionStatus {
        requestCalls++
        return status
    }

    override suspend fun openSettings(): Boolean {
        settingsCalls++
        return true
    }
}

/**
 * A `FileStore`-backed stand-in for Drive: the `backup` row runs the real `BackupOrchestrator`
 * against it, so the orchestration (seal → upload → verify → prune → unseal → restore) is
 * genuinely executed — only the remote is local.
 */
class FileStoreRemoteBackupStore(
    private val store: FileStore,
    private val scratchDir: File,
) : RemoteBackupStore {
    override suspend fun list(folder: String): List<RemoteFile> {
        val prefix = "$folder/"
        val listed =
            when (val result = store.list(prefix)) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> throw result.error
            }
        return listed.map { stored ->
            RemoteFile(id = stored.key, name = stored.key.removePrefix(prefix), size = stored.sizeBytes)
        }
    }

    override suspend fun uploadIfAbsent(
        folder: String,
        name: String,
        file: File,
    ): RemoteFile {
        if (store.exists("$folder/$name")) {
            return RemoteFile(id = "$folder/$name", name = name, size = file.length())
        }
        return upload(folder, name, file)
    }

    override suspend fun upload(
        folder: String,
        name: String,
        file: File,
    ): RemoteFile {
        val bytes = file.readBytes()
        when (val result = store.write("$folder/$name", bytes)) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> throw result.error
        }
        return RemoteFile(id = "$folder/$name", name = name, size = bytes.size.toLong())
    }

    override suspend fun download(
        fileId: String,
        dest: File,
    ) {
        val bytes =
            when (val result = store.read(fileId)) {
                is AppResult.Success -> result.data
                is AppResult.Failure -> throw result.error
            }
        dest.parentFile?.mkdirs()
        dest.writeBytes(bytes)
    }

    override suspend fun delete(fileId: String) {
        when (val result = store.delete(fileId)) {
            is AppResult.Success -> Unit
            is AppResult.Failure -> throw result.error
        }
    }
}

/** Three tiny records plus one media blob — enough for a manifest count and a byte diff. */
class DemoBackupDataSource(
    private val mediaFile: File,
) : BackupDataSource {
    private val records =
        listOf("alpha", "beta", "gamma").mapIndexed { index, id ->
            BackupRecord(
                id = id,
                createdAtMillis = 1_700_000_000_000L + index,
                modifiedAtMillis = 1_700_000_000_000L + index,
                body = """{"id":"$id","body":"demo record $id"}""",
                mediaNames = if (index == 0) listOf(mediaFile.name) else emptyList(),
            )
        }

    override val payloadSchema: String = "demo.records"
    override val payloadSchemaVersion: Int = 1

    override suspend fun listRecordSummaries(): List<RecordSummary> =
        records.map { RecordSummary(it.id, it.createdAtMillis, it.modifiedAtMillis) }

    override suspend fun loadRecord(id: String): BackupRecord? = records.firstOrNull { it.id == id }

    override suspend fun resolveLocalMedia(name: String): File? = mediaFile.takeIf { it.name == name && it.isFile }
}

/** Accepts every restored record and remembers it, so the row can diff bodies and media bytes. */
class RecordingRestoreTarget(
    private val mediaDir: File,
) : BackupRestoreTarget {
    val accepted = LinkedHashMap<String, BackupRecord>()
    val acceptedMedia = LinkedHashMap<String, File>()

    @Volatile
    var header: ManifestHeader? = null
        private set

    override fun mediaDirectory(): File = mediaDir

    override suspend fun onRestoreStart(header: ManifestHeader) {
        this.header = header
    }

    override suspend fun accept(
        record: BackupRecord,
        resolvedMedia: Map<String, File>,
    ): Boolean {
        accepted[record.id] = record
        acceptedMedia.putAll(resolvedMedia)
        return true
    }
}
