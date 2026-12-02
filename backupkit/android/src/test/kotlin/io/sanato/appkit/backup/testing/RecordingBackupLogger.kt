package io.sanato.appkit.backup.testing

import io.sanato.appkit.backup.core.BackupLogger

/** 记录日志的 [BackupLogger] 假实现——用来断言"这条路径不是静默失败"。 */
class RecordingBackupLogger : BackupLogger {
    val infos: MutableList<String> = mutableListOf()
    val warnings: MutableList<String> = mutableListOf()
    val errors: MutableList<Throwable?> = mutableListOf()

    override fun info(message: String) {
        infos += message
    }

    override fun warn(
        message: String,
        error: Throwable?,
    ) {
        warnings += message
        errors += error
    }
}
