package io.sanato.appkit.backup.format

import io.sanato.appkit.backup.archive.ArchiveBuilder
import io.sanato.appkit.backup.core.BackupRecord
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.remote.BackupOrchestrator
import io.sanato.appkit.backup.remote.RemoteBackupStore
import io.sanato.appkit.backup.testing.FakeBackupDataSource
import io.sanato.appkit.backup.testing.FakeBackupRestoreTarget
import io.sanato.appkit.backup.testing.InMemoryRemoteBackupStore
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * 裸 zip（legacy `PLAIN_ZIP`）是**未认证**的历史格式：`LegacySdbCodec.detect()` 只看前 4 个
 * 字节是不是 `PK\x03\x04`，口令一个字节都不参与，manifest 的 `payloadSchema` 校验也不生效
 * （见 `ManifestCodec.decodeLegacy`）。把它当成"可以恢复的备份"等于承认"任何能往备份目录写
 * 文件的人都能往用户库里注入任意记录"，而且 `restore()` 用 `maxByName()` 取最新快照，
 * 一个 `snapshot_9999999999999.sdb` 就能把真实密文快照顶掉。
 *
 * 因此默认**拒绝**（`AuthenticationFailed` 语义），只在本机显式 opt-in 时放行。
 * 每个"拒绝"用例旁边都有正向对照：合法的 SBK1 容器照旧能恢复——否则这些断言只是在证明
 * "所有恢复都失败了"。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class PlainZipRestoreOptInTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val passphrase = PassphraseProvider { "test-passphrase".toByteArray() }

    private suspend fun plainZipWithRecord(id: String): File {
        val zip = File(tmp.newFolder(), "plain.zip")
        // 用 SDK 自己的 builder 造一个"完全合法"的明文归档——如果这条路径被放行，
        // 下面这条记录真的会被写进宿主库。
        ArchiveBuilder.build(
            outputZip = zip,
            payloadSchema = SCHEMA,
            payloadSchemaVersion = 1,
            producer = "",
            createdAtMillis = 1L,
            records = listOf(BackupRecord(id, 1L, 1L, """{"id":"$id"}""", emptyList())),
            includeMediaBytes = false,
            resolveMedia = { null },
        )
        return zip
    }

    private suspend fun assertRejected(block: suspend () -> Unit): BackupFormatException.AuthenticationFailed {
        val error = runCatching { block() }.exceptionOrNull()
        assertTrue("expected AuthenticationFailed but got $error", error is BackupFormatException.AuthenticationFailed)
        return error as BackupFormatException.AuthenticationFailed
    }

    @Test
    fun `unseal rejects an unauthenticated plain zip by default`() =
        runTest {
            val plainZip = plainZipWithRecord("injected")
            val output = File(tmp.newFolder(), "out.zip")

            assertRejected { Sbk1BackupCodec().unseal(plainZip, output, listOf(passphrase)) }

            assertFalse("默认拒绝时不得产出任何明文", output.exists())
        }

    /** 口令候选存在与否都不能成为"放行裸 zip"的理由——那正是原来的洞。 */
    @Test
    fun `unseal rejects a plain zip even when several passphrase candidates are supplied`() =
        runTest {
            val plainZip = plainZipWithRecord("injected")
            val output = File(tmp.newFolder(), "out.zip")
            val candidates = listOf(passphrase, PassphraseProvider { "other".toByteArray() })

            assertRejected { Sbk1BackupCodec().unseal(plainZip, output, candidates) }

            assertFalse(output.exists())
        }

    /** 正向对照：显式 opt-in 之后裸 zip 仍然按老语义原样透传（这是有意的兼容开关）。 */
    @Test
    fun `unseal copies a plain zip when the codec is explicitly opted in`() =
        runTest {
            val plainZip = plainZipWithRecord("legacy")
            val output = File(tmp.newFolder(), "out.zip")

            Sbk1BackupCodec(allowUnauthenticatedLegacyRestore = true).unseal(plainZip, output, listOf(passphrase))

            assertArrayEquals(plainZip.readBytes(), output.readBytes())
        }

    /** 正向对照：默认构造的 codec 对真正的 SBK1 容器行为完全不变。 */
    @Test
    fun `a real SBK1 container still unseals with the default codec`() =
        runTest {
            val codec = Sbk1BackupCodec()
            val plain = File(tmp.newFolder(), "plain.bin").apply { writeBytes("authenticated payload".toByteArray()) }
            val sealed = File(plain.parentFile, "sealed.sdb")
            codec.seal(plain, sealed, passphrase)
            val output = File(plain.parentFile, "out.bin")

            codec.unseal(sealed, output, listOf(passphrase))

            assertArrayEquals(plain.readBytes(), output.readBytes())
        }

    /**
     * 攻击现场：备份目录里放一份裸 zip，名字比真实快照"更新"（文件名是定长 epoch millis，
     * `maxByName()` 取最大）。修复前它会被当成最新快照导入，真实快照反而不被读。
     */
    @Test
    fun `restore refuses a plain zip planted as the newest snapshot`() =
        runTest {
            val store = InMemoryRemoteBackupStore()
            val dataSource = FakeBackupDataSource(payloadSchema = SCHEMA)
            dataSource.seed(BackupRecord("real", 1L, 1L, """{"id":"real"}""", emptyList()))
            val target = FakeBackupRestoreTarget(tmp.newFolder())
            val orch = orchestrator(store, dataSource, target, Sbk1BackupCodec())
            orch.writeSnapshot(snapshotTimeMillis = 5_000L)

            store.upload(
                RemoteBackupStore.FOLDER_SNAPSHOTS,
                "snapshot_9999999999999.sdb",
                plainZipWithRecord("injected"),
            )

            assertRejected { orch.restore() }
            assertTrue("注入的记录绝不能落进宿主库", target.accepted.isEmpty())
        }

    /** 同一条恢复链路的正向对照：没有裸 zip 时快照照旧能恢复。 */
    @Test
    fun `restore still imports a real snapshot`() =
        runTest {
            val store = InMemoryRemoteBackupStore()
            val dataSource = FakeBackupDataSource(payloadSchema = SCHEMA)
            dataSource.seed(BackupRecord("real", 1L, 1L, """{"id":"real"}""", emptyList()))
            val target = FakeBackupRestoreTarget(tmp.newFolder())
            val orch = orchestrator(store, dataSource, target, Sbk1BackupCodec())
            orch.writeSnapshot(snapshotTimeMillis = 5_000L)

            val restored = orch.restore()

            assertEquals(1, restored)
            assertEquals(listOf("real"), target.accepted.map { it.id })
        }

    private fun orchestrator(
        store: InMemoryRemoteBackupStore,
        dataSource: FakeBackupDataSource,
        target: FakeBackupRestoreTarget,
        codec: BackupCodec,
    ) = BackupOrchestrator(
        store = store,
        dataSource = dataSource,
        restoreTarget = target,
        sealPassphrase = passphrase,
        unsealPassphrases = listOf(passphrase),
        workDir = tmp.newFolder(),
        codec = codec,
        ioDispatcher = UnconfinedTestDispatcher(),
    )

    private companion object {
        const val SCHEMA = "test.schema"
    }
}
