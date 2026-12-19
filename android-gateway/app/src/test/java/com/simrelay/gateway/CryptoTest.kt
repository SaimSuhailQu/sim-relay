package com.simrelay.gateway
import org.junit.Assert.*
import org.junit.Test

/** Protocol v2 vectors — identical values asserted in Dart + Node. */
class CryptoTest {
    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
    private fun unhex(s: String) = ByteArray(s.length / 2) {
        s.substring(it * 2, it * 2 + 2).toInt(16).toByte() }

    @Test fun hkdfAndKeysMatchVector() {
        val keys = SimCrypto.deriveKeys("ABCD2345",
            "0123456789abcdef0123456789abcdef",
            unhex("000102030405060708090a0b0c0d0e0f"),
            unhex("101112131415161718191a1b1c1d1e1f"))
        assertEquals("ab4fc04c5ed3e3e4d1d1b7b766e550316dc424aaf3e6d05d694763be1ae8b6f6",
            hex(keys.c2g))
        assertEquals("28305d9705726e991f79a9d1c51cf01317fbab373442a9ce55a18710c7478e35",
            hex(keys.g2c))
    }
    @Test fun aesGcmMatchesVector() {
        val keys = SimCrypto.deriveKeys("ABCD2345",
            "0123456789abcdef0123456789abcdef",
            unhex("000102030405060708090a0b0c0d0e0f"),
            unhex("101112131415161718191a1b1c1d1e1f"))
        val nonce = unhex("aabbccdd0000000000000001")
        val ct = SimCrypto.encrypt(keys.c2g, nonce,
            SimCrypto.aad("c2g", "dev-test"),
            """{"type":"ping","deviceId":"dev-test"}""".toByteArray())
        assertEquals("0Rpo33p9x48F5prM4q3moXndAQfEGcnFWpWjZGCUyg6Pnbwx3YLTDACBuXD+arMd7dvZuv8=",
            SimCrypto.b64(ct))
        val pt = SimCrypto.decrypt(keys.c2g, nonce,
            SimCrypto.aad("c2g", "dev-test"), ct)
        assertEquals("""{"type":"ping","deviceId":"dev-test"}""", String(pt))
    }
    @Test fun tamperAndWrongDirectionFail() {
        val keys = SimCrypto.deriveKeys("ABCD2345", "s",
            ByteArray(16), ByteArray(16))
        val nonce = SimCrypto.nonce(byteArrayOf(1, 2, 3, 4), 1)
        val ct = SimCrypto.encrypt(keys.g2c, nonce,
            SimCrypto.aad("g2c", "dev-1"), "hello".toByteArray())
        val bad = ct.copyOf(); bad[0] = (bad[0].toInt() xor 1).toByte()
        assertThrows(Exception::class.java) {
            SimCrypto.decrypt(keys.g2c, nonce, SimCrypto.aad("g2c", "dev-1"), bad) }
        assertThrows(Exception::class.java) {
            SimCrypto.decrypt(keys.c2g, nonce, SimCrypto.aad("c2g", "dev-1"), ct) }
        assertThrows(Exception::class.java) {
            SimCrypto.decrypt(keys.g2c, nonce, SimCrypto.aad("g2c", "dev-2"), ct) }
    }
    @Test fun sessionReplayRejected() {
        val keys = SimCrypto.deriveKeys("ABCD2345", "s", ByteArray(16), ByteArray(16))
        // Client side simulated with same keys: craft c2g envelope manually.
        val sess = SimSession("dev-1", "iPhone", "local", keys, "nonce")
        fun env(ctr: Long): Pair<String, String> {
            val n = SimCrypto.nonce(byteArrayOf(9, 9, 9, 9), ctr)
            val ct = SimCrypto.encrypt(keys.c2g, n,
                SimCrypto.aad("c2g", "dev-1"), """{"type":"ping"}""".toByteArray())
            return SimCrypto.b64(n) to SimCrypto.b64(ct)
        }
        val (n1, c1) = env(5)
        assertNotNull(sess.decryptText(n1, c1))
        assertNull(sess.decryptText(n1, c1)) // replay
        val (n0, c0) = env(4)
        assertNull(sess.decryptText(n0, c0)) // stale counter
        val (n2, c2) = env(6)
        assertNotNull(sess.decryptText(n2, c2))
    }
    @Test fun audioFrameRoundTrip() {
        val keys = SimCrypto.deriveKeys("ABCD2345", "s", ByteArray(16), ByteArray(16))
        val gw = SimSession("dev-1", "iPhone", "internet", keys, "nonce")
        val frame = ByteArray(640) { 0x2a }
        val env = gw.encryptAudio(frame)
        val parsed = SimSession.parseAudio(env)!!
        assertEquals("dev-1", parsed.first)
        assertEquals(640 + 16, parsed.third.size)
        val pt = SimCrypto.decrypt(keys.g2c, parsed.second,
            SimCrypto.aad("g2c", "dev-1"), parsed.third)
        assertArrayEquals(frame, pt)
        assertNull(SimSession.parseAudio(ByteArray(640))) // plaintext frame rejected
    }
    @Test fun backoffCeilingsAndJitterBounds() {
        assertEquals(1000L, Backoff.ceilingMs(0))
        assertEquals(2000L, Backoff.ceilingMs(1))
        assertEquals(4000L, Backoff.ceilingMs(2))
        assertEquals(16000L, Backoff.ceilingMs(4))
        assertEquals(30000L, Backoff.ceilingMs(5))
        assertEquals(30000L, Backoff.ceilingMs(20))
        for (attempt in 0..8) {
            val c = Backoff.ceilingMs(attempt)
            assertTrue(Backoff.delayMs(attempt, 0.0) >= c / 2)
            assertTrue(Backoff.delayMs(attempt, 0.999) <= c)
        }
    }
    @Test fun authTokenVector() {
        assertEquals("94d0f5571187c0cde4c2d06c8f4d2fc34655c9a03f81b69abad0543cafd813be",
            sha256("ABCD2345:deadbeefnonce"))
    }
}
