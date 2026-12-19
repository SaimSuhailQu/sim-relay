package com.simrelay.gateway
import java.security.SecureRandom
import java.util.Base64
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * SIM Relay protocol v2 end-to-end encryption (v1.4.0).
 *
 * AES-256-GCM for every control/SMS message and every audio frame.
 * Session keys are HKDF-SHA256 derived from the pairing code plus the
 * high-entropy pairing secret carried only in the gateway QR code
 * (manual code-only pairing still works but is weaker — the relay room
 * name is the code, so code-only keys are relay-derivable; QR pairing
 * is the strong path and the UI says so). Per-session salts from both
 * sides, separate keys per direction, counter nonces (random 4-byte
 * prefix + 64-bit counter), AAD binds direction + device id, and the
 * receiver rejects replayed/old counters. The internet relay only
 * ever forwards ciphertext envelopes.
 *
 * Pure JVM (javax.crypto) so unit tests run on the CI host and the
 * exact same vectors are asserted in Dart and Node tests.
 */
object SimCrypto {
    const val PROTO = 2
    private val rng = SecureRandom()
    fun randomBytes(n: Int): ByteArray = ByteArray(n).also { rng.nextBytes(it) }
    fun b64(b: ByteArray): String = Base64.getEncoder().encodeToString(b)
    fun unb64(s: String): ByteArray = Base64.getDecoder().decode(s)

    private fun hmac(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }
    /** RFC 5869 HKDF-SHA256. Empty salt = HashLen zeros. */
    fun hkdf(ikm: ByteArray, salt: ByteArray, info: String, len: Int = 32): ByteArray {
        val prk = hmac(if (salt.isEmpty()) ByteArray(32) else salt, ikm)
        val infoB = info.toByteArray(Charsets.UTF_8)
        var out = ByteArray(0); var t = ByteArray(0); var i = 1
        while (out.size < len) {
            t = hmac(prk, t + infoB + byteArrayOf(i.toByte()))
            out += t; i++
        }
        return out.copyOf(len)
    }
    class SessionKeys(val c2g: ByteArray, val g2c: ByteArray)
    fun deriveKeys(code: String, secret: String,
                   gwSalt: ByteArray, clientSalt: ByteArray): SessionKeys {
        val master = hkdf("$code:$secret".toByteArray(Charsets.UTF_8),
            gwSalt + clientSalt, "simrelay-v2-master")
        return SessionKeys(
            hkdf(master, ByteArray(0), "simrelay-v2-c2g"),
            hkdf(master, ByteArray(0), "simrelay-v2-g2c"))
    }
    fun aad(direction: String, deviceId: String): ByteArray =
        "simrelay-v2|$direction|$deviceId".toByteArray(Charsets.UTF_8)
    fun encrypt(key: ByteArray, nonce: ByteArray, aad: ByteArray,
                plaintext: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"),
            GCMParameterSpec(128, nonce))
        c.updateAAD(aad)
        return c.doFinal(plaintext) // ciphertext || 16-byte tag
    }
    fun decrypt(key: ByteArray, nonce: ByteArray, aad: ByteArray,
                ciphertext: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"),
            GCMParameterSpec(128, nonce))
        c.updateAAD(aad)
        return c.doFinal(ciphertext) // throws AEADBadTagException on tamper
    }
    fun nonce(prefix: ByteArray, counter: Long): ByteArray {
        val n = ByteArray(12)
        System.arraycopy(prefix, 0, n, 0, 4)
        for (i in 0 until 8) n[4 + i] = (counter ushr (56 - 8 * i)).toByte()
        return n
    }
    fun counterOf(nonce: ByteArray): Long {
        var v = 0L
        for (i in 0 until 8) v = (v shl 8) or (nonce[4 + i].toLong() and 0xFF)
        return v
    }
}

