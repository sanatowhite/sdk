package io.sanato.logkit

import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/** 确定性测试接缝——测试用 `TemporaryFolder` 支撑的实现或抛 IO 异常的 fake。 */
internal interface LogDirectory {
    fun root(): File

    fun ensureExists()

    fun list(): List<File>

    /** `File.createNewFile()`(`O_CREAT|O_EXCL`)语义:已存在则返回 null,不覆盖。 */
    fun create(name: String): FileSink?

    fun delete(file: File): Boolean
}

/** 单个日志文件的写句柄。[sync] 是 `flushBlocking`/`fatal` 持久性承诺的落点。 */
internal interface FileSink {
    val file: File

    fun write(
        bytes: ByteArray,
        offset: Int,
        length: Int,
    )

    fun sync(): Boolean

    fun length(): Long

    fun close()
}

internal class FileLogDirectory(
    private val root: File,
) : LogDirectory {
    /**
     * "打开写句柄"这一层的接缝。生产路径永远是 [FileOutputStreamSink];注入点存在的
     * 唯一理由,是让"文件建出来了、但打开流失败(EMFILE/ENOSPC)"这条路径可以被测试
     * 确定性触发——见 [create] 里的注释。
     */
    private var openSink: (File) -> FileSink = { FileOutputStreamSink(it) }

    /** 测试用:换掉 [openSink]。写成二级构造器而不是给主构造器加默认参数,是因为后者会
     *  把现有的 `FileLogDirectory(File)` 构造器从字节码里删掉(API 快照里等于一次移除)。 */
    internal constructor(
        root: File,
        openSink: (File) -> FileSink,
    ) : this(root) {
        this.openSink = openSink
    }

    override fun root(): File = root

    override fun ensureExists() {
        if (!root.exists()) root.mkdirs()
    }

    override fun list(): List<File> = root.listFiles()?.toList().orEmpty()

    override fun create(name: String): FileSink? {
        val file = File(root, name)
        if (!file.createNewFile()) return null
        return try {
            openSink(file)
        } catch (e: IOException) {
            // `createNewFile()`(O_CREAT|O_EXCL)先成功了、打开流才失败——这时必须把这个
            // 0 字节文件删掉。旧实现直接吞掉异常返回 null,文件却留在目录里,于是
            // LogWriter 的 MAX_CREATE_ATTEMPTS 循环用同一个名字重试时全都撞在
            // `createNewFile() == false` 上,一次也走不出去;那个名字也被永久占用。
            file.delete()
            null
        }
    }

    override fun delete(file: File): Boolean = file.delete()
}

internal class FileOutputStreamSink(
    override val file: File,
) : FileSink {
    // append=false——每次都是全新文件,见 LogWriter 的"永不追加已有文件"规则。
    private val stream = FileOutputStream(file, false)
    private var bytesWritten = 0L

    override fun write(
        bytes: ByteArray,
        offset: Int,
        length: Int,
    ) {
        stream.write(bytes, offset, length)
        bytesWritten += length
    }

    override fun sync(): Boolean =
        try {
            stream.fd.sync()
            true
        } catch (e: IOException) {
            false
        }

    override fun length(): Long = bytesWritten

    override fun close() {
        try {
            stream.close()
        } catch (e: IOException) {
            // 关闭失败无法补救,吞掉——不能让它冒泡到写线程循环外面。
        }
    }
}
