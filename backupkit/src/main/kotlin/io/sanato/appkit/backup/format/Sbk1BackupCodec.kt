package io.sanato.appkit.backup.format

import io.sanato.appkit.backup.core.PassphraseProvider
import java.io.File
import java.io.RandomAccessFile
import java.security.SecureRandom

/**
 * [BackupCodec] 的唯一实现：写当前的 SBK1 格式，读 SBK1 + 三种只读的历史格式
 * （见 [LegacySdbCodec]）。
 *
 * @param allowUnauthenticatedLegacyRestore 是否允许恢复**未认证**的裸 zip（legacy
 *   `PLAIN_ZIP`）。默认 `false`，即**拒绝**。
 *
 *   裸 zip 是三种 legacy 格式里唯一没有任何认证材料的一种：`LegacySdbCodec.detect()` 只看
 *   前 4 字节是不是 `PK\x03\x04`，[Sbk1BackupCodec.unseal] 收到的口令**一个字节都不参与**，
 *   而且它的 manifest 是 legacy 信封（没有 `payloadSchema` 字段），`ManifestCodec` 的
 *   schema 校验在那条分支上不生效。等于"任何能往备份目录/云盘写文件的人，都能往用户库里
 *   注入任意记录"——`BackupOrchestrator.restore()` 又按文件名取最新快照，一个
 *   `snapshot_9999999999999.sdb` 就能把真实的密文快照顶掉。
 *
 *   所以这条路径只能由宿主在本机显式打开（典型场景：帮用户抢救一份迁移前导出的明文包，
 *   且宿主自己知道文件来源可信）。打开后它的语义与旧实现完全相同：字节原样拷贝。
 */
