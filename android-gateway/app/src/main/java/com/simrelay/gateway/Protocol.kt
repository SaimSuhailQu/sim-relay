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
    // --- v1.4.0 pairing secret: high-entropy secret carried ONLY in the
    // gateway QR code. Session keys derive from code+secret, so the
    // internet relay (which sees the code as its room name) cannot
    // derive them. Manual code-only pairing still works, weaker.
    fun pairingSecret(c: Context): String {
        val p = get(c); var sec = p.getString("pairSecret", null)
        if (sec == null) {
            sec = SimCrypto.randomBytes(16).joinToString("") { "%02x".format(it) }
            p.edit().putString("pairSecret", sec).apply()
        }
        return sec
    }
    /** Rotate pairing: new code + new secret; old code/secret die now. */
    fun rotatePairing(c: Context): String {
        val chars = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"; val r = SecureRandom()
        val code = (1..8).map { chars[r.nextInt(chars.length)] }.joinToString("")
        val sec = SimCrypto.randomBytes(16).joinToString("") { "%02x".format(it) }
        get(c).edit().putString("code", code).putString("pairSecret", sec).apply()
        return code
    }
    // --- Per-device revoke list + known devices (v1.4.0). ---
    fun revokedDevices(c: Context): Set<String> =
        get(c).getStringSet("revokedDevices", emptySet()) ?: emptySet()
    fun isRevoked(c: Context, id: String) = id.isNotBlank() && revokedDevices(c).contains(id)
    fun setRevoked(c: Context, id: String, revoked: Boolean) {
        val s = revokedDevices(c).toMutableSet()
        if (revoked) s.add(id) else s.remove(id)
        get(c).edit().putStringSet("revokedDevices", s).apply()
    }
    /** Known devices as "id|name|lastSeenMs" entries, for revoke UI. */
    fun knownDevices(c: Context): List<Triple<String, String, Long>> =
        (get(c).getStringSet("knownDevices", emptySet()) ?: emptySet())
            .mapNotNull { e ->
                val parts = e.split("|")
                if (parts.size >= 3) Triple(parts[0], parts[1],
                    parts[2].toLongOrNull() ?: 0L) else null
            }.sortedByDescending { it.third }
    fun rememberDevice(c: Context, id: String, name: String) {
        if (id.isBlank()) return
        val clean = name.replace("|", " ").ifBlank { "iPhone" }
        val s = (get(c).getStringSet("knownDevices", emptySet()) ?: emptySet())
            .filter { !it.startsWith("$id|") }.toMutableSet()
        s.add("$id|$clean|${System.currentTimeMillis()}")
        get(c).edit().putStringSet("knownDevices", s).apply()
    }
    // --- Audit log (v1.4.0): pair/revoke/lock/unlock/answer/end/rotate.
    // Persisted, capped, shown on gateway + iPhone, included in export.
    fun audit(c: Context, event: String) {
        try {
            val arr = org.json.JSONArray(get(c).getString("auditLog", "[]"))
            val line = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss",
                java.util.Locale.US).format(java.util.Date()) + " " + event
            val out = org.json.JSONArray(); out.put(line)
            for (i in 0 until minOf(arr.length(), 199)) out.put(arr.get(i))
            get(c).edit().putString("auditLog", out.toString()).apply()
        } catch (e: Exception) { }
    }
    fun auditLog(c: Context, limit: Int = 50): List<String> = try {
        val arr = org.json.JSONArray(get(c).getString("auditLog", "[]"))
        (0 until minOf(arr.length(), limit)).map { arr.getString(it) }
    } catch (e: Exception) { emptyList() }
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
    // --- PIN lockout (v1.4.0): 3 wrong tries lock PIN entry 30s,
    // doubling per further failure, capped 15 min. Survives restart.
    fun pinLockedForMs(c: Context): Long =
        maxOf(0L, get(c).getLong("pinLockUntil", 0L) - System.currentTimeMillis())
    /** Returns null on success, else a plain refusal message. */
    fun verifyPinGuarded(c: Context, pin: String): String? {
        val locked = pinLockedForMs(c)
        if (locked > 0) return "Too many wrong PINs — wait ${(locked + 999) / 1000}s"
        if (verifyPin(c, pin)) {
            get(c).edit().putInt("pinFails", 0).putLong("pinLockUntil", 0L).apply()
            return null
        }
        val fails = get(c).getInt("pinFails", 0) + 1
        val e = get(c).edit().putInt("pinFails", fails)
        if (fails >= 3) {
            val lockMs = minOf(15 * 60_000L, 30_000L shl minOf(5, fails - 3))
            e.putLong("pinLockUntil", System.currentTimeMillis() + lockMs)
            audit(c, "PIN lockout after $fails wrong tries (${lockMs / 1000}s)")
        }
        e.apply()
        return if (fails >= 3) "Wrong PIN — locked, wait before retrying"
               else "Wrong PIN"
    }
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
    // --- v1.5.0 smart rules / shop mode / scheduled SMS / recording.
    // All persisted on the gateway so rules work even while every
    // iPhone is offline; edited from the iPhone (encrypted) or S8.
    fun rulesJson(c: Context): org.json.JSONObject = try {
        org.json.JSONObject(get(c).getString("smartRules", "{}"))
    } catch (e: Exception) { org.json.JSONObject() }
    fun setRulesJson(c: Context, o: org.json.JSONObject) =
        get(c).edit().putString("smartRules", o.toString()).apply()
    fun ruleBool(c: Context, key: String, def: Boolean = false) =
        rulesJson(c).optBoolean(key, def)
    fun ruleInt(c: Context, key: String, def: Int) = rulesJson(c).optInt(key, def)
    fun ruleText(c: Context, key: String, def: String) =
        rulesJson(c).optString(key, def)
    fun ruleList(c: Context, key: String): List<String> {
        val arr = rulesJson(c).optJSONArray(key) ?: return emptyList()
        return (0 until arr.length()).map { arr.optString(it) }.filter { it.isNotBlank() }
    }
    fun autoReplyLast(c: Context, number: String): Long =
        get(c).getLong("autoReply:" + number.filter { it.isDigit() }.takeLast(10), 0L)
    fun setAutoReplyLast(c: Context, number: String, at: Long) =
        get(c).edit().putLong("autoReply:" + number.filter { it.isDigit() }.takeLast(10), at).apply()
    fun recordingEnabled(c: Context) = get(c).getBoolean("callRecording", false)
    fun setRecordingEnabled(c: Context, on: Boolean) =
        get(c).edit().putBoolean("callRecording", on).apply()
    fun selectedSubId(c: Context) = get(c).getInt("selectedSubId", -1)
    fun setSelectedSubId(c: Context, id: Int) =
        get(c).edit().putInt("selectedSubId", id).apply()
    fun lastMmsId(c: Context) = get(c).getLong("lastMmsId", -1L)
    fun setLastMmsId(c: Context, id: Long) =
        get(c).edit().putLong("lastMmsId", id).apply()
    // Scheduled SMS: [{id,to,body,at,sent}] persisted across restarts.
    fun scheduledSms(c: Context): org.json.JSONArray = try {
        org.json.JSONArray(get(c).getString("scheduledSms", "[]"))
    } catch (e: Exception) { org.json.JSONArray() }
    fun setScheduledSms(c: Context, a: org.json.JSONArray) =
        get(c).edit().putString("scheduledSms", a.toString()).apply()
    // Shop-mode call-back queue: [{id,number,name,date,count,done}].
    fun shopQueue(c: Context): List<Rules.ShopEntry> = try {
        val arr = org.json.JSONArray(get(c).getString("shopQueue", "[]"))
        (0 until arr.length()).map { i ->
            val o = arr.getJSONObject(i)
            Rules.ShopEntry(o.optString("id"), o.optString("number"),
                o.optString("name"), o.optLong("date"), o.optInt("count", 1),
                o.optBoolean("done"))
        }
    } catch (e: Exception) { emptyList() }
    fun setShopQueue(c: Context, q: List<Rules.ShopEntry>) {
        val arr = org.json.JSONArray()
        q.forEach { e -> arr.put(org.json.JSONObject()
            .put("id", e.id).put("number", e.number).put("name", e.name)
            .put("date", e.date).put("count", e.count).put("done", e.done)) }
        get(c).edit().putString("shopQueue", arr.toString()).apply()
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
