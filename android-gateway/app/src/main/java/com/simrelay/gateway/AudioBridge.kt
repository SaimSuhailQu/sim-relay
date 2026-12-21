package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.media.*
import java.util.concurrent.ArrayBlockingQueue
import kotlin.concurrent.thread

/** Streams call audio as 16 kHz mono PCM16, 20 ms frames (640 bytes).
 *
 *  v1.3.9 capture supervisor. The v1.3.6 silence fallback burned through
 *  VOICE_CALL -> VOICE_DOWNLINK -> MIC during ringing/dialing silence
 *  (capture started ~600 ms after dial/answer, far end not talking yet),
 *  landing on MIC — which Samsung mutes/errors during a telecom call —
 *  and then never recovered: read() errors looped forever, zero frames
 *  sent, iPhone "waiting for audio" (screenshot 2026-12-19 23:12,
 *  gateway sent 0, source MIC). v1.2.0 worked because it stayed on the
 *  first initialised source (VOICE_CALL).
 *
 *  Rules now:
 *  - Silence only counts toward fallback while the call is ACTIVE.
 *  - Read errors (n <= 0) are logged and count toward switching source;
 *    a dead source can never loop forever sending nothing.
 *  - Sources CYCLE (VOICE_CALL -> DOWNLINK -> MIC -> VOICE_CALL ...)
 *    until one actually hears sound, then it locks for the call.
 *  - Every frame read is sent, silent or not, so counters always climb
 *    while capture is alive.
 *  - MIC source = acoustic ONLY in explicit Speaker pickup mode:
 *    speakerphone on so the mic can hear (NOT private). In Normal
 *    (voicecall/private) mode speakerphone is forced OFF and MIC
 *    fallback never turns it on — a handset-owned call must not be
 *    audible on the S8 speaker (v1.6.3 privacy).
 *  - Playback is a bounded queue + writer thread: AudioTrack.write()
 *    blocking used to stall the WebSocket reader thread (748 ms ping). */
