package io.sanato.appkit.backup.format

import io.sanato.appkit.backup.core.PassphraseProvider
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.util.zip.CRC32

/**
 * 头部里 `kdfIterations`/`saltLength`/`ivLength`/`macLength`/`keyLength` 这五个字段是**未认证**的
 * （MAC 覆盖 header，但要先按这些字段算 MAC），却是 `PBKDF2` 轮数和 `IvParameterSpec` 长度
 * 的直接输入：
 *
 * - `kdfIterations = 0x7FFFFFFF` → PBKDF2 空转（ANR / 电池），任何校验都要在它之前；
 * - `ivLength = 1` → `InvalidAlgorithmParameterException`；
 * - `keyLength = 0` → `IllegalArgumentException`。
 *
 * 后两个**不继承** [BackupFormatException]，所以会从 `restore()` 里直接冒出去，宿主拿到的
 * 是"算法参数异常"而不是"这个备份文件不合法"。修复：`ContainerHeaderCodec.decode` 按规范
 * 常量硬校验（salt 16 / iv 16 / key 32 / mac 32，iterations ∈ [10_000, 1_000_000]），
 * 不合即抛 [BackupFormatException] 且**指名**是哪个字段。
 *
 * ⚠️ `kdfIterations` 的上界用 `inspect()` 测（它同样走 `decode`）：真跑一遍 `unseal` 在今天
 * 会用 2^31 轮 PBKDF2 把测试挂住——那正是这条缺陷本身。
 */
class ContainerHeaderValidationTest {
    private lateinit var tmpDir: File
    private val codec = Sbk1BackupCodec()
    private val passphrase = PassphraseProvider { "correct horse battery staple".toByteArray() }

    @Before
    fun setUp() {
        tmpDir =
            File.createTempFile("headervalidation", "").apply {
                delete()
                mkdirs()
            }
    }

    private suspend fun sealedFile(): File {
        val plain = File(tmpDir, "plain.bin").apply { writeBytes("payload".toByteArray()) }
        val sealed = File(tmpDir, "sealed_${System.nanoTime()}.sdb")
        codec.seal(plain, sealed, passphrase)
        return sealed
    }

    /** 断言"被明确报成格式错误"且错误信息指出是哪个字段——而不是变成别的异常。 */
    private suspend fun assertFieldRejected(
        field: String,
        block: suspend () -> Unit,
    ) {
        val error = runCatching { block() }.exceptionOrNull()
        assertTrue("expected BackupFormatException but got $error", error is BackupFormatException)
        val message = error?.message.orEmpty()
        assertTrue("错误信息必须指出字段 $field，实际=$message", message.contains(field, ignoreCase = true))
    }

    @Test
    fun `inspect rejects kdfIterations above the cap without running PBKDF2`() =
        runTest {
            val sealed = sealedFile()
            // 0x7FFFFFFF：修复前 inspect() 会安静地返回，unseal() 则会在这里空转几小时。
            patchInt32AndFixCrc(sealed, offset = 12, value = Int.MAX_VALUE)

            assertFieldRejected("kdfIterations") { codec.inspect(sealed) }
        }

