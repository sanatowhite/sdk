package io.sanato.logkit.format

import java.security.GeneralSecurityException
import java.security.PrivateKey

/**
 * One decoded `.logkit` file. Carries both the records and every diagnostic the
 * reader needs to report *without* throwing — see [LogFileDecoder].
 */
internal data class DecodedFile(
    val sourceFileName: String,
    val fileSeq: Long,
    val processTag: String,
    val metadata: Map<String, String>,
    val records: List<LogRecordData>,
    val resyncs: Int,
    val authFailures: Int,
    /**
     * 最后一帧只写了前缀的字节数——"进程被杀在写这一帧的中途"。正常现象,不是损坏。
     *
     * 判据:那个偏移上一共有两种合法形状。剩余不足一整个帧头,或者帧头 CRC 通过、
     * 但声明的 `payloadLen` 超出文件末尾。写方是把 `header ‖ payload` 作为一个连续
     * 数组一次 `write()` 出去的,所以被截断的前缀**必然**以合法帧头开头。
     */
    val incompleteFinalFrameBytes: Int,
    /**
     * 尾部那些"连帧前缀都算不上"的字节:该偏移上帧头 CRC 不过,而且向后重同步也
     * 找不到下一帧。这是被裁剪/篡改的形状(见 [LogFileDecoder] 的恢复策略),与
     * "被杀在写中途"分开报告。
     */
    val damagedTailBytes: Int,
    val keyMismatch: Boolean,
    val formatUnsupported: Boolean,
    val headerUnusable: Boolean,
) {
    /**
     * 两种尾部原因之和。保留给既有调用方(解密工具的诊断行、宿主的"有 N 字节未写完的
     * 尾部"提示):它只回答"尾部的字节被多少帧覆盖不到",不区分原因。要区分原因,
     * 看 [incompleteFinalFrameBytes] / [damagedTailBytes]。
     */
    val truncatedTailBytes: Int get() = incompleteFinalFrameBytes + damagedTailBytes
}

/**
 * 与写路径(`:logkit` 的 `LogWriter`/`FrameBuilder`)完全独立的读方实现——只依赖
 * `io.sanato.logkit.format` 里的纯函数。这是 [io.sanato.logkit.format.EnvelopeRoundTripTest]
 * 那条"两套独立实现互相校验"原则在真实解密工具里的落地。
 *
 * 放在 `logkit` 的 `format/` 源码集里而不是 `tools/logkit-decrypt/` 里,是因为
 * 这个包被 `:logkit`(公开的 `io.sanato.logkit.LogReader`)和 `:logkit-decrypt`
 * 命令行工具**共用同一份源码**(tools 的 build 用 `srcDir` 指过来)。读路径只有
 * 这一份实现——任何一端新增恢复策略,另一端自动拿到,不存在"两个解析器各自漂移"。
 *
 * 恢复策略与格式文档("Reader algorithm")逐条对应:
 *  - 头不可用 ⇒ 整个文件不可用,不做部分头恢复。
 *  - keyId 不匹配的 wrappedKey ⇒ 密钥不对,不是格式不对。
 *  - 单帧认证失败(GCM tag 不过)⇒ 只丢这一帧,继续读后面的帧。
 *  - 帧头 CRC 不过 ⇒ 逐字节向后扫描,找下一个 CRC 能过的 "LKFR",不是直接判定整份文件损坏。
 *  - 长度字段永远先过 CRC 才敢用来 seek/分配。
 *  - 尾部读不下去时,**两种原因分开记账**:[DecodedFile.incompleteFinalFrameBytes]
 *    (最后一帧被截断,写方是被杀在中途)与 [DecodedFile.damagedTailBytes]
 *    (帧头 CRC 不过且重同步失败,形状上不可能是"写了一半的帧")。
 *    两者共用一个 `truncatedTailBytes` 会让"进程被杀"和"有人裁掉了这段"长得一模一样。
 *
 * 本函数自身只在"字节数组完全读不出来"以外的情况下不抛异常:它要么返回一个
 * 带诊断的 [DecodedFile],要么抛出调用方无法解释的运行时异常。调用方
 * (`LogReader` / 命令行工具)仍应把整个调用包在 try/catch 里,以防平台 provider
 * 抛出意料之外的异常——"读日志失败不能连累宿主的崩溃上报"是一条硬要求。
 */
internal object LogFileDecoder {
    private const val MAX_INFLATE_BYTES = FrameCodec.MAX_PLAINTEXT_BYTES // 攻击面上界,见格式文档 §2.6。

