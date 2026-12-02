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
            val result = runShell(listOf("sh", "-c", command)) ?: return@runCatching false
            result.exitCode == 0 && result.output.lineSequence().any { it.trim() == ROOT_UID_LINE }
        }.getOrDefault(false)

    /**
     * `getprop` with no argument prints the whole table (`[key]: [value]`). Reading it through the
     * shell rather than `android.os.SystemProperties` reflection is deliberate: the hidden-API
     * greylist can refuse that reflection on newer releases, and a refused reflection would look
     * exactly like "the device has no such property".
     */
    private fun readPropertyTable(): Map<String, String>? =
        runCatching {
            val result = runShell(listOf("getprop")) ?: return null
            if (result.exitCode != 0) return null
            result.output
                .lineSequence()
                .mapNotNull { line ->
                    val match = PROPERTY_LINE.matchEntire(line.trim()) ?: return@mapNotNull null
                    match.groupValues[1] to match.groupValues[2]
                }.toMap()
        }.getOrNull()

    private data class ShellResult(
        val exitCode: Int,
        val output: String,
    )

    /**
     * Runs a command with a deadline, returning `null` when it did not finish in time.
     *
     * `Process.waitFor(timeout, unit)` only exists from API 26 and this module's `minSdk` is 24.
     * The fallback is a daemon thread rather than an untimed `waitFor()`: the interesting input
     * here is a hostile `su` wrapper that never exits, and blocking the caller on it forever is
     * exactly the denial of service this probe must not introduce.
     */
    private fun runShell(command: List<String>): ShellResult? =
        runCatching {
            val process = ProcessBuilder(command).redirectErrorStream(true).start()
            val output = process.inputStream.bufferedReader().use { it.readText() }
            val exited = process.awaitExit(EXEC_TIMEOUT_SECONDS)
            if (!exited) {
                process.destroy()
                return@runCatching null
            }
            ShellResult(process.exitValue(), output)
        }.getOrNull()

    private fun Process.awaitExit(timeoutSeconds: Long): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            return waitFor(timeoutSeconds, TimeUnit.SECONDS)
        }
        var exited = false
        val waiter =
            Thread {
                runCatching {
                    waitFor()
                    exited = true
                }
            }
        waiter.isDaemon = true
        waiter.start()
        waiter.join(TimeUnit.SECONDS.toMillis(timeoutSeconds))
        return exited
    }

    private companion object {
        const val EXEC_TIMEOUT_SECONDS = 2L
        const val ROOT_UID_LINE = "uid=0(root) gid=0(root)"
        val PROPERTY_LINE = Regex("""^\[([^\]]+)]\s*:\s*\[([^\]]*)].*$""")
    }
}
