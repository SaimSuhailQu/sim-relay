package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.media.*
import java.nio.ByteBuffer
import kotlin.concurrent.thread

/** Streams call audio as 16 kHz mono PCM16, 20 ms frames (640 bytes).
 *  Capture tries VOICE_CALL then VOICE_DOWNLINK then MIC (acoustic fallback).
 *  Playback uses STREAM_VOICE_CALL; whether the far end hears it depends on
 *  the device audio HAL — acoustic mode (speaker+mic) is the fallback. */
class AudioBridge(private val ctx: Context, private val send: (ByteArray) -> Unit) {
    @Volatile var running = false; private set
    var captureSourceUsed = "none"; private set
    private var record: AudioRecord? = null
    private var track: AudioTrack? = null
    private val rate = 16000

    @SuppressLint("MissingPermission")
    fun start(mode: String) {
        if (running) return; running = true
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        if (mode == "acoustic") { am.mode = AudioManager.MODE_IN_CALL; am.isSpeakerphoneOn = true }
        val sources = if (mode == "acoustic") listOf(MediaRecorder.AudioSource.MIC)
            else listOf(MediaRecorder.AudioSource.VOICE_CALL, MediaRecorder.AudioSource.VOICE_DOWNLINK, MediaRecorder.AudioSource.MIC)
        val names = mapOf(MediaRecorder.AudioSource.VOICE_CALL to "VOICE_CALL",
            MediaRecorder.AudioSource.VOICE_DOWNLINK to "VOICE_DOWNLINK", MediaRecorder.AudioSource.MIC to "MIC")
        val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        for (src in sources) {
            try {
                val r = AudioRecord(src, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, 1280))
                if (r.state == AudioRecord.STATE_INITIALIZED) { record = r; captureSourceUsed = names[src] ?: "$src"; break }
                r.release()
            } catch (e: Exception) { }
        }
        track = AudioTrack(AudioManager.STREAM_VOICE_CALL, rate, AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT), 1280),
            AudioTrack.MODE_STREAM)
        track?.play()
        record?.startRecording()
        thread(isDaemon = true) {
            val buf = ByteArray(640)
            while (running) {
                val n = record?.read(buf, 0, buf.size) ?: -1
                if (n > 0) send(buf.copyOf(n)) else Thread.sleep(5)
            }
        }
    }
    fun play(frame: ByteArray) { try { track?.write(frame, 0, frame.size) } catch (e: Exception) { } }
    fun stop() {
        running = false
        try { record?.stop(); record?.release() } catch (e: Exception) { }
        try { track?.stop(); track?.release() } catch (e: Exception) { }
        record = null; track = null; captureSourceUsed = "none"
    }
}
