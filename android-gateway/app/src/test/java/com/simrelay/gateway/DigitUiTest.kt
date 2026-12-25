package com.simrelay.gateway
import org.junit.Assert.*
import org.junit.Test
class DigitUiTest {
    @Test fun textIsLargeButFits() {
        assertEquals(15f, DigitUi.textSize(12f), 0f)
        assertEquals(16f, DigitUi.textSize(14f), 0f)
        assertEquals(19f, DigitUi.textSize(18f), 0f)
        assertEquals(22f, DigitUi.textSize(26f), 0f)
        assertEquals(30f, DigitUi.textSize(40f), 0f)
    }
    @Test fun qrNeverOverflows240() {
        assertEquals(224, DigitUi.qrSizePx(240, 16))
        assertTrue(DigitUi.qrSizePx(240, 16) <= 240)
        assertEquals(560, DigitUi.qrSizePx(1080, 96))
    }
    @Test fun dpadWraps() {
        assertEquals(1, DigitUi.nextIndex(0, 5, true))
        assertEquals(0, DigitUi.nextIndex(4, 5, true))
        assertEquals(4, DigitUi.nextIndex(0, 5, false))
        assertEquals(0, DigitUi.nextIndex(-1, 5, true))
        assertEquals(-1, DigitUi.nextIndex(0, 0, true))
    }
}
