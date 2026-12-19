package com.simrelay.gateway
import android.content.Context
import android.net.Uri
import android.provider.CallLog
import android.provider.ContactsContract
import android.provider.Telephony
import org.json.JSONArray
import org.json.JSONObject

object DataProviders {
    fun contacts(c: Context): JSONArray {
        val out = JSONArray()
        try {
            val cur = c.contentResolver.query(ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                arrayOf(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME, ContactsContract.CommonDataKinds.Phone.NUMBER),
                null, null, ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME + " ASC")
            cur?.use { while (it.moveToNext() && out.length() < 2000) {
                out.put(JSONObject().put("name", it.getString(0) ?: "").put("number", it.getString(1) ?: ""))
            } }
        } catch (e: Exception) { }
        return out
    }
    fun callLog(c: Context): JSONArray {
        val out = JSONArray()
        try {
            val cur = c.contentResolver.query(CallLog.Calls.CONTENT_URI,
                arrayOf(CallLog.Calls.NUMBER, CallLog.Calls.CACHED_NAME, CallLog.Calls.TYPE, CallLog.Calls.DATE, CallLog.Calls.DURATION),
                null, null, CallLog.Calls.DATE + " DESC")
            cur?.use { while (it.moveToNext() && out.length() < 200) {
                out.put(JSONObject().put("number", it.getString(0) ?: "").put("name", it.getString(1) ?: "")
                    .put("kind", it.getInt(2)).put("date", it.getLong(3)).put("duration", it.getLong(4)))
            } }
        } catch (e: Exception) { }
        return out
    }
    fun smsThreads(c: Context): JSONArray {
        val out = JSONArray(); val seen = HashSet<String>()
        try {
            val cur = c.contentResolver.query(Telephony.Sms.CONTENT_URI,
                arrayOf(Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE),
                null, null, Telephony.Sms.DATE + " DESC")
            cur?.use { while (it.moveToNext() && out.length() < 300) {
                val addr = it.getString(0) ?: continue
                val first = seen.add(addr)
                out.put(JSONObject().put("address", addr).put("body", it.getString(1) ?: "")
                    .put("date", it.getLong(2)).put("kind", it.getInt(3)).put("threadHead", first))
            } }
        } catch (e: Exception) { }
        return out
    }
    fun contactName(c: Context, number: String): String {
        if (number.isBlank()) return ""
        return try {
            val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number))
            c.contentResolver.query(uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) ?: "" else "" } ?: ""
        } catch (e: Exception) { "" }
    }
}
