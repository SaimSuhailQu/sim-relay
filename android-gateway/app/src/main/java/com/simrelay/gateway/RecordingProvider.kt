package com.simrelay.gateway
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import java.io.File

/**
 * Read-only provider so the gateway screen can share a call recording
 * WAV with other apps (WhatsApp/Files) without androidx FileProvider.
 * Only files inside the recordings dir are served; URI permission is
 * granted per-share by the intent flag.
 */
class RecordingProvider : ContentProvider() {
    override fun onCreate() = true
    override fun getType(uri: Uri) = "audio/wav"
    override fun query(uri: Uri, p: Array<out String>?, s: String?,
                       a: Array<out String>?, o: String?): Cursor? = null
    override fun insert(uri: Uri, v: ContentValues?): Uri? = null
    override fun delete(uri: Uri, s: String?, a: Array<out String>?) = 0
    override fun update(uri: Uri, v: ContentValues?, s: String?,
                        a: Array<out String>?) = 0
    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? {
        val ctx = context ?: return null
        val name = uri.lastPathSegment ?: return null
        if (name.contains("/") || name.contains("..")) return null
        val dir = File(ctx.getExternalFilesDir(null), "recordings")
        val file = File(dir, name)
        if (!file.exists()) return null
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }
    companion object {
        fun uriFor(file: File): Uri =
            Uri.parse("content://${BuildConfig.APPLICATION_ID}.recordings/${file.name}")
    }
}
