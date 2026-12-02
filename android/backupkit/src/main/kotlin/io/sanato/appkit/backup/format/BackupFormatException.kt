package io.sanato.appkit.backup.format

/**
 * 容器格式相关的异常层级。核心诉求：`formatVersion`/算法字段不认识时必须是明确的报错，
 * 不能被当成"口令错了"或"不是备份文件"含糊过去——旧格式(SDB1/SDB2)manifest 写了
 * `version` 字段却从不校验正是这个问题的真实案例。
 */
public sealed class BackupFormatException(
    message: String,
) : Exception(message) {
    /** 文件太短，连固定头都装不下，或明显不是本格式（既非 SBK1 也非已知 legacy 格式）。 */
    public class NotABackupFile(
        public val path: String,
    ) : BackupFormatException("Not a recognizable backup file: $path")

    /** `formatVersion` 是未知值。绝不降级成其它错误——升级 SDK 前的旧版本读到更新的包时，用户能看懂"版本太新"而不是"包坏了"。 */
    public class UnsupportedFormatVersion(
        public val found: Int,
        public val supportedRange: IntRange,
    ) : BackupFormatException("Unsupported formatVersion=$found (supported: $supportedRange)")

    /** `cipherId`/`macId`/`kdfId` 之一是未知值，即使 formatVersion 已知——新增算法不需要 bump formatVersion，但旧 SDK 必须能明确认出"这个算法我不认识"。 */
    public class UnsupportedAlgorithm(
        public val field: String,
        public val value: Int,
    ) : BackupFormatException("Unsupported $field=$value")

    /** 头部 CRC32 校验失败——文件在传输/存储中已损坏。这是未认证的完整性检查，只挡意外损坏。 */
    public class HeaderCorrupted(
        public val path: String,
    ) : BackupFormatException("Header CRC32 mismatch, file corrupted: $path")

    /**
     * 头部里某个**未认证的长度/轮数字段**不符合格式规范：`saltLength`/`ivLength`/`macLength`/
     * `keyLength`/`kdfIterations`/`headerLength`。
     *
     * 为什么必须是一个明确的格式错误，而不是让它去炸别的地方：这些字段直接喂给 PBKDF2 与
     * `IvParameterSpec`，`ivLength=1` 会抛 `InvalidAlgorithmParameterException`、`keyLength=0`
     * 会抛 `IllegalArgumentException`——两个都**不继承** [BackupFormatException]，会从
     * `restore()` 里直接冒到宿主；`kdfIterations=Int.MAX_VALUE` 更狠，PBKDF2 直接空转
     * （ANR）。校验必须发生在任何派生运算之前。
     */
    public class InvalidHeaderParameter(
        public val field: String,
        public val value: Long,
        public val requirement: String,
    ) : BackupFormatException("Invalid $field=$value in backup header ($requirement)")

    /** MAC 校验失败：口令错误，或文件被篡改。fail-closed——在这个异常之前不会向调用方交付任何一个明文字节。 */
    public class AuthenticationFailed(
        public val path: String,
    ) : BackupFormatException("MAC verification failed (wrong passphrase or tampered file): $path")

    /** 文件在预期结束位置之前就没有字节了。 */
    public class Truncated(
        public val path: String,
    ) : BackupFormatException("Unexpected end of file, backup is truncated: $path")

    /** manifest 的 schema 名与调用方声明的不一致——防止把别的 app 的备份包灌进来。 */
    public class SchemaMismatch(
        public val expected: String,
        public val found: String,
    ) : BackupFormatException("Backup schema mismatch: expected=$expected found=$found")

    /** manifest 的 `manifestVersion` 是未知值。 */
    public class UnsupportedManifestVersion(
        public val found: Int,
        public val supportedRange: IntRange,
    ) : BackupFormatException("Unsupported manifestVersion=$found (supported: $supportedRange)")

    /**
     * manifest 解压后超过读取上限。manifest 只是 JSON 元数据,上限 [limitBytes](4 MiB)
     * 对它是极宽的量;超限只可能是像 zip 炸弹那样被构造出来的包,所以必须在读的过程中
     * 就失败,而不是一路读到 OOM。
     */
    public class ManifestTooLarge(
        public val path: String,
        public val limitBytes: Int,
    ) : BackupFormatException("Manifest exceeds $limitBytes bytes (zip-bomb style archive?): $path")
}
