package io.sanato.appkit.backup.archive

import java.io.File

/**
 * 归档 entry 名 / 媒体名的**唯一**策略实现。
 *
 * 为什么抽出来：同一份名字会从两条路径进来——zip entry 名（[ArchiveReader]）和**解密后的
 * manifest** 里的 `mediaNames`（[io.sanato.appkit.backup.remote.BackupOrchestrator] 恢复时
 * 把它当文件路径用）。原来只有 [ArchiveReader] 有策略，编排层直接用 `File(mediaDir, name)`，
 * 于是一个 `../escape.jpg` / `/tmp/x` / `C:x` 就能让恢复把字节读写到媒体目录之外。
 * 两处必须调**同一个函数**，否则迟早再次漂移。
 *
 * 规则（与 [ArchiveReader] 原有的实现逐条一致，只是搬了个家）：
 * 1. 非空白；
 * 2. 不含 `..`；
 * 3. 不以 `/` 或 `\` 开头（绝对路径 / UNC）；
 * 4. 第二个字符不是 `:`（Windows 盘符）；
 * 5. 解析成绝对路径后（[File.getCanonicalFile]，会解开符号链接）必须仍然位于目标目录之下
 *    ——前四条都过了、但符号链接把路径带出去的情况，由这一条兜住。
 *
 * 只做"名字是否可用"的判断，不做 IO（`canonicalFile` 只会解析路径，不读内容）。
 */
internal object ArchiveEntryNames {
    /** `null` 表示这个名字可用；否则返回**给人看的**拒绝原因，调用方应当把它写进 warn 日志。 */
    fun rejectionReason(name: String): String? {
        if (name.isBlank()) return "the name is blank"
        if (name.contains("..")) return "the name contains \"..\""
        if (name.startsWith("/") || name.startsWith("\\")) return "the name is an absolute path"
        if (name.length >= 2 && name[1] == ':') return "the name starts with a Windows drive letter"
        return null
    }

    fun isSafe(name: String): Boolean = rejectionReason(name) == null

    /**
     * 把 [name] 解析成 [directory] 下的文件；名字不合规或解析后逃出 [directory] 时返回 null。
     * 调用方拿到非 null 结果才可以把它当路径用。
     */
    fun resolveWithin(
        directory: File,
        name: String,
    ): File? {
        if (!isSafe(name)) return null
        val root = directory.canonicalFile
        val resolved = File(root, name).canonicalFile
        val rootPrefix = root.path + File.separator
        return resolved.takeIf { it.path.startsWith(rootPrefix) }
    }
}
