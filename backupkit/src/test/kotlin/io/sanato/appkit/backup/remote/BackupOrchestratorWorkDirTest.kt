package io.sanato.appkit.backup.remote

import io.sanato.appkit.backup.core.BackupRecord
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.testing.FakeBackupDataSource
import io.sanato.appkit.backup.testing.FakeBackupRestoreTarget
import io.sanato.appkit.backup.testing.InMemoryRemoteBackupStore
import io.sanato.appkit.backup.testing.RecordingBackupLogger
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * `workDir` 里躺的是**明文**：快照/整包/单条 zip、解密后的媒体、审计下载的密文与明文。
 *
 * 旧实现只在 `finally` 里逐个删，再配一个前缀白名单兜底（`media_dl_`/`media_pl_`/`restore_`），
 * 而实际写出的名字是 `snapshot_*.zip`（全量明文备份）、`bundle_*.zip`、`bk_entry_*.zip`、
 * `snapshot_seal_*.sdb`、`audit_*`——白名单从一开始就不覆盖它们。进程被系统回收（几百 MB
 * 的 bundle 尤其容易）就永久留下全部记录 + 媒体明文字节。
 *
 * 修复方向：不再维护名字白名单，改成"每次操作进入时把 workDir 整目录清空，SDK 只在
 * 自己的子目录里落临时文件"。下面的用例用**任意名字**的残留文件验证这一点（白名单式实现
 * 必然只认得其中几个）。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class BackupOrchestratorWorkDirTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val passphrase = PassphraseProvider { "test-passphrase".toByteArray() }

    private fun orchestrator(
        store: InMemoryRemoteBackupStore,
        dataSource: FakeBackupDataSource = FakeBackupDataSource(payloadSchema = "test.schema"),
        workDir: File,
        logger: RecordingBackupLogger = RecordingBackupLogger(),
    ) = BackupOrchestrator(
        store = store,
        dataSource = dataSource,
        restoreTarget = FakeBackupRestoreTarget(tmp.newFolder()),
        sealPassphrase = passphrase,
        unsealPassphrases = listOf(passphrase),
        workDir = workDir,
        logger = logger,
        ioDispatcher = UnconfinedTestDispatcher(),
    )

    private fun seedResidue(workDir: File): List<File> {
        workDir.mkdirs()
        // 名字刻意覆盖"旧白名单认识的"和"旧白名单不认识的"两类，再混一个纯属未来的名字。
        val names =
            listOf(
                "snapshot_1700000000000.zip",
                "bundle_1700000000000.zip",
                "bk_entry_1700000000000.zip",
                "snapshot_seal_1700000000000.sdb",
                "audit_1700000000000.zip",
                "media_dl_1700000000000.sdb",
                "media_1700000000000.sdb",
                "some_future_temp_file.bin",
            )
        val files = names.map { name -> File(workDir, name).apply { writeBytes(ByteArray(1024) { 7 }) } }
        // 子目录里的残留也必须清掉（SDK 自己的暂存区）。
        val nested = File(workDir, "backupkit-work/snapshot_1.zip").apply { parentFile.mkdirs() }
        nested.writeBytes(ByteArray(1024) { 7 })
        return files + nested
    }

    private fun filesUnder(dir: File): List<File> =
        if (!dir.exists()) emptyList() else dir.walkTopDown().filter { it.isFile }.toList()

    @Test
    fun `residue from a killed process is wiped before the next operation runs`() =
        runTest {
            val workDir = tmp.newFolder()
            val residue = seedResidue(workDir)
            val orch = orchestrator(InMemoryRemoteBackupStore(), workDir = workDir)

            orch.restore() // 空远端，一行都不恢复——但进入操作就应该清干净

            assertEquals("上一次进程留下的明文必须一个不剩: ${filesUnder(workDir)}", emptyList<File>(), filesUnder(workDir))
            assertTrue("残留文件本来就该存在过（自检）", residue.isNotEmpty())
        }

    @Test
    fun `residue is wiped before a snapshot too`() =
        runTest {
            val workDir = tmp.newFolder()
            seedResidue(workDir)
            val dataSource = FakeBackupDataSource(payloadSchema = "test.schema")
            dataSource.seed(BackupRecord("1", 1L, 1L, """{"id":"1"}""", emptyList()))
            val orch = orchestrator(InMemoryRemoteBackupStore(), dataSource, workDir)

            orch.writeSnapshot(snapshotTimeMillis = 5_000L)

            assertEquals(emptyList<File>(), filesUnder(workDir))
        }

    /** 正常路径也不许留下任何临时文件（原来靠 finally + 前缀白名单，两边都会漏）。 */
    @Test
    fun `a successful snapshot leaves no plaintext behind`() =
        runTest {
            val workDir = tmp.newFolder()
            val dataSource = FakeBackupDataSource(payloadSchema = "test.schema")
            dataSource.seed(BackupRecord("1", 1L, 1L, """{"id":"1"}""", emptyList()))
            val orch = orchestrator(InMemoryRemoteBackupStore(), dataSource, workDir)

            orch.writeSnapshot(snapshotTimeMillis = 5_000L)
            orch.auditRemote()

            assertEquals(emptyList<File>(), filesUnder(workDir))
        }

    /** 失败路径同样不能留：上传炸掉时 media_* / *_seal_* 已经在盘上了。 */
    @Test
    fun `a failed snapshot leaves no plaintext behind`() =
        runTest {
            val workDir = tmp.newFolder()
            val dataSource = FakeBackupDataSource(payloadSchema = "test.schema")
            dataSource.seed(BackupRecord("1", 1L, 1L, """{"id":"1"}""", emptyList()))
            val store = InMemoryRemoteBackupStore()
            store.failNextUpload = true
            val orch = orchestrator(store, dataSource, workDir)

            runCatching { orch.writeSnapshot(snapshotTimeMillis = 5_000L) }

            assertEquals(emptyList<File>(), filesUnder(workDir))
        }

    // ── 不删"不是自己建的东西" ──────────────────────────────────────────

    @Test
    fun aDirectoryThatIsNotOursIsRefusedInsteadOfWiped() =
        runTest {
            // 传进来的目录可能根本不是 scratch：宿主最容易写的就是 cacheDir / filesDir 本身。
            // "进入就清空" 在这种输入上等于删用户数据，所以必须先确认这个目录是 SDK 自己
            // 建的（空目录或带我们的标记），否则拒绝执行并且一个字节都不动。
            val work = tmp.newFolder("shared")
            val userFile = File(work, "user-notes.txt").apply { writeText("irreplaceable") }

            val failure =
                runCatching { orchestrator(InMemoryRemoteBackupStore(), workDir = work).writeSnapshot(1L) }
                    .exceptionOrNull()

            assertTrue("a foreign directory must be refused, got: $failure", failure != null)
            assertTrue(
                "the refusal must name workDir and say what to do: ${failure!!.message}",
                failure.message.orEmpty().contains("workDir"),
            )
            assertEquals("nothing may be deleted", "irreplaceable", userFile.readText())
        }

    @Test
    fun anEmptyDirectoryIsAdoptedAndWipedOnTheNextRun() =
        runTest {
            // Behavioural proof of adoption — deliberately not keyed on the marker's file name,
            // so renaming the marker cannot silently break this test.
            val work = tmp.newFolder("fresh")
            val orchestrator = orchestrator(InMemoryRemoteBackupStore(), workDir = work)
            orchestrator.writeSnapshot(1L)

            val leftover = File(work, "leftover.bin").apply { writeText("from a killed run") }
            orchestrator.writeSnapshot(2L)

            assertTrue("after adoption the directory is ours and can be wiped", !leftover.exists())
        }

    @Test
    fun aDirectoryLeftByThePreviousVersionIsRefusedRatherThanSilentlyWiped() =
        runTest {
            // The previous implementation wrote snapshot_*.zip straight into workDir, so an
            // upgrade can find a non-empty, unmarked directory. It holds *plaintext backups*, so
            // deleting it is arguably fine and deleting something else is not — and we cannot
            // tell the two apart. Refuse, and say what to do; a crashed first run after upgrade
            // is much cheaper than deleting a host's files.
            val work = tmp.newFolder("upgraded")
            val old = File(work, "snapshot_1700000000000.zip").apply { writeText("plaintext backup") }

            val failure =
                runCatching { orchestrator(InMemoryRemoteBackupStore(), workDir = work).writeSnapshot(1L) }
                    .exceptionOrNull()

            assertTrue("must refuse rather than guess", failure != null)
            assertTrue("the inherited file must survive the refusal", old.exists())
        }
}
