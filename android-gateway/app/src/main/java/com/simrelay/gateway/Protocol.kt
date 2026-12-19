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
    fun relayUrl(c: Context) = get(c).getString("relayUrl", "") ?: ""
    fun setRelayUrl(c: Context, u: String) = get(c).edit().putString("relayUrl", u).apply()
    fun audioMode(c: Context) = get(c).getString("audioMode", "voicecall") ?: "voicecall"
    fun setAudioMode(c: Context, m: String) = get(c).edit().putString("audioMode", m).apply()
}
fun sha256(s: String): String =
    MessageDigest.getInstance("SHA-256").digest(s.toByteArray()).joinToString("") { "%02x".format(it) }
fun msg(type: String, vararg kv: Pair<String, Any?>): String {
    val o = JSONObject(); o.put("type", type); kv.forEach { o.put(it.first, it.second) }; return o.toString()
}
