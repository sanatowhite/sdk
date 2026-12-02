package io.sanato.appkit.safemode

/**
 * The safe-mode passcode gesture: pull past the refresh trigger at the top of the page, then
 * hold for at least [holdMs]. Pure logic with the timestamp passed in (`MotionEvent.eventTime`,
 * `SystemClock.uptimeMillis`), so a host or a test can replay a gesture without a touch screen.
 *
 * The invariants this class owns:
 *
 * - A hold that is never satisfied is just an ordinary pull-to-refresh and must not fire.
 * - [consumeIfSatisfied] fires **exactly once** per gesture, at the moment the hold becomes
 *   long enough — while the finger is still down, not on release — and later `move`/`up`
 *   events from the same gesture must not fire again.
 * - Pushing back above the trigger, a second finger, or a cancel voids the current timing.
 *
 * [DecoyActivity] is the Android-bound facade: it maps touch events and drives the vibration
 * and the authenticator, it does not decide anything.
 */
class HoldToUnlockDetector(
    private val triggerPx: Float,
    val holdMs: Long,
) {
    private var tracking = false
    private var downY = 0f

    /** 本次越过触发点的时间；未越过或已作废时为 null。 */
    var holdStartTime: Long? = null
        private set

    fun onDown(
        atTop: Boolean,
        y: Float,
        t: Long,
    ) {
        tracking = atTop
        downY = y
        holdStartTime = null
    }

    fun onMove(
        y: Float,
        t: Long,
    ) {
        if (!tracking) return
        val pastTrigger = y - downY >= triggerPx
        if (pastTrigger) {
            if (holdStartTime == null) holdStartTime = t
        } else {
            holdStartTime = null
        }
    }

    fun isHoldSatisfied(t: Long): Boolean {
        val start = holdStartTime ?: return false
        return tracking && t - start >= holdMs
    }

    /** 按住已满足则触发并结束本次手势（之后的 move/up 不会再触发），返回是否触发。 */
    fun consumeIfSatisfied(t: Long): Boolean {
        if (!isHoldSatisfied(t)) return false
        onCancel()
        return true
    }

    fun onUp(t: Long): Boolean {
        val satisfied = isHoldSatisfied(t)
        onCancel()
        return satisfied
    }

    fun onCancel() {
        tracking = false
        holdStartTime = null
    }
}
