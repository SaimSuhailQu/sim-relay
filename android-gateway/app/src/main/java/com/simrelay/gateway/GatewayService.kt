package com.simrelay.gateway
import android.app.*
import android.content.*
import android.net.Uri
import android.os.*
import android.telecom.Call
import android.telecom.TelecomManager
import android.content.pm.PackageManager
import android.Manifest
import android.telephony.*
import android.media.ToneGenerator
import android.media.AudioManager
import org.java_websocket.WebSocket
import org.java_websocket.client.WebSocketClient
import org.java_websocket.handshake.ClientHandshake
import org.java_websocket.handshake.ServerHandshake
import org.java_websocket.server.WebSocketServer
import org.json.JSONArray
import org.json.JSONObject
import java.net.InetSocketAddress
import java.net.URI
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap

class GatewayService : Service() {
    companion object {
        @Volatile var instance: GatewayService? = null
        const val PORT = 8765
        // Diagnostics: every call command + result, shown on the gateway
        // screen and broadcast to clients (Settings -> Diagnostics log).
        val diagLog = java.util.Collections.synchronizedList(mutableListOf<String>())
        @Volatile var pendingPhoneState: Pair<String,String>? = null
    }
    /** Audit event: persisted (Prefs) + diagnostics. Pair/revoke/lock/
     *  unlock/answer/end/rotate all land here. */
    fun audit(event: String) { Prefs.audit(this, event); diag("AUDIT $event") }
    // Reentrancy guard: diag -> broadcast -> send error -> diag was a
    // StackOverflow path (crash 2026-12-24 19:09, stack 995KB).
    private val diagDepth = ThreadLocal.withInitial { 0 }
    fun diag(text: String) {
        val line = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
            .format(java.util.Date()) + " " + text
        synchronized(diagLog) { diagLog.add(0, line); while (diagLog.size > 400) diagLog.removeAt(diagLog.size - 1) }
        val d = diagDepth.get() ?: 0
        if (d >= 2) return
        diagDepth.set(d + 1)
        try { broadcast(msg("diag", "message" to text)) }
        finally { diagDepth.set(d) }
    }
    fun isDefaultDialer(): Boolean = try {
        getSystemService(TelecomManager::class.java).defaultDialerPackage == packageName
    } catch (e: Exception) { false }
    private fun hasPerm(perm: String) =
        checkSelfPermission(perm) == PackageManager.PERMISSION_GRANTED
    fun lockSummary(): String = when {
        !Prefs.lockEnabled(this) -> "Call controls on this phone: UNLOCKED (lock turned off in settings)"
        ControlLock.isTemporarilyUnlocked(this) ->
            "Call controls on this phone: temporarily unlocked (re-locks when the call ends or after 2 minutes)"
        !Prefs.hasPin(this) ->
            "Call controls on this phone: LOCKED — no PIN set yet, tap below to set one"
        else -> "Call controls on this phone: LOCKED (PIN needed to answer/end from the S8)"
    }
    // Status-only line shown on the S8 during a call (no cut control while locked).
    fun callStatusLine(): String {
        val who = DataProviders.contactName(this, ringingNumber)
            .ifBlank { ringingNumber }.ifBlank { "unknown number" }
        return when (callStateName()) {
            "ringing" -> "Incoming call: $who — ringing"
            "active", "holding" ->
                if (callOwnerName.isNotBlank() && callOwnerName != "S8 gateway")
                    "In call with $who — answered on $callOwnerName"
                else "In call with $who"
            "dialing", "connecting", "new" -> "Calling $who…"
            "disconnecting" -> "Ending call…"
            else -> "No call"
        }
    }
    fun callControlSummary(): String =
        "${callStatusLine()}\n" +
        "${lockSummary()}\n" +
        "Default phone app: ${if (isDefaultDialer()) "YES — answer/end enabled" else "NO — tap the button below"}\n" +
        "Answer permission: ${if (hasPerm(Manifest.permission.ANSWER_PHONE_CALLS)) "granted" else "NOT granted"}\n" +
        "Phone-state permission: ${if (hasPerm(Manifest.permission.READ_PHONE_STATE)) "granted" else "NOT granted — incoming detection crippled"}\n" +
        "Call-log permission: ${if (hasPerm(Manifest.permission.READ_CALL_LOG)) "granted" else "NOT granted"}\n" +
        "Incoming detection: listener ${if (phoneListener != null) "registered" else "NOT registered"} · broadcast receiver on · telecom ${if (CallService.instance != null) "bound" else "not bound (needs default phone app)"}\n" +
        "Clients online: ${devices.values.count { it.online }} · paths: Wi-Fi server on${if (relayAuthed) " + internet relay" else ""}\n" +
        "Call state: ${callStateName()}${if (ringingNumber.isNotBlank()) " · $ringingNumber" else ""}\n" +
        "Health: battery ${batteryPercent()}%${if (isCharging()) " charging" else ""} · battery exemption ${if (batteryExempt()) "YES" else "NO — tap Allow background"} · signal ${signalLevel()}/4\n" +
        "Encryption: protocol v2 AES-GCM · ${allSessions().count { it.authed }} encrypted session(s) · revoked devices ${Prefs.revokedDevices(this).size}\n" +
        "Permissions: SMS ${if (hasPerm(Manifest.permission.RECEIVE_SMS)) "yes" else "NO"} · contacts ${if (hasPerm(Manifest.permission.READ_CONTACTS)) "yes" else "NO"} · mic ${if (hasPerm(Manifest.permission.RECORD_AUDIO)) "yes" else "NO"} · call ${if (hasPerm(Manifest.permission.CALL_PHONE)) "yes" else "NO"}\n" +
        "Smart rules: silent hours ${if (Prefs.ruleBool(this, "silentEnabled")) "ON${if (silentNow()) " (active now)" else ""}" else "off"} · VIP ${Prefs.ruleList(this, "vip").size} · auto-reply busy=${Prefs.ruleBool(this, "autoReplyBusy")} silent=${Prefs.ruleBool(this, "autoReplySilent")} · spam keywords ${Prefs.ruleList(this, "spamKeywords").size}\n" +
        "Shop call-backs open: ${Prefs.shopQueue(this).count { !it.done }} · scheduled SMS pending: ${(0 until Prefs.scheduledSms(this).length()).count { !Prefs.scheduledSms(this).getJSONObject(it).optBoolean("sent") }}\n" +
        "Call recording: ${if (Prefs.recordingEnabled(this)) "ON (records to this phone)" else "off"} · SIM slots: ${simSlotsJson().length()} · selected subId ${Prefs.selectedSubId(this)}"
    fun dashboardStats(): Map<String, Any> = mapOf(
        "online" to devices.values.count { it.online },
        "paired" to devices.size, "battery" to batteryPercent(),
        "charging" to isCharging(), "signal" to signalLevel(),
        "relay" to relayAuthed, "state" to callStateName(),
        "audioMode" to Prefs.audioMode(this))
    fun callStateName(): String = when {
        CallService.currentCall != null -> CallService.stateName(CallService.currentCall!!.state)
        lastCallState == TelephonyManager.CALL_STATE_RINGING -> "ringing"
        lastCallState == TelephonyManager.CALL_STATE_OFFHOOK -> "active"
        else -> "idle"
    }
    // ---- call-state machine: ONE emitter for every source ----
    // Telecom (InCallService) is primary; PhoneStateListener is fallback.
    // Before v1.3.4 only PhoneStateListener broadcast, so when it did
    // not deliver, the iPhone never rang and the call screen stuck.
    @Volatile private var lastEmittedState = "idle"
    @Volatile private var wasRinging = false
    @Volatile private var wasActive = false
    @Volatile private var telecomRestartDone = false // v1.6.3: one ACTIVE restart per call
    @Volatile private var lastEmitAt = 0L
    @Volatile var testCallActive = false
    // ---- v1.5.0 smart rules helpers ----
    fun silentNow(): Boolean {
        val cal = java.util.Calendar.getInstance()
        val nowMin = cal.get(java.util.Calendar.HOUR_OF_DAY) * 60 +
            cal.get(java.util.Calendar.MINUTE)
        return Rules.inSilentHours(nowMin,
            Prefs.ruleInt(this, "silentStartMin", 22 * 60),
            Prefs.ruleInt(this, "silentEndMin", 7 * 60),
            Prefs.ruleBool(this, "silentEnabled"))
    }
    fun maybeAutoReply(number: String, inCall: Boolean) {
        try {
            val decision = Rules.autoReply(number,
                Prefs.ruleList(this, "vip"),
                Prefs.isBlocked(this, number),
                Prefs.ruleBool(this, "autoReplyBusy"),
                Prefs.ruleBool(this, "autoReplySilent"),
                inCall, silentNow(),
                Prefs.autoReplyLast(this, number),
                System.currentTimeMillis(),
                Prefs.ruleInt(this, "autoReplyCooldownMin", 30) * 60_000L)
            if (!decision.send) {
                diag("Auto-reply skipped for $number: ${decision.reason}")
                return
            }
            val text = Prefs.ruleText(this, "autoReplyText",
                "Assalam-o-Alaikum, I am busy right now and will call you back shortly. — SIM Relay auto-reply")
            Prefs.setAutoReplyLast(this, number, System.currentTimeMillis())
            audit("Auto-reply SMS sent to $number (${decision.reason})")
            sendSms(number, text, "autoreply-${System.currentTimeMillis()}")
            broadcast(msg("auto_reply", "number" to number, "reason" to decision.reason))
        } catch (e: Exception) { diag("Auto-reply failed (ignored): ${e.message}") }
    }
    fun shopQueueJson(): JSONArray {
        val arr = JSONArray()
        Prefs.shopQueue(this).forEach { e -> arr.put(JSONObject()
            .put("id", e.id).put("number", e.number).put("name", e.name)
            .put("date", e.date).put("count", e.count).put("done", e.done)) }
        return arr
    }
    fun broadcastShop() = broadcast(msg("shop_queue", "items" to shopQueueJson()))
    fun onHeldCallEnded() {
        diag("Held call ended — swap-back no longer available")
        heldNumber = ""
        broadcast(msg("held_ended"))
        broadcastStatus()
    }
    /** v1.6.3 call privacy (user: only one phone should have audio;
     *  someone near the S8 must not hear the conversation).
     *  Downlink already goes only to the owning handset; this makes
     *  the S8 itself quiet: Normal mode forces telecom earpiece
     *  route + speakerphone OFF. Speaker pickup (acoustic) is the
     *  explicit opt-in and is labelled NOT private. No mic-mute or
     *  STREAM_VOICE_CALL volume lowering: telecom mute is the call
     *  mute (would kill the iPhone uplink) and voice-call volume
     *  scales the injected uplink/capture path on Samsung — no
     *  evidence either is safe, so earpiece is the quietest route
     *  Android allows; keep the S8 pocketed/locked. */
    fun applyCallPrivacy(reason: String) {
        val mode = Prefs.audioMode(this)
        if (mode == "acoustic") {
            diag("Privacy ($reason): Speaker pickup selected — NOT private, people near S8 can hear")
            audio?.enforcePrivacy(reason); return
        }
        audio?.relayOwner = callOwnerId != null
        // v1.7.14: during a relay-owner Shizuku call the shell
        // silent-route (forceUse wired/BT) IS the privacy route —
        // forcing earpiece here would undo gateway silence (Oppo
        // min voice volume 1/7 is still audible). Normal call
        // (no owner) keeps earpiece forcing.
        val route = if (mode == "shizuku" && callOwnerId != null)
            "route=silent-route kept (relay owner, earpiece NOT forced)"
        else try { CallService.instance?.applyEarpieceRoute(reason) } catch (e: Exception) { "route apply failed: ${e.message}" }
        diag("Privacy ($reason): Normal/private owner=${callOwnerName.ifBlank { "none" }} ${route ?: "route=unknown (gateway not default phone app?)"}")
        audio?.enforcePrivacy(reason)
    }
    /** Telecom route changed under us (user/Samsung/BT): re-apply. */
    @Volatile private var applyingPrivacy = false
    fun onCallAudioRouteChanged(route: Int) {
        // Guard the ColorOS callback storm: applying privacy sets
        // route/mode, which fires this again. Only act on a real
        // non-earpiece route, never re-enter.
        if (applyingPrivacy) return
        // v1.7.19: during relay-owner Shizuku call, WIRED/BT is
        // our silent route (ignore); EARPIECE/SPEAKER is ColorOS
        // flipping back = audible leak, re-apply silence.
        if (Prefs.audioMode(this) == "shizuku" && callOwnerId != null &&
            (route == android.telecom.CallAudioState.ROUTE_WIRED_HEADSET ||
             route == android.telecom.CallAudioState.ROUTE_BLUETOOTH)) return
        if (route == android.telecom.CallAudioState.ROUTE_EARPIECE &&
            !(Prefs.audioMode(this) == "shizuku" && callOwnerId != null)) return
        if (lastEmittedState == "active" || lastEmittedState == "dialing" || lastEmittedState == "holding") {
            applyingPrivacy = true
            try { applyCallPrivacy("route change to ${CallService.instance?.routeName(route) ?: route}") }
            finally { applyingPrivacy = false }
        }
    }
    fun emitCallState(state: String, source: String, reason: String = "") {
        val terminal = state == "ended" || state == "missed"
        // Dedupe duplicate sources, but never let a stuck state swallow a
        // NEW ringing call: re-emit ringing if number changed or >90s old.
        if (state == lastEmittedState && !terminal) {
            val stale = System.currentTimeMillis() - lastEmitAt > 90_000
            if (!(state == "ringing" && stale)) return
            diag("Ringing re-emitted (previous ringing state was stale)")
        }
        if (terminal && (lastEmittedState == "ended" || lastEmittedState == "missed" ||
                lastEmittedState == "idle")) return
        val prev = lastEmittedState
        lastEmittedState = state; lastEmitAt = System.currentTimeMillis()
        if (state == "ringing" || state == "dialing") telecomRestartDone = false
        if (state == "ringing") {
            wasRinging = true
            if (prev != "active" && prev != "holding") { callOwnerId = null; callOwnerName = "" }
            // v1.5.0 silent hours: ring suppressed on iPhones except VIP.
            suppressedRing = ringingNumber != "TEST" && Rules.suppressRing(
                ringingNumber, Prefs.ruleList(this, "vip"), silentNow())
            if (suppressedRing) {
                diag("Silent hours: ring suppressed for $ringingNumber (not VIP)")
                audit("Silent-hours suppressed ring from $ringingNumber")
                maybeAutoReply(ringingNumber, inCall = false)
            }
        }
        if (state == "active") wasActive = true
        val name = if (ringingNumber == "TEST") "Test ring" else DataProviders.contactName(this, ringingNumber)
        diag("Call state $prev -> $state ($source)${if (ringingNumber.isNotBlank()) " $ringingNumber" else ""}${if (reason.isNotBlank()) " · $reason" else ""}")
        broadcast(msg("call_state", "state" to state, "number" to ringingNumber, "name" to name,
            "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName, "reason" to reason,
            "muted" to muted, "heldNumber" to heldNumber,
            "suppressed" to (suppressedRing && (state == "ringing" || state == "missed"))))
        when (state) {
            "ringing" -> { preArmShizuku("ringing, before answer/active")
                Handler(Looper.getMainLooper()).postDelayed({
                if (lastEmittedState == "ringing") {
                    diag("Re-broadcasting ringing (still ringing)")
                    broadcast(msg("call_state", "state" to "ringing", "number" to ringingNumber,
                        "name" to DataProviders.contactName(this, ringingNumber),
                        "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName,
                        "suppressed" to suppressedRing))
                }
            }, 6000) }
            "dialing" -> preArmShizuku("dialing, before active")
            "active" -> { audit("Call active (answered) owner=${callOwnerName.ifBlank { "S8/unknown" }} number=$ringingNumber"); val wasRunning = audio?.running == true; startAudio(); if (wasRunning && Prefs.audioMode(this) != "shizuku") audio?.onCallActive() else audio?.callActive = true; applyCallPrivacy("ACTIVE"); diag("Audio at ACTIVE: capture=${audio?.captureSourceUsed} owner=${callOwnerId ?: "none"}")
                // v1.5.0 recording: only when the toggle is ON.
                if (Prefs.recordingEnabled(this) && recorder?.recording != true) {
                    if (recorder == null) recorder = CallRecorder(this) { diag(it) }
                    recorder?.start(ringingNumber)
                    wireRecorderTaps()
                    broadcastStatus()
                } }
            "holding" -> diag("Call on HOLD (far side hears hold tone); audio stays up for resume")
            "ended", "missed" -> {
                audit("Call $state number=$ringingNumber${if (reason.isNotBlank()) " $reason" else ""}")
                // v1.5.0 shop mode: missed customer joins call-back queue.
                if (state == "missed" && ringingNumber.isNotBlank() &&
                    ringingNumber != "TEST" && !Prefs.isBlocked(this, ringingNumber)) {
                    val q = Rules.shopAdd(Prefs.shopQueue(this), ringingNumber,
                        DataProviders.contactName(this, ringingNumber),
                        System.currentTimeMillis())
                    Prefs.setShopQueue(this, q)
                    diag("Shop mode: missed $ringingNumber queued for call-back (${q.count { !it.done }} open)")
                    broadcastShop()
                }
                recorder?.stop()?.let { f ->
                    broadcast(msg("recording_saved", "name" to f.name,
                        "size" to f.length(), "number" to ringingNumber)) }
                if (Prefs.audioMode(this) == "shizuku") audio?.onCallEndedKeepPrearm() else audio?.stop()
                ringingNumber = ""; callOwnerId = null; callOwnerName = ""
                muted = false; heldNumber = ""; waitingNumberGw = ""
                // v1.6.3: physically undo mute so a call ended while
                // muted cannot poison the next call's uplink.
                try { CallService.instance?.setTelecomMuted(false) } catch (e: Exception) { }
                try { getSystemService(AudioManager::class.java).isMicrophoneMute = false } catch (e: Exception) { }
                suppressedRing = false
                wasRinging = false; wasActive = false
                if (ControlLock.isTemporarilyUnlocked(this)) {
                    ControlLock.relock(); diag("Call controls re-locked (call ended)")
                }
                broadcastStatus()
            }
        }
    }
    private fun terminalState() = if (wasRinging && !wasActive) "missed" else "ended"
    fun onTelecomCallState(call: Call, state: Int) {
        // Held/waiting calls must never overwrite the live call's state
        // or number (v1.5.0 swap). Their removal is handled separately.
        if (CallService.currentCall != null && call !== CallService.currentCall) {
            diag("Telecom ${CallService.stateName(state)} for non-current call " +
                "(held/waiting) — live call untouched")
            return
        }
        val number = call.details?.handle?.schemeSpecificPart ?: ""
        if (number.isNotBlank()) ringingNumber = number
        diag("Telecom call ${CallService.stateName(state)}${if (number.isNotBlank()) " $number" else ""}")
        if (ringingNumber.isNotBlank() && Prefs.isBlocked(this, ringingNumber)) return
        when (state) {
            Call.STATE_RINGING -> emitCallState("ringing", "telecom")
            Call.STATE_ACTIVE -> {
                // v1.6.3 OFFHOOK race: broadcast/listener may emit
                // "active" before the 600ms post-answer timer, so the
                // transition handler fresh-starts capture pre-ACTIVE and
                // dedupe then swallows telecom ACTIVE — onCallActive
                // restart never ran (incoming only; outgoing pre-starts
                // audio so it always restarted). Guarantee it once.
                val alreadyActive = lastEmittedState == "active"
                emitCallState("active", "telecom")
                if (!telecomRestartDone) {
                    telecomRestartDone = true
                    if (alreadyActive) {
                        diag("Telecom ACTIVE after early OFFHOOK — restarting capture+playback")
                        if (audio?.running == true) audio?.onCallActive() else startAudio()
                    }
                }
            }
            Call.STATE_HOLDING -> emitCallState("holding", "telecom")
            Call.STATE_DIALING -> emitCallState("dialing", "telecom")
            Call.STATE_DISCONNECTING, Call.STATE_DISCONNECTED ->
                emitCallState(terminalState(), "telecom",
                    CallService.disconnectCauseText(call))
            // NEW/CONNECTING: direction unknown on API 28, wait for a
            // definite state instead of guessing dialing vs ringing.
        }
    }
    fun onTelecomCallRemoved(call: Call? = null) {
        val cause = call?.let { CallService.disconnectCauseText(it) } ?: ""
        diag("Telecom call removed (last emitted: $lastEmittedState) $cause")
        emitCallState(terminalState(), "telecom-removed", cause)
    }
    /** Blocked caller auto-rejected: clear any ring already shown. */
    fun onBlockedCallRejected(number: String) {
        diag("Blocked caller $number rejected — clearing ring on clients")
        if (lastEmittedState == "ringing")
            emitCallState("missed", "block-list", "blocked number auto-rejected")
        ringingNumber = ""
    }
    /** Current call snapshot for a (re)connecting client. */
    fun sendCallSnapshot(reply: (String) -> Unit) {
        // Mid-call reconnect recovery: capture keeps running on the S8
        // while a client is away; on re-auth the snapshot + fresh audio
        // frames resume the call on the iPhone without redialling.
        if (lastEmittedState == "active" && audio?.running != true) startAudio()
        if (lastEmittedState in listOf("ringing", "active", "dialing", "holding")) {
            diag("Sending call snapshot ($lastEmittedState) to reconnecting client")
            reply(msg("call_state", "state" to lastEmittedState, "number" to ringingNumber,
                "name" to DataProviders.contactName(this, ringingNumber),
                "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName,
                "muted" to muted, "heldNumber" to heldNumber,
                "suppressed" to suppressedRing))
        }
    }
    // Local buttons on the gateway screen. Gated by the control lock:
    // while locked, an S8 tap can never answer/reject/end the call.
    // (iPhone commands go through answer()/hangup() directly, ungated.)
    fun localAnswer() {
        if (ControlLock.isLocked(this)) {
            diag("LOCKED: Answer tapped on S8 but call controls are locked — ignored (PIN required)")
            return
        }
        answer("", "S8 gateway") { }
    }
    fun localHangup() {
        if (ControlLock.isLocked(this)) {
            diag("LOCKED: End/Reject tapped on S8 but call controls are locked — ignored (PIN required)")
            return
        }
        hangup("") { }
    }
    // v2 encrypted sessions. Local: one per socket. Internet: one per
    // device id (relay forwards addressed ciphertext envelopes).
    private val sessionsByConn = ConcurrentHashMap<WebSocket, SimSession>()
    private val sessionsByDevice = ConcurrentHashMap<String, SimSession>()
    private data class Pending(val gwSalt: ByteArray, val nonce: String, val at: Long,
                               val clientSalt: ByteArray? = null)
    private val pendingLocal = ConcurrentHashMap<WebSocket, Pending>()
    private val pendingRelay = ConcurrentHashMap<String, Pending>()
    fun allSessions(): List<SimSession> =
        (sessionsByConn.values + sessionsByDevice.values).distinct()
    private fun sessionReply(session: SimSession): (String) -> Unit = { text ->
        synchronized(session.sendLock) {
            try {
                val env = session.encryptText(text)
                if (session.transport == "local") {
                    sessionsByConn.entries.firstOrNull { it.value === session }?.key?.send(env)
                } else if (relayAuthed) {
                    relayClient?.send(env)
                } else {
                    // No live path; frame dropped, reconnect will resume.
                }
            } catch (e: Exception) { }
        }
    }
    // Multi-device: many clients paired at once (XS + 15 Pro + ...).
    data class Device(val id: String, @Volatile var name: String, val transport: String,
                      @Volatile var online: Boolean, @Volatile var lastSeen: Long, val conn: WebSocket?)
    private val devices = ConcurrentHashMap<String, Device>()
    private val connDevice = ConcurrentHashMap<WebSocket, String>()
        @Volatile private var callOwnerId: String? = null
    @Volatile private var callOwnerName: String = ""
    // v1.5.0 calling state
    @Volatile var muted = false
    @Volatile private var heldNumber = ""
    @Volatile private var waitingNumberGw = ""
    @Volatile private var suppressedRing = false
    private var recorder: CallRecorder? = null
    private var batteryAlertArmed = true
    private var signalBadStreak = 0
    private var signalAlerted = false
    private var hadSignal = false
    // One-line summary for the floating status pill on the gateway screen.
    fun pillSummary(): String {
        val online = devices.values.count { it.online }
        val call = callStatusLine()
        return if (callStateName() != "idle") "● $call"
            else "● Gateway running · $online client${if (online == 1) "" else "s"} online" +
                if (relayAuthed) " · internet relay" else " · Wi-Fi"
    }
    fun deviceSummary(): String =
        if (devices.isEmpty()) "No clients paired yet"
        else devices.values.sortedBy { it.name }.joinToString("\n") {
            "${if (it.online) "●" else "○"} ${it.name} (${it.transport})" }
    private fun devicesJson(): JSONArray {
        val arr = JSONArray()
        devices.values.sortedBy { it.name }.forEach {
            arr.put(JSONObject().put("id", it.id).put("name", it.name)
                .put("transport", it.transport).put("online", it.online))
        }
        return arr
    }
    private fun registerDevice(id: String, name: String, transport: String, conn: WebSocket?) {
        if (id.isBlank()) return
        val cleanName = name.ifBlank { "iPhone" }
        devices[id] = Device(id, cleanName, transport, true, System.currentTimeMillis(), conn)
        Prefs.rememberDevice(this, id, cleanName)
        if (conn != null) connDevice[conn] = id
        broadcastStatus()
    }
    private var server: WebSocketServer? = null
    private var relayClient: WebSocketClient? = null
    @Volatile var relayAuthed = false
    private var audio: AudioBridge? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var lastCallState = TelephonyManager.CALL_STATE_IDLE
    private var ringingNumber = ""

