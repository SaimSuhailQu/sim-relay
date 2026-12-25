package com.simrelay.gateway
import org.junit.Assert.*
import org.junit.Test

/** v1.5.0 smart-rules / shop / recording / alert logic. */
class RulesTest {
    @Test fun sameNumberLocalVsInternational() {
        assertTrue(Rules.sameNumber("03001234567", "+92 300 1234567"))
        assertFalse(Rules.sameNumber("03001234567", "03001234568"))
        assertFalse(Rules.sameNumber("12345", "12345")) // short never matches
    }
    @Test fun silentHoursWrapMidnight() {
        // 22:00 -> 07:00
        assertTrue(Rules.inSilentHours(23 * 60, 22 * 60, 7 * 60, true))
        assertTrue(Rules.inSilentHours(6 * 60 + 59, 22 * 60, 7 * 60, true))
        assertFalse(Rules.inSilentHours(7 * 60, 22 * 60, 7 * 60, true))
        assertFalse(Rules.inSilentHours(12 * 60, 22 * 60, 7 * 60, true))
        assertFalse(Rules.inSilentHours(23 * 60, 22 * 60, 7 * 60, false))
        // same-day window 13:00 -> 15:00
        assertTrue(Rules.inSilentHours(14 * 60, 13 * 60, 15 * 60, true))
        assertFalse(Rules.inSilentHours(15 * 60, 13 * 60, 15 * 60, true))
    }
    @Test fun vipAlwaysRings() {
        val vips = listOf("03001234567")
        assertFalse(Rules.suppressRing("+923001234567", vips, silentNow = true))
        assertTrue(Rules.suppressRing("03009998888", vips, silentNow = true))
        assertFalse(Rules.suppressRing("03009998888", vips, silentNow = false))
    }
    @Test fun autoReplyGuards() {
        val vips = listOf("03001234567")
        fun decide(number: String, blocked: Boolean = false, inCall: Boolean = true,
                   silent: Boolean = false, last: Long = 0, now: Long = 1_000_000) =
            Rules.autoReply(number, vips, blocked, busyEnabled = true,
                silentEnabled = true, inCall = inCall, silentNow = silent,
                lastReplyAt = last, now = now, cooldownMs = 30 * 60_000)
        assertTrue(decide("03009998888").send)
        assertFalse(decide("03001234567").send)          // VIP exempt
        assertFalse(decide("03009998888", blocked = true).send)
        assertFalse(decide("JAZZ").send)                  // alphanumeric sender
        assertFalse(decide("1234").send)                  // short code
        assertFalse(decide("03009998888", inCall = false).send) // no trigger
        assertTrue(decide("03009998888", inCall = false, silent = true).send)
        assertFalse(decide("03009998888", last = 900_000).send) // cooldown
        assertTrue(decide("03009998888", last = 100_000, now = 100_000 + 31 * 60_000).send) // cooldown over
    }
    @Test fun spamKeywords() {
        val kw = listOf("win prize", "lottery", " ")
        assertEquals("lottery", Rules.spamMatch("You won the LOTTERY today", kw))
        assertNull(Rules.spamMatch("Your OTP is 123456", kw))
        assertNull(Rules.spamMatch("anything", emptyList()))
    }
    @Test fun t9Search() {
        assertEquals("6268", Rules.t9Digits("Mamu"))
        assertTrue(Rules.t9Match("Jamshad Mamu", "03001234567", "526")) // JAM
        assertTrue(Rules.t9Match("Jamshad Mamu", "03001234567", "626")) // MAM
        assertTrue(Rules.t9Match("Jamshad Mamu", "03001234567", "12345")) // number
        assertFalse(Rules.t9Match("Jamshad Mamu", "03001234567", "999"))
        assertFalse(Rules.t9Match("Jamshad Mamu", "03001234567", "5")) // too short
    }
    @Test fun initialsAvatar() {
        assertEquals("JM", Rules.initials("Jamshad Mamu"))
        assertEquals("M", Rules.initials("Mamu"))
        assertEquals("#", Rules.initials("", "03001234567"))
        assertEquals("?", Rules.initials(""))
    }
    @Test fun recordingMixSaturates() {
        fun pcm(vararg v: Int): ByteArray {
            val b = ByteArray(v.size * 2)
            v.forEachIndexed { i, s -> b[i * 2] = (s and 0xFF).toByte()
                b[i * 2 + 1] = ((s shr 8) and 0xFF).toByte() }
            return b
        }
        val mixed = Rules.mixPcm(pcm(30000, -30000, 100), pcm(30000, -30000))
        fun sample(i: Int): Int {
            val v = (mixed[i * 2].toInt() and 0xFF) or (mixed[i * 2 + 1].toInt() shl 8)
            return if (v > 32767) v - 65536 else v
        }
        assertEquals(32767, sample(0))
        assertEquals(-32768, sample(1))
        assertEquals(100, sample(2)) // shorter side padded with silence
        val h = Rules.wavHeader(32000)
        assertEquals(44, h.size)
        assertEquals("RIFF", String(h, 0, 4))
        assertEquals("WAVE", String(h, 8, 4))
    }
    @Test fun batteryAlertEdgeTriggered() {
        var armed = true
        var r = Rules.batteryAlert(19, charging = false, armed = armed)
        assertTrue(r.first); armed = r.second
        r = Rules.batteryAlert(18, charging = false, armed = armed)
        assertFalse(r.first) // no repeat spam
        r = Rules.batteryAlert(18, charging = true, armed = armed)
        assertFalse(r.first); armed = r.second; assertTrue(armed) // re-armed
        r = Rules.batteryAlert(10, charging = false, armed = armed)
        assertTrue(r.first)
        assertFalse(Rules.batteryAlert(20, charging = false, armed = true).first)
    }
    @Test fun signalAlertNeedsTwoBadChecks() {
        var s = Rules.signalAlert(0, hadSignal = true, badStreak = 0, alerted = false)
        assertFalse(s.first)
        s = Rules.signalAlert(-1, hadSignal = true, badStreak = s.second, alerted = s.third)
        assertTrue(s.first)
        s = Rules.signalAlert(0, hadSignal = true, badStreak = s.second, alerted = s.third)
        assertFalse(s.first) // once until recovery
        s = Rules.signalAlert(3, hadSignal = true, badStreak = s.second, alerted = s.third)
        assertEquals(0, s.second); assertFalse(s.third)
        assertFalse(Rules.signalAlert(0, hadSignal = false, 0, false).first)
    }
    @Test fun shopQueueMergesRepeatMissed() {
        var q = Rules.shopAdd(emptyList(), "03001234567", "Customer", 1_000_000)
        assertEquals(1, q.size); assertEquals(1, q[0].count)
        q = Rules.shopAdd(q, "+923001234567", "", 1_600_000)
        assertEquals(1, q.size); assertEquals(2, q[0].count)
        assertEquals("Customer", q[0].name)
        // After 4h a fresh entry; short numbers never queued.
        q = Rules.shopAdd(q, "03001234567", "Customer", 1_000_000 + 5 * 3600_000L)
        assertEquals(2, q.size)
        assertEquals(2, Rules.shopAdd(q, "1234", "", 2_000_000).size)
        // Done entries do not absorb new missed calls.
        val done = q.map { it.copy(done = true) }
        assertEquals(3, Rules.shopAdd(done, "03001234567", "C", 1_700_000).size)
    }
    private fun frameOf(peak: Int): ByteArray {
        val f = ByteArray(640)
        for (i in 0 until 320) {
            val v = if (i % 2 == 0) peak else -peak
            f[i * 2] = (v and 0xFF).toByte(); f[i * 2 + 1] = ((v shr 8) and 0xFF).toByte()
        }
        return f
    }
    private fun peakOf(f: ByteArray): Int {
        var p = 0; var i = 0
        while (i + 1 < f.size) {
            var v = (f[i].toInt() and 0xFF) or (f[i + 1].toInt() shl 8)
            if (v > 32767) v -= 65536
            if (kotlin.math.abs(v) > p) p = kotlin.math.abs(v); i += 2
        }
        return p
    }
    @Test fun agcDoesNotPumpOnQuietFramesThenClip() {
        // v1.7.10 regression: quiet frames drove gain to 7x, loud
        // syllable clipped at 30335. Envelope AGC must stay bounded.
        val agc = PcmAgc(target = 11000.0, maxGain = 3.0)
        repeat(250) { agc.process(frameOf(300)) } // 5s quiet
        assertTrue("gain=${agc.gain}", agc.gain <= 3.0)
        val out = agc.process(frameOf(9213)) // loud syllable from diag
        assertTrue("peak=${peakOf(out)}", peakOf(out) < 29000)
        // Sustained loud speech: gain falls back toward 1.
        repeat(100) { agc.process(frameOf(9213)) }
        assertTrue("gain=${agc.gain}", agc.gain < 1.6)
    }
    @Test fun agcLiftsQuietMic() {
        val agc = PcmAgc(target = 14000.0, maxGain = 6.0)
        var out = frameOf(1500)
        repeat(500) { out = agc.process(frameOf(1500)) } // 10s low mic
        assertTrue("gain=${agc.gain}", agc.gain > 3.0)
        assertTrue("peak=${peakOf(out)}", peakOf(out) > 6000)
        assertTrue(peakOf(out) < 29000)
    }
    @Test fun softLimitNeverClips() {
        assertTrue(PcmAgc.softLimit(100000.0) < 32767)
        assertTrue(PcmAgc.softLimit(-100000.0) > -32768)
        assertEquals(1000, PcmAgc.softLimit(1000.0))
    }
    @Test fun agcNeverAttenuatesOrMutes() {
        // v1.7.12 regression guard: user heard nothing after v1.7.11;
        // AGC must never be the mute — gain stays >=1 and quiet/loud
        // frames come out at least as loud as they went in.
        for (peak in listOf(50, 300, 1500, 9213, 20000)) {
            val agc = PcmAgc(target = 11000.0, maxGain = 3.0)
            var out = frameOf(peak)
            repeat(100) { out = agc.process(frameOf(peak)) }
            assertTrue("peak=$peak gain=${agc.gain}", agc.gain >= 1.0)
            assertTrue("peak=$peak out=${peakOf(out)}", peakOf(out) >= peak)
        }
    }
    @Test fun scheduledDue() {
        assertTrue(Rules.dueScheduled(100, 100, sent = false))
        assertFalse(Rules.dueScheduled(101, 100, sent = false))
        assertFalse(Rules.dueScheduled(100, 200, sent = true))
    }

    @Test fun gatewaySilenceNeedsMinVolumeAndSilentRoute() {
        // Oppo: min voice-call index is 1, stream-mute ignored.
        assertTrue(Rules.gatewaySilentProof(1, 1, false, true))
        assertTrue(Rules.gatewaySilentProof(0, 0, false, true))
        assertFalse(Rules.gatewaySilentProof(1, 1, false, false)) // v1.7.13: min vol alone audible
        assertFalse(Rules.gatewaySilentProof(1, 1, true, true))
        assertFalse(Rules.gatewaySilentProof(3, 1, false, true))
        assertFalse(Rules.gatewaySilentProof(7, 1, false, true))
    }
}
