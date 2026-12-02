package io.sanato.appkit.backup.remote

import io.sanato.appkit.backup.archive.ArchiveBuilder
import io.sanato.appkit.backup.core.BackupRecord
import io.sanato.appkit.backup.core.PassphraseProvider
import io.sanato.appkit.backup.format.Sbk1BackupCodec
import io.sanato.appkit.backup.testing.FakeBackupDataSource
import io.sanato.appkit.backup.testing.FakeBackupRestoreTarget
import io.sanato.appkit.backup.testing.InMemoryRemoteBackupStore
import io.sanato.appkit.backup.testing.RecordingBackupLogger
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * manifest 里的媒体名是**解密后的宿主/历史数据**，不是可信输入：`BackupOrchestrator`
 * 原来直接 `File(mediaDir, name)` 写/读，一个 `../escape.jpg` 就能把字节读进宿主的
 * resolvedMedia（恢复时又把远端的密文解密写到媒体目录之外）。
 *
 * `ArchiveReader` 早就有一套完整的名字策略（`..`、绝对路径、反斜杠、盘符、canonical 前缀），
 * 但编排层一条都没用——两处不对称。修复后两处共用同一份实现，不合规的名字**丢弃该条并
 * warn**（记录正文照常导入，媒体缺失不能让整条记录失败）。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class HostileMediaNameTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val passphrase = PassphraseProvider { "test-passphrase".toByteArray() }
    private val codec = Sbk1BackupCodec()

    private suspend fun sealedSnapshot(
        recordId: String,
        mediaNames: List<String>,
    ): File {
        val zip = File(tmp.newFolder(), "plain.zip")
        ArchiveBuilder.build(
            outputZip = zip,
            payloadSchema = SCHEMA,
            payloadSchemaVersion = 1,
            producer = "",
            createdAtMillis = 5_000L,
            records = listOf(BackupRecord(recordId, 1L, 1L, """{"id":"$recordId"}""", mediaNames)),
            includeMediaBytes = false,
            resolveMedia = { null },
        )
        return File(zip.parentFile, "snapshot.sdb").also {
            codec.seal(zip, it, passphrase)
        }
    }

    private fun orchestrator(
        store: InMemoryRemoteBackupStore,
        target: FakeBackupRestoreTarget,
        logger: RecordingBackupLogger,
    ) = BackupOrchestrator(
        store = store,
        dataSource = FakeBackupDataSource(payloadSchema = SCHEMA),
        restoreTarget = target,
        sealPassphrase = passphrase,
        unsealPassphrases = listOf(passphrase),
        workDir = tmp.newFolder(),
        codec = codec,
        logger = logger,
        ioDispatcher = UnconfinedTestDispatcher(),
    )

    /** 读侧：本机媒体目录之外同名文件不能被当成"这条记录的媒体"。 */
    @Test
    fun `restore never reads media from outside the media directory`() =
        runTest {
            val store = InMemoryRemoteBackupStore()
            val mediaDir = tmp.newFolder("media")
            val outside = File(mediaDir.parentFile, "escape.jpg").apply { writeBytes(ByteArray(8) { 9 }) }
            val outsideBytes = outside.readBytes()
            val target = FakeBackupRestoreTarget(mediaDir)
            val logger = RecordingBackupLogger()
            store.upload(
                RemoteBackupStore.FOLDER_SNAPSHOTS,
                "snapshot_5000.sdb",
                sealedSnapshot("r1", listOf("../escape.jpg")),
            )

            orchestrator(store, target, logger).restore()

            val resolved = target.resolvedMediaByRecordId["r1"].orEmpty()
            assertTrue(
                "越界媒体名必须被丢弃，实际 resolved=${resolved.keys}",
                "../escape.jpg" !in resolved,
            )
            assertArrayEquals("媒体目录之外的文件不得被改写", outsideBytes, outside.readBytes())
            assertEquals("正文照常导入（媒体缺失不能让整条记录失败）", listOf("r1"), target.accepted.map { it.id })
            assertTrue(
                "不合规的媒体名必须 warn，不能静默: ${logger.warnings}",
                logger.warnings.any { it.contains("../escape.jpg") },
            )
        }

    /** 写侧：远端 media 库里一个 `../` 名字的密文，解密后不能落到媒体目录之外。 */
    @Test
    fun `restore never writes media outside the media directory`() =
        runTest {
            val store = InMemoryRemoteBackupStore()
            val mediaDir = tmp.newFolder("media")
            val escapeTarget = File(mediaDir.parentFile, "escape.jpg")
            val target = FakeBackupRestoreTarget(mediaDir)
            val logger = RecordingBackupLogger()
            store.upload(
                RemoteBackupStore.FOLDER_SNAPSHOTS,
                "snapshot_5000.sdb",
                sealedSnapshot("r1", listOf("../escape.jpg")),
            )
            // 远端确实有这份"媒体"：修复前它会一路 unseal 到 mediaDir/../escape.jpg。
            val sealedMedia = File(tmp.newFolder(), "m.sdb")
            val plainMedia = File(sealedMedia.parentFile, "m.bin").apply { writeBytes(ByteArray(16) { 3 }) }
            codec.seal(plainMedia, sealedMedia, passphrase)
            store.upload(RemoteBackupStore.FOLDER_MEDIA, "../escape.jpg.sdb", sealedMedia)

            orchestrator(store, target, logger).restore()

            assertTrue("媒体目录之外不得出现任何解密产物: $escapeTarget", !escapeTarget.exists())
            assertEquals(listOf("r1"), target.accepted.map { it.id })
        }

    /** 正向对照：正常名字的媒体照旧从本地/远端解析出来。 */
    @Test
    fun `a well formed media name still resolves from local and remote`() =
        runTest {
            val store = InMemoryRemoteBackupStore()
            val mediaDir = tmp.newFolder("media")
            File(mediaDir, "local.jpg").apply { writeBytes(ByteArray(4) { 1 }) }
            val target = FakeBackupRestoreTarget(mediaDir)
            val logger = RecordingBackupLogger()
            store.upload(
                RemoteBackupStore.FOLDER_SNAPSHOTS,
                "snapshot_5000.sdb",
                sealedSnapshot("r1", listOf("local.jpg", "remote.jpg")),
            )
            val sealedMedia = File(tmp.newFolder(), "m.sdb")
            val plainMedia = File(sealedMedia.parentFile, "m.bin").apply { writeBytes(ByteArray(16) { 3 }) }
            codec.seal(plainMedia, sealedMedia, passphrase)
            store.upload(RemoteBackupStore.FOLDER_MEDIA, "remote.jpg.sdb", sealedMedia)

            orchestrator(store, target, logger).restore()

            val resolved = target.resolvedMediaByRecordId["r1"].orEmpty()
            assertEquals(setOf("local.jpg", "remote.jpg"), resolved.keys)
            assertTrue("远端媒体必须真的落进媒体目录", File(mediaDir, "remote.jpg").isFile)
            assertTrue("正常路径不该有媒体 warn: ${logger.warnings}", logger.warnings.none { it.contains("remote.jpg") })
        }

    /** 绝对路径 / 盘符 / 反斜杠同样是"不合规"，与 `ArchiveReader` 的策略必须一致。 */
    @Test
    fun `absolute drive letter and backslash media names are dropped too`() =
        runTest {
            val hostile = listOf("/tmp/abs.jpg", "C:win.jpg", "dir\\back.jpg", "", " ")
            val store = InMemoryRemoteBackupStore()
            val mediaDir = tmp.newFolder("media")
            val target = FakeBackupRestoreTarget(mediaDir)
            val logger = RecordingBackupLogger()
            store.upload(
                RemoteBackupStore.FOLDER_SNAPSHOTS,
                "snapshot_5000.sdb",
                sealedSnapshot("r1", hostile),
            )

            orchestrator(store, target, logger).restore()

            assertTrue(
                "不合规名字都必须被丢弃，实际=${target.resolvedMediaByRecordId["r1"].orEmpty().keys}",
                target.resolvedMediaByRecordId["r1"].orEmpty().isEmpty(),
            )
            assertEquals(listOf("r1"), target.accepted.map { it.id })
        }

    private companion object {
        const val SCHEMA = "test.schema"
    }
}
