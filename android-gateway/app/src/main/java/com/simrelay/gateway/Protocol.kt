package com.simrelay.gateway
import android.content.Context
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom

object Prefs {
    fun get(c: Context) = c.getSharedPreferences("simrelay", Context.MODE_PRIVATE)
    fun pairingCode(c: Context): String {
        val p = get(c); var code = p.getString("code", null)
        if (code == null) {
            val chars = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"; val r = SecureRandom()
            code = (1..8).map { chars[r.nextInt(chars.length)] }.joinToString("")
            p.edit().putString("code", code).apply()
        }
        return code
    }
    // Deployed Cloudflare relay prefilled so internet mode works out of
    // the box; still editable (clearing it explicitly keeps it empty).
    const val DEFAULT_RELAY_URL = "wss://sim-relay.saimsuhailqu.workers.dev"
    fun relayUrl(c: Context) = get(c).getString("relayUrl", DEFAULT_RELAY_URL) ?: DEFAULT_RELAY_URL
    fun setRelayUrl(c: Context, u: String) = get(c).edit().putString("relayUrl", u).apply()
    fun audioMode(c: Context) = get(c).getString("audioMode", "voicecall") ?: "voicecall"
    fun setAudioMode(c: Context, m: String) = get(c).edit().putString("audioMode", m).apply()
    // --- Call-control lock (v1.3.0): someone holding the S8 must not be
    // able to answer/reject/end a call the iPhone is handling. Default ON.
    fun lockEnabled(c: Context) = get(c).getBoolean("lockCallControls", true)
    fun setLockEnabled(c: Context, on: Boolean) =
        get(c).edit().putBoolean("lockCallControls", on).apply()
    // PIN is never stored in plaintext: random salt + iterated SHA-256.
    fun hasPin(c: Context) = get(c).getString("pinHash", null) != null
    private fun pinHash(salt: String, pin: String): String {
        var h = "$salt:$pin"
        repeat(10000) { h = sha256("$salt:$h") }
        return h
    }
    fun setPin(c: Context, pin: String) {
        val salt = ByteArray(16).also { SecureRandom().nextBytes(it) }
            .joinToString("") { "%02x".format(it) }
        get(c).edit().putString("pinSalt", salt)
            .putString("pinHash", pinHash(salt, pin)).apply()
    }
    // --- Block list: auto-reject these callers before clients ring. ---
    fun blockedNumbers(c: Context): List<String> =
        (get(c).getStringSet("blocked", emptySet()) ?: emptySet()).sorted()
    fun addBlocked(c: Context, number: String) {
        val s = (get(c).getStringSet("blocked", emptySet()) ?: emptySet()).toMutableSet()
        s.add(number.trim()); get(c).edit().putStringSet("blocked", s).apply()
    }
    fun removeBlocked(c: Context, number: String) {
        val s = (get(c).getStringSet("blocked", emptySet()) ?: emptySet()).toMutableSet()
        s.remove(number); get(c).edit().putStringSet("blocked", s).apply()
    }
    private fun digits(n: String) = n.filter { it.isDigit() }
    // Strict match only. The old rule matched any 7+ digit suffix, so a
    // short/partial blocked entry could false-match a different caller
    // and auto-reject a call that should have rung. Now both sides must
    // carry a full number (>=10 digits) and agree on the last 10 digits
    // (covers 03xx local vs +92 3xx international forms of one number).
    fun blockedMatch(c: Context, number: String): String? {
        val d = digits(number); if (d.length < 10) return null
        return blockedNumbers(c).firstOrNull {
            val b = digits(it)
            b.length >= 10 && b.takeLast(10) == d.takeLast(10)
        }
    }
    fun isBlocked(c: Context, number: String): Boolean = blockedMatch(c, number) != null
    fun verifyPin(c: Context, pin: String): Boolean {
        val p = get(c)
        val salt = p.getString("pinSalt", null) ?: return false
        val stored = p.getString("pinHash", null) ?: return false
        val candidate = pinHash(salt, pin)
        // Constant-time compare.
        var diff = candidate.length xor stored.length
        for (i in 0 until minOf(candidate.length, stored.length))
            diff = diff or (candidate[i].code xor stored[i].code)
        return diff == 0
    }
}

/**
 * Temporary unlock window for the S8's own Answer/End buttons.
 * Unlocking with the PIN lasts until the call ends or 2 minutes pass,
 * whichever comes first, then the controls re-lock automatically.
 * iPhone clients are never gated by this — only local S8 taps are.
 */
object ControlLock {
    const val UNLOCK_MS = 2 * 60 * 1000L
    @Volatile private var unlockedUntil = 0L
    fun isLocked(c: Context): Boolean =
        Prefs.lockEnabled(c) && System.currentTimeMillis() >= unlockedUntil
    fun isTemporarilyUnlocked(c: Context): Boolean =
        Prefs.lockEnabled(c) && System.currentTimeMillis() < unlockedUntil
    fun unlock() { unlockedUntil = System.currentTimeMillis() + UNLOCK_MS }
    fun relock() { unlockedUntil = 0L }
}
fun sha256(s: String): String =
    MessageDigest.getInstance("SHA-256").digest(s.toByteArray()).joinToString("") { "%02x".format(it) }
fun msg(type: String, vararg kv: Pair<String, Any?>): String {
    val o = JSONObject(); o.put("type", type); kv.forEach { o.put(it.first, it.second) }; return o.toString()
}