/** One encrypted session with one client (local socket or relay device). */
class SimSession(
    val deviceId: String,
    @Volatile var deviceName: String,
    val transport: String, // "local" | "internet"
    private val keys: SimCrypto.SessionKeys,
    val authNonce: String
) {
    @Volatile var authed = false
    /** Encrypt+send must be atomic: counter order must equal wire order
     *  or the receiver's replay check drops the overtaken message. */
    val sendLock = Any()
    @Volatile var strongPairing = false // QR secret used, not code-only
    private val sendPrefix = SimCrypto.randomBytes(4)
    private val sendCounter = AtomicLong(0)
    @Volatile private var lastRecvCounter = -1L
    private val recvLock = Any()

    /** Encrypt a control/SMS JSON text into an envelope JSON text. */
    fun encryptText(plaintext: String): String {
        val ctr = sendCounter.getAndIncrement()
        val nonce = SimCrypto.nonce(sendPrefix, ctr)
        val ct = SimCrypto.encrypt(keys.g2c, nonce,
            SimCrypto.aad("g2c", deviceId),
            plaintext.toByteArray(Charsets.UTF_8))
        return msg("enc", "v" to SimCrypto.PROTO, "d" to deviceId,
            "n" to SimCrypto.b64(nonce), "c" to SimCrypto.b64(ct))
    }
    /** Decrypt an envelope; null on tamper/replay/wrong session. */
    fun decryptText(nonceB64: String, ctB64: String): String? = try {
        val nonce = SimCrypto.unb64(nonceB64)
        if (nonce.size != 12) null else {
            val ctr = SimCrypto.counterOf(nonce)
            synchronized(recvLock) {
                if (ctr <= lastRecvCounter) return null // replay / stale
                val pt = SimCrypto.decrypt(keys.c2g, nonce,
                    SimCrypto.aad("c2g", deviceId), SimCrypto.unb64(ctB64))
                lastRecvCounter = ctr
                String(pt, Charsets.UTF_8)
            }
        }
    } catch (e: Exception) { null }

    /** Binary audio frame: "SR2A" + idLen + deviceId + nonce + ct. */
    fun encryptAudio(frame: ByteArray): ByteArray {
        val ctr = sendCounter.getAndIncrement()
        val nonce = SimCrypto.nonce(sendPrefix, ctr)
        val ct = SimCrypto.encrypt(keys.g2c, nonce,
            SimCrypto.aad("g2c", deviceId), frame)
        val id = deviceId.toByteArray(Charsets.UTF_8)
        return "SR2A".toByteArray(Charsets.UTF_8) +
            byteArrayOf(id.size.toByte()) + id + nonce + ct
    }
    fun decryptAudio(nonce: ByteArray, ct: ByteArray): ByteArray? = try {
        if (nonce.size != 12) null else {
            val ctr = SimCrypto.counterOf(nonce)
            synchronized(recvLock) {
                if (ctr <= lastRecvCounter) return null
                val pt = SimCrypto.decrypt(keys.c2g, nonce,
                    SimCrypto.aad("c2g", deviceId), ct)
                lastRecvCounter = ctr
                pt
            }
        }
    } catch (e: Exception) { null }

    companion object {
        /** Parse an SR2A frame header; returns (deviceId, nonce, ct). */
        fun parseAudio(frame: ByteArray): Triple<String, ByteArray, ByteArray>? {
            if (frame.size < 5 + 12 + 16) return null
            if (String(frame, 0, 4, Charsets.UTF_8) != "SR2A") return null
            val idLen = frame[4].toInt() and 0xFF
            if (frame.size < 5 + idLen + 12 + 16) return null
            val id = String(frame, 5, idLen, Charsets.UTF_8)
            val nonce = frame.copyOfRange(5 + idLen, 5 + idLen + 12)
            val ct = frame.copyOfRange(5 + idLen + 12, frame.size)
            return Triple(id, nonce, ct)
        }
    }
}

/** Exponential backoff with full jitter, shared formula both sides. */
object Backoff {
    const val BASE_MS = 1000L
    const val CAP_MS = 30_000L
    /** Deterministic ceiling for attempt n (0-based): 1s,2s,4s,...30s. */
    fun ceilingMs(attempt: Int): Long {
        var d = BASE_MS
        repeat(attempt.coerceIn(0, 10)) { d = minOf(CAP_MS, d * 2) }
        return minOf(CAP_MS, d)
    }
    /** Full jitter: uniform in [ceiling/2, ceiling]. rand in [0,1). */
    fun delayMs(attempt: Int, rand: Double): Long {
        val c = ceilingMs(attempt)
        return c / 2 + (rand.coerceIn(0.0, 0.999999) * (c / 2)).toLong()
    }
}