class AudioBridge(private val ctx: Context,
                  private val send: (ByteArray) -> Unit,
                  private val diag: (String) -> Unit = {}) {
    @Volatile var running = false; private set
    @Volatile var captureSourceUsed = "none"; private set
    @Volatile var framesCaptured = 0L; private set
    @Volatile var framesPlayed = 0L; private set
    @Volatile var silentFrames = 0L; private set
    @Volatile var lastPeak = 0; private set // max sample in latest frame: 0 = source feeding zeros
    @Volatile var heardSoundEver = false; private set
    @Volatile var callActive = false
    // v1.5.0 recording taps (null unless recording toggle is on).
    @Volatile var recordDown: ((ByteArray) -> Unit)? = null
    @Volatile var recordUp: ((ByteArray) -> Unit)? = null
    @Volatile var uplinkMuted = false // gateway mute: drop iPhone voice
    private var record: AudioRecord? = null
    private var track: AudioTrack? = null
    private val rate = 16000
    @Volatile private var generation = 0
    @Volatile private var playGeneration = 0
    @Volatile private var mode = "voicecall"
    @Volatile private var firstFrameLogged = false
    @Volatile private var firstSoundLogged = false
    private val playQueue = ArrayBlockingQueue<ByteArray>(8) // ~160 ms max: lower latency, drop-oldest bounds jitter

    private fun sourcesFor(mode: String): List<Int> =
        if (mode == "acoustic") listOf(MediaRecorder.AudioSource.MIC,
                    MediaRecorder.AudioSource.VOICE_CALL,
                    MediaRecorder.AudioSource.VOICE_DOWNLINK)
        else listOf(MediaRecorder.AudioSource.VOICE_CALL,
                    MediaRecorder.AudioSource.VOICE_DOWNLINK,
                    MediaRecorder.AudioSource.MIC)
    private fun nameOf(src: Int) = when (src) {
        MediaRecorder.AudioSource.VOICE_CALL -> "VOICE_CALL"
        MediaRecorder.AudioSource.VOICE_DOWNLINK -> "VOICE_DOWNLINK"
        MediaRecorder.AudioSource.MIC -> "MIC"
        else -> "$src"
    }

    /** v1.6.3 call privacy: Normal mode = S8 speaker OFF, always.
     *  Only explicit Speaker pickup (acoustic) may use the speaker.
     *  Telecom earpiece routing is applied by CallService; this is
     *  the AudioManager half + diagnostics naming the state. */
    fun enforcePrivacy(reason: String) {
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (mode == "acoustic") {
                am.mode = AudioManager.MODE_IN_CALL; am.isSpeakerphoneOn = true
                diag("Privacy route ($reason): Speaker pickup — NOT private, people near S8 can hear (speakerphone=${am.isSpeakerphoneOn})")
            } else {
                if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
                diag("Privacy route ($reason): Normal/private, S8 speakerphone=${am.isSpeakerphoneOn} mode=${am.mode} voiceVol=${am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)}/${am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)} micMute=${am.isMicrophoneMute}")
            }
        } catch (e: Exception) { diag("Privacy route ($reason) failed: ${e.message}") }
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
        this.mode = mode; firstFrameLogged = false; firstSoundLogged = false
        running = true
        framesCaptured = 0; framesPlayed = 0; silentFrames = 0; lastPeak = 0; heardSoundEver = false
        playQueue.clear()
        enforcePrivacy("audio start")
        startTrack()
        startCapture(mode, 0, cycle = 0)
    }

    @Volatile var playWriteErrors = 0L; private set
    /** (Re)create uplink AudioTrack + writer. Called at start and at
     *  telecom ACTIVE (v1.6.3): a track created pre-ACTIVE on a ringing
     *  route could stay dead all call, writes silently discarded. */
    private fun startTrack() {
        playQueue.clear()
        try { track?.stop(); track?.release() } catch (e: Exception) { }
        track = AudioTrack(AudioManager.STREAM_VOICE_CALL, rate, AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT), 1280),
            AudioTrack.MODE_STREAM)
        track?.play()
        val gen = ++playGeneration
        thread(isDaemon = true) { // playback writer, never blocks WS thread
            while (running && gen == playGeneration) {
                val frame = try { playQueue.poll(200, java.util.concurrent.TimeUnit.MILLISECONDS) }
                    catch (e: Exception) { null } ?: continue
                try {
                    val written = track?.write(frame, 0, frame.size) ?: -1
                    if (written > 0) framesPlayed++
                    else {
                        playWriteErrors++
                        if (playWriteErrors == 1L || playWriteErrors % 100 == 0L)
                            diag("AudioTrack write=$written state=${track?.state} playState=${track?.playState} errors=$playWriteErrors")
                    }
                } catch (e: Exception) { }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun startCapture(mode: String, index: Int, cycle: Int) {
        if (!running) return
        val sources = sourcesFor(mode)
        val src = sources[index % sources.size]
        val minBuf = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val r = try {
            AudioRecord(src, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, 1280))
        } catch (e: Exception) { null }
        if (r == null || r.state != AudioRecord.STATE_INITIALIZED) {
            diag("Audio capture ${nameOf(src)} failed to initialise, trying next")
            try { r?.release() } catch (e: Exception) {}
            rotate(mode, index, cycle, delayMs = 300); return
        }
        record = r; captureSourceUsed = nameOf(src)
        val gen = ++generation
        if (src == MediaRecorder.AudioSource.MIC) {
            // Speaker pickup only: far-end voice out of the S8 speaker
            // so the mic can hear it. Normal/private mode must NEVER
            // turn the speaker on for a MIC fallback (privacy leak);
            // MIC may then hear little — that is the honest tradeoff,
            // Speaker pickup is the explicit opt-in.
            if (mode == "acoustic") enforcePrivacy("MIC capture")
            else diag("Privacy: MIC fallback in Normal mode — S8 speaker stays OFF (select Speaker pickup explicitly if audio is silent; NOT private)")
        }
        diag("Audio capture started: ${nameOf(src)} (cycle $cycle, callActive=$callActive)")
        try { r.startRecording() } catch (e: Exception) {
            diag("Audio capture ${nameOf(src)} start failed: ${e.message}, trying next")
            try { r.release() } catch (e2: Exception) {}
            rotate(mode, index, cycle, delayMs = 300); return
        }
        thread(isDaemon = true) {
            val buf = ByteArray(640)
            var activeSilentFrames = 0L
            var errorStreak = 0
            var heardSound = false
            while (running && gen == generation) {
                val n = try { r.read(buf, 0, buf.size) } catch (e: Exception) { -99 }
                if (n > 0) {
                    errorStreak = 0
                    framesCaptured++
                    var peak = 0
                    var i = 0
                    while (i + 1 < n) {
                        val v = (buf[i].toInt() and 0xFF) or (buf[i + 1].toInt() shl 8)
                        val a = if (v > 32767) 65536 - v else v
                        if (a > peak) peak = a
                        i += 2
                    }
                    lastPeak = peak
                    if (!firstFrameLogged) { firstFrameLogged = true; diag("Audio first capture frame: ${nameOf(src)} callActive=$callActive peak=$peak") }
                    if (peak > 64 && callActive) {
                        if (!heardSound) diag("Audio capture ${nameOf(src)} HEARD SOUND (peak $peak) — locked for this call")
                        if (!firstSoundLogged) { firstSoundLogged = true; diag("Audio first non-silent frame while ACTIVE: ${nameOf(src)} peak=$peak") }
                        heardSound = true; heardSoundEver = true; activeSilentFrames = 0
                    } else {
                        silentFrames++
                        if (callActive && !heardSound) activeSilentFrames++
                    }
                    recordDown?.invoke(buf.copyOf(n))
                    send(buf.copyOf(n)) // silent frames sent too: counters climb
                    // 4 s of silence WHILE ACTIVE and never heard sound:
                    // HAL is feeding zeros on this source; rotate.
                    if (!heardSound && activeSilentFrames >= 200) {
                        diag("Audio capture ${nameOf(src)} silent 4s while call active — rotating to ${nameOf(sources[(index + 1) % sources.size])}")
                        try { r.stop(); r.release() } catch (e: Exception) {}
                        if (running && gen == generation) rotate(mode, index, cycle, delayMs = 0)
                        break
                    }
                } else {
                    // Read error / muted source: the old code looped here
                    // forever sending nothing. Log and rotate.
                    errorStreak++
                    if (errorStreak == 1 || errorStreak % 100 == 0)
                        diag("Audio capture ${nameOf(src)} read returned $n (streak $errorStreak)")
                    if (errorStreak >= 50) { // ~0.5-1 s of errors
                        diag("Audio capture ${nameOf(src)} dead (read errors) — rotating to ${nameOf(sources[(index + 1) % sources.size])}")
                        try { r.stop(); r.release() } catch (e: Exception) {}
                        if (running && gen == generation) rotate(mode, index, cycle, delayMs = 300)
                        break
                    }
                    Thread.sleep(10)
                }
            }
        }
    }

    private fun rotate(mode: String, index: Int, cycle: Int, delayMs: Long) {
        if (!running) return
        val sources = sourcesFor(mode)
        val next = index + 1
        val nextCycle = if (next % sources.size == 0) cycle + 1 else cycle
        // Epoch guard (v1.6.2): a delayed rotation scheduled before an
        // ACTIVE restart (or stop+start of the next call) must not fire
        // afterwards and kill the fresh capture by bumping generation.
        val epoch = generation
        if (delayMs > 0) thread(isDaemon = true) {
            Thread.sleep(delayMs)
            if (running && generation == epoch) startCapture(mode, next, nextCycle)
            else diag("Audio stale rotation dropped (epoch $epoch, now $generation)")
        } else startCapture(mode, next, nextCycle)
    }

    /** Telecom ACTIVE is the only trustworthy capture start for an
     *  answered incoming call: capture begun 600ms after the answer tap
     *  runs while still ringing/connecting, where read errors rotate
     *  sources and ambient/ringtone sound could lock MIC (muted by
     *  Samsung in-call). Restart fresh from the first source at ACTIVE. */
    fun onCallActive() {
        callActive = true
        enforcePrivacy("telecom ACTIVE")
        if (!running) return
        diag("Audio capture restart at telecom ACTIVE (fresh ${nameOf(sourcesFor(mode)[0])}, was $captureSourceUsed, captured=$framesCaptured silent=$silentFrames peak=$lastPeak)")
        firstFrameLogged = false; firstSoundLogged = false
        generation++ // old capture thread + pending rotations are now stale
        startTrack() // uplink track also rebuilt at ACTIVE (v1.6.3)
        try { record?.stop(); record?.release() } catch (e: Exception) { }
        record = null
        startCapture(mode, 0, cycle = 0)
    }
    fun play(frame: ByteArray) {
        if (!running) return
        if (uplinkMuted) return // muted: iPhone voice never reaches the call
        recordUp?.invoke(frame)
        if (!playQueue.offer(frame)) { playQueue.poll(); playQueue.offer(frame) } // drop oldest
    }
    fun stop() {
        if (running) diag("Audio stopped: captured=$framesCaptured played=$framesPlayed silent=$silentFrames source=$captureSourceUsed")
        running = false; generation++; playGeneration++; callActive = false
        playQueue.clear()
        try { record?.stop(); record?.release() } catch (e: Exception) { }
        try { track?.stop(); track?.release() } catch (e: Exception) { }
        record = null; track = null; captureSourceUsed = "none"
        try { (ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager).isSpeakerphoneOn = false } catch (e: Exception) { }
    }
}
