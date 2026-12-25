package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.media.*
import java.util.concurrent.ArrayBlockingQueue
import kotlin.concurrent.thread

/** Streams call audio as 16 kHz mono PCM16, 20 ms frames (640 bytes).
 *
 *  v1.6.4 capture supervisor rewrite. Device evidence (v1.6.3, S8):
 *  "Audio stopped: captured=0 played=601 source=MIC" and the first
 *  "MIC read returned 0" only appeared in the same second the call
 *  ended. The old capture thread used BLOCKING AudioRecord.read():
 *  when Samsung's HAL never delivers (MIC muted in a telecom call,
 *  VOICE_CALL starved pre-ACTIVE), read() parks forever, the error/
 *  silence rotation code after it never runs, and downlink is zero
 *  for the whole call while uplink (played=601) works fine.
 *  Concurrent startCapture() calls (ACTIVE restart racing a delayed
 *  rotation) also overwrote `record` without releasing the previous
 *  AudioRecord, leaking a live recorder that can starve the new one.
 *
 *  Rules now:
 *  - ONE supervisor thread owns the AudioRecord lifecycle. start /
 *    onCallActive / stop only set flags; the supervisor releases the
 *    old recorder BEFORE creating a new one, so recorders can never
 *    leak or compete.
 *  - Reads are NON-BLOCKING (READ_NON_BLOCKING) with a per-source
 *    no-frame timeout: a source that delivers nothing while the call
 *    is ACTIVE is rotated within ~0.9 s instead of hanging the call.
 *  - MODE_IN_CALL is set in BOTH modes (was acoustic-only; leaving
 *    MODE_NORMAL can starve VOICE_CALL capture). Speakerphone only
 *    in explicit Speaker pickup (acoustic, NOT private); Normal mode
 *    forces it OFF and MIC fallback never turns it on (v1.6.3 privacy).
 *  - Sources cycle until one hears sound, then lock for the call:
 *    Normal: VOICE_CALL -> VOICE_DOWNLINK -> VOICE_COMMUNICATION -> MIC
 *    Speaker pickup: MIC -> VOICE_COMMUNICATION -> VOICE_CALL -> VOICE_DOWNLINK
 *  - Bigger capture buffer, recordingState verified after start,
 *    8 kHz fallback (upsampled x2) if 16 kHz will not initialise.
 *  - Every attempt logs a summary: source, rate, state, frames,
 *    zero reads, errors, first-frame latency, peak, AudioManager
 *    mode/speakerphone — the next device log names the dead leg.
 *  - Playback is a bounded queue + writer thread. */
