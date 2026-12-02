package io.sanato.appkit.feature.feedback

import java.io.File

/**
 * 反馈邮件附件的落盘规则,独立于 [FeedbackViewModel]——ViewModel 需要 `Application`
 * (要拉起 `ACTION_SEND` chooser),这几条规则只需要一个目录、两个文件名和一次删除。
 * 拆出来才让"文件落在 `FileProvider` 声明的那个窄目录里""上次尝试的残留不会一直
 * 堆着""清残留时不碰 cacheDir 里的其他东西"这三件事真的可测。
 *
 * ⚠️ **不要**把文件写回 `cacheDir` 根目录:那需要 `FileProvider` 声明
 * `<cache-path path="."/>`,等于把整个缓存目录读权限发给收件 App(以及 chooser 里
 * 列出来的任何一个),而不是只发这两个附件。见 `res/xml/appkit_feedback_file_paths.xml`。
 */
internal object FeedbackAttachments {
    /** 必须与 `appkit_feedback_file_paths.xml` 里 `<cache-path path="…"/>` 的值一致(带尾斜杠)。 */
    const val DIRECTORY_NAME = "feedback"
    const val LOGS_FILE_NAME = "feedback_logs.txt"
    const val SCREENSHOT_FILE_NAME = "feedback_screenshot.png"

    fun directory(cacheDir: File): File = File(cacheDir, DIRECTORY_NAME).apply { mkdirs() }

    fun file(
        cacheDir: File,
        name: String,
    ): File = File(directory(cacheDir), name)

    /** 从 [java.io.InputStream] 写入(截图压缩用),返回写好的文件。 */
    fun write(
        cacheDir: File,
        name: String,
        write: (java.io.OutputStream) -> Unit,
    ): File {
        val target = file(cacheDir, name)
        target.outputStream().use(write)
        return target
    }

    fun writeText(
        cacheDir: File,
        name: String,
        text: String,
    ): File = file(cacheDir, name).apply { writeText(text) }

    /**
     * 唯一入口:先清残留、再写这一次请求的附件,返回要挂进 `ACTION_SEND_MULTIPLE` 的文件。
     *
     * [screenshot] / [logs] 为 `null` 表示用户没有勾选——此时**不写**对应文件(而不是
     * 写个空文件再让收件人自己忽略)。返回顺序固定为 截图 → 日志,方便断言。
     *
     * 把"清残留 + 写"放在一个函数里,是因为这条顺序一旦散到调用方就有被漏掉一半的
     * 风险(上一版就是:谁也没清,文件在 cacheDir 里永久堆积)。
     */
    fun prepare(
        cacheDir: File,
        screenshot: ((java.io.OutputStream) -> Unit)?,
        logs: List<String>?,
    ): List<File> {
        deleteStale(cacheDir)
        val files = mutableListOf<File>()
        if (screenshot != null) files += write(cacheDir, SCREENSHOT_FILE_NAME, screenshot)
        if (logs != null) files += writeText(cacheDir, LOGS_FILE_NAME, logs.joinToString("\n"))
        return files
    }

    /**
     * 清掉上一次尝试留下的附件。
     *
     * ⚠️ 清理时机是"下一次发送开始之前",不是"发送完之后":`ACTION_SEND_MULTIPLE`
     * 的 `content://` URI 由收件 App **异步**读取,邮件客户端完全可能在我们的
     * `startActivity` 返回之后才打开流——发完立刻删附件换来的是空附件,不是
     * 隐私收益。cacheDir 本来就会被系统在空间紧张时回收,残留不会永久存在。
     */
    fun deleteStale(cacheDir: File) {
        val directory = File(cacheDir, DIRECTORY_NAME)
        directory.listFiles()?.forEach { it.delete() }
    }
}

/**
 * 反馈页两个"附带"勾选的初始状态。
 *
 * 都默认 `false`:截图里可能有用户当时正在看的第三方内容(别人的聊天/订单/邮件),
 * 日志里可能有诊断信息——两者都是"用户主动选择才附带",不是"默认帮用户多传一份"。
 * 单独抽成值对象是为了让这个默认值有测试可依,而不是散在 Compose 的
 * `remember { mutableStateOf(true) }` 里(那种写法改错一个字没人发现)。
 */
internal data class FeedbackAttachmentChoice(
    val includeScreenshot: Boolean = false,
    val includeLogs: Boolean = false,
)
