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
        // v1.5.0 contact photos: thumbnail only, hard caps so the
        // encrypted channel/relay never carries a photo album —
        // max 40 photos, max 24 KB each (base64). Initials otherwise.
        var photos = 0
        try {
            val cur = c.contentResolver.query(ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                arrayOf(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                    ContactsContract.CommonDataKinds.Phone.NUMBER,
                    ContactsContract.CommonDataKinds.Phone.PHOTO_THUMBNAIL_URI),
                null, null, ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME + " ASC")
            cur?.use { while (it.moveToNext() && out.length() < 2000) {
                val o = JSONObject().put("name", it.getString(0) ?: "")
                    .put("number", it.getString(1) ?: "")
                val photoUri = it.getString(2)
                if (!photoUri.isNullOrBlank() && photos < 40) {
                    try {
                        c.contentResolver.openInputStream(Uri.parse(photoUri))?.use { ins ->
                            val bytes = ins.readBytes()
                            if (bytes.isNotEmpty() && bytes.size <= 24 * 1024) {
                                o.put("photo", android.util.Base64.encodeToString(
                                    bytes, android.util.Base64.NO_WRAP))
                                photos++
                            }
                        }
                    } catch (e: Exception) { }
                }
                out.put(o)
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
                val body = it.getString(1) ?: ""
                out.put(JSONObject().put("address", addr).put("body", body)
                    .put("date", it.getLong(2)).put("kind", it.getInt(3)).put("threadHead", first)
                    // v1.5.0 spam folder tag (keyword filter from smart rules)
                    .put("spam", Rules.spamMatch(body,
                        Prefs.ruleList(c, "spamKeywords")) != null))
            } }
        } catch (e: Exception) { }
        return out
    }
    /**
     * v1.5.0 MMS fetch (best effort). Android delivers the MMS WAP-push
     * only to the default SMS app, which the gateway is not — so we
     * poll the MMS content provider instead (READ_SMS). If the
     * provider exposes the message we return subject/text and a small
     * image part; if Samsung/carrier keeps it hidden, the caller
     * falls back to notify-only with the reason in diagnostics.
     * Returns newest MMS with _id > afterId, or null.
     */
    fun maxMmsId(c: Context): Long = try {
        c.contentResolver.query(Uri.parse("content://mms"),
            arrayOf("_id"), null, null, "_id DESC")?.use {
            if (it.moveToFirst()) it.getLong(0) else 0L } ?: 0L
    } catch (e: Exception) { 0L }
    fun newestMms(c: Context, afterId: Long): JSONObject? {
        try {
            val cur = c.contentResolver.query(Uri.parse("content://mms"),
                arrayOf("_id", "date", "sub"), "_id > ?",
                arrayOf(afterId.toString()), "_id ASC") ?: return null
            cur.use {
                if (!it.moveToFirst()) return null
                val id = it.getLong(0)
                val date = it.getLong(1) * 1000L
                val subject = it.getString(2) ?: ""
                var address = ""
                try {
                    c.contentResolver.query(Uri.parse("content://mms/$id/addr"),
                        arrayOf("address", "type"), null, null, null)?.use { a ->
                        while (a.moveToNext()) {
                            // type 137 = From
                            if (a.getInt(1) == 137) address = a.getString(0) ?: ""
                        }
                    }
                } catch (e: Exception) { }
                var text = ""
                var imageB64 = ""
                try {
                    c.contentResolver.query(Uri.parse("content://mms/part"),
                        arrayOf("_id", "ct", "text"), "mid = ?",
                        arrayOf(id.toString()), null)?.use { part ->
                        while (part.moveToNext()) {
                            val partId = part.getLong(0)
                            val ct = part.getString(1) ?: ""
                            if (ct == "text/plain") {
                                text = part.getString(2) ?: text
                                if (text.isBlank()) {
                                    try {
                                        c.contentResolver.openInputStream(
                                            Uri.parse("content://mms/part/$partId"))
                                            ?.use { ins -> text = String(ins.readBytes()) }
                                    } catch (e: Exception) { }
                                }
                            } else if (ct.startsWith("image/") && imageB64.isEmpty()) {
                                try {
                                    c.contentResolver.openInputStream(
                                        Uri.parse("content://mms/part/$partId"))
                                        ?.use { ins ->
                                            val bytes = ins.readBytes()
                                            if (bytes.isNotEmpty() && bytes.size <= 300 * 1024)
                                                imageB64 = android.util.Base64.encodeToString(
                                                    bytes, android.util.Base64.NO_WRAP)
                                        }
                                } catch (e: Exception) { }
                            }
                        }
                    }
                } catch (e: Exception) { }
                return JSONObject().put("mmsId", id).put("address", address)
                    .put("subject", subject).put("body", text).put("date", date)
                    .put("image", imageB64)
                    .put("name", contactName(c, address))
            }
        } catch (e: Exception) { return null }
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
