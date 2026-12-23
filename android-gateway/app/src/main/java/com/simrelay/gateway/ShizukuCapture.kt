package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.ComponentName
import android.content.ServiceConnection
import android.media.*
import android.os.Build
import android.os.IBinder
import android.os.Process
import rikka.shizuku.Shizuku
import kotlin.concurrent.thread

/** Shizuku (Android 11+) call capture, separate from the S8 path.
 *
 *  Why: a normal app cannot open VOICE_CALL/VOICE_DOWNLINK on locked
 *  phones (S8 proof: "Cannot create AudioRecord", captured=0). On
 *  Android 11+ the shell identity (uid 2000) holds the capture
 *  privilege, and Shizuku runs our UserService as shell — so the
 *  AudioRecord is created in THAT process, not the app process.
 *  Frames (16 kHz mono PCM16, 640 B / 20 ms) stream back over AIDL
 *  into the existing AudioBridge send path. Uplink playback stays in
 *  the app process (it already worked: played=601 on the S8).
 *
 *  Limits, plainly: Android 11+ only (shell capture arrived in 11;
 *  the Android 9 S8 gains nothing), Shizuku must be installed and
 *  started (wireless debugging, restart after every reboot), and the
 *  user must grant this app Shizuku permission. Any leg missing ->
 *  status() says which, and AudioBridge falls back to Normal sources
 *  instead of going silent. Capture runs only during a relay call
 *  (AudioBridge start/stop), never for ordinary gateway calls. */
object ShizukuCapture {
    fun status(): String {
        if (Build.VERSION.SDK_INT < 30)
            return "needs Android 11+ (this phone is Android ${Build.VERSION.RELEASE}) — use Normal pickup"
        return try {
            if (!Shizuku.pingBinder()) "Shizuku not running — install Shizuku, start it via wireless debugging, then grant permission"
            else if (Shizuku.checkSelfPermission() != android.content.pm.PackageManager.PERMISSION_GRANTED)
                "Shizuku running (uid=${Shizuku.getUid()}) but permission not granted — tap Gateway pickup until Shizuku and allow"
            else "ready (uid=${Shizuku.getUid()}, Android ${Build.VERSION.RELEASE})"
        } catch (e: Exception) { "unavailable: ${e.javaClass.simpleName} ${e.message}" }
    }
    fun ready(): Boolean = status().startsWith("ready")
    fun requestPermission(code: Int) {
        try { if (Shizuku.pingBinder()) Shizuku.requestPermission(code) } catch (e: Exception) { }
    }
}

/** Runs in the Shizuku UserService process as shell (uid 2000) or
 *  root (uid 0). No Context APIs here — AudioRecord only. */
class ShizukuCaptureService : IShizukuCapture.Stub() {
    @Volatile private var running = false
    @Volatile private var callActive = false
    @Volatile private var callback: IShizukuCaptureCallback? = null
    private var worker: Thread? = null

    private fun diag(s: String) { try { callback?.onDiag(s) } catch (e: Exception) { } }

    override fun startCapture(cb: IShizukuCaptureCallback?) {
        callback = cb
        if (running) { diag("Shizuku capture already running (uid=${Process.myUid()})"); return }
        running = true
        diag("Shizuku capture starting as uid=${Process.myUid()} (2000=shell, 0=root) Android ${Build.VERSION.RELEASE}")
        worker = thread(isDaemon = true, name = "simrelay-shizuku-capture") { captureLoop() }
    }
    override fun setCallActive(active: Boolean) { callActive = active }
    override fun stopCapture() {
        running = false
        worker?.interrupt(); worker = null
        diag("Shizuku capture stopped")
    }
    override fun destroy() { stopCapture(); System.exit(0) }

