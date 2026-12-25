package com.simrelay.gateway
import org.junit.Assert.*
import org.junit.Test

class DigitAudioTest {
    @Test fun oppoSpecsUnchangedEveryCycle() {
        for (c in 0..5) {
            val s = DigitAudio.specsForCycle(c, digit = false)
            assertEquals(listOf("VOICE_DOWNLINK", "VOICE_CALL", "REMOTE_SUBMIX"), s.map { it.name })
            assertTrue(s.all { it.rate == 16000 && it.channels == 1 })
        }
    }
    @Test fun digitCyclesExpandRateAndSources() {
        val c1 = DigitAudio.specsForCycle(1, digit = true)
        assertTrue(c1.all { it.rate == 8000 })
        assertTrue(c1.any { it.name == "VOICE_UPLINK" })
        assertTrue(c1.any { it.name == "MIC" })
        val c2 = DigitAudio.specsForCycle(2, digit = true)
        assertTrue(c2.any { it.name == "VOICE_CALL" && it.channels == 2 })
        assertTrue(c2.any { it.name == "UNPROCESSED" })
        assertEquals(DigitAudio.specsForCycle(0, true), DigitAudio.specsForCycle(3, true))
    }
    @Test fun rebuildOnlyDigitActiveUnheard() {
        assertTrue(DigitAudio.shouldRebuild(true, true, false, 4000, 4000, 0))
        assertFalse(DigitAudio.shouldRebuild(false, true, false, 9000, 9000, 0))
        assertFalse(DigitAudio.shouldRebuild(true, true, true, 9000, 9000, 0))
        assertFalse(DigitAudio.shouldRebuild(true, false, false, 9000, 9000, 0))
        assertFalse(DigitAudio.shouldRebuild(true, true, false, 9000, 9000, 4))
    }
    @Test fun convert8kUpsamplesAndStereoDownmixes() {
        // 8k mono: one sample 1000 -> two samples
        val up = DigitAudio.to16kMono(byteArrayOf(0xE8.toByte(), 0x03), 2, 8000, 1)
        assertEquals(4, up.size)
        assertEquals(1000, (up[0].toInt() and 0xFF) or (up[1].toInt() shl 8))
        assertEquals(1000, (up[2].toInt() and 0xFF) or (up[3].toInt() shl 8))
        // 16k stereo: L=1000 R=-1000 -> mono 0
        val down = DigitAudio.to16kMono(
            byteArrayOf(0xE8.toByte(), 0x03, 0x18, 0xFC.toByte()), 4, 16000, 2)
        assertEquals(2, down.size)
        assertEquals(0, (down[0].toInt() and 0xFF) or (down[1].toInt() shl 8))
    }
    @Test fun safeStartNoAutoPrearmDigit() {
        assertFalse(DigitAudio.autoPrearmOnGatewayStart(true))
        assertTrue(DigitAudio.autoPrearmOnGatewayStart(false))
    }
    @Test fun uplinkKindOnlyTelephonyPrivate() {
        assertEquals("telephony", DigitAudio.uplinkKind("telephony id=11"))
        assertEquals("earpiece-acoustic", DigitAudio.uplinkKind("acoustic-speaker-shell"))
        assertEquals("none", DigitAudio.uplinkKind("none no-TYPE_TELEPHONY-output"))
    }
}