class AudioBridge(private val ctx: Context,
                  private val send: (ByteArray) -> Unit,
                  private val diag: (String) -> Unit = {}) {
    @Volatile var running = false; private set
    @Volatile var captureSourceUsed = "none"; private set
    @Volatile var framesCaptured = 0L; private set
    @Volatile var framesPlayed = 0L; private set
    @Volatile var silentFrames = 0L; private set
    @Volatile var lastPeak = 0; private set
    @Volatile var heardSoundEver = false; private set
    @Volatile var callActive = false
    // Silence ONLY relay-owner calls; normal Oppo call untouched.
    @Volatile var relayOwner = false
    @Volatile var silenceDetail = "silence=not-applied"; private set
    @Volatile var silenceProof = false; private set
    @Volatile var recordDown: ((ByteArray) -> Unit)? = null
    @Volatile var recordUp: ((ByteArray) -> Unit)? = null
    @Volatile var uplinkMuted = false
    @Volatile var uplinkRoute = "none"; private set // telephony | earpiece-acoustic | none
    @Volatile var playWriteErrors = 0L; private set
    @Volatile var droppedUplink = 0L; private set // quality: uplink frames dropped (queue full)
    @Volatile var captureGaps = 0L; private set // quality: >60ms gaps between captured frames
    @Volatile var downPeakRecent = 0; private set
    @Volatile var lastCaptureFrameAt = 0L; private set
    @Volatile var activeSinceMs = 0L; private set
    fun doctorLine(): String {
        val activeSecs = if (callActive && activeSinceMs > 0)
            (System.currentTimeMillis() - activeSinceMs) / 1000 else 0
        val frameAge = if (lastCaptureFrameAt > 0)
            (System.currentTimeMillis() - lastCaptureFrameAt) / 1000 else -1
        return "mode=$mode running=$running preArmed=$preArmed callActive=$callActive activeSecs=$activeSecs " +
            "source=$captureSourceUsed captured=$framesCaptured silent=$silentFrames peakRecent=$downPeakRecent " +
            "heard=$heardSoundEver played=$framesPlayed playErrors=$playWriteErrors droppedUplink=$droppedUplink uplinkRoute=$uplinkRoute " +
            "lastFrameAgeSecs=$frameAge relayOwner=$relayOwner $silenceDetail ${amState()}"
    }

    private val lock = Object()
    private var record: AudioRecord? = null // supervisor thread only
    private var track: AudioTrack? = null
    private val rate = 16000
    @Volatile private var generation = 0
    @Volatile private var playGeneration = 0
    @Volatile private var mode = "voicecall"
    @Volatile private var supervisorAlive = false
    @Volatile private var restartRequested = false
    private val playQueue = ArrayBlockingQueue<ByteArray>(8)
    @Volatile private var shizukuClient: ShizukuCaptureClient? = null
    // v1.7.8 pre-arm: Oppo proof idle Capture Test STARTED every
    // source, in-call creation Cannot create AudioRecord. So the
    // Shizuku record is created while IDLE (before ringing) and kept
    // alive across ringing/active/ended. Frames are discarded until
    // the call is ACTIVE (owner gate in GatewayService is second lock).
    @Volatile var preArmed = false; private set
    @Volatile private var preArmFrames = 0L
    @Volatile private var preArmDiagDone = false
    val modeName: String get() = mode

    private fun sourcesFor(mode: String): List<Int> =
        if (mode == "acoustic") listOf(
            MediaRecorder.AudioSource.MIC,
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.VOICE_CALL,
            MediaRecorder.AudioSource.VOICE_DOWNLINK)
        else listOf(
            MediaRecorder.AudioSource.VOICE_CALL,
            MediaRecorder.AudioSource.VOICE_DOWNLINK,
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.MIC)
    private fun nameOf(src: Int) = when (src) {
        MediaRecorder.AudioSource.VOICE_CALL -> "VOICE_CALL"
        MediaRecorder.AudioSource.VOICE_DOWNLINK -> "VOICE_DOWNLINK"
        MediaRecorder.AudioSource.VOICE_COMMUNICATION -> "VOICE_COMMUNICATION"
        MediaRecorder.AudioSource.MIC -> "MIC"
        else -> "$src"
    }
    private fun amState(): String = try {
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        "amMode=${am.mode} speakerphone=${am.isSpeakerphoneOn} micMute=${am.isMicrophoneMute} voiceVol=${am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)}/${am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)} streamMute=${am.isStreamMute(AudioManager.STREAM_VOICE_CALL)}"
    } catch (e: Exception) { "amState=unavailable" }

    /** Privacy + capture route: MODE_IN_CALL always (capture needs it),
     *  speakerphone only for explicit Speaker pickup. */
    @Volatile private var savedVoiceVol = -1
    /** STREAM_VOICE_CALL minimum index (1 on Oppo — 0 clamps to 1,
     *  v1.7.13 diag voiceVol=1/7). Reflection: API 28+ method,
     *  minSdk 26. */
    private fun minVoiceVol(am: AudioManager): Int = try {
        AudioManager::class.java.getMethod("getStreamMinVolume", Int::class.javaPrimitiveType)
            .invoke(am, AudioManager.STREAM_VOICE_CALL) as Int
    } catch (e: Exception) { 0 }
    @Volatile private var silenceApplied = false
    // Digit v1.7.16: silent-route applied while capture delivered
    // no frames / all silent and no telephony-TX existed. On the
    // Digit HAL the wired-accessory forceUse can starve the taps
    // and kills the acoustic uplink. Voice outranks silence:
    // suspend silent-route until far voice is heard / telephony-TX
    // exists, Doctor names the suspension (not private meanwhile).
    @Volatile var silenceSuspended = false; private set
    @Volatile private var silenceSuspendReason = ""
    @Volatile private var lastPrivacySig = ""
    private fun silenceGateway(am: AudioManager) {
        // v1.7.14: Oppo min voice-call index is 1 and stream-mute
        // is ignored for STREAM_VOICE_CALL (v1.7.13 diag
        // voiceVol=1/7 streamMute=false, cmd audio unimplemented
        // on ColorOS). App layer: volume to device minimum +
        // speaker OFF; real silence is the shell silent-route
        // (forceUse/master-mute). Relay-owner only.
        if (!callActive || !relayOwner) {
            silenceProof = false
            silenceDetail = "silence=off callActive=$callActive relayOwner=$relayOwner"
            return
        }
        if (silenceSuspended) {
            silenceProof = false
            silenceDetail = "silenceProof=false silenceSuspended=true reason=$silenceSuspendReason " +
                "voiceVol=${am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)} speakerphone=${am.isSpeakerphoneOn} shellSilent=false"
            return
        }
        try {
            val cur = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
            if (!silenceApplied && cur > 0) savedVoiceVol = cur
            if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
            am.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL,
                AudioManager.ADJUST_MUTE, 0)
            am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, minVoiceVol(am), 0)
            val shell = if (mode == "shizuku")
                shizukuClient?.setGatewaySilent(true) ?: "shellSilent=false client=null"
            else "shellSilent=false mode=$mode"
            // Shell/cmd path can flip flags; app layer last.
            am.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL,
                AudioManager.ADJUST_MUTE, 0)
            am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, minVoiceVol(am), 0)
            if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
            silenceApplied = true
            // v1.7.19: pick telecom WIRED_HEADSET/BLUETOOTH route
            // (fake wired device from shell) — re-asserted here
            // every privacy cycle because the fake device appears
            // after shell apply and ColorOS flips route back.
            val telecom = if (mode == "shizuku")
                try { CallService.instance?.applySilentRoute("gateway silence") }
                    catch (e: Exception) { "telecomSilent=false ${e.message}" }
                    ?: "telecomSilent=false callService=null"
                else "telecomSilent=false mode=$mode"
            if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
            am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, minVoiceVol(am), 0)
            val vol = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
            val muted = am.isStreamMute(AudioManager.STREAM_VOICE_CALL)
            silenceProof = Rules.gatewaySilentProof(vol, minVoiceVol(am),
                am.isSpeakerphoneOn, shell.contains("shellSilent=true") ||
                    telecom.contains("telecomSilent=true"))
            silenceDetail = "silenceProof=$silenceProof voiceVol=$vol " +
                "minVol=${minVoiceVol(am)} streamMute=$muted speakerphone=${am.isSpeakerphoneOn} $telecom $shell"
        } catch (e: Exception) {
            silenceProof = false
            silenceDetail = "silenceProof=false error=${e.javaClass.simpleName}:${e.message}"
        }
    }
    private fun restoreVoiceVol(am: AudioManager) {
        try {
            val shell = if (mode == "shizuku")
                shizukuClient?.setGatewaySilent(false) ?: "shellSilent=false client=null"
            else "shellSilent=false mode=$mode"
            if (silenceApplied || savedVoiceVol >= 0) {
                am.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL,
                    AudioManager.ADJUST_UNMUTE, 0)
                if (savedVoiceVol >= 0)
                    am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, savedVoiceVol, 0)
            }
            silenceApplied = false; savedVoiceVol = -1; silenceProof = false
            silenceDetail = "silence=restored voiceVol=" +
                "${am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)} " +
                "streamMute=${am.isStreamMute(AudioManager.STREAM_VOICE_CALL)} $shell"
            diag("Gateway silence restored: $silenceDetail")
        } catch (e: Exception) { }
    }
    fun enforcePrivacy(reason: String) {
        // Pre-armed idle: do NOT switch to MODE_IN_CALL / focus /
        // speaker / mute yet — Capture Test STARTED in MODE_NORMAL,
        // in-call route setup is part of what blocks creation.
        if (mode == "shizuku" && !callActive) {
            if (!preArmDiagDone) {
                preArmDiagDone = true
                diag("Privacy route ($reason): Shizuku pre-armed idle — MODE_IN_CALL/privacy deferred until ACTIVE, frames discarded")
            }
            return
        }
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            // Only set when changed: unconditional mode/speaker/mute
            // sets fire onCallAudioStateChanged on ColorOS, which
            // re-enters applyCallPrivacy -> enforcePrivacy (route
            // callback storm, StackOverflow crash 2026-12-24 19:09).
            if (am.mode != AudioManager.MODE_IN_CALL) am.mode = AudioManager.MODE_IN_CALL
            try {
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                    .setAudioAttributes(AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                    .build()
                diag("Audio focus request ($reason): result=${am.requestAudioFocus(req)}")
            } catch (e: Exception) { diag("Audio focus request failed: ${e.message}") }
            if (mode == "acoustic") {
                am.isSpeakerphoneOn = true
                diag("Privacy route ($reason): Speaker pickup — NOT private, people near S8 can hear (${amState()})")
            } else {
                if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
                silenceGateway(am)
                if (mode == "shizuku") {
                    // Oppo proof 2026-12-24: XS mic worked but Oppo
                    // speaker+mic stayed live. Mute the gateway mic
                    // (injected XS uplink is an AudioTrack, not the
                    // mic) and keep speaker OFF; re-asserted every
                    // 2s in runShizukuCapture because ColorOS flips
                    // route/mute back during the call.
                    // v1.7.6: mic mute applied before capture creation
                    // may block AudioRecord creation in-call (idle
                    // Capture Test unmuted STARTED, in-call muted
                    // Cannot create). Mute only once capture frames
                    // flow; re-assert every 2s applies it then.
                    // v1.7.10: mic mute ONLY when telephony-TX
                    // injection is accepted. Muting while uplink
                    // is earpiece playback kills XS mic to far
                    // side (played>0, far hears nothing) — that
                    // acoustic path was the old working uplink.
                    val status = shizukuClient?.uplinkStatus() ?: "route=none"
                    uplinkRoute = when {
                        status.contains("route=telephony") -> "telephony"
                        status.contains("route=acoustic") || status.contains("route=incall") -> "earpiece-acoustic"
                        framesPlayed > 0 -> "earpiece-acoustic"
                        else -> "none"
                    }
                    if (BuildConfig.DIGIT && callActive && relayOwner) {
                        val activeMs = if (activeSinceMs > 0)
                            System.currentTimeMillis() - activeSinceMs else 0
                        val wantSuspend = when {
                            uplinkRoute == "earpiece-acoustic" ->
                                "acoustic-uplink-no-telephony-TX"
                            !heardSoundEver && activeMs >= 3000 ->
                                "capture-no-voice-${activeMs / 1000}s"
                            else -> ""
                        }
                        if (wantSuspend.isNotEmpty() && !silenceSuspended) {
                            silenceSuspended = true; silenceSuspendReason = wantSuspend
                            diag("Gateway silence SUSPENDED (Digit): $wantSuspend captured=$framesCaptured heard=$heardSoundEver uplinkRoute=$uplinkRoute — releasing silent-route so taps/acoustic uplink can work, NOT private until voice+telephony proven")
                            restoreVoiceVol(am)
                            // Acoustic uplink needs audible volume for
                            // the live mic to pick XS voice up.
                            if (uplinkRoute == "earpiece-acoustic") {
                                val target = maxOf(am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL) / 2, 1)
                                am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, target, 0)
                                diag("Gateway silence suspended: voiceVol raised to $target for acoustic uplink pickup")
                            }
                        } else if (wantSuspend.isEmpty() && silenceSuspended &&
                            heardSoundEver && uplinkRoute == "telephony") {
                            silenceSuspended = false; silenceSuspendReason = ""
                            diag("Gateway silence resumed (Digit): far voice heard + telephony-TX — silent-route re-applied")
                            silenceGateway(am)
                        }
                    }
                    val privacySig: String
                    if (framesCaptured > 0 && uplinkRoute == "telephony") {
                        if (!am.isMicrophoneMute) am.isMicrophoneMute = true
                        privacySig = "telephony-muted $silenceDetail"
                        if (privacySig != lastPrivacySig)
                            diag("Privacy route ($reason): Shizuku/private, speaker OFF + mic MUTED, uplink=telephony-TX ($status) $silenceDetail (${amState()})")
                    } else if (framesCaptured > 0) {
                        if (am.isMicrophoneMute) am.isMicrophoneMute = false
                        privacySig = "acoustic-live $silenceDetail"
                        if (privacySig != lastPrivacySig)
                            diag("Privacy route ($reason): Shizuku speaker OFF, mic LIVE for earpiece acoustic uplink — NOT private, no telephony-TX ($status) $silenceDetail (${amState()})")
                    } else {
                        if (am.isMicrophoneMute) am.isMicrophoneMute = false
                        privacySig = "deferred $silenceDetail"
                        if (privacySig != lastPrivacySig)
                            diag("Privacy route ($reason): Shizuku/private, speaker OFF, mic mute deferred until capture frames flow $silenceDetail (${amState()})")
                    }
                    lastPrivacySig = privacySig
                } else diag("Privacy route ($reason): Normal/private, S8 speaker stays OFF (${amState()})")
            }
        } catch (e: Throwable) { diag("Privacy route ($reason) failed: ${e.javaClass.simpleName} ${e.message}") }
    }

    fun start(mode: String, preArm: Boolean = false) {
        synchronized(lock) {
            if (running) {
                if (this.mode == mode && mode == "shizuku") {
                    diag("Audio start: Shizuku capture already ${if (preArmed) "pre-armed/alive" else "running"} (source=$captureSourceUsed callActive=$callActive) — keeping same AudioRecord")
                    return
                }
                diag("Audio start ignored: already running (mode=${this.mode} source=$captureSourceUsed)"); return
            }
            this.mode = mode
            preArmed = preArm && mode == "shizuku"
            preArmFrames = 0; preArmDiagDone = false
            running = true
            framesCaptured = 0; framesPlayed = 0; silentFrames = 0
            lastPeak = 0; heardSoundEver = false; playWriteErrors = 0; droppedUplink = 0; captureGaps = 0
            restartRequested = false
            generation++
        }
        diag("Audio start: mode=$mode callActive=$callActive preArmed=$preArmed ${amState()}")
        enforcePrivacy("audio start")
        if (!preArmed || callActive) startTrack()
        else diag("Audio pre-arm: uplink track deferred until ACTIVE")
        synchronized(lock) {
            if (!supervisorAlive) {
                supervisorAlive = true
                thread(isDaemon = true, name = "simrelay-capture") { supervisor() }
            }
        }
    }

    /** Telecom ACTIVE: restart capture fresh from first source and
     *  rebuild uplink track. Flag-only; supervisor does the work so
     *  the old recorder is always released before the new one. */
    fun onCallActive() {
        callActive = true
        silenceSuspended = false; silenceSuspendReason = ""
        activeSinceMs = System.currentTimeMillis()
        downPeakRecent = 0
        preArmDiagDone = false
        diag("Audio ACTIVE: keeping pre-armed Shizuku AudioRecord alive (preArmFrames=$preArmFrames source=$captureSourceUsed) — no recreation in-call")
        enforcePrivacy("telecom ACTIVE")
        if (!running) { diag("Audio ACTIVE but not running — start will use ACTIVE timeouts"); return }
        diag("Audio capture restart requested at telecom ACTIVE (was $captureSourceUsed captured=$framesCaptured silent=$silentFrames peak=$lastPeak)")
        shizukuClient?.setCallActive(true)
        if (mode != "shizuku") synchronized(lock) { restartRequested = true; generation++ }
        startTrack()
    }

    /** Call ended: keep the idle-created Shizuku record alive for
     *  the next call (recreating in-call is the proven failure).
     *  Counters/track/route reset; frames discarded while idle. */
    fun onCallEndedKeepPrearm() {
        if (mode != "shizuku" || !running) { stop(); return }
        diag("Audio call ended: captured=$framesCaptured played=$framesPlayed heard=$heardSoundEver — keeping Shizuku AudioRecord pre-armed idle for next call")
        callActive = false; relayOwner = false; activeSinceMs = 0
        silenceSuspended = false; silenceSuspendReason = ""
        preArmed = true; preArmFrames = 0; preArmDiagDone = false
        framesCaptured = 0; framesPlayed = 0; silentFrames = 0
        lastPeak = 0; heardSoundEver = false; droppedUplink = 0; captureGaps = 0
        shizukuClient?.setCallActive(false)
        playGeneration++; playQueue.clear()
        synchronized(lock) {
            try { track?.stop(); track?.release() } catch (e: Exception) { }
            track = null
        }
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
            if (am.isMicrophoneMute) am.isMicrophoneMute = false
            restoreVoiceVol(am)
            if (am.mode != AudioManager.MODE_NORMAL) am.mode = AudioManager.MODE_NORMAL
        } catch (e: Exception) { }
    }
    fun stop() {
        val wasRunning: Boolean
        synchronized(lock) {
            wasRunning = running
            running = false
            preArmed = false
            generation++
            restartRequested = false
        }
        if (wasRunning) diag("Audio stopped: captured=$framesCaptured played=$framesPlayed silent=$silentFrames source=$captureSourceUsed heard=$heardSoundEver droppedUplink=$droppedUplink captureGaps=$captureGaps")
        callActive = false; relayOwner = false
        playGeneration++
        playQueue.clear()
        synchronized(lock) {
            try { track?.stop(); track?.release() } catch (e: Exception) { }
            track = null
        }
        shizukuClient?.stop(); shizukuClient = null
        captureSourceUsed = "none"
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            am.isSpeakerphoneOn = false
            am.isMicrophoneMute = false
            restoreVoiceVol(am)
            am.mode = AudioManager.MODE_NORMAL
        } catch (e: Exception) { }
    }

    private fun startTrack() {
        synchronized(lock) {
            playQueue.clear()
            try { track?.stop(); track?.release() } catch (e: Exception) { }
            track = try {
                AudioTrack(AudioManager.STREAM_VOICE_CALL, rate, AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT), 2560),
                    AudioTrack.MODE_STREAM).also { it.play() }
            } catch (e: Exception) {
                diag("AudioTrack create failed: ${e.javaClass.simpleName} ${e.message}"); null
            }
            val gen = ++playGeneration
            val t = track
            thread(isDaemon = true, name = "simrelay-uplink") {
                while (running && gen == playGeneration) {
                    val frame = try { playQueue.poll(200, java.util.concurrent.TimeUnit.MILLISECONDS) }
                        catch (e: Exception) { null } ?: continue
                    try {
                        val written = t?.write(frame, 0, frame.size) ?: -1
                        if (written > 0) framesPlayed++
                        else {
                            playWriteErrors++
                            if (playWriteErrors == 1L || playWriteErrors % 100 == 0L)
                                diag("AudioTrack write=$written state=${t?.state} playState=${t?.playState} errors=$playWriteErrors")
                        }
                    } catch (e: Exception) { }
                }
            }
        }
    }

    fun play(frame: ByteArray) {
        if (!running || uplinkMuted) return
        recordUp?.invoke(frame)
        // v1.7.10: shell telephony-TX injection first (private,
        // mic can mute). False = no such route on this phone ->
        // earpiece track below + mic stays live (acoustic).
        if (mode == "shizuku" && callActive && shizukuClient?.playUplink(frame) == true) {
            // Route kind is proven by uplinkStatus in enforcePrivacy
            // (telephony vs Digit acoustic); never claim telephony
            // from a successful write alone.
            if (uplinkRoute == "none") uplinkRoute = "earpiece-acoustic"
            framesPlayed++
            return
        }
        if (mode == "shizuku" && callActive && uplinkRoute == "none") uplinkRoute = "earpiece-acoustic"
        if (!playQueue.offer(frame)) { playQueue.poll(); droppedUplink++; playQueue.offer(frame) }
    }

    // ---- capture supervisor (single thread owns AudioRecord) ----

    @SuppressLint("MissingPermission")
    private fun createRecord(src: Int, sampleRate: Int): AudioRecord? {
        val minBuf = AudioRecord.getMinBufferSize(sampleRate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        if (minBuf <= 0) {
            diag("Audio capture ${nameOf(src)} getMinBufferSize=$minBuf at ${sampleRate}Hz — unsupported")
            return null
        }
        val bufSize = maxOf(minBuf * 2, 6400)
        val r = try {
            AudioRecord.Builder()
                .setAudioSource(src)
                .setAudioFormat(AudioFormat.Builder()
                    .setSampleRate(sampleRate)
                    .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build())
                .setBufferSizeInBytes(bufSize)
                .build()
        } catch (e: Exception) {
            diag("Audio capture ${nameOf(src)} create exception at ${sampleRate}Hz: ${e.javaClass.simpleName} ${e.message}")
            null
        }
        if (r == null) return null
        if (r.state != AudioRecord.STATE_INITIALIZED) {
            diag("Audio capture ${nameOf(src)} not initialised at ${sampleRate}Hz (state=${r.state} minBuf=$minBuf buf=$bufSize ${amState()})")
            try { r.release() } catch (e: Exception) { }
            return null
        }
        return r
    }

    private fun releaseRecord(reason: String) {
        val r = record ?: return
        record = null
        try { if (r.recordingState == AudioRecord.RECORDSTATE_RECORDING) r.stop() } catch (e: Exception) { }
        try { r.release() } catch (e: Exception) { }
        diag("Audio capture released ($reason)")
    }

    private fun supervisor() {
        try {
            while (true) {
                synchronized(lock) { if (!running) { supervisorAlive = false; return } }
                if (mode == "shizuku") {
                    if (runShizukuCapture()) {
                        synchronized(lock) { restartRequested = false }
                        continue
                    }
                    if (preArmed && !callActive) {
                        // Idle pre-arm must never fall back to Normal
                        // capture (mic/record open with no call).
                        diag("Shizuku pre-arm waiting: not ready idle — retry in 5s, Normal fallback NOT started")
                        Thread.sleep(5000)
                        continue
                    }
                }
                runCaptureCycle()
                synchronized(lock) { restartRequested = false }
            }
        } catch (e: Throwable) {
            diag("Audio supervisor died: ${e.javaClass.simpleName} ${e.message}")
            synchronized(lock) { supervisorAlive = false }
            releaseRecord("supervisor died")
        }
    }

    /** Shizuku mode (Android 11+): shell-UID UserService captures
     *  VOICE_DOWNLINK/VOICE_CALL, frames arrive over AIDL. Returns
     *  false when Shizuku is not ready so the supervisor falls back
     *  to Normal sources instead of silence. Privacy route is the
     *  Normal one (speaker OFF) — enforcePrivacy only turns the
     *  speaker on for acoustic. */
    private fun runShizukuCapture(): Boolean {
        diag("Shizuku pickup selected: ${ShizukuCapture.status()}")
        if (!ShizukuCapture.ready()) {
            diag("Shizuku pickup unavailable — falling back to Normal capture sources this call")
            return false
        }
        captureSourceUsed = "SHIZUKU"
        val client = ShizukuCaptureClient({ frame ->
            var peak = 0; var i = 0
            while (i + 1 < frame.size) {
                val v = (frame[i].toInt() and 0xFF) or (frame[i + 1].toInt() shl 8)
                val a = if (v > 32767) 65536 - v else v
                if (a > peak) peak = a
                i += 2
            }
            if (!callActive) {
                // Pre-armed idle/ringing: record alive, audio goes
                // nowhere until ACTIVE + owner (privacy/bypass).
                if (++preArmFrames == 1L)
                    diag("Shizuku pre-arm frames flowing idle (peak=$peak) — discarding until ACTIVE")
            } else {
                lastPeak = peak; framesCaptured++
                lastCaptureFrameAt = System.currentTimeMillis()
                downPeakRecent = maxOf(peak, (downPeakRecent * 0.92).toInt())
                if (peak > 64) heardSoundEver = true else silentFrames++
                recordDown?.invoke(frame)
                send(frame)
            }
        }, diag)
        shizukuClient = client
        if (!client.start()) { shizukuClient = null; return false }
        client.setCallActive(callActive)
        var privacyTicks = 0
        while (running) {
            Thread.sleep(200)
            if (++privacyTicks % 3 == 0) enforcePrivacy("shizuku re-assert")
        }
        client.stop()
        if (shizukuClient === client) shizukuClient = null
        return true
    }

    /** One pass over the source list, cycling until sound locks,
     *  stop, or an ACTIVE restart request. */
    private fun runCaptureCycle() {
        val sources = sourcesFor(mode)
        var index = 0
        var heardSound = false
        while (running && !restartRequested) {
            val src = sources[index % sources.size]
            val cycle = index / sources.size
            releaseRecord("before ${nameOf(src)}")
            enforcePrivacy("capture ${nameOf(src)}")
            var sampleRate = rate
            var r = createRecord(src, sampleRate)
            if (r == null && running && !restartRequested) {
                sampleRate = 8000
                r = createRecord(src, sampleRate)
                if (r != null) diag("Audio capture ${nameOf(src)} using 8000Hz fallback (upsampled x2)")
            }
            if (r == null) {
                diag("Audio capture ${nameOf(src)} unavailable (cycle $cycle) — next source")
                index++
                Thread.sleep(150)
                continue
            }
            record = r
            captureSourceUsed = nameOf(src)
            try { r.startRecording() } catch (e: Exception) {
                diag("Audio capture ${nameOf(src)} startRecording failed: ${e.message} — next source")
                releaseRecord("start failed")
                index++
                Thread.sleep(150)
                continue
            }
            if (r.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                diag("Audio capture ${nameOf(src)} recordingState=${r.recordingState} after start (state=${r.state} ${amState()}) — next source")
                releaseRecord("not recording")
                index++
                Thread.sleep(150)
                continue
            }
            diag("Audio capture started: ${nameOf(src)} ${sampleRate}Hz cycle=$cycle callActive=$callActive state=${r.state} recordingState=${r.recordingState} ${amState()}")
            if (src == MediaRecorder.AudioSource.MIC && mode != "acoustic")
                diag("Privacy: MIC fallback in Normal mode — S8 speaker stays OFF (select Speaker pickup explicitly if audio is silent; NOT private)")

            val frameBytes = if (sampleRate == rate) 640 else 320
            val buf = ByteArray(frameBytes)
            val pending = java.io.ByteArrayOutputStream()
            val attemptStart = System.currentTimeMillis()
            var lastFrameAt = attemptStart
            var firstFrameMs = -1L
            var attemptFrames = 0L
            var zeroReads = 0L
            var errorReads = 0L
            var lastError = 0
            var activeSilentFrames = 0L
            var rotateReason: String? = null

            while (running && !restartRequested) {
                val n = try { r.read(buf, 0, buf.size, AudioRecord.READ_NON_BLOCKING) }
                        catch (e: Exception) { -99 }
                val now = System.currentTimeMillis()
                if (n > 0) {
                    if (firstFrameMs < 0) {
                        firstFrameMs = now - attemptStart
                        diag("Audio first frame: ${nameOf(src)} after ${firstFrameMs}ms callActive=$callActive")
                    }
                    if (firstFrameMs >= 0 && now - lastFrameAt > 60) captureGaps++
                    lastFrameAt = now
                    if (sampleRate == rate) {
                        pending.write(buf, 0, n)
                    } else {
                        var i = 0
                        while (i + 1 < n) {
                            pending.write(buf[i].toInt()); pending.write(buf[i + 1].toInt())
                            pending.write(buf[i].toInt()); pending.write(buf[i + 1].toInt())
                            i += 2
                        }
                    }
                    while (pending.size() >= 640) {
                        val all = pending.toByteArray()
                        val frame = all.copyOfRange(0, 640)
                        pending.reset()
                        if (all.size > 640) pending.write(all, 640, all.size - 640)
                        var peak = 0
                        var i = 0
                        while (i + 1 < frame.size) {
                            val v = (frame[i].toInt() and 0xFF) or (frame[i + 1].toInt() shl 8)
                            val a = if (v > 32767) 65536 - v else v
                            if (a > peak) peak = a
                            i += 2
                        }
                        lastPeak = peak
                        framesCaptured++
                        attemptFrames++
                        if (peak > 64 && callActive) {
                            if (!heardSound) diag("Audio capture ${nameOf(src)} HEARD SOUND (peak $peak) — locked for this call")
                            heardSound = true; heardSoundEver = true; activeSilentFrames = 0
                        } else {
                            silentFrames++
                            if (callActive && !heardSound) activeSilentFrames++
                        }
                        recordDown?.invoke(frame)
                        send(frame)
                    }
                    if (!heardSound && activeSilentFrames >= 200) {
                        rotateReason = "silent 4s while ACTIVE, never heard sound"
                        break
                    }
                } else {
                    if (n == 0) zeroReads++ else { errorReads++; lastError = n }
                    val noFrameMs = now - lastFrameAt
                    val timeoutMs = if (callActive) 900L else 2500L
                    if (noFrameMs >= timeoutMs) {
                        rotateReason = "no frames for ${noFrameMs}ms (timeout ${timeoutMs}ms, callActive=$callActive)"
                        break
                    }
                    if (errorReads >= 100) {
                        rotateReason = "100 read errors (last=$lastError)"
                        break
                    }
                    Thread.sleep(5)
                }
            }
            diag("Audio capture attempt end: ${nameOf(src)} ${sampleRate}Hz frames=$attemptFrames zeroReads=$zeroReads errorReads=$errorReads lastError=$lastError firstFrameMs=$firstFrameMs heard=$heardSound reason=${rotateReason ?: if (!running) "stopped" else "restart requested"} ${amState()}")
            releaseRecord("attempt end ${nameOf(src)}")
            if (rotateReason != null) {
                index++
                Thread.sleep(120)
            }
        }
        releaseRecord("cycle end")
    }
}