    @Test
    fun `unseal rejects kdfIterations above the cap`() =
        runTest {
            val sealed = sealedFile()
            patchInt32AndFixCrc(sealed, offset = 12, value = 1_000_001)

            assertFieldRejected("kdfIterations") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    /** 下界同样要挡：一个 100 轮的容器等于把口令强度白送。 */
    @Test
    fun `unseal rejects kdfIterations below the floor`() =
        runTest {
            val sealed = sealedFile()
            patchInt32AndFixCrc(sealed, offset = 12, value = 100)

            assertFieldRejected("kdfIterations") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    @Test
    fun `unseal rejects an ivLength other than 16`() =
        runTest {
            val sealed = sealedFile()
            patchByteAndFixCrc(sealed, offset = 17, newValue = 1)

            assertFieldRejected("ivLength") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    @Test
    fun `unseal rejects a keyLength other than 32`() =
        runTest {
            val sealed = sealedFile()
            patchByteAndFixCrc(sealed, offset = 19, newValue = 0)

            assertFieldRejected("keyLength") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    @Test
    fun `unseal rejects a saltLength other than 16`() =
        runTest {
            val sealed = sealedFile()
            patchByteAndFixCrc(sealed, offset = 16, newValue = 8)

            assertFieldRejected("saltLength") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    @Test
    fun `unseal rejects a macLength other than 32`() =
        runTest {
            val sealed = sealedFile()
            patchByteAndFixCrc(sealed, offset = 18, newValue = 16)

            assertFieldRejected("macLength") { codec.unseal(sealed, File(tmpDir, "out.bin"), listOf(passphrase)) }
        }

    /** 尾部长度字段（producerLength）同样未认证：撑爆头部不能变成 BufferUnderflowException。 */
    @Test
    fun `a producerLength that overflows the header is reported as a format error`() =
        runTest {
            val sealed = sealedFile()
            patchInt16AndFixCrc(sealed, offset = 28, value = 0xFFFF)

            assertFieldRejected("header") { codec.inspect(sealed) }
        }

    /** 正向对照：合规头部一个字节都不受影响。 */
    @Test
    fun `a well formed header still decodes and unseals`() =
        runTest {
            val sealed = sealedFile()

            val info = codec.inspect(sealed)
            assertEquals(BackupAlgorithms.DEFAULT_PBKDF2_ITERATIONS, info.kdfIterations)
            assertEquals(BackupAlgorithms.FORMAT_VERSION, info.formatVersion)

            val output = File(tmpDir, "out.bin")
            codec.unseal(sealed, output, listOf(passphrase))
            assertArrayEquals("payload".toByteArray(), output.readBytes())
        }

    /** 头部字段(offset, 1 字节)被篡改后，重新回填 headerCrc32——模拟"看起来没有意外损坏"。 */
    private fun patchByteAndFixCrc(
        file: File,
        offset: Int,
        newValue: Int,
    ) {
        patchAndFixCrc(file) { raf ->
            raf.seek(offset.toLong())
            raf.write(newValue and 0xFF)
        }
    }

    private fun patchInt16AndFixCrc(
        file: File,
        offset: Int,
        value: Int,
    ) {
        patchAndFixCrc(file) { raf ->
            raf.seek(offset.toLong())
            raf.write((value shr 8) and 0xFF)
            raf.write(value and 0xFF)
        }
    }

    private fun patchInt32AndFixCrc(
        file: File,
        offset: Int,
        value: Int,
    ) {
        patchAndFixCrc(file) { raf ->
            raf.seek(offset.toLong())
            raf.write((value shr 24) and 0xFF)
            raf.write((value shr 16) and 0xFF)
            raf.write((value shr 8) and 0xFF)
            raf.write(value and 0xFF)
        }
    }

    private fun patchAndFixCrc(
        file: File,
        patch: (RandomAccessFile) -> Unit,
    ) {
        RandomAccessFile(file, "rw").use { raf ->
            val headerLenBytes = ByteArray(2)
            raf.seek(8)
            raf.readFully(headerLenBytes)
            val headerLength = ((headerLenBytes[0].toInt() and 0xFF) shl 8) or (headerLenBytes[1].toInt() and 0xFF)

            patch(raf)

            val full = ByteArray(headerLength)
            raf.seek(0)
            raf.readFully(full)
            val crc = CRC32()
            crc.update(full, 0, 32)
            crc.update(full, 36, headerLength - 36)
            raf.seek(32)
            raf.write((crc.value shr 24).toInt() and 0xFF)
            raf.write((crc.value shr 16).toInt() and 0xFF)
            raf.write((crc.value shr 8).toInt() and 0xFF)
            raf.write(crc.value.toInt() and 0xFF)
        }
    }
}