    @SuppressLint("MissingPermission")
    private fun captureLoop() {
        // Far side first (private, no local voice echo), then the mix.
        val sources = listOf(
            MediaRecorder.AudioSource.VOICE_DOWNLINK to "VOICE_DOWNLINK",
            MediaRecorder.AudioSource.VOICE_CALL to "VOICE_CALL")
        var index = 0
        while (running) {
            val (src, name) = sources[index % sources.size]; index++
            var record: AudioRecord? = null
            try {
                val minBuf = AudioRecord.getMinBufferSize(16000,
                    AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                if (minBuf <= 0) { diag("Shizuku $name getMinBufferSize=$minBuf — next source"); Thread.sleep(200); continue }
                record = AudioRecord.Builder().setAudioSource(src)
                    .setAudioFormat(AudioFormat.Builder().setSampleRate(16000)
                        .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setBufferSizeInBytes(maxOf(minBuf * 2, 6400)).build()
                if (record.state != AudioRecord.STATE_INITIALIZED) {
                    diag("Shizuku $name not initialised (state=${record.state} uid=${Process.myUid()}) — next source")
                    record.release(); Thread.sleep(200); continue
                }
                record.startRecording()
                if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                    diag("Shizuku $name recordingState=${record.recordingState} after start — next source")
                    record.release(); Thread.sleep(200); continue
                }
                diag("Shizuku capture started: $name 16000Hz uid=${Process.myUid()} callActive=$callActive")
                val buf = ByteArray(640)
                val pending = java.io.ByteArrayOutputStream()
                var lastFrameAt = System.currentTimeMillis()
                var frames = 0L; var heard = false; var activeSilent = 0L
                var rotate: String? = null
                while (running) {
                    val n = try { record.read(buf, 0, buf.size, AudioRecord.READ_NON_BLOCKING) }
                            catch (e: Exception) { -99 }
                    val now = System.currentTimeMillis()
                    if (n > 0) {
                        lastFrameAt = now
                        pending.write(buf, 0, n)
                        while (pending.size() >= 640) {
                            val all = pending.toByteArray()
                            val frame = all.copyOfRange(0, 640)
                            pending.reset()
                            if (all.size > 640) pending.write(all, 640, all.size - 640)
                            var peak = 0; var i = 0
                            while (i + 1 < frame.size) {
                                val v = (frame[i].toInt() and 0xFF) or (frame[i + 1].toInt() shl 8)
                                val a = if (v > 32767) 65536 - v else v
                                if (a > peak) peak = a
                                i += 2
                            }
                            frames++
                            if (peak > 64 && callActive) {
                                if (!heard) diag("Shizuku $name HEARD SOUND (peak $peak) — locked for this call")
                                heard = true; activeSilent = 0
                            } else if (callActive && !heard) activeSilent++
                            try { callback?.onFrame(frame) } catch (e: Exception) {
                                rotate = "callback dead: ${e.message}"; break
                            }
                        }
                        if (rotate != null) break
                        if (!heard && activeSilent >= 200) { rotate = "silent 4s while ACTIVE"; break }
                    } else {
                        val timeout = if (callActive) 900L else 2500L
                        if (now - lastFrameAt >= timeout) { rotate = "no frames ${now - lastFrameAt}ms"; break }
                        Thread.sleep(5)
                    }
                }
                diag("Shizuku capture attempt end: $name frames=$frames heard=$heard reason=${rotate ?: "stopped"}")
            } catch (e: InterruptedException) { break }
              catch (e: Exception) { diag("Shizuku $name failed: ${e.javaClass.simpleName} ${e.message} — next source") }
              finally {
                try { record?.stop() } catch (e: Exception) { }
                try { record?.release() } catch (e: Exception) { }
            }
            if (running) Thread.sleep(150)
        }
    }
}

/** App-process client: binds the UserService, forwards frames. */
class ShizukuCaptureClient(
    private val onFrame: (ByteArray) -> Unit,
    private val diag: (String) -> Unit) {
    @Volatile private var service: IShizukuCapture? = null
    @Volatile var bound = false; private set
    private val args = Shizuku.UserServiceArgs(
        ComponentName("com.simrelay.gateway", ShizukuCaptureService::class.java.name))
        .daemon(false).processNameSuffix("shizuku_capture").debuggable(false).version(1)
    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = IShizukuCapture.Stub.asInterface(binder)
            bound = true
            diag("Shizuku UserService connected — starting capture")
            try { service?.startCapture(callback) }
            catch (e: Exception) { diag("Shizuku startCapture failed: ${e.message}") }
        }
        override fun onServiceDisconnected(name: ComponentName?) {
            bound = false; service = null
            diag("Shizuku UserService disconnected (Shizuku stopped? restart it after reboot)")
        }
    }
    private val callback = object : IShizukuCaptureCallback.Stub() {
        override fun onFrame(frame: ByteArray?) { if (frame != null) onFrame(frame) }
        override fun onDiag(line: String?) { if (line != null) diag(line) }
    }
    fun start(): Boolean {
        if (!ShizukuCapture.ready()) { diag("Shizuku capture not ready: ${ShizukuCapture.status()}"); return false }
        return try { Shizuku.bindUserService(args, conn); true }
        catch (e: Exception) { diag("Shizuku bindUserService failed: ${e.javaClass.simpleName} ${e.message}"); false }
    }
    fun setCallActive(active: Boolean) { try { service?.setCallActive(active) } catch (e: Exception) { } }
    fun stop() {
        try { service?.stopCapture() } catch (e: Exception) { }
        try { Shizuku.unbindUserService(args, conn, true) } catch (e: Exception) { }
        bound = false; service = null
    }
}