    override fun onBind(intent: Intent?) = null
    override fun onCreate() {
        super.onCreate(); instance = this
        // Crash guard: record (never swallow silently) then delegate.
        try {
            val prev = Thread.getDefaultUncaughtExceptionHandler()
            Thread.setDefaultUncaughtExceptionHandler { t, e ->
                try { Prefs.get(this).edit().putString("lastCrash",
                    "${java.util.Date()} ${t.name}: ${e.javaClass.simpleName} ${e.message}").apply()
                    val frames = e.stackTrace.take(6).joinToString(" <- ") {
                        "${it.className.substringAfterLast('.')}.${it.methodName}:${it.lineNumber}" }
                    Prefs.audit(this, "Crash recorded: ${e.javaClass.simpleName} ${e.message} at $frames")
                } catch (_: Exception) { }
                prev?.uncaughtException(t, e)
            }
            Prefs.get(this).getString("lastCrash", null)?.let {
                Prefs.get(this).edit().remove("lastCrash").apply()
                Handler(Looper.getMainLooper()).postDelayed(
                    { diag("Previous crash recorded: $it") }, 3000)
            }
        } catch (e: Exception) { }
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("gw", "SIM Relay Gateway", NotificationManager.IMPORTANCE_LOW))
        val notif = Notification.Builder(this, "gw").setContentTitle("SIM Relay Gateway running")
            .setContentText("Tap to open — pairing code is on the gateway screen")
            .setSmallIcon(android.R.drawable.stat_sys_phone_call).build()
        try { startForeground(1, notif) } catch (e: Throwable) {
            diag("startForeground failed (app stays open): ${e.javaClass.simpleName} ${e.message}") }
        try {
            val pm = getSystemService(PowerManager::class.java)
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "simrelay:gw").apply { acquire() }
        } catch (e: Throwable) { diag("WakeLock failed: ${e.javaClass.simpleName} ${e.message}") }
        // Push health updates when battery % / charging changes.
        var lastBattery = -2; var lastCharging = false
        registerReceiver(object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                val b = batteryPercent(); val ch = isCharging()
                if (b != lastBattery || ch != lastCharging) {
                    lastBattery = b; lastCharging = ch; broadcastStatus(); checkAlerts()
                }
            }
        }, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        try { startLocalServer() } catch (e: Throwable) { diag("Local server start failed: ${e.message}") }
        try { connectRelay() } catch (e: Throwable) { diag("Relay connect failed: ${e.message}") }
        try { listenCalls() } catch (e: Throwable) { diag("Call listener failed: ${e.message}") }
        Handler(Looper.getMainLooper()).postDelayed({
            checkScheduledSms(); checkMms(); checkAlerts() }, 8000)
        startWatchdog()
        diag("Gateway started · defaultDialer=${isDefaultDialer()} readPhoneState=${hasPerm(Manifest.permission.READ_PHONE_STATE)} answer=${hasPerm(Manifest.permission.ANSWER_PHONE_CALLS)}")
        // Digit v1.7.17 opens-and-closes: do not bind Shizuku
        // UserService merely on app/gateway open. Pre-arm still
        // runs on ringing/dialing/manual Relay Audio ON.
        if (DigitAudio.autoPrearmOnGatewayStart(BuildConfig.DIGIT))
            Handler(Looper.getMainLooper()).postDelayed({ preArmShizuku("gateway start, idle") }, 2000)
        else diag("Digit safe-start: Shizuku pre-arm deferred until ringing/dialing/manual (app-open crash guard)")
        pendingPhoneState?.let { pendingPhoneState = null; onPhoneStateBroadcast(it.first, it.second) }
    }
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_STICKY
    override fun onDestroy() { instance = null; watchdogOn = false
        try { server?.stop() } catch (e: Exception) {}
        try { relayClient?.close() } catch (e: Exception) {}
        try { wakeLock?.release() } catch (e: Exception) {}
        super.onDestroy() }
    // ---- watchdog: relay/local/listener/wakelock self-heal ----
    @Volatile private var watchdogOn = false
    @Volatile private var localServerUp = false
    private fun startWatchdog() {
        if (watchdogOn) return; watchdogOn = true
        val h = Handler(Looper.getMainLooper())
        h.postDelayed(object : Runnable { override fun run() {
            if (!watchdogOn || instance == null) return
            try {
                if (!localServerUp) { diag("Watchdog: local server down — restarting"); startLocalServer() }
                val rc = relayClient
                if (Prefs.relayUrl(this@GatewayService).isNotBlank() &&
                    (rc == null || (!rc.isOpen && !rc.isClosing))) {
                    diag("Watchdog: internet relay socket dead — reconnecting")
                    connectRelay()
                }
                if (phoneListener == null) { diag("Watchdog: call listener missing — re-registering"); listenCalls() }
                checkAlerts(); checkScheduledSms(); checkMms()
                if (wakeLock?.isHeld != true) {
                    wakeLock = getSystemService(PowerManager::class.java)
                        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "simrelay:gw")
                        .apply { acquire() }
                    diag("Watchdog: wake lock re-acquired")
                }
            } catch (e: Exception) { diag("Watchdog error (ignored): ${e.message}") }
            h.postDelayed(this, 30_000)
        } }, 30_000)
    }
    fun batteryExempt(): Boolean = try {
        getSystemService(PowerManager::class.java)
            .isIgnoringBatteryOptimizations(packageName)
    } catch (e: Exception) { false }

    // ---------- transport (protocol v2, encrypted) ----------
    private fun upgradeErrorText() =
        "Gateway updated to SIM Relay v1.6.5 (encrypted protocol). " +
        "Update this iPhone app too — both sides must update, then re-pair by QR if asked."
    private fun startLocalServer() {
        try { server?.stop() } catch (e: Exception) { }
        server = object : WebSocketServer(InetSocketAddress(PORT)) {
            override fun onOpen(conn: WebSocket, hs: ClientHandshake) {
                val gwSalt = SimCrypto.randomBytes(16)
                val nonce = SimCrypto.b64(SimCrypto.randomBytes(16))
                pendingLocal[conn] = Pending(gwSalt, nonce, System.currentTimeMillis())
                try { conn.send(msg("hello2", "v" to SimCrypto.PROTO,
                    "gwSalt" to SimCrypto.b64(gwSalt), "nonce" to nonce,
                    "gwVersion" to BuildConfig.VERSION_NAME)) } catch (e: Exception) { }
                // Old (v1.3) client never answers hello2: tell it plainly
                // in a message type it already displays, never silently.
                Handler(Looper.getMainLooper()).postDelayed({
                    if (sessionsByConn[conn]?.authed != true && conn.isOpen) {
                        try { conn.send(msg("error", "message" to upgradeErrorText())) }
                        catch (e: Exception) { }
                    }
                }, 2500)
            }
            override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) {
                pendingLocal.remove(conn)
                sessionsByConn.remove(conn)?.let { sess ->
                    connDevice.remove(conn)?.let { devices[it]?.online = false }
                    diag("Client disconnected (${sess.deviceName}, local)")
                }
                broadcastStatus()
            }
            override fun onMessage(conn: WebSocket, message: String) =
                handleText(conn, message, viaRelay = false)
            override fun onMessage(conn: WebSocket, message: ByteBuffer) {
                val sess = sessionsByConn[conn] ?: return
                if (!sess.authed) return
                val parsed = SimSession.parseAudio(message.array()) ?: return
                if (parsed.first != sess.deviceId) return
                val frame = sess.decryptAudio(parsed.second, parsed.third) ?: return
                if (echoLoopback(sess, frame)) return
                // Privacy: uplink only from the owning handset. No
                // owner (e.g. answered on S8) = no handset audio.
                if (callOwnerId != null && sess.deviceId == callOwnerId) {
                    audioFramesRecv++; audio?.play(frame)
                } else if (++nonOwnerUplinkDropped == 1L) diag("Privacy: uplink frame from non-owner ${sess.deviceName} dropped (owner=${callOwnerId ?: "none"})")
            }
            override fun onError(conn: WebSocket?, ex: Exception) {
                diag("Local server error: ${ex.message}")
                if (conn == null) localServerUp = false
            }
            override fun onStart() { localServerUp = true }
        }.apply { isReuseAddr = true; setTcpNoDelay(true); start() }
    }
    @Volatile private var relayAttempt = 0
    @Volatile private var relayGen = 0
    fun connectRelay() {
        var base = Prefs.relayUrl(this).trim(); if (base.isBlank()) return
        // Normalize stored relay URL (https/bare host/stored path junk
        // from old configs broke internet only, local fine).
        if (base.startsWith("https://")) base = "wss://" + base.removePrefix("https://")
        if (base.startsWith("http://")) base = "ws://" + base.removePrefix("http://")
        if (!base.contains("://")) base = "wss://$base"
        base = try { val u = URI(base); "${u.scheme}://${u.host}" + if (u.port > 0) ":${u.port}" else "" } catch (e: Exception) { base.trimEnd('/') }
        val url = base + "/?room=" + Prefs.pairingCode(this) + "&role=gateway"
        val gen = ++relayGen
        try { relayClient?.close() } catch (e: Exception) { }
        relayClient = object : WebSocketClient(URI(url)) {
            override fun onOpen(hs: ServerHandshake) {
                relayAuthed = true; relayAttempt = 0
                diag("Internet relay connected (encrypted protocol v2)")
                broadcastStatus()
                // App-level keepalive: worker replies sr_pong; protocol
                // ping under Cloudflare hibernation may go unanswered
                // and connectionLostTimeout then reconnect-cycles.
                val h = Handler(Looper.getMainLooper())
                h.postDelayed(object : Runnable {
                    override fun run() {
                        if (gen != relayGen || !relayAuthed) return
                        try { relayClient?.send("{\"type\":\"sr_ping\"}") } catch (e: Exception) { }
                        h.postDelayed(this, 15_000)
                    }
                }, 15_000)
            }
            override fun onMessage(message: String) =
                handleText(null, message, viaRelay = true)
            override fun onMessage(message: ByteBuffer) {
                val parsed = SimSession.parseAudio(message.array()) ?: return
                val sess = sessionsByDevice[parsed.first] ?: return
                if (!sess.authed) return
                val frame = sess.decryptAudio(parsed.second, parsed.third) ?: return
                if (echoLoopback(sess, frame)) return
                // Privacy: uplink only from the owning handset. No
                // owner (e.g. answered on S8) = no handset audio.
                if (callOwnerId != null && sess.deviceId == callOwnerId) {
                    audioFramesRecv++; audio?.play(frame)
                } else if (++nonOwnerUplinkDropped == 1L) diag("Privacy: uplink frame from non-owner ${sess.deviceName} dropped (owner=${callOwnerId ?: "none"})")
            }
            override fun onClose(code: Int, reason: String, remote: Boolean) {
                if (gen != relayGen) return
                relayAuthed = false
                devices.values.filter { it.transport == "internet" }
                    .forEach { it.online = false }
                // Exponential backoff + jitter (1s -> 30s cap). Mid-call
                // the SIM call itself is unaffected; audio resumes on
                // re-auth via the call snapshot.
                val delay = if (code == 1012) 30000L else Backoff.delayMs(relayAttempt++, Math.random())
                if (code == 1012) diag("Internet relay replaced by ANOTHER gateway with the same pairing code (1012) — only one gateway per code; retry in 30s so they do not fight")
                diag("Internet relay closed ($code) — reconnecting in ${delay / 1000}s (attempt $relayAttempt)")
                Handler(Looper.getMainLooper()).postDelayed(
                    { if (instance != null && gen == relayGen) connectRelay() }, delay)
            }
            override fun onError(ex: Exception) {
                diag("Internet relay error: ${ex.message}")
            }
        }.apply { setTcpNoDelay(true); setConnectionLostTimeout(30); connect() }
    }
    /** Broadcast plaintext JSON, encrypted per authed session. */
    fun broadcast(text: String) {
        for (sess in allSessions()) {
            if (!sess.authed) continue
            try { sessionReply(sess)(text) } catch (e: Exception) { }
        }
    }
    @Volatile private var audioFramesSent = 0L
    @Volatile private var audioFramesRecv = 0L
    @Volatile private var nonOwnerDownlinkSkipped = 0L
    @Volatile private var nonOwnerUplinkDropped = 0L
    @Volatile private var audioPathName = "none" // single session downlink sent on
    private fun broadcastAudio(frame: ByteArray) {
        // Privacy: downlink ONLY to the call-owning device, encrypted
        // with that device's session key. No owner = sent to nobody
        // (previously owner==null broadcast to every client).
        val owner = callOwnerId
        if (owner == null) {
            if (++nonOwnerDownlinkSkipped == 1L) diag("Privacy: downlink frame with no call owner — sent to nobody")
            return
        }
        // ONE session only (v1.7.12): local preferred over internet
        // relay. Same frame on both paths duplicates voice on XS
        // (broken/delayed, then backlog-cap silence in v1.6.25).
        val ownerSessions = allSessions().filter { it.authed && it.deviceId == owner }
        val sess = ownerSessions.firstOrNull { it.transport == "local" } ?: ownerSessions.firstOrNull()
        if (sess == null) { audioPathName = "none"; nonOwnerDownlinkSkipped++; return }
        audioPathName = when (sess.transport) { "local" -> "local"; else -> "internet-relay" }
        audioFramesSent++
        synchronized(sess.sendLock) {
            try {
                val env = sess.encryptAudio(frame)
                if (sess.transport == "local") {
                    sessionsByConn.entries.firstOrNull { it.value === sess }?.key?.send(env)
                } else if (relayAuthed) {
                    relayClient?.send(env)
                } else { }
            } catch (e: Exception) { }
        }
    }
    /** Rotate pairing code+secret: every session dies, clients must
     *  re-pair (QR). Relay room changes with the new code. */
    fun rotatePairing() {
        val plain = msg("error", "message" to
            "Pairing was rotated on the gateway. Scan the new QR code on the S8 to re-pair.")
        for (conn in sessionsByConn.keys) try { conn.send(plain); conn.close() } catch (e: Exception) { }
        if (relayAuthed) try { relayClient?.send(plain) } catch (e: Exception) { }
        sessionsByConn.clear(); sessionsByDevice.clear()
        pendingLocal.clear(); pendingRelay.clear()
        devices.values.forEach { it.online = false }
        Prefs.rotatePairing(this)
        audit("Pairing code ROTATED — old code invalidated, all clients must re-pair")
        relayAttempt = 0; connectRelay()
    }
    /** Revoke (or un-revoke) one device; live session is cut at once. */
    fun setDeviceRevoked(id: String, revoked: Boolean, by: String) {
        Prefs.setRevoked(this, id, revoked)
        if (revoked) {
            sessionsByDevice.remove(id)
            sessionsByConn.entries.filter { it.value.deviceId == id }
                .forEach { try { it.key.close() } catch (e: Exception) { }
                    sessionsByConn.remove(it.key) }
            devices[id]?.online = false
        }
        audit("Device $id ${if (revoked) "REVOKED" else "un-revoked"} by $by")
        broadcastStatus()
    }
    /** Root-cause Doctor, same shape on Android gateway, iPhone 7
     *  gateway and XS: every leg named OK/CULPRIT with the next
     *  step, so one paste settles which leg is dead instead of
     *  guessing. Legs: link, owner, capture (down), uplink (up),
     *  privacy route, Shizuku, permissions/default-dialer. */
    fun doctorReport(): String {
        val mode = Prefs.audioMode(this)
        val online = devices.values.count { it.online }
        val culprits = mutableListOf<String>()
        val lines = mutableListOf<String>()
        fun leg(ok: Boolean, name: String, detail: String, fix: String = "") {
            lines.add("${if (ok) "OK  " else "BAD "} [$name] $detail")
            if (!ok) culprits.add("$name: $fix")
        }
        leg(online > 0, "link", "clientsOnline=$online relay=$relayAuthed state=$lastEmittedState",
            "no handset connected — check pairing/Wi-Fi/relay first, audio tests mean nothing while link is down")
        leg(lastEmittedState != "active" || callOwnerId != null, "owner",
            "owner=${callOwnerName.ifBlank { "none" }} state=$lastEmittedState",
            "call active with no owner — downlink is sent to nobody by privacy design; answer/dial from the XS")
        val a = audio
        val captured = a?.framesCaptured ?: 0
        val heard = a?.heardSoundEver ?: false
        leg(lastEmittedState != "active" || captured > 0, "capture-frames",
            "captured=$captured source=${a?.captureSourceUsed ?: "none"} mode=$mode",
            "no capture frames in ACTIVE — capture leg dead (Shizuku taps / source creation), see DOCTOR Shizuku lines")
        leg(lastEmittedState != "active" || heard, "capture-voice",
            "heard=$heard peakRecent=${a?.downPeakRecent ?: 0} silent=${a?.silentFrames ?: 0}",
            "frames flow but all silent — wrong/muted tap; multi-tap selection should switch" +
            if (BuildConfig.DIGIT) ", Digit recovery rebuilds taps in-call (8k/wide sets) and suspends silent-route — check DOCTOR Digit recovery lines" else ", check per-tap peaks")
        leg(lastEmittedState != "active" || (a?.framesPlayed ?: 0) > 0, "uplink",
            "played=${a?.framesPlayed ?: 0} recv=$audioFramesRecv sent=$audioFramesSent route=${a?.uplinkRoute ?: "none"}",
            "XS mic frames not played on gateway — uplink leg (owner/track), not capture")
        if (mode == "shizuku" && lastEmittedState == "active")
            leg((a?.uplinkRoute ?: "none") != "none", "uplink-inject",
                "route=${a?.uplinkRoute ?: "none"}" +
                    if ((a?.uplinkRoute ?: "") == "earpiece-acoustic")
                        " (acoustic fallback, NOT private, mic LIVE)" else "",
                "no telephony-TX and no acoustic uplink route on this phone — XS mic cannot reach far side; send Doctor diag (outputs list)")
        if (mode == "shizuku")
            leg(ShizukuCapture.ready(), "shizuku", ShizukuCapture.status(),
                "start Shizuku via computer/adb on Android 8.1 (wireless debugging on newer) and grant permission, then Capture Test")
        if (mode == "shizuku" && lastEmittedState == "active")
            leg(a?.silenceProof == true, "gateway-silence",
                a?.silenceDetail ?: "silence=not-applied",
                if (a?.silenceSuspended == true)
                    "gateway silence suspended for voice (Digit capture/acoustic uplink leg) — not private until far voice heard + telephony-TX; fix capture/uplink legs first"
                else "Gateway still audible leg: need voiceVol=minVol + speakerphone=false + (telecomSilent=true WIRED_HEADSET/BT route, or shellSilent=true forceUse/masterMute); layers[...] in Doctor line names each layer rc/error — send this Doctor line")
        leg(true, "audio-path", "downlink sent on ONE session only: $audioPathName sent=$audioFramesSent (local preferred; duplicate local+relay = broken voice; AGC gain>=1 never attenuates)")
        leg(isDefaultDialer(), "default-dialer", "defaultDialer=${isDefaultDialer()}",
            "set SIM Relay as default phone app — Android silently refuses answer/end/route otherwise")
        leg(hasPerm(Manifest.permission.RECORD_AUDIO), "mic-permission",
            "recordAudio=${hasPerm(Manifest.permission.RECORD_AUDIO)}",
            "grant microphone permission in app settings")
        lines.add("audio: ${a?.doctorLine() ?: "not started"}")
        val verdict = if (culprits.isEmpty())
            "--- NO CULPRIT in gateway legs --- if XS still silent, culprit is XS playback/session leg: run Doctor on XS"
        else "--- CULPRITS FOUND (${culprits.size}) ---\n" +
            culprits.mapIndexed { i, c -> "${i + 1}. $c" }.joinToString("\n")
        return "=== DOCTOR VERDICT (Android gateway v${BuildConfig.VERSION_NAME}) ===\n" +
            lines.joinToString("\n") + "\n" + verdict
    }
    /** Diagnostics export text (no pairing code/secret inside). */
    fun diagnosticsExport(): String {
        // v1.6.5: recent diag lines FIRST-class in the export. The
        // old 80-line cap let audit/header noise push per-source
        // capture lines out before the user shared the log, so a
        // capture=0 report arrived with no capture evidence at all.
        val log = synchronized(diagLog) { diagLog.take(300) }
        return "SIM Relay gateway diagnostics v${BuildConfig.VERSION_NAME}\n" +
            doctorReport() + "\n\n" +
            callControlSummary() +
            "\n\nDiagnostics (newest first, ${log.size} lines):\n" +
            log.joinToString("\n").ifBlank { "(empty)" } +
            "\n\nAudit log:\n" +
            Prefs.auditLog(this, 50).joinToString("\n").ifBlank { "(empty)" }
    }
    fun broadcastStatus() = broadcast(msg("status", "sim" to simInfo(), "relay" to relayAuthed,
        "audioSource" to (audio?.captureSourceUsed ?: "none"), "audioMode" to Prefs.audioMode(this),
        "audioSent" to audioFramesSent, "audioPath" to audioPathName, "audioRecv" to audioFramesRecv,
        "audioPeak" to (audio?.lastPeak ?: 0), "audioSilent" to (audio?.silentFrames ?: 0),
        "audioCaptured" to (audio?.framesCaptured ?: 0), "audioPlayed" to (audio?.framesPlayed ?: 0),
        "audioDroppedUplink" to (audio?.droppedUplink ?: 0), "audioCaptureGaps" to (audio?.captureGaps ?: 0),
        "audioHeard" to (audio?.heardSoundEver ?: false), "audioPeakRecent" to (audio?.downPeakRecent ?: 0), "shizukuStatus" to if (Prefs.audioMode(this) == "shizuku") ShizukuCapture.status() else "", "audioRunning" to (audio?.running ?: false),
        "nonOwnerDownlinkSkipped" to nonOwnerDownlinkSkipped, "nonOwnerUplinkDropped" to nonOwnerUplinkDropped,
        "devices" to devicesJson(), "callOwnerId" to (callOwnerId ?: ""), "callOwnerName" to callOwnerName,
        "defaultDialer" to isDefaultDialer(),
        "answerPermission" to hasPerm(Manifest.permission.ANSWER_PHONE_CALLS),
        // Extra fields; older clients ignore them (protocol stays compatible).
        "lockEnabled" to Prefs.lockEnabled(this),
        "callControlsLocked" to ControlLock.isLocked(this),
        "pinSet" to Prefs.hasPin(this),
        // Gateway health for the iPhone Settings screen.
        "battery" to batteryPercent(), "charging" to isCharging(),
        "signalLevel" to signalLevel(),
        "blocked" to JSONArray(Prefs.blockedNumbers(this)),
        "callState" to lastEmittedState, "callNumber" to ringingNumber,
        // v1.4.0 health checklist + security state for the iPhone.
        "proto" to SimCrypto.PROTO, "gwVersion" to BuildConfig.VERSION_NAME,
        "batteryExempt" to batteryExempt(),
        "permSms" to hasPerm(Manifest.permission.RECEIVE_SMS),
        "permContacts" to hasPerm(Manifest.permission.READ_CONTACTS),
        "permCallLog" to hasPerm(Manifest.permission.READ_CALL_LOG),
        "permMic" to hasPerm(Manifest.permission.RECORD_AUDIO),
        "permCall" to hasPerm(Manifest.permission.CALL_PHONE),
        "permPhoneState" to hasPerm(Manifest.permission.READ_PHONE_STATE),
        "detectionListener" to (phoneListener != null),
        "detectionTelecom" to (CallService.instance != null),
        "relayConnected" to relayAuthed,
        "revoked" to JSONArray(Prefs.revokedDevices(this).toList()),
        "audit" to JSONArray(Prefs.auditLog(this, 30)),
        // v1.5.0: smart rules, shop queue, scheduled SMS, recording,
        // dual-SIM slots, mute/hold state. Older clients ignore these.
        "rules" to Prefs.rulesJson(this),
        "silentNow" to silentNow(),
        "shopQueue" to shopQueueJson(),
        "scheduledSms" to Prefs.scheduledSms(this),
        "recordingEnabled" to Prefs.recordingEnabled(this),
        "recordingNow" to (recorder?.recording == true),
        "recordings" to recordingsJson(),
        "simSlots" to simSlotsJson(),
        "selectedSubId" to Prefs.selectedSubId(this),
        "muted" to muted, "heldNumber" to heldNumber))
    fun recordingsJson(): JSONArray {
        val arr = JSONArray()
        try {
            if (recorder == null) recorder = CallRecorder(this) { diag(it) }
            recorder?.list()?.take(20)?.forEach { f -> arr.put(JSONObject()
                .put("name", f.name).put("size", f.length())
                .put("date", f.lastModified())) }
        } catch (e: Exception) { }
        return arr
    }
    /** Dual-SIM slots as Android exposes them (READ_PHONE_STATE).
     *  Display always; selection applies to dial/SMS best-effort. */
    fun simSlotsJson(): JSONArray {
        val arr = JSONArray()
        try {
            val sm = getSystemService(android.telephony.SubscriptionManager::class.java)
            val list = sm?.activeSubscriptionInfoList ?: emptyList()
            for (info in list) {
                arr.put(JSONObject()
                    .put("subId", info.subscriptionId)
                    .put("slot", info.simSlotIndex + 1)
                    .put("carrier", info.carrierName?.toString() ?: "")
                    .put("displayName", info.displayName?.toString() ?: "")
                    .put("number", try { info.number ?: "" } catch (e: Exception) { "" }))
            }
        } catch (e: Exception) { diag("SIM slots unreadable: ${e.message}") }
        return arr
    }
    private fun wireRecorderTaps() {
        val rec = recorder ?: return
        audio?.recordDown = { frame -> rec.onDownlink(frame) }
        audio?.recordUp = { frame -> rec.onUplink(frame) }
    }
    /** Low-battery (<20%, not charging) + signal-loss alerts to iPhones. */
    fun checkAlerts() {
        try {
            val (alert, armed) = Rules.batteryAlert(batteryPercent(), isCharging(), batteryAlertArmed)
            batteryAlertArmed = armed
            if (alert) {
                diag("ALERT: S8 battery ${batteryPercent()}% — plug in the gateway")
                broadcast(msg("alert", "kind" to "battery",
                    "title" to "Gateway battery low",
                    "body" to "S8 battery is ${batteryPercent()}% — plug in the gateway phone"))
            }
            val level = signalLevel()
            if (level > 0) hadSignal = true
            val (sAlert, streak, alerted) = Rules.signalAlert(level, hadSignal, signalBadStreak, signalAlerted)
            signalBadStreak = streak; signalAlerted = alerted
            if (sAlert) {
                diag("ALERT: S8 signal lost (level $level)")
                broadcast(msg("alert", "kind" to "signal",
                    "title" to "Gateway signal lost",
                    "body" to "The S8 has no mobile signal — calls/SMS on the SIM will not arrive"))
            }
        } catch (e: Exception) { }
    }
    /** Scheduled SMS due check (watchdog cadence, ~30s accuracy). */
    fun checkScheduledSms() {
        try {
            val arr = Prefs.scheduledSms(this)
            var changed = false
            val now = System.currentTimeMillis()
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                if (Rules.dueScheduled(o.optLong("at"), now, o.optBoolean("sent"))) {
                    o.put("sent", true); changed = true
                    diag("Scheduled SMS sending to ${o.optString("to")}")
                    audit("Scheduled SMS sent to ${o.optString("to")}")
                    sendSms(o.optString("to"), o.optString("body"), o.optString("id"))
                }
            }
            if (changed) {
                // Keep sent items visible briefly, cap the list.
                val kept = JSONArray()
                for (i in maxOf(0, arr.length() - 50) until arr.length()) kept.put(arr.get(i))
                Prefs.setScheduledSms(this, kept)
                broadcast(msg("scheduled_list", "items" to kept))
                broadcastStatus()
            }
        } catch (e: Exception) { diag("Scheduled SMS check failed: ${e.message}") }
    }
    /** MMS poll: provider fetch if exposed, else nothing to show —
     *  the reason is logged once so notify-only is explainable. */
    @Volatile private var mmsBaselineSet = false
    fun checkMms() {
        try {
            if (!mmsBaselineSet) {
                mmsBaselineSet = true
                if (Prefs.lastMmsId(this) < 0) {
                    val maxId = DataProviders.maxMmsId(this)
                    Prefs.setLastMmsId(this, maxId)
                    diag("MMS baseline set at id=$maxId (old MMS not replayed); provider " +
                        if (maxId > 0) "readable" else "empty/hidden — MMS will be notify-only if the carrier app hides it")
                    return
                }
            }
            var guard = 0
            while (guard++ < 5) {
                val mms = DataProviders.newestMms(this, Prefs.lastMmsId(this)) ?: break
                Prefs.setLastMmsId(this, mms.optLong("mmsId"))
                diag("MMS received from ${mms.optString("address")} " +
                    "(text=${mms.optString("body").length} chars, image=${mms.optString("image").length} b64)")
                broadcast(msg("mms_in", "address" to mms.optString("address"),
                    "name" to mms.optString("name"), "subject" to mms.optString("subject"),
                    "body" to mms.optString("body"), "date" to mms.optLong("date"),
                    "image" to mms.optString("image")))
            }
        } catch (e: Exception) { diag("MMS check failed (ignored): ${e.message}") }
    }
    private fun batteryIntent(): Intent? = try {
        registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
    } catch (e: Exception) { null }
    private fun batteryPercent(): Int {
        val i = batteryIntent() ?: return -1
        val level = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1)
        val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, -1)
        return if (level >= 0 && scale > 0) level * 100 / scale else -1
    }
    private fun isCharging(): Boolean {
        val s = batteryIntent()?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        return s == BatteryManager.BATTERY_STATUS_CHARGING ||
            s == BatteryManager.BATTERY_STATUS_FULL
    }
    private fun signalLevel(): Int = try {
        // TelephonyManager.signalStrength needs API 28 (the S8 is API 28).
        if (Build.VERSION.SDK_INT >= 28)
            getSystemService(TelephonyManager::class.java).signalStrength?.level ?: -1
        else -1
    } catch (e: Exception) { -1 }
    fun onCallWaiting(number: String) {
        diag("Call waiting: second call from $number")
        waitingNumberGw = number
        maybeAutoReply(number, inCall = true) // busy auto-reply (rules)
        broadcast(msg("call_waiting", "number" to number,
            "name" to DataProviders.contactName(this, number),
            "canSwap" to (CallService.instance?.canHold(CallService.currentCall) == true)))
    }
    fun onCallWaitingEnded() { waitingNumberGw = ""; broadcast(msg("call_waiting_ended")) }
    private fun simInfo(): String = try {
        val tm = getSystemService(TelephonyManager::class.java)
        "${tm.networkOperatorName ?: "?"} · ${if (tm.simState == TelephonyManager.SIM_STATE_READY) "SIM ready" else "SIM state ${tm.simState}"}"
    } catch (e: Exception) { "unknown" }

    // ---------- commands ----------
    private fun handleText(conn: WebSocket?, text: String, viaRelay: Boolean) {
        try { handleTextInner(conn, text, viaRelay) }
        catch (e: Exception) { diag("Message handling error (ignored): ${e.javaClass.simpleName} ${e.message}") }
    }
    private fun plainReply(conn: WebSocket?, viaRelay: Boolean, text: String) {
        try { if (viaRelay) relayClient?.send(text) else conn?.send(text) }
        catch (e: Exception) { }
    }
    private fun handleTextInner(conn: WebSocket?, text: String, viaRelay: Boolean) {
        val o = try { JSONObject(text) } catch (e: Exception) { return }
        when (o.optString("type")) {
            "sr_pong", "sr_ping" -> return
            // Relay handshake step 1 (metadata only, no secrets): client
            // salt + device id. Gateway answers with its salt + nonce.
            "hello2" -> {
                if (!viaRelay) return
                val id = o.optString("d").ifBlank { o.optString("deviceId") }
                val name = o.optString("deviceName")
                if (id.isBlank()) return
                if (Prefs.isRevoked(this, id)) {
                    audit("Revoked device $id ($name) refused at handshake (internet)")
                    plainReply(conn, true, msg("error", "d" to id, "message" to
                        "This device was revoked on the gateway. Ask the gateway owner to un-revoke it, or re-pair."))
                    return
                }
                val clientSalt = try { SimCrypto.unb64(o.optString("clientSalt")) }
                    catch (e: Exception) { return }
                if (clientSalt.size != 16) return
                // IDEMPOTENT (internet fix 2026-12-26): XS resends
                // hello2 every 1.5s until ack; a new salt per resend
                // orphaned the client's keys and internet never
                // authed. Same device+clientSalt = same attempt,
                // resend the SAME ack.
                val existing = pendingRelay[id]
                val gwSalt: ByteArray
                val nonce: String
                if (existing != null && existing.clientSalt != null &&
                    existing.clientSalt.contentEquals(clientSalt)) {
                    gwSalt = existing.gwSalt; nonce = existing.nonce
                } else {
                    gwSalt = SimCrypto.randomBytes(16)
                    nonce = SimCrypto.b64(SimCrypto.randomBytes(16))
                    pendingRelay[id] = Pending(gwSalt, nonce,
                        System.currentTimeMillis(), clientSalt)
                }
                plainReply(conn, true, msg("hello2_ack", "v" to SimCrypto.PROTO,
                    "d" to id, "gwSalt" to SimCrypto.b64(gwSalt), "nonce" to nonce,
                    "gwVersion" to BuildConfig.VERSION_NAME))
            }
            // Local handshake step 2: client salt + device id, then the
            // first encrypted message (auth2) proves code+secret.
            "auth2_hello" -> {
                val id = o.optString("d").ifBlank { o.optString("deviceId") }
                val name = o.optString("deviceName")
                if (id.isBlank()) return
                if (Prefs.isRevoked(this, id)) {
                    audit("Revoked device $id ($name) refused at handshake (${if (viaRelay) "internet" else "local"})")
                    plainReply(conn, viaRelay, msg("error", "d" to id, "message" to
                        "This device was revoked on the gateway. Ask the gateway owner to un-revoke it, or re-pair."))
                    return
                }
                val clientSalt = try { SimCrypto.unb64(o.optString("clientSalt")) }
                    catch (e: Exception) { return }
                if (clientSalt.size != 16) return
                val pending = if (viaRelay) pendingRelay[id]
                    else conn?.let { pendingLocal[it] } ?: return
                if (pending == null) {
                    plainReply(conn, viaRelay, msg("error", "d" to id, "message" to
                        "Handshake expired — reconnecting."))
                    return
                }
                // Try strong (code+QR secret) first; if the client paired
                // manually with code only, its auth2 will not decrypt
                // under the strong key and we retry code-only, flagged.
                val strong = SimCrypto.deriveKeys(Prefs.pairingCode(this),
                    Prefs.pairingSecret(this), pending.gwSalt, clientSalt)
                val sess = SimSession(id, name.ifBlank { "iPhone" },
                    if (viaRelay) "internet" else "local", strong, pending.nonce)
                sess.strongPairing = true
                pendingFallback[id] = SimCrypto.deriveKeys(Prefs.pairingCode(this),
                    "", pending.gwSalt, clientSalt)
                if (viaRelay) sessionsByDevice[id] = sess
                else if (conn != null) sessionsByConn[conn] = sess
            }
            "enc" -> {
                val id = o.optString("d")
                val sess = if (viaRelay) sessionsByDevice[id]
                    else conn?.let { sessionsByConn[it] }
                if (sess == null || sess.deviceId != id) {
                    if (viaRelay && id.isNotBlank()) plainReply(conn, true,
                        msg("error", "d" to id, "message" to
                            "Gateway session restarted - reconnecting"))
                    return
                }
                var plain = sess.decryptText(o.optString("n"), o.optString("c"))
                if (plain == null && !sess.authed) {
                    // Maybe code-only pairing: swap in fallback keys once.
                    val fb = pendingFallback.remove(id)
                    if (fb != null) {
                        val retry = SimSession(id, sess.deviceName, sess.transport,
                            fb, sess.authNonce)
                        retry.strongPairing = false
                        if (viaRelay) sessionsByDevice[id] = retry
                        else if (conn != null) sessionsByConn[conn] = retry
                        plain = retry.decryptText(o.optString("n"), o.optString("c"))
                        if (plain != null) { handleEncrypted(retry, plain); return }
                    }
                }
                if (plain == null) {
                    diag("Encrypted message failed verification from ${sess.deviceName} — dropped")
                    return
                }
                handleEncrypted(sess, plain)
            }
            // Legacy plaintext protocol (v1.3 client): fail PLAINLY in a
            // message type the old app displays. Never silently ignore,
            // never execute plaintext commands.
            "auth", "hello", "dial", "answer", "reject", "hangup", "ping",
            "get_status", "send_sms", "dtmf" -> {
                diag("Old plaintext client refused (${o.optString("type")}) — upgrade message sent")
                plainReply(conn, viaRelay, msg("error", "message" to upgradeErrorText()))
            }
            else -> diag("Unknown plaintext message ignored: ${o.optString("type")}")
        }
    }
    private val pendingFallback = ConcurrentHashMap<String, SimCrypto.SessionKeys>()
    private fun handleEncrypted(sess: SimSession, plain: String) {
        val o = try { JSONObject(plain) } catch (e: Exception) { return }
        val reply = sessionReply(sess)
        if (!sess.authed) {
            if (o.optString("type") != "auth2") {
                reply(msg("error", "message" to "Not authenticated — reconnecting."))
                return
            }
            val expected = sha256(Prefs.pairingCode(this) + ":" + sess.authNonce)
            if (o.optString("token") != expected) {
                audit("Pairing FAILED for ${sess.deviceName} (${sess.transport}) — wrong code")
                reply(msg("auth_fail", "message" to
                    "Pairing failed — wrong code. Scan the QR on the S8 gateway."))
                return
            }
            sess.authed = true
            sess.deviceName = o.optString("deviceName").ifBlank { sess.deviceName }
            registerDevice(sess.deviceId, sess.deviceName, sess.transport,
                sessionsByConn.entries.firstOrNull { it.value === sess }?.key)
            audit("Paired/connected ${sess.deviceName} (${sess.transport}, " +
                if (sess.strongPairing) "QR-secret encryption)" else "CODE-ONLY pairing — scan QR for strong encryption)")
            reply(msg("auth_ok", "proto" to SimCrypto.PROTO,
                "strongPairing" to sess.strongPairing, "gwVersion" to BuildConfig.VERSION_NAME))
            broadcastStatus(); sendCallSnapshot(reply)
            return
        }
        handleCommand(reply, o, sess.deviceId, sess.deviceName)
    }
    private fun handleCommand(reply: (String) -> Unit, o: JSONObject, deviceId: String = "", deviceName: String = "") {
        when (o.optString("type")) {
            "ping" -> { reply(msg("pong")); Handler(Looper.getMainLooper()).post { broadcastStatus() } }
            "get_status" -> { broadcastStatus(); sendCallSnapshot(reply) }
            "get_contacts" -> reply(msg("contacts", "items" to DataProviders.contacts(this)))
            "get_call_log" -> reply(msg("call_log", "items" to DataProviders.callLog(this)))
            "get_sms" -> reply(msg("sms_list", "items" to DataProviders.smsThreads(this)))
            "send_sms" -> sendSms(o.optString("to"), o.optString("body"), o.optString("id"))
            "dial" -> dial(o.optString("number"), deviceId, deviceName, reply)
            "answer" -> answer(deviceId, deviceName, reply)
            "reject" -> reject(deviceId)
            "hangup" -> hangup(deviceId, reply)
            "dtmf" -> dtmf(o.optString("digit"))
            "audio_start" -> startAudio()
            "audio_stop" -> { audio?.stop(); broadcastStatus(); preArmShizuku("after audio_stop, idle") }
            "set_audio_mode" -> { Prefs.setAudioMode(this, o.optString("mode", "voicecall")); onAudioModeChanged(); broadcastStatus() }
            "test_ring" -> sendTestRing()
            "test_tone" -> sendTestTone()
            "test_loopback" -> armTestLoopback(deviceId)
            "reject_waiting" -> {
                if (CallService.instance?.rejectWaiting() == true) diag("Waiting call rejected from iPhone")
                else diag("Reject waiting: no waiting call")
            }
            // iPhone is the owner's trusted device (full call control), so it
            // may edit the block list; editing ON the S8 is behind the PIN.
            "block_number" -> {
                val n = o.optString("number").trim()
                if (n.isNotBlank()) { Prefs.addBlocked(this, n); diag("Blocked number added: $n") }
                broadcastStatus()
            }
            "unblock_number" -> {
                val n = o.optString("number").trim()
                Prefs.removeBlocked(this, n); diag("Blocked number removed: $n")
                broadcastStatus()
            }
            // Remote gateway lock toggle from the owner's iPhone.
            "set_lock" -> {
                val on = o.optBoolean("enabled", true)
                Prefs.setLockEnabled(this, on)
                if (on) ControlLock.relock()
                audit("Call-control lock turned ${if (on) "ON" else "OFF"} from iPhone ($deviceName)")
                broadcastStatus()
            }
            "revoke_device" -> {
                val id = o.optString("id")
                if (id.isNotBlank() && id != deviceId)
                    setDeviceRevoked(id, true, deviceName.ifBlank { "iPhone" })
                else if (id == deviceId)
                    reply(msg("error", "message" to "You cannot revoke this device from itself — revoke it on the S8 or another paired phone."))
            }
            "unrevoke_device" -> {
                val id = o.optString("id")
                if (id.isNotBlank()) setDeviceRevoked(id, false, deviceName.ifBlank { "iPhone" })
            }
            "get_diagnostics" -> reply(msg("diagnostics", "text" to diagnosticsExport()))
            "doctor" -> { val report = doctorReport(); diag(report.lineSequence().lastOrNull() ?: "doctor run")
                reply(msg("doctor_report", "text" to report)) }
            // ---- v1.5.0 calling ----
            "hold_call" -> {
                if (CallService.instance?.hold() == true) {
                    audit("Call put on HOLD from $deviceName")
                } else reply(msg("error", "message" to
                    "Hold not available on this call (carrier/call does not allow hold, or gateway is not default phone app)"))
            }
            "unhold_call" -> {
                if (CallService.instance?.unhold() == true) {
                    audit("Call RESUMED from hold by $deviceName")
                } else reply(msg("error", "message" to "Resume failed — call is not on hold"))
            }
            "swap_call" -> {
                val waiting = waitingNumberGw
                val err = CallService.instance?.swap() ?: "gateway is not default phone app"
                if (err.isEmpty()) {
                    // Exchange live/held numbers for the UI.
                    val oldLive = ringingNumber
                    if (waiting.isNotBlank()) {
                        heldNumber = oldLive; ringingNumber = waiting; waitingNumberGw = ""
                        broadcast(msg("call_waiting_ended"))
                    } else {
                        ringingNumber = heldNumber; heldNumber = oldLive
                    }
                    audit("Call SWAPPED by $deviceName (now $ringingNumber, held $heldNumber)")
                    lastEmittedState = "idle" // force fresh emit for swapped call
                    emitCallState("active", "swap")
                    broadcastStatus()
                } else reply(msg("error", "message" to "Swap not possible: $err"))
            }
            "set_mute" -> setMute(o.optBoolean("muted"), deviceName)
            // ---- v1.5.0 smart rules ----
            "set_rules" -> {
                val incoming = o.optJSONObject("rules") ?: JSONObject()
                val merged = Prefs.rulesJson(this)
                val keys = incoming.keys()
                while (keys.hasNext()) { val k = keys.next(); merged.put(k, incoming.get(k)) }
                // Caps: lists stay sane whatever a client sends.
                for (listKey in listOf("vip", "spamKeywords")) {
                    val a = merged.optJSONArray(listKey)
                    if (a != null && a.length() > 100) {
                        val capped = JSONArray()
                        for (i in 0 until 100) capped.put(a.get(i))
                        merged.put(listKey, capped)
                    }
                }
                Prefs.setRulesJson(this, merged)
                audit("Smart rules updated from $deviceName")
                diag("Smart rules updated: silent=${Prefs.ruleBool(this, "silentEnabled")} " +
                    "(${Prefs.ruleInt(this, "silentStartMin", 1320)}-${Prefs.ruleInt(this, "silentEndMin", 420)}) " +
                    "vip=${Prefs.ruleList(this, "vip").size} spamKw=${Prefs.ruleList(this, "spamKeywords").size} " +
                    "autoBusy=${Prefs.ruleBool(this, "autoReplyBusy")} autoSilent=${Prefs.ruleBool(this, "autoReplySilent")}")
                reply(msg("rules", "rules" to merged, "silentNow" to silentNow()))
                broadcastStatus()
            }
            "get_rules" -> reply(msg("rules", "rules" to Prefs.rulesJson(this),
                "silentNow" to silentNow()))
            // ---- v1.5.0 scheduled SMS ----
            "schedule_sms" -> {
                val to = o.optString("to").trim(); val body = o.optString("body")
                val at = o.optLong("at")
                if (to.isBlank() || body.isBlank() || at <= System.currentTimeMillis()) {
                    reply(msg("error", "message" to "Scheduled SMS needs a number, text and a future time"))
                } else {
                    val arr = Prefs.scheduledSms(this)
                    val id = o.optString("id").ifBlank { "sched-${System.currentTimeMillis()}" }
                    arr.put(JSONObject().put("id", id).put("to", to)
                        .put("body", body).put("at", at).put("sent", false))
                    Prefs.setScheduledSms(this, arr)
                    audit("SMS scheduled to $to at ${java.util.Date(at)} by $deviceName")
                    broadcast(msg("scheduled_list", "items" to arr))
                    broadcastStatus()
                }
            }
            "cancel_scheduled" -> {
                val id = o.optString("id")
                val arr = Prefs.scheduledSms(this); val kept = JSONArray()
                for (i in 0 until arr.length()) {
                    val e = arr.getJSONObject(i)
                    if (e.optString("id") != id) kept.put(e)
                }
                Prefs.setScheduledSms(this, kept)
                diag("Scheduled SMS cancelled: $id")
                broadcast(msg("scheduled_list", "items" to kept))
                broadcastStatus()
            }
            "get_scheduled" -> reply(msg("scheduled_list", "items" to Prefs.scheduledSms(this)))
            // ---- v1.5.0 shop mode ----
            "shop_done" -> {
                val id = o.optString("id")
                val q = Prefs.shopQueue(this).map {
                    if (it.id == id) it.copy(done = true) else it }
                Prefs.setShopQueue(this, q)
                diag("Shop call-back marked done: $id")
                broadcastShop(); broadcastStatus()
            }
            "shop_clear_done" -> {
                Prefs.setShopQueue(this, Prefs.shopQueue(this).filter { !it.done })
                broadcastShop(); broadcastStatus()
            }
            "get_shop" -> reply(msg("shop_queue", "items" to shopQueueJson()))
            // ---- v1.5.0 recording + SIM slot ----
            "set_recording" -> {
                val on = o.optBoolean("enabled")
                Prefs.setRecordingEnabled(this, on)
                audit("Call recording turned ${if (on) "ON" else "OFF"} from $deviceName")
                diag("Call recording ${if (on) "ON — next active call records to the S8 (consent note in both apps)" else "OFF"}")
                broadcastStatus()
            }
            "get_recordings" -> reply(msg("recordings", "items" to recordingsJson()))
            "set_sim_slot" -> {
                val subId = o.optInt("subId", -1)
                Prefs.setSelectedSubId(this, subId)
                audit("SIM slot selection set to subId=$subId by $deviceName")
                diag("Dial/SMS SIM selection: ${if (subId < 0) "default" else "subId $subId"}")
                broadcastStatus()
            }
        }
    }
    /** Gateway mute: telecom setMuted + drop iPhone uplink frames +
     *  AudioManager mic mute. Any one path alone can miss on Samsung. */
    fun setMute(on: Boolean, by: String) {
        muted = on
        audio?.uplinkMuted = on
        CallService.instance?.setTelecomMuted(on)
        try {
            val am = getSystemService(AudioManager::class.java)
            @Suppress("DEPRECATION") am.isMicrophoneMute = on
        } catch (e: Exception) { }
        audit("Call ${if (on) "MUTED" else "UNMUTED"} by $by")
        diag("Mute=$on (telecom + uplink-drop + mic-mute)")
        broadcast(msg("mute_state", "muted" to on))
        broadcastStatus()
    }
    fun onSmsReceived(address: String, body: String, date: Long) {
        val spam = Rules.spamMatch(body, Prefs.ruleList(this, "spamKeywords")) != null
        if (spam) diag("SMS from $address filed to Spam folder (keyword match)")
        broadcast(msg("sms_in", "address" to address, "body" to body, "date" to date,
            "name" to DataProviders.contactName(this, address), "spam" to spam))
        // Busy auto-reply also answers SMS senders while in a call
        // (never spam, never short codes — Rules.autoReply guards).
        if (!spam && lastEmittedState in listOf("active", "holding"))
            maybeAutoReply(address, inCall = true)
        else if (!spam && silentNow())
            maybeAutoReply(address, inCall = false)
    }
    private fun sendSms(to: String, body: String, id: String) {
        try {
            val sent = PendingIntent.getBroadcast(this, id.hashCode(),
                Intent("com.simrelay.SMS_SENT").putExtra("id", id), PendingIntent.FLAG_IMMUTABLE)
            val delivered = PendingIntent.getBroadcast(this, id.hashCode() + 1,
                Intent("com.simrelay.SMS_DELIVERED").putExtra("id", id), PendingIntent.FLAG_IMMUTABLE)
            registerReceiver(object : BroadcastReceiver() {
                override fun onReceive(c: Context, i: Intent) {
                    broadcast(msg("sms_status", "id" to i.getStringExtra("id"),
                        "status" to if (resultCode == Activity.RESULT_OK) "sent" else "failed"))
                    try { unregisterReceiver(this) } catch (e: Exception) { }
                }
            }, IntentFilter("com.simrelay.SMS_SENT"))
            @Suppress("DEPRECATION") val sm = try {
                val subId = Prefs.selectedSubId(this)
                if (subId >= 0) SmsManager.getSmsManagerForSubscriptionId(subId)
                else SmsManager.getDefault()
            } catch (e: Exception) { SmsManager.getDefault() }
            val parts = sm.divideMessage(body)
            if (parts.size > 1) sm.sendMultipartTextMessage(to, null, parts, null, null)
            else sm.sendTextMessage(to, null, body, sent, delivered)
            broadcast(msg("sms_status", "id" to id, "status" to "queued"))
        } catch (e: Exception) { broadcast(msg("sms_status", "id" to id, "status" to "failed: ${e.message}")) }
    }
    private fun claimCall(deviceId: String, deviceName: String): Boolean {
        if (callOwnerId == null || callOwnerId == deviceId || deviceId.isBlank()) {
            if (deviceId.isNotBlank()) { callOwnerId = deviceId; callOwnerName = deviceName.ifBlank { "iPhone" }
                audio?.relayOwner = true
                if (lastEmittedState == "active") applyCallPrivacy("owner claimed") }
            return true
        }
        return false
    }
    private fun dial(number: String, deviceId: String, deviceName: String, reply: (String) -> Unit) {
        if (number.isBlank()) return
        if (lastCallState != TelephonyManager.CALL_STATE_IDLE && !claimCall(deviceId, deviceName)) {
            reply(msg("call_state", "state" to "answered_elsewhere", "number" to ringingNumber,
                "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName)); return
        }
        claimCall(deviceId, deviceName)
        if (!hasPerm(Manifest.permission.CALL_PHONE)) {
            diag("Dial $number FAILED: CALL_PHONE permission not granted on S8")
            broadcast(msg("error", "message" to "Dial failed: phone permission not granted on S8 gateway")); return
        }
        try {
            diag("Dial $number requested by ${deviceName.ifBlank { deviceId }}")
            ringingNumber = number; wasRinging = false; wasActive = false
            val dialIntent = Intent(Intent.ACTION_CALL, Uri.parse("tel:$number"))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            // Dual-SIM: attach the selected SIM's phone account when
            // Android exposes a matching handle; else default SIM.
            try {
                val subId = Prefs.selectedSubId(this)
                if (subId >= 0) {
                    val tm = getSystemService(TelecomManager::class.java)
                    val handle = tm.callCapablePhoneAccounts.firstOrNull {
                        it.id.contains(subId.toString()) }
                    if (handle != null) {
                        dialIntent.putExtra(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle)
                        diag("Dialling via selected SIM subId=$subId (account ${handle.id})")
                    } else diag("Selected SIM subId=$subId has no matching phone account — dialling on default SIM")
                }
            } catch (e: Exception) { diag("SIM selection ignored: ${e.message}") }
            preArmShizuku("outgoing dial, before ACTION_CALL")
            startActivity(dialIntent)
            emitCallState("dialing", "dial-command")
            Handler(Looper.getMainLooper()).postDelayed({ startAudio() }, 600)
        } catch (e: Exception) { broadcast(msg("error", "message" to "Dial failed: ${e.message}")) }
    }
    /** Self-test: fake incoming ring to every client, isolating
     *  transport+client from SIM detection. Auto-missed after 20s. */

    /** v1.6.5 verification gate: 1kHz tone S8 -> iPhone bypassing
     *  AudioRecord entirely. Tone heard + captured=0 on a call =
     *  S8 cellular capture block, IP/iPhone RX intact. Tone silent =
     *  return path / iOS RX bug. Owner-only during a call; idle, all
     *  authed paired handsets (tone only, no call audio). */
    @Volatile private var loopbackDeviceId: String? = null
    @Volatile private var loopbackUntilMs = 0L
    private var loopbackCarry = ByteArray(0)
    /** XS send-tone loopback parity with iPhone 7 bridge: echo uplink
     *  straight back as downlink for 6s (idle test only). */
    fun armTestLoopback(deviceId: String) {
        loopbackDeviceId = deviceId
        loopbackUntilMs = System.currentTimeMillis() + 6000
        loopbackCarry = ByteArray(0)
        diag("TEST loopback armed for $deviceId")
    }
    private fun echoLoopback(sess: SimSession, frame: ByteArray): Boolean {
        if (loopbackDeviceId != sess.deviceId || System.currentTimeMillis() > loopbackUntilMs) return false
        var buf = loopbackCarry + frame
        while (buf.size >= 640) {
            val out = buf.copyOfRange(0, 640); buf = buf.copyOfRange(640, buf.size)
            synchronized(sess.sendLock) {
                try {
                    val env = sess.encryptAudio(out)
                    if (sess.transport == "local") {
                        sessionsByConn.entries.firstOrNull { it.value === sess }?.key?.send(env)
                    } else if (relayAuthed) { relayClient?.send(env) }
                    Unit
                } catch (e: Exception) { }
            }
        }
        loopbackCarry = buf
        return true
    }
    fun sendTestTone() {
        val owner = callOwnerId
        broadcast(msg("test_tone", "ownerId" to (owner ?: "")))
        diag("TEST TONE 1kHz sending to ${owner ?: "all paired handsets (idle)"} — bypasses AudioRecord capture")
        Thread {
            var sent = 0
            for (f in 0 until 100) { // 2s, 20ms frames, 16kHz PCM16
                val frame = ByteArray(640)
                for (i in 0 until 320) {
                    val t = (f * 320 + i) / 16000.0
                    val v = (kotlin.math.sin(2 * kotlin.math.PI * 1000 * t) * 8000).toInt()
                    frame[i * 2] = (v and 0xFF).toByte()
                    frame[i * 2 + 1] = ((v shr 8) and 0xFF).toByte()
                }
                for (sess in allSessions()) {
                    if (!sess.authed) continue
                    if (owner != null && sess.deviceId != owner) continue
                    synchronized(sess.sendLock) {
                        try {
                            val env = sess.encryptAudio(frame)
                            if (sess.transport == "local") {
                                sessionsByConn.entries.firstOrNull { it.value === sess }?.key?.send(env)
                            } else if (relayAuthed) { relayClient?.send(env) }
                            Unit
                        } catch (e: Exception) { }
                    }
                }
                sent++
                Thread.sleep(20)
            }
            diag("TEST TONE done: $sent frames sent")
        }.start()
    }
    fun sendTestRing() {
        if (lastEmittedState in listOf("ringing","active","dialing") && !testCallActive) {
            diag("Test ring skipped: real call in progress ($lastEmittedState)"); return }
        testCallActive = true; ringingNumber = "TEST"
        lastEmittedState = "idle" // force emit even if a prior test stuck
        diag("TEST RING sent to ${devices.values.count { it.online }} online client(s) — iPhone should ring 'Test ring'")
        emitCallState("ringing", "test-ring")
        Handler(Looper.getMainLooper()).postDelayed({
            if (testCallActive && lastEmittedState == "ringing") {
                diag("Test ring timed out (no answer) — sending missed")
                testCallActive = false; emitCallState("missed", "test-ring")
            } }, 20000)
    }
    private fun endTestCall(how: String) {
        diag("Test ring $how from iPhone — transport + client OK")
        testCallActive = false; emitCallState("ended", "test-ring")
    }
    private fun answer(deviceId: String, deviceName: String, reply: (String) -> Unit) {
        if (testCallActive) { claimCall(deviceId, deviceName); endTestCall("answered"); return }
        // First answer wins; other clients are told it was answered elsewhere.
        if (!claimCall(deviceId, deviceName)) {
            reply(msg("call_state", "state" to "answered_elsewhere", "number" to ringingNumber,
                "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName))
            return
        }
        audit("Answer tapped by ${deviceName.ifBlank { deviceId }}")
        diag("Answer requested by ${deviceName.ifBlank { deviceId }} at ${System.currentTimeMillis()} (state=${callStateName()}, defaultDialer=${isDefaultDialer()}, owner=${callOwnerId ?: "none"})")
        // Preferred: real Call object via InCallService (default phone app).
        // Audio capture starts AFTER the answer is issued: opening
        // VOICE_CALL capture on a still-ringing Samsung call is a
        // suspect in calls dying at answer time ("powered off").
        if (CallService.instance?.answer() == true) {
            diag("Answer sent via InCallService")
            Handler(Looper.getMainLooper()).postDelayed({ startAudio() }, 600)
            return
        }
        // Fallback: acceptRingingCall needs ANSWER_PHONE_CALLS granted.
        if (!hasPerm(Manifest.permission.ANSWER_PHONE_CALLS)) {
            diag("Answer FAILED: ANSWER_PHONE_CALLS not granted and gateway is not default phone app")
            broadcast(msg("error", "message" to
                "Answer failed: on the S8, set SIM Relay Gateway as default phone app (button in gateway app) and grant phone permissions"))
            return
        }
        try {
            getSystemService(TelecomManager::class.java).acceptRingingCall()
            diag("Answer sent via acceptRingingCall — verifying…")
            Handler(Looper.getMainLooper()).postDelayed({ startAudio() }, 600)
            Handler(Looper.getMainLooper()).postDelayed({
                if (lastCallState == TelephonyManager.CALL_STATE_RINGING) {
                    diag("Answer did NOT take effect (still ringing) — set gateway as default phone app on S8")
                    broadcast(msg("error", "message" to
                        "Answer did not take effect. On the S8 open SIM Relay Gateway and tap 'Set as default phone app', then retry."))
                } else diag("Answer verified: call state ${callStateName()}")
            }, 2000)
        } catch (e: Exception) {
            diag("Answer FAILED: ${e.javaClass.simpleName} ${e.message}")
            broadcast(msg("error", "message" to "Answer failed: ${e.message}. Set gateway as default phone app on the S8."))
        }
    }
    private fun reject(deviceId: String) {
        if (testCallActive) { endTestCall("rejected"); return }
        // Any ringing client may reject; first tap wins.
        audit("Reject tapped (state=${callStateName()})")
        diag("Reject requested (state=${callStateName()})")
        if (CallService.instance?.reject() == true) diag("Reject sent via InCallService")
        else endCall("reject")
        endWatchdog("reject")
    }
    /** If no terminal state arrives within 4s of end/reject, emit it
     *  ourselves when Android shows no live call — screen never sticks. */
    private fun endWatchdog(what: String) {
        Handler(Looper.getMainLooper()).postDelayed({
            val c = CallService.currentCall
            if (lastEmittedState in listOf("ringing", "active", "dialing", "holding") &&
                (c == null || c.state == Call.STATE_DISCONNECTED ||
                    lastCallState == TelephonyManager.CALL_STATE_IDLE)) {
                diag("$what watchdog: no terminal broadcast arrived, emitting ${terminalState()}")
                emitCallState(terminalState(), "$what-watchdog")
            } else if (lastEmittedState in listOf("ringing", "active", "dialing", "holding")) {
                diag("$what watchdog: call still live on S8 (state=${callStateName()})")
            }
        }, 4000)
    }
    private fun hangup(deviceId: String, reply: (String) -> Unit) {
        if (testCallActive) { endTestCall("ended"); return }
        if (callOwnerId != null && deviceId.isNotBlank() && callOwnerId != deviceId) {
            reply(msg("error", "message" to "Call is on $callOwnerName")); return
        }
        audit("End tapped by $deviceId (state=${callStateName()})")
        diag("Hangup requested by $deviceId (state=${callStateName()})")
        if (CallService.instance?.disconnect() == true) diag("End sent via InCallService")
        else endCall("hangup")
        endWatchdog("hangup")
    }
    private fun endCall(what: String) {
        // TelecomManager.endCall() needs signature MODIFY_PHONE_STATE or
        // the default-dialer role; without them it returns FALSE silently
        // (no exception) — v1.1.5 ignored the result, so cut did nothing.
        try {
            @Suppress("DEPRECATION")
            val ok = getSystemService(TelecomManager::class.java).endCall()
            if (ok) diag("$what sent via TelecomManager.endCall")
            else {
                diag("$what FAILED: Android refused endCall (gateway is not default phone app)")
                broadcast(msg("error", "message" to
                    "End call refused by Android. On the S8 open SIM Relay Gateway and tap 'Set as default phone app', then retry."))
            }
        } catch (e: Exception) {
            diag("$what FAILED: ${e.javaClass.simpleName} ${e.message}")
            broadcast(msg("error", "message" to "End call failed: ${e.message}"))
        }
    }
    private fun dtmf(digit: String) {
        if (CallService.instance?.dtmf(digit) == true) { diag("DTMF $digit via InCallService"); return }
        diag("DTMF $digit via tone generator (no InCallService call — may not reach the other side)")
        val tones = mapOf("0" to ToneGenerator.TONE_DTMF_0, "1" to ToneGenerator.TONE_DTMF_1, "2" to ToneGenerator.TONE_DTMF_2,
            "3" to ToneGenerator.TONE_DTMF_3, "4" to ToneGenerator.TONE_DTMF_4, "5" to ToneGenerator.TONE_DTMF_5,
            "6" to ToneGenerator.TONE_DTMF_6, "7" to ToneGenerator.TONE_DTMF_7, "8" to ToneGenerator.TONE_DTMF_8,
            "9" to ToneGenerator.TONE_DTMF_9, "*" to ToneGenerator.TONE_DTMF_S, "#" to ToneGenerator.TONE_DTMF_P)
        tones[digit]?.let { ToneGenerator(AudioManager.STREAM_VOICE_CALL, 100).startTone(it, 200) }
    }
    /** v1.6.5: Speaker pickup (acoustic) may have been left selected
     *  from earlier silent-audio troubleshooting — the v1.6.3 log
     *  ended on source=MIC and the user could hear the call on the
     *  S8. Reset to Normal/private once on upgrade; re-selecting
     *  Speaker pickup afterwards is an explicit opt-in again. */
    private fun migrateAudioModeOnce() {
        val prefs = getSharedPreferences("simrelay", MODE_PRIVATE)
        if (prefs.getBoolean("audioModeMigrated164", false)) return
        prefs.edit().putBoolean("audioModeMigrated164", true).apply()
        if (Prefs.audioMode(this) == "acoustic") {
            Prefs.setAudioMode(this, "voicecall")
            diag("Audio mode reset: Speaker pickup -> Normal/private (v1.6.5 privacy; re-select Speaker pickup only if Normal is silent — NOT private)")
        }
    }
    /** Shizuku pre-arm: create the AudioRecord while IDLE (Capture
     *  Test STARTED idle; in-call creation Cannot create). Kept
     *  alive through ringing/active/ended; frames discarded until
     *  ACTIVE+owner. No-op in Normal/Speaker modes. */
    fun preArmShizuku(reason: String) {
        if (Prefs.audioMode(this) != "shizuku") return
        try {
            if (audio == null) audio = AudioBridge(this, { frame -> broadcastAudio(frame) },
                { text -> diag(text) })
            if (audio?.running == true && audio?.modeName == "shizuku") {
                diag("Shizuku pre-arm ($reason): capture already alive source=${audio?.captureSourceUsed}")
                return
            }
            diag("Shizuku pre-arm ($reason): creating AudioRecord before call active/ringing")
            audio?.callActive = false
            audio?.start("shizuku", preArm = true)
        } catch (e: Throwable) {
            diag("Shizuku pre-arm failed (call unaffected): ${e.javaClass.simpleName} ${e.message}")
        }
    }
    fun onAudioModeChanged() {
        val mode = Prefs.audioMode(this)
        diag("Audio mode changed to $mode")
        if (mode == "shizuku") preArmShizuku("mode selected, idle")
        else if (audio?.preArmed == true && lastEmittedState !in listOf("active", "dialing", "holding")) {
            diag("Audio mode $mode: stopping idle Shizuku pre-arm")
            audio?.stop()
        }
    }
    private fun startAudio() {
        migrateAudioModeOnce()
        // Audio must NEVER take the call (or the process) down with it.
        try {
            if (audio == null) audio = AudioBridge(this, { frame -> broadcastAudio(frame) },
                { text -> diag(text) })
            val mode = Prefs.audioMode(this)
            if (audio?.running == true && audio?.modeName == "shizuku" && mode == "shizuku") {
                // Pre-armed record: keep it, never recreate in-call.
                audio?.uplinkMuted = muted
                if (lastEmittedState == "active") audio?.onCallActive()
                else diag("Audio start: Shizuku pre-arm alive (state=$lastEmittedState) — keeping AudioRecord")
                broadcastStatus(); return
            }
            if (audio?.running != true) { audioFramesSent = 0; audioFramesRecv = 0; nonOwnerDownlinkSkipped = 0; nonOwnerUplinkDropped = 0 }
            audio?.callActive = lastEmittedState == "active"
            audio?.uplinkMuted = muted
            if (recorder?.recording == true) wireRecorderTaps()
            audio?.start(mode, preArm = mode == "shizuku" && lastEmittedState != "active")
            audio?.callActive = lastEmittedState == "active"
        } catch (e: Throwable) {
            diag("Audio start failed (call unaffected): ${e.javaClass.simpleName} ${e.message}")
        }
        broadcastStatus()
    }
    // CRITICAL: Android holds PhoneStateListener by WEAK reference.
    // v1.3.4 passed an anonymous listener with no field reference, so
    // GC collected it and incoming callbacks silently stopped — the
    // main reason the iPhone never rang. Keep it in a field forever.
    @Volatile private var phoneListener: PhoneStateListener? = null
    fun refreshCallListener() { listenCalls(force = true) }
    fun onPhoneStateBroadcast(state: String, number: String) {
        diag("Raw PHONE_STATE broadcast: $state${if (number.isNotBlank()) " $number" else ""}")
        if (number.isNotBlank()) ringingNumber = number
        if (ringingNumber.isNotBlank() && Prefs.isBlocked(this, ringingNumber) &&
            state != TelephonyManager.EXTRA_STATE_OFFHOOK) {
            if (state == TelephonyManager.EXTRA_STATE_IDLE) ringingNumber = ""
            return
        }
        when (state) {
            TelephonyManager.EXTRA_STATE_RINGING -> { lastCallState = TelephonyManager.CALL_STATE_RINGING; emitCallState("ringing", "broadcast") }
            TelephonyManager.EXTRA_STATE_OFFHOOK -> { lastCallState = TelephonyManager.CALL_STATE_OFFHOOK
                if (CallService.currentCall?.state == Call.STATE_HOLDING) emitCallState("holding", "broadcast")
                else emitCallState("active", "broadcast") }
            TelephonyManager.EXTRA_STATE_IDLE -> { lastCallState = TelephonyManager.CALL_STATE_IDLE; emitCallState(terminalState(), "broadcast") }
        }
    }
    private fun listenCalls(force: Boolean = false) {
        if (phoneListener != null && !force) return
        val tm = getSystemService(TelephonyManager::class.java)
        val listener = object : PhoneStateListener() {
            @Deprecated("deprecated") override fun onCallStateChanged(state: Int, number: String?) {
                diag("Raw phone-state callback: state=$state${if (!number.isNullOrBlank()) " $number" else ""}")
                if (!number.isNullOrBlank()) ringingNumber = number
                if (ringingNumber.isNotBlank() &&
                    Prefs.isBlocked(this@GatewayService, ringingNumber) &&
                    state != TelephonyManager.CALL_STATE_OFFHOOK) {
                    if (state == TelephonyManager.CALL_STATE_IDLE) ringingNumber = ""
                    lastCallState = state; return
                }
                when (state) {
                    TelephonyManager.CALL_STATE_RINGING ->
                        emitCallState("ringing", "phone-state")
                    TelephonyManager.CALL_STATE_OFFHOOK ->
                        if (CallService.currentCall?.state == Call.STATE_HOLDING)
                            emitCallState("holding", "phone-state")
                        else emitCallState("active", "phone-state")
                    TelephonyManager.CALL_STATE_IDLE ->
                        emitCallState(terminalState(), "phone-state")
                }
                lastCallState = state
            }
        }
        phoneListener = listener // retained: never GC'd
        try {
            @Suppress("DEPRECATION")
            tm.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
            diag("Phone-state listener registered (retained) · READ_PHONE_STATE=${hasPerm(Manifest.permission.READ_PHONE_STATE)}")
        } catch (e: Exception) {
            diag("Phone-state listener FAILED: ${e.javaClass.simpleName} ${e.message}")
        }
    }
}
