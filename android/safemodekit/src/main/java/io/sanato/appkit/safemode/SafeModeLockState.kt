package io.sanato.appkit.safemode

/**
 * The lock state machine of safe mode, and the only place its rules live. Public on purpose:
 * this is the testable core a host (or the demo app) can construct, drive with an injected
 * clock, and assert on. [SafeMode] is the Android-bound facade over it — [SafeModeGate] owns
 * the process-wide instance and turns the `true` returns into `finish()`/redirect calls.
 *
 * The invariants this class owns, none of which need an `Application` to observe:
 *
 * - A fresh instance is **locked**, so process death always lands on the decoy page.
 * - Leaving the foreground at grace 0 locks immediately; with a grace period it only records
 *   the departure and locks when the app returns after the period has elapsed.
 * - Keep-alive ([postponeBackground]) postpones the decision, it never cancels it — the
 *   postponed lock is applied by [onKeepAliveEnded], or by [onAppForegrounded] once the
 *   grace period is over.
 * - Being in the middle of authentication is not a background event.
 * - An external-trip allowance is one-shot: it must be followed by an actual background
 *   within [TRIP_ARM_MS], and it is void once the screen goes off.
 *
 * @param graceMs re-read on every decision rather than cached at construction: the host can
 *   change the grace period while the app sits in the background.
 * @param now monotonic milliseconds. Compared and subtracted only, never persisted — a value
 *   that survives a process restart would let a killed process come back unlocked.
 */
class SafeModeLockState(
    private val graceMs: () -> Long = { 0L },
    private val now: () -> Long,
) {
    var isLocked = true
        private set

    private var tripStartedAt: Long? = null

    /** 解锁状态下退到后台、宽限期内尚未回来的离开时间。 */
    private var backgroundedAt: Long? = null

    /** 验证框（API 30 以下会打开系统确认凭据页，让 App 进后台）正在进行中。 */
    private var authenticating = false

    fun unlock() {
        isLocked = false
        backgroundedAt = null
    }

    fun allowExternalTrip() {
        if (!isLocked) tripStartedAt = now()
    }

    fun beginAuthentication() {
        authenticating = true
    }

    fun endAuthentication() {
        authenticating = false
    }

    /** 返回 true 表示此刻由解锁变为上锁（调用方应关闭真实页面）。 */
    fun onAppBackgrounded(): Boolean {
        // 验证进行中离开前台的只可能是系统确认凭据页；不靠 TRIP_ARM_MS——用户可能在指纹框上
        // 停留很久才切到密码
        if (authenticating) return false
        val start = tripStartedAt
        // 登记后 TRIP_ARM_MS 内真的离开了才算外跳；否则（验证框、普通 Dialog 不会触发 resume
        // 来清标记）视为没跳出去，按普通退后台处理
        if (start != null && now() - start <= TRIP_ARM_MS) return false
        tripStartedAt = null
        if (isLocked) return false
        if (graceMs() > 0L) {
            backgroundedAt = now()
            return false
        }
        isLocked = true
        return true
    }

    /** 返回 true 表示此刻由解锁变为上锁（调用方应跳回伪装页）。 */
    fun onAppForegrounded(): Boolean {
        val grace = graceMs()
        val tripStart = tripStartedAt
        val leftAt = backgroundedAt
        tripStartedAt = null
        backgroundedAt = null
        if (isLocked) return false
        val expired =
            when {
                tripStart != null -> now() - tripStart > maxOf(TRIP_MAX_MS, grace)
                leftAt != null -> now() - leftAt >= grace
                else -> false
            }
        if (expired) isLocked = true
        return expired
    }

    fun onActivityResumed() {
        tripStartedAt = null
    }

    /**
     * keep-alive（宿主的"先别锁"，例如安全模式下正在放视频）期间的退后台/锁屏：
     * 只登记"其实已经离开前台"，不上锁。
     *
     * 等 keep-alive 结束时用 [onKeepAliveEnded] 按宽限期规则补上锁；宽限期内回到前台
     * 仍然走 [onAppForegrounded]，由它决定要不要上锁。
     */
    fun postponeBackground() {
        if (isLocked) return
        tripStartedAt = null
        backgroundedAt = now()
    }

    /** keep-alive 期间又回到前台：刚才那次"离开"作废，不许事后补锁。 */
    fun cancelPostponedBackground() {
        backgroundedAt = null
    }

    /**
     * keep-alive 结束（例如视频放完/被暂停）。返回 true 表示此刻由解锁变为上锁
     * （调用方应关闭真实页面）。
     *
     * 宽限期未满时不上锁：和普通退后台一致，等下次回到前台再由 [onAppForegrounded] 判定。
     */
    fun onKeepAliveEnded(): Boolean {
        if (isLocked) return false
        val leftAt = backgroundedAt ?: return false
        if (graceMs() > 0L && now() - leftAt < graceMs()) return false
        backgroundedAt = null
        isLocked = true
        return true
    }

    /**
     * 屏幕关闭。[lockImmediately] 为 true 时立即上锁（作废外跳放行和宽限期）；为 false 时不做
     * 任何事——Activity 随之 stop，按普通退后台走宽限期。
     */
    fun onScreenOff(lockImmediately: Boolean = true): Boolean = if (lockImmediately) lockNow() else false

    /** 立即上锁，作废外跳放行、宽限期和验证中状态。返回 true 表示由解锁变为上锁。 */
    fun lockNow(): Boolean {
        tripStartedAt = null
        backgroundedAt = null
        authenticating = false
        val changed = !isLocked
        isLocked = true
        return changed
    }

    companion object {
        const val TRIP_MAX_MS = 10 * 60 * 1000L
        const val TRIP_ARM_MS = 5_000L
    }
}
