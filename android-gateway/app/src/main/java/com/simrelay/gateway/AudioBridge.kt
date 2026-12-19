package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.media.*
import kotlin.concurrent.thread

/** Streams call audio as 16 kHz mono PCM16, 20 ms frames (640 bytes).
 *  Capture tries VOICE_CALL then VOICE_DOWNLINK then MIC (acoustic fallback).
 *  A source that initialises but returns pure silence (Samsung HAL does
 *  this for VOICE_CALL in some states) is detected within ~2s and the
 *  next source is tried automatically — that was a silent-call cause.
 *  Playback uses STREAM_VOICE_CALL; whether the far end hears it depends on
 *  the device audio HAL — acoustic mode (speaker+mic) is the fallback. */
class AudioBridge(private val ctx: Context,
                  private val send: (ByteArray) -> Unit,
                  private val diag: (String) -> Unit = {}) {
    @Volatile var running = false; private set
    var captureSourceUsed = "none"; private set
    @Volatile var framesCaptured = 0L; private set
    @Volatile var framesPlayed = 0L; private set
    @Volatile var silentFrames = 0L; private set
    private var record: AudioRecord? = null
    private var track: AudioTrack? = null
    private val rate = 16000
    @Volatile private var generation = 0

    private fun sourcesFor(mode: String): List<Int> =
        if (mode == "acoustic") listOf(MediaRecorder.AudioSource.MIC)
        else listOf(MediaRecorder.AudioSource.VOICE_CALL,
                    MediaRecorder.AudioSource.VOICE_DOWNLINK,
                    MediaRecorder.AudioSource.MIC)
    private fun nameOf(src: Int) = when (src) {
        MediaRecorder.AudioSource.VOICE_CALL -> "VOICE_CALL"
        MediaRecorder.AudioSource.VOICE_DOWNLINK -> "VOICE_DOWNLINK"
        MediaRecorder.AudioSource.MIC -> "MIC"
        else -> "$src"
    }

    @SuppressLint("MissingPermission")
    fun start(mode: String) {
        if (running) return
        try { startInner(mode) } catch (e: Exception) {
            running = false
            diag("Audio start exception (call unaffected): ${e.javaClass.simpleName} ${e.message}")
        }
    }
    private fun startInner(mode: String) {
        running = true
        framesCaptured = 0; framesPlayed = 0; silentFrames = 0
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (mode == "acoustic") { am.mode = AudioManager.MODE_IN_CALL; am.isSpeakerphoneOn = true }
        track = AudioTrack(AudioManager.STREAM_VOICE_CALL, rate, AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT), 1280),
            AudioTrack.MODE_STREAM)
        track?.play()
        startCapture(mode, 0)
    }

    @SuppressLint("MissingPermission")
    private fun startCapture(mode: String, index: Int) {
        val sources = sourcesFor(mode)
        if (index >= sources.size) {
            diag("Audio capture: ALL sources silent/failed — switch to Acoustic in iPhone Settings")
            captureSourceUsed = "none"; return
        }
        val src = sources[index]
        val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val r = try {
            AudioRecord(src, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, 1280))
        } catch (e: Exception) { null }
        if (r == null || r.state != AudioRecord.STATE_INITIALIZED) {
            diag("Audio capture ${nameOf(src)} failed to initialise, trying next")
            try { r?.release() } catch (e: Exception) {}
            startCapture(mode, index + 1); return
        }
        record = r; captureSourceUsed = nameOf(src)
        val gen = ++generation
        diag("Audio capture started: ${nameOf(src)}")
        try { r.startRecording() } catch (e: Exception) {
            diag("Audio capture ${nameOf(src)} start failed: ${e.message}, trying next")
            startCapture(mode, index + 1); return
        }
        thread(isDaemon = true) {
            val buf = ByteArray(640)
            var framesThisSource = 0L
            var heardSound = false
            while (running && gen == generation) {
                val n = try { record?.read(buf, 0, buf.size) ?: -1 } catch (e: Exception) { -1 }
                if (n > 0) {
                    framesCaptured++; framesThisSource++
                    // Peak amplitude of this frame (PCM16 LE).
                    var peak = 0
                    var i = 0
                    while (i + 1 < n) {
                        val v = (buf[i].toInt() and 0xFF) or (buf[i + 1].toInt() shl 8)
                        val a = if (v > 32767) 65536 - v else v
                        if (a > peak) peak = a
                        i += 2
                    }
                    if (peak > 64) heardSound = true else silentFrames++
                    send(buf.copyOf(n))
                    // ~2.5s of exact silence from a call source = HAL is
                    // feeding zeros; fall through to the next source.
                    if (!heardSound && framesThisSource >= 125 && index + 1 < sources.size) {
                        diag("Audio capture ${nameOf(src)} silent for 2.5s — falling back to ${nameOf(sources[index + 1])}")
                        try { r.stop(); r.release() } catch (e: Exception) {}
                        if (running && gen == generation) startCapture(mode, index + 1)
                        break
                    }
                } else Thread.sleep(5)
            }
        }
    }

    fun play(frame: ByteArray) {
        try {
            val written = track?.write(frame, 0, frame.size) ?: -1
            if (written > 0) framesPlayed++
        } catch (e: Exception) { }
    }
    fun stop() {
        if (running) diag("Audio stopped: captured=$framesCaptured played=$framesPlayed silent=$silentFrames source=$captureSourceUsed")
        running = false; generation++
        try { record?.stop(); record?.release() } catch (e: Exception) { }
        try { track?.stop(); track?.release() } catch (e: Exception) { }
        record = null; track = null; captureSourceUsed = "none"
    }
}