public class Sbk1BackupCodec(
    private val allowUnauthenticatedLegacyRestore: Boolean,
) : BackupCodec {
    /** 默认行为：拒绝未认证的裸 zip，其余格式（SBK1/SDB1/SDB2）照常能读。 */
    public constructor() : this(allowUnauthenticatedLegacyRestore = false)

    override fun inspect(sealedFile: File): BackupContainerInfo {
        val legacy = LegacySdbCodec.detect(sealedFile)
        if (legacy != null && !isSbk1(sealedFile)) {
            return BackupContainerInfo(
                formatVersion = 0,
                cipherId = 0,
                macId = 0,
                kdfId = 0,
                kdfIterations = 0,
                contentType = BackupAlgorithms.CONTENT_ARCHIVE_ZIP,
                payloadProfile = BackupAlgorithms.PROFILE_FULL,
                createdAtMillis = -1L,
                plaintextLength = -1L,
                producer = "",
                isLegacyFormat = true,
            )
        }
        RandomAccessFile(sealedFile, "r").use { raf ->
            val header = ContainerHeaderCodec.decode(raf, sealedFile.path)
            return BackupContainerInfo(
                formatVersion = header.formatVersion,
                cipherId = header.cipherId,
                macId = header.macId,
                kdfId = header.kdfId,
                kdfIterations = header.kdfIterations,
                contentType = header.contentType,
                payloadProfile = header.payloadProfile,
                createdAtMillis = header.createdAtWallMillis,
                plaintextLength = header.plaintextLength,
                producer = header.producer,
                isLegacyFormat = false,
            )
        }
    }

    override suspend fun seal(
        plainFile: File,
        outputFile: File,
        passphrase: PassphraseProvider,
        options: SealOptions,
    ) {
        val secret = passphrase.passphrase()
        var master: ByteArray? = null
        try {
            // 写侧也守同一个区间：读侧已经拒绝超出区间的 kdfIterations，所以写一个区间外的容器
            // 等于产出一个自己都打不开的备份——宁可在 seal 时就把宿主的配置错误炸出来。
            require(
                options.kdfIterations in
                    BackupAlgorithms.MIN_PBKDF2_ITERATIONS..BackupAlgorithms.MAX_PBKDF2_ITERATIONS,
            ) {
                "kdfIterations=${options.kdfIterations} is outside the supported range " +
                    "[${BackupAlgorithms.MIN_PBKDF2_ITERATIONS}, ${BackupAlgorithms.MAX_PBKDF2_ITERATIONS}]"
            }
            val salt = ByteArray(BackupAlgorithms.SALT_SIZE).also { SecureRandom().nextBytes(it) }
            val iv = ByteArray(BackupAlgorithms.IV_SIZE).also { SecureRandom().nextBytes(it) }
            master =
                KeySchedule.deriveMasterKey(secret, salt, options.kdfIterations, BackupAlgorithms.KEY_SIZE)
            val encKey = KeySchedule.deriveEncKey(master)
            val macKey = KeySchedule.deriveMacKey(master)

            val headerBytes =
                ContainerHeaderCodec.encode(
                    cipherId = BackupAlgorithms.CIPHER_AES256_CTR,
                    macId = BackupAlgorithms.MAC_HMAC_SHA256,
                    kdfId = BackupAlgorithms.KDF_PBKDF2_HMAC_SHA256,
                    contentType = options.contentType,
                    payloadProfile = options.payloadProfile,
                    kdfIterations = options.kdfIterations,
                    saltLength = BackupAlgorithms.SALT_SIZE,
                    ivLength = BackupAlgorithms.IV_SIZE,
                    macLength = BackupAlgorithms.MAC_SIZE,
                    keyLength = BackupAlgorithms.KEY_SIZE,
                    createdAtWallMillis = System.currentTimeMillis(),
                    plaintextLength = plainFile.length(),
                    producer = options.producer,
                    salt = salt,
                    iv = iv,
                )

            StreamCipherPipeline.seal(headerBytes, plainFile, outputFile, encKey, macKey, iv, BackupAlgorithms.MAC_SIZE)
        } finally {
            master?.let(KeySchedule::wipe)
            KeySchedule.wipe(secret)
        }
    }

    override suspend fun unseal(
        sealedFile: File,
        outputFile: File,
        passphrases: List<PassphraseProvider>,
    ) {
        require(passphrases.isNotEmpty()) { "unseal() needs at least one PassphraseProvider candidate" }
        val path = sealedFile.path

        if (isSbk1(sealedFile)) {
            val header = RandomAccessFile(sealedFile, "r").use { ContainerHeaderCodec.decode(it, path) }
            var lastError: BackupFormatException.AuthenticationFailed? = null
            for (provider in passphrases) {
                val secret = provider.passphrase()
                var master: ByteArray? = null
                try {
                    master = KeySchedule.deriveMasterKey(secret, header.salt, header.kdfIterations, header.keyLength)
                    val encKey = KeySchedule.deriveEncKey(master)
                    val macKey = KeySchedule.deriveMacKey(master)
                    StreamCipherPipeline.unseal(sealedFile, header, outputFile, encKey, macKey, path)
                    return
                } catch (e: BackupFormatException.AuthenticationFailed) {
                    lastError = e
                } finally {
                    master?.let(KeySchedule::wipe)
                    KeySchedule.wipe(secret)
                }
            }
            throw lastError ?: BackupFormatException.AuthenticationFailed(path)
        }

        when (val legacy = LegacySdbCodec.detect(sealedFile)) {
            LegacySdbCodec.LegacyFormat.PLAIN_ZIP -> {
                if (!allowUnauthenticatedLegacyRestore) {
                    // 未认证格式：口令不参与、manifest 也不受 schema 校验约束，默认拒绝。
                    // 语义上与"这个文件没通过认证"一致（AuthenticationFailed），并且绝不产出
                    // 任何明文字节——outputFile 都不创建。
                    throw BackupFormatException.AuthenticationFailed(path)
                }
                sealedFile.copyTo(outputFile, overwrite = true)
                return
            }

            LegacySdbCodec.LegacyFormat.SDB1_GCM, LegacySdbCodec.LegacyFormat.SDB2_CTR -> {
                var lastError: BackupFormatException.AuthenticationFailed? = null
                for (provider in passphrases) {
                    val secret = provider.passphrase()
                    try {
                        if (legacy == LegacySdbCodec.LegacyFormat.SDB1_GCM) {
                            LegacySdbCodec.decodeSdb1(sealedFile, outputFile, secret, path)
                        } else {
                            LegacySdbCodec.decodeSdb2(sealedFile, outputFile, secret, path)
                        }
                        return
                    } catch (e: BackupFormatException.AuthenticationFailed) {
                        lastError = e
                    } finally {
                        KeySchedule.wipe(secret)
                    }
                }
                throw lastError ?: BackupFormatException.AuthenticationFailed(path)
            }

            null -> {
                throw BackupFormatException.NotABackupFile(path)
            }
        }
    }

    private fun isSbk1(file: File): Boolean {
        if (file.length() < 4) return false
        val magic = ByteArray(4)
        RandomAccessFile(file, "r").use { raf ->
            raf.seek(0)
            raf.readFully(magic)
        }
        return String(magic, Charsets.US_ASCII) == BackupAlgorithms.MAGIC
    }
}
