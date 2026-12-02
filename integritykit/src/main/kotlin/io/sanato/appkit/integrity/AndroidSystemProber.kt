package io.sanato.appkit.integrity

import android.os.Build
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * [SystemProber] against the real system. Deliberately dumb: it reads and reports, and every
 * judgement lives in [RootDetector]. Anything it cannot read comes back as `null`, never as an
 * empty value.
 *
 * Cost: the property table is read once, lazily, with a single `getprop` invocation (the whole
 * table at once rather than one process per property), and `su` is probed by actually running it.
 * That is a handful of milliseconds, but it is still I/O — call [Integrity.check] off the main
 * thread.
 */
public class AndroidSystemProber : SystemProber {
    override val sdkInt: Int get() = Build.VERSION.SDK_INT

    override val buildTags: String? get() = Build.TAGS

    override val buildType: String? get() = Build.TYPE

    private val propertyTable: Map<String, String>? by lazy { readPropertyTable() }

    override fun properties(): Map<String, String>? = propertyTable

    override fun exists(path: String): Boolean = runCatching { File(path).exists() }.getOrDefault(false)

    override fun isWritable(directory: String): Boolean = runCatching { File(directory).canWrite() }.getOrDefault(false)

    override fun readProcFile(path: String): String? = runCatching { File(path).readText() }.getOrNull()

    override fun runsAsRoot(command: String): Boolean =
        runCatching {
            val process =
                ProcessBuilder("sh", "-c", command)
                    .redirectErrorStream(true)
                    .start()
            val output = process.inputStream.bufferedReader().use { it.readText() }
            val exited = process.waitFor(EXEC_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            if (!exited) process.destroy()
            exited && process.exitValue() == 0 && output.lineSequence().any { it.trim() == ROOT_UID_LINE }
        }.getOrDefault(false)

    /**
     * `getprop` with no argument prints the whole table (`[key]: [value]`). Reading it through the
     * shell rather than `android.os.SystemProperties` reflection is deliberate: the hidden-API
     * greylist can refuse that reflection on newer releases, and a refused reflection would look
     * exactly like "the device has no such property".
     */
    private fun readPropertyTable(): Map<String, String>? =
        runCatching {
            val process = ProcessBuilder("getprop").redirectErrorStream(true).start()
            val output = process.inputStream.bufferedReader().use { it.readText() }
            val exited = process.waitFor(EXEC_TIMEOUT_SECONDS, TimeUnit.SECONDS)
            if (!exited) process.destroy()
            if (!exited || process.exitValue() != 0) return null
            output
                .lineSequence()
                .mapNotNull { line ->
                    val match = PROPERTY_LINE.matchEntire(line.trim()) ?: return@mapNotNull null
                    match.groupValues[1] to match.groupValues[2]
                }.toMap()
        }.getOrNull()

    private companion object {
        const val EXEC_TIMEOUT_SECONDS = 2L
        const val ROOT_UID_LINE = "uid=0(root) gid=0(root)"
        val PROPERTY_LINE = Regex("""^\[([^\]]+)]\s*:\s*\[([^\]]*)].*$""")
    }
}
