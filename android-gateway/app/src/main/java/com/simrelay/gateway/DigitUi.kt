package com.simrelay.gateway

/** Pure layout rules for the Digit keypad phone (~240x320). Only used
 *  when BuildConfig.DIGIT; the original Oppo flavor never calls this. */
object DigitUi {
    /** Large, readable text that still fits 240px wide: body >=15sp,
     *  headings 19sp, title 22sp, pairing code 30sp. */
    fun textSize(requested: Float): Float = when {
        requested >= 40f -> 30f
        requested >= 26f -> 22f
        requested >= 18f -> 19f
        requested >= 16f -> 17f
        requested >= 14f -> 16f
        else -> 15f
    }
    /** QR must never exceed screen width minus padding (was fixed 560px). */
    fun qrSizePx(screenWidthPx: Int, paddingPx: Int): Int =
        (screenWidthPx - paddingPx).coerceIn(120, 560)
    /** D-pad focus chain wraps at both ends. */
    fun nextIndex(current: Int, count: Int, forward: Boolean): Int {
        if (count <= 0) return -1
        if (current < 0) return if (forward) 0 else count - 1
        return if (forward) (current + 1) % count else (current - 1 + count) % count
    }
}