    fun decode(
        bytes: ByteArray,
        sourceFileName: String,
        privateKey: PrivateKey,
    ): DecodedFile {
        val header =
            try {
                FileHeaderCodec.decode(bytes)
            } catch (e: LogFormatException) {
                return DecodedFile(
                    sourceFileName,
                    -1,
                    "",
                    emptyMap(),
                    emptyList(),
                    0,
                    0,
                    // 没有可用文件头就没有任何帧可言,不该报出一段"尾部":整个文件的字节数
                    // 由 `sizeBytes` 报告,原因由 `HEADER_UNUSABLE` 报告。
                    0,
                    0,
                    false,
                    false,
                    true,
                )
            }

        if (header.formatVersion != FileHeaderCodec.FORMAT_VERSION) {
            return DecodedFile(
                sourceFileName,
                header.fileSeq,
                header.processTag,
                header.metadata,
                emptyList(),
                0,
                0,
                0,
                0,
                false,
                true,
                false,
            )
        }

        val contentKey =
            try {
                Envelope.unwrap(privateKey, header.wrappedKey, header.keyId, header.fileSeq)
            } catch (e: GeneralSecurityException) {
                return DecodedFile(
                    sourceFileName,
                    header.fileSeq,
                    header.processTag,
                    header.metadata,
                    emptyList(),
                    0,
                    0,
                    0,
                    0,
                    true,
                    false,
                    false,
                )
            }

        val records = mutableListOf<LogRecordData>()
        var resyncs = 0
        var authFailures = 0
        var incompleteFinalFrameBytes = 0
        var damagedTailBytes = 0
        var offset = headerLengthOf(bytes)

        while (true) {
            val remaining = bytes.size - offset
            if (remaining < FrameCodec.HEADER_LEN) {
                // 连帧头都不完整——只能是被杀在写这一帧的中途(写方一次 write 出整帧)。
                incompleteFinalFrameBytes = remaining
                break
            }
            val frameHeader =
                try {
                    FrameCodec.decodeHeader(bytes, offset)
                } catch (e: LogFormatException) {
                    val resyncOffset = findNextValidFrame(bytes, offset + 1)
                    if (resyncOffset == null) {
                        // 帧头 CRC 不过、后面也找不到任何合法帧:这 40 字节既不是帧,
                        // 也不可能是"写了一半的帧"(那必然以合法帧头开头)。归为 damaged。
                        damagedTailBytes = remaining
                        break
                    }
                    resyncs++
                    offset = resyncOffset
                    continue
                }
            if (offset + FrameCodec.HEADER_LEN + frameHeader.payloadLen > bytes.size) {
                // 帧头合法、payload 越界:最后一个帧没写完。
                incompleteFinalFrameBytes = remaining
                break
            }
            if (frameHeader.plaintextLen > MAX_INFLATE_BYTES) {
                // 公钥随 APK 分发,任何人都能造出语法合法、认证通过的文件——
                // 这个上界拒绝的是"合法但离谱"的输入,不是等 inflate 炸内存才发现。
                authFailures++
                offset += FrameCodec.HEADER_LEN + frameHeader.payloadLen
                continue
            }
            try {
                val plaintext = FrameCodec.open(contentKey, header.nonceSalt, frameHeader, bytes, offset)
                records.addAll(RecordCodec.decodeAll(plaintext, frameHeader.recordCount))
            } catch (e: GeneralSecurityException) {
                authFailures++
            } catch (e: LogFormatException) {
                authFailures++
            }
            offset += FrameCodec.HEADER_LEN + frameHeader.payloadLen
        }

        return DecodedFile(
            sourceFileName,
            header.fileSeq,
            header.processTag,
            header.metadata,
            records,
            resyncs,
            authFailures,
            incompleteFinalFrameBytes,
            damagedTailBytes,
            keyMismatch = false,
            formatUnsupported = false,
            headerUnusable = false,
        )
    }

    private fun findNextValidFrame(
        bytes: ByteArray,
        from: Int,
    ): Int? {
        var candidate = from
        while (candidate + FrameCodec.HEADER_LEN <= bytes.size) {
            try {
                FrameCodec.decodeHeader(bytes, candidate)
                return candidate
            } catch (e: LogFormatException) {
                candidate++
            }
        }
        return null
    }

    private fun headerLengthOf(bytes: ByteArray): Int =
        ((bytes[8].toInt() and 0xFF) shl 24) or
            ((bytes[9].toInt() and 0xFF) shl 16) or
            ((bytes[10].toInt() and 0xFF) shl 8) or
            (bytes[11].toInt() and 0xFF)
}
