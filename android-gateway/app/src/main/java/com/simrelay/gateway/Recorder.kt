package com.simrelay.gateway
import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ArrayBlockingQueue
import kotlin.concurrent.thread

/**
 * v1.5.0 gateway-side call recording (toggle, default OFF).
 * Mixes the captured downlink frames with the iPhone uplink frames
 * into one 16 kHz mono WAV on the S8. The file never leaves the
 * gateway by itself: list/share happens on the S8 screen.
 *
 * Honest limit: if Android/Samsung feeds silence on the capture
 * source (VOICE_CALL blocked), the far side of the recording is
 * silent — same limit as live call audio. The gateway diagnostics
 * log names the capture source so a silent recording is explainable.
 */
class CallRecorder(private val ctx: Context, private val diag: (String) -> Unit) {
    @Volatile var recording = false; private set
    @Volatile var currentFile: File? = null; private set
    private val downQ = ArrayBlockingQueue<ByteArray>(64)
    private val upQ = ArrayBlockingQueue<ByteArray>(64)
    @Volatile private var generation = 0

    fun dir(): File = File(ctx.getExternalFilesDir(null), "recordings").apply { mkdirs() }

    fun start(number: String) {
        if (recording) return
        try {
            val safe = number.filter { it.isDigit() || it == '+' }.ifBlank { "unknown" }
            val ts = java.text.SimpleDateFormat("yyyyMMdd-HHmmss", java.util.Locale.US)
                .format(java.util.Date())
            val file = File(dir(), "call-$ts-$safe.wav")
            currentFile = file
            recording = true
            downQ.clear(); upQ.clear()
            val gen = ++generation
            thread(isDaemon = true) { writeLoop(file, gen) }
            diag("Call recording STARTED -> ${file.name} (toggle on; consent note shown in both apps)")
        } catch (e: Exception) {
            recording = false
            diag("Call recording start failed (call unaffected): ${e.message}")
        }
    }

    fun onDownlink(frame: ByteArray) { if (recording && !downQ.offer(frame.copyOf())) { downQ.poll(); downQ.offer(frame.copyOf()) } }
    fun onUplink(frame: ByteArray) { if (recording && !upQ.offer(frame.copyOf())) { upQ.poll(); upQ.offer(frame.copyOf()) } }

    /** Stop and finalise the WAV header. Returns the file, or null. */
    fun stop(): File? {
        if (!recording) return null
        recording = false
        generation++
        val f = currentFile
        // Give the writer a moment to flush queued frames + header.
        Thread.sleep(250)
        if (f != null && f.exists()) {
            diag("Call recording saved: ${f.name} (${f.length()} bytes) — share it from the gateway screen")
            prune()
            return f
        }
        return null
    }

    private fun writeLoop(file: File, gen: Int) {
        var raf: RandomAccessFile? = null
        var dataBytes = 0L
        try {
            raf = RandomAccessFile(file, "rw")
            raf.write(Rules.wavHeader(0)) // placeholder, patched at end
            while (gen == generation) {
                val down = downQ.poll(100, java.util.concurrent.TimeUnit.MILLISECONDS)
                val up = upQ.poll()
                if (down == null && up == null) {
                    if (!recording) break
                    continue
                }
                val mixed = Rules.mixPcm(down ?: ByteArray(640), up ?: ByteArray(640))
                raf.write(mixed); dataBytes += mixed.size
            }
            // Drain whatever is left so the tail of the call is kept.
            while (true) {
                val down = downQ.poll(); val up = upQ.poll()
                if (down == null && up == null) break
                val mixed = Rules.mixPcm(down ?: ByteArray(640), up ?: ByteArray(640))
                raf.write(mixed); dataBytes += mixed.size
            }
            raf.seek(0); raf.write(Rules.wavHeader(dataBytes))
        } catch (e: Exception) {
            diag("Call recording write error (call unaffected): ${e.message}")
        } finally {
            try { raf?.close() } catch (e: Exception) { }
        }
    }

    /** Keep the newest 50 recordings; older ones are deleted. */
    private fun prune() {
        try {
            val files = dir().listFiles()?.sortedByDescending { it.lastModified() } ?: return
            files.drop(50).forEach { it.delete() }
        } catch (e: Exception) { }
    }

    fun list(): List<File> = try {
        dir().listFiles()?.filter { it.name.endsWith(".wav") }
            ?.sortedByDescending { it.lastModified() } ?: emptyList()
    } catch (e: Exception) { emptyList() }
}
