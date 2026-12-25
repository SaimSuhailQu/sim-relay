package com.simrelay.gateway

/** Pure Android 8.1 Digit audio rules (unit-tested, no Android APIs).
 *
 *  v1.7.16 device Doctor: capture-frames=0, every tap silent, no
 *  telephony-TX. The Oppo-proven recipe (3 taps, 16 kHz mono,
 *  pre-armed idle, never recreated) cannot be assumed on the Digit
 *  HAL: telephony may be native 8 kHz, VOICE_* taps may only deliver
 *  when created in-call, and TYPE_TELEPHONY may not exist. Digit
 *  therefore cycles tap sets and rebuilds in-call while no far voice
 *  has been heard yet; Oppo keeps the proven set untouched. */
object DigitAudio {
    data class Spec(val src: Int, val name: String, val rate: Int, val channels: Int = 1)

    // MediaRecorder.AudioSource values (stable API constants):
    // MIC=1 VOICE_UPLINK=2 VOICE_DOWNLINK=3 VOICE_CALL=4
    // VOICE_RECOGNITION=6 VOICE_COMMUNICATION=7 REMOTE_SUBMIX=8
    // UNPROCESSED=9
    fun specsForCycle(cycle: Int, digit: Boolean): List<Spec> {
        val proven = listOf(
            Spec(3, "VOICE_DOWNLINK", 16000),
            Spec(4, "VOICE_CALL", 16000),
            Spec(8, "REMOTE_SUBMIX", 16000))
        if (!digit) return proven
        return when (((cycle % 3) + 3) % 3) {
            0 -> proven
            // Native telephony rate set: many 8.1 HALs deliver
            // VOICE_* only at 8 kHz (16 kHz taps start but stay
            // silent / deliver no frames).
            1 -> listOf(
                Spec(4, "VOICE_CALL", 8000),
                Spec(3, "VOICE_DOWNLINK", 8000),
                Spec(2, "VOICE_UPLINK", 8000),
                Spec(7, "VOICE_COMMUNICATION", 8000),
                Spec(1, "MIC", 8000),
                Spec(8, "REMOTE_SUBMIX", 8000))
            // Wide set: stereo call taps + mic-family sources.
            else -> listOf(
                Spec(4, "VOICE_CALL", 16000, 2),
                Spec(3, "VOICE_DOWNLINK", 16000, 2),
                Spec(7, "VOICE_COMMUNICATION", 16000),
                Spec(1, "MIC", 16000),
                Spec(9, "UNPROCESSED", 16000),
                Spec(6, "VOICE_RECOGNITION", 16000))
        }
    }

    /** Rebuild taps in-call only while far voice has never been
     *  heard this call (silence after hearing is just nobody
     *  speaking — never churn recorders then). */
    fun shouldRebuild(digit: Boolean, callActive: Boolean, heard: Boolean,
                      activeMs: Long, sinceRebuildMs: Long, rebuilds: Int): Boolean =
        digit && callActive && !heard && activeMs >= 4000 &&
            sinceRebuildMs >= 4000 && rebuilds < 4

    /** Convert a PCM16 chunk to 16 kHz mono: stereo downmix,
     *  8 kHz upsample x2 (sample repeat, same as Normal fallback). */
    fun to16kMono(buf: ByteArray, n: Int, rate: Int, channels: Int): ByteArray {
        val frames = n / (2 * channels)
        if (frames <= 0) return ByteArray(0)
        val out = ByteArray(frames * 2 * if (rate == 8000) 2 else 1)
        var o = 0
        for (f in 0 until frames) {
            var sum = 0
            for (c in 0 until channels) {
                val i = (f * channels + c) * 2
                var v = (buf[i].toInt() and 0xFF) or (buf[i + 1].toInt() shl 8)
                if (v > 32767) v -= 65536
                sum += v
            }
            val v = sum / channels
            out[o++] = (v and 0xFF).toByte(); out[o++] = ((v shr 8) and 0xFF).toByte()
            if (rate == 8000) {
                out[o++] = (v and 0xFF).toByte(); out[o++] = ((v shr 8) and 0xFF).toByte()
            }
        }
        return out
    }

    /** Uplink route classification for Doctor/mic-mute decisions.
     *  Only telephony-TX allows gateway mic mute (private). */
    /** Digit safe-start (v1.7.17 opens-and-closes): never auto
     *  pre-arm Shizuku just because the app/gateway opened. The
     *  UserService bind/capture starts only on ringing/dialing/
     *  manual Relay Audio ON, so a shell/HAL failure cannot close
     *  the app on open. Oppo keeps proven idle pre-arm. */
    fun autoPrearmOnGatewayStart(digit: Boolean): Boolean = !digit

    fun uplinkKind(route: String): String = when {
        route.startsWith("telephony") -> "telephony"
        route.startsWith("acoustic") || route.startsWith("incall") -> "earpiece-acoustic"
        else -> "none"
    }
}
