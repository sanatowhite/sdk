package io.sanato.appkit.core.im

import java.math.BigInteger
import java.security.SecureRandom

/**
 * ULID generation for `clientMessageId` / local message ids.
 *
 * ULID, not UUID: the wire contract requires **lexicographic order == time
 * order** so a relay/gateway can sort by `cmid` when `sentAt` ties, and so a
 * Slack 3,500-char payload keeps a short id (26 chars vs 36).
 *
 * Monotonic within a process even when two ids land in the same millisecond
 * (the case that actually breaks: a user pastes and sends twice quickly). It is
 * not monotonic across processes — that is not needed, ids only need to be
 * unique per device.
 */
public object ImIds {
    private const val ENCODING = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    private val random = SecureRandom()
    private val lock = Any()
    private var last: String = ""

    /** 26-char Crockford Base32 ULID. */
    public fun ulid(nowMillis: Long = System.currentTimeMillis()): String =
        synchronized(lock) {
            var candidate = encode(nowMillis)
            if (candidate <= last) {
                candidate = increment(last)
            }
            last = candidate
            candidate
        }

    /** `cli_` + ULID — the prefix keeps ids self-describing in logs and in the wire JSON. */
    public fun clientMessageId(nowMillis: Long = System.currentTimeMillis()): String = "cli_" + ulid(nowMillis)

    /** `msg_` + ULID, only used for optimistic local rows before the server assigns one. */
    public fun localMessageId(nowMillis: Long = System.currentTimeMillis()): String = "local_" + ulid(nowMillis)

    private fun encode(nowMillis: Long): String {
        val bytes = ByteArray(16)
        var time = nowMillis
        for (i in 5 downTo 0) {
            bytes[i] = (time and 0xFF).toByte()
            time = time ushr 8
        }
        val tail = ByteArray(10).also(random::nextBytes)
        tail.copyInto(bytes, 6)
        var value = BigInteger(1, bytes)
        val out = CharArray(26)
        val base = BigInteger.valueOf(32)
        for (i in 25 downTo 0) {
            out[i] = ENCODING[value.mod(base).toInt()]
            value = value.shiftRight(5)
        }
        return String(out)
    }

    private fun increment(last: String): String {
        var value = BigInteger.ZERO
        val base = BigInteger.valueOf(32)
        for (c in last) {
            value = value.multiply(base).add(BigInteger.valueOf(ENCODING.indexOf(c).toLong()))
        }
        value = value.add(BigInteger.ONE)
        val out = CharArray(26)
        for (i in 25 downTo 0) {
            out[i] = ENCODING[value.mod(base).toInt()]
            value = value.shiftRight(5)
        }
        return String(out)
    }
}
