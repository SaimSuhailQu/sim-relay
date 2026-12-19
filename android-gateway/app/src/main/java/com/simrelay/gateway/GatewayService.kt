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
    fun diag(text: String) {
        val line = java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
            .format(java.util.Date()) + " " + text
        synchronized(diagLog) { diagLog.add(0, line); while (diagLog.size > 80) diagLog.removeAt(diagLog.size - 1) }
        broadcast(msg("diag", "message" to text))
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
        "Call state: ${callStateName()}${if (ringingNumber.isNotBlank()) " · $ringingNumber" else ""}"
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
    @Volatile private var lastEmitAt = 0L
    @Volatile var testCallActive = false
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
        if (state == "ringing") { wasRinging = true; if (prev != "active") { callOwnerId = null; callOwnerName = "" } }
        if (state == "active") wasActive = true
        val name = if (ringingNumber == "TEST") "Test ring" else DataProviders.contactName(this, ringingNumber)
        diag("Call state $prev -> $state ($source)${if (ringingNumber.isNotBlank()) " $ringingNumber" else ""}${if (reason.isNotBlank()) " · $reason" else ""}")
        broadcast(msg("call_state", "state" to state, "number" to ringingNumber, "name" to name,
            "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName, "reason" to reason))
        when (state) {
            "ringing" -> Handler(Looper.getMainLooper()).postDelayed({
                if (lastEmittedState == "ringing") {
                    diag("Re-broadcasting ringing (still ringing)")
                    broadcast(msg("call_state", "state" to "ringing", "number" to ringingNumber,
                        "name" to DataProviders.contactName(this, ringingNumber),
                        "ownerId" to "", "ownerName" to ""))
                }
            }, 6000)
            "active" -> { val wasRunning = audio?.running == true; startAudio(); if (wasRunning) audio?.onCallActive() else audio?.callActive = true; diag("Audio at ACTIVE: capture=${audio?.captureSourceUsed} owner=${callOwnerId ?: "none"}") }
            "ended", "missed" -> {
                audio?.stop(); ringingNumber = ""; callOwnerId = null; callOwnerName = ""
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
        val number = call.details?.handle?.schemeSpecificPart ?: ""
        if (number.isNotBlank()) ringingNumber = number
        diag("Telecom call ${CallService.stateName(state)}${if (number.isNotBlank()) " $number" else ""}")
        if (ringingNumber.isNotBlank() && Prefs.isBlocked(this, ringingNumber)) return
        when (state) {
            Call.STATE_RINGING -> emitCallState("ringing", "telecom")
            Call.STATE_ACTIVE, Call.STATE_HOLDING -> emitCallState("active", "telecom")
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
        if (lastEmittedState in listOf("ringing", "active", "dialing")) {
            diag("Sending call snapshot ($lastEmittedState) to reconnecting client")
            reply(msg("call_state", "state" to lastEmittedState, "number" to ringingNumber,
                "name" to DataProviders.contactName(this, ringingNumber),
                "ownerId" to (callOwnerId ?: ""), "ownerName" to callOwnerName))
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
    private val authed = ConcurrentHashMap<WebSocket, Boolean>()
    // Multi-device: many clients paired at once (XS + 15 Pro + ...).
    data class Device(val id: String, @Volatile var name: String, val transport: String,
                      @Volatile var online: Boolean, @Volatile var lastSeen: Long, val conn: WebSocket?)
    private val devices = ConcurrentHashMap<String, Device>()
    private val connDevice = ConcurrentHashMap<WebSocket, String>()
    @Volatile private var callOwnerId: String? = null
    @Volatile private var callOwnerName: String = ""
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
        if (conn != null) connDevice[conn] = id
        broadcastStatus()
    }
    private val nonces = ConcurrentHashMap<WebSocket, String>()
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
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("gw", "SIM Relay Gateway", NotificationManager.IMPORTANCE_LOW))
        val notif = Notification.Builder(this, "gw").setContentTitle("SIM Relay Gateway running")
            .setContentText("Pairing code: ${Prefs.pairingCode(this)}")
            .setSmallIcon(android.R.drawable.stat_sys_phone_call).build()
        startForeground(1, notif)
        val pm = getSystemService(PowerManager::class.java)
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "simrelay:gw").apply { acquire() }
        // Push health updates when battery % / charging changes.
        var lastBattery = -2; var lastCharging = false
        registerReceiver(object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                val b = batteryPercent(); val ch = isCharging()
                if (b != lastBattery || ch != lastCharging) {
                    lastBattery = b; lastCharging = ch; broadcastStatus()
                }
            }
        }, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        startLocalServer(); connectRelay(); listenCalls()
        diag("Gateway started · defaultDialer=${isDefaultDialer()} readPhoneState=${hasPerm(Manifest.permission.READ_PHONE_STATE)} answer=${hasPerm(Manifest.permission.ANSWER_PHONE_CALLS)}")
        pendingPhoneState?.let { pendingPhoneState = null; onPhoneStateBroadcast(it.first, it.second) }
    }
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_STICKY
    override fun onDestroy() { instance = null; try { server?.stop() } catch (e: Exception) {}; relayClient?.close(); wakeLock?.release(); super.onDestroy() }

    // ---------- transport ----------
    private fun startLocalServer() {
        server = object : WebSocketServer(InetSocketAddress(PORT)) {
            override fun onOpen(conn: WebSocket, hs: ClientHandshake) {
                val nonce = System.nanoTime().toString(); nonces[conn] = nonce
                conn.send(msg("auth_challenge", "nonce" to nonce))
            }
            override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) {
                authed.remove(conn); nonces.remove(conn)
                connDevice.remove(conn)?.let { devices[it]?.online = false }
                broadcastStatus()
            }
            override fun onMessage(conn: WebSocket, message: String) = handleText({ conn.send(it) }, conn, message)
            override fun onMessage(conn: WebSocket, message: ByteBuffer) {
                // Uplink audio only from the call-owning device.
                if (authed[conn] == true && (callOwnerId == null || connDevice[conn] == callOwnerId)) {
                    audioFramesRecv++; audio?.play(message.array())
                }
            }
            override fun onError(conn: WebSocket?, ex: Exception) { }
            override fun onStart() { }
        }.apply { isReuseAddr = true; setTcpNoDelay(true); start() }
    }
    fun connectRelay() {
        val base = Prefs.relayUrl(this); if (base.isBlank()) return
        val url = base.trimEnd('/') + "/?room=" + Prefs.pairingCode(this) + "&role=gateway"
        try { relayClient?.close() } catch (e: Exception) { }
        relayClient = object : WebSocketClient(URI(url)) {
            override fun onOpen(hs: ServerHandshake) { relayAuthed = true; broadcastStatus() }
            override fun onMessage(message: String) = handleText({ send(it) }, null, message, viaRelay = true)
            override fun onMessage(message: ByteBuffer) { audioFramesRecv++; audio?.play(message.array()) }
            override fun onClose(code: Int, reason: String, remote: Boolean) {
                relayAuthed = false
                devices.values.filter { it.transport == "internet" }.forEach { it.online = false }
                Handler(Looper.getMainLooper()).postDelayed({ if (instance != null) connectRelay() }, 5000)
            }
            override fun onError(ex: Exception) { }
        }.apply { setTcpNoDelay(true); connect() }
    }
    fun broadcast(text: String) {
        authed.keys.filter { authed[it] == true }.forEach { try { it.send(text) } catch (e: Exception) { } }
        if (relayAuthed) try { relayClient?.send(text) } catch (e: Exception) { }
    }
    @Volatile private var audioFramesSent = 0L
    @Volatile private var audioFramesRecv = 0L
    private fun broadcastAudio(frame: ByteArray) {
        audioFramesSent++
        // Downlink audio only to the call-owning device (local). Via internet
        // relay every client receives the frame; non-owner clients ignore it.
        authed.keys.filter { authed[it] == true && (callOwnerId == null || connDevice[it] == callOwnerId) }
            .forEach { try { it.send(frame) } catch (e: Exception) { } }
        if (relayAuthed) try { relayClient?.send(frame) } catch (e: Exception) { }
    }
    fun broadcastStatus() = broadcast(msg("status", "sim" to simInfo(), "relay" to relayAuthed,
        "audioSource" to (audio?.captureSourceUsed ?: "none"), "audioMode" to Prefs.audioMode(this),
        "audioSent" to audioFramesSent, "audioRecv" to audioFramesRecv,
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
        "callState" to lastEmittedState, "callNumber" to ringingNumber))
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
        broadcast(msg("call_waiting", "number" to number,
            "name" to DataProviders.contactName(this, number)))
    }
    fun onCallWaitingEnded() = broadcast(msg("call_waiting_ended"))
    private fun simInfo(): String = try {
        val tm = getSystemService(TelephonyManager::class.java)
        "${tm.networkOperatorName ?: "?"} · ${if (tm.simState == TelephonyManager.SIM_STATE_READY) "SIM ready" else "SIM state ${tm.simState}"}"
    } catch (e: Exception) { "unknown" }

    // ---------- commands ----------
    private fun handleText(reply: (String) -> Unit, conn: WebSocket?, text: String, viaRelay: Boolean = false) {
        val o = try { JSONObject(text) } catch (e: Exception) { return }
        val deviceId = o.optString("deviceId")
        val deviceName = o.optString("deviceName")
        when (o.optString("type")) {
            "auth" -> {
                if (viaRelay) {
                    registerDevice(deviceId, deviceName, "internet", null)
                    reply(msg("auth_ok")); broadcastStatus(); sendCallSnapshot(reply); return
                }
                val nonce = conn?.let { nonces[it] } ?: ""
                val expected = sha256(Prefs.pairingCode(this) + ":" + nonce)
                if (o.optString("token") == expected && conn != null) {
                    authed[conn] = true
                    registerDevice(deviceId, deviceName, "local", conn)
                    reply(msg("auth_ok")); broadcastStatus(); sendCallSnapshot(reply)
                } else reply(msg("auth_fail"))
            }
            "hello" -> {
                if (!viaRelay && conn != null && authed[conn] != true) { reply(msg("auth_fail")); return }
                registerDevice(deviceId, deviceName, if (viaRelay) "internet" else "local", conn)
                reply(msg("auth_ok")); broadcastStatus(); sendCallSnapshot(reply)
            }
            else -> {
                if (!viaRelay && conn != null && authed[conn] != true) { reply(msg("auth_fail")); return }
                if (deviceId.isNotBlank())
                    registerDevice(deviceId, deviceName, if (viaRelay) "internet" else "local", conn)
                handleCommand(reply, o, deviceId, deviceName)
            }
        }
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
            "audio_stop" -> { audio?.stop(); broadcastStatus() }
            "set_audio_mode" -> { Prefs.setAudioMode(this, o.optString("mode", "voicecall")); broadcastStatus() }
            "test_ring" -> sendTestRing()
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
        }
    }
    fun onSmsReceived(address: String, body: String, date: Long) =
        broadcast(msg("sms_in", "address" to address, "body" to body, "date" to date,
            "name" to DataProviders.contactName(this, address)))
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
            @Suppress("DEPRECATION") val sm = SmsManager.getDefault()
            val parts = sm.divideMessage(body)
            if (parts.size > 1) sm.sendMultipartTextMessage(to, null, parts, null, null)
            else sm.sendTextMessage(to, null, body, sent, delivered)
            broadcast(msg("sms_status", "id" to id, "status" to "queued"))
        } catch (e: Exception) { broadcast(msg("sms_status", "id" to id, "status" to "failed: ${e.message}")) }
    }
    private fun claimCall(deviceId: String, deviceName: String): Boolean {
        if (callOwnerId == null || callOwnerId == deviceId || deviceId.isBlank()) {
            if (deviceId.isNotBlank()) { callOwnerId = deviceId; callOwnerName = deviceName.ifBlank { "iPhone" } }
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
            startActivity(Intent(Intent.ACTION_CALL, Uri.parse("tel:$number")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            emitCallState("dialing", "dial-command")
            Handler(Looper.getMainLooper()).postDelayed({ startAudio() }, 600)
        } catch (e: Exception) { broadcast(msg("error", "message" to "Dial failed: ${e.message}")) }
    }
    /** Self-test: fake incoming ring to every client, isolating
     *  transport+client from SIM detection. Auto-missed after 20s. */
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
            if (lastEmittedState in listOf("ringing", "active", "dialing") &&
                (c == null || c.state == Call.STATE_DISCONNECTED ||
                    lastCallState == TelephonyManager.CALL_STATE_IDLE)) {
                diag("$what watchdog: no terminal broadcast arrived, emitting ${terminalState()}")
                emitCallState(terminalState(), "$what-watchdog")
            } else if (lastEmittedState in listOf("ringing", "active", "dialing")) {
                diag("$what watchdog: call still live on S8 (state=${callStateName()})")
            }
        }, 4000)
    }
    private fun hangup(deviceId: String, reply: (String) -> Unit) {
        if (testCallActive) { endTestCall("ended"); return }
        if (callOwnerId != null && deviceId.isNotBlank() && callOwnerId != deviceId) {
            reply(msg("error", "message" to "Call is on $callOwnerName")); return
        }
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
    private fun startAudio() {
        // Audio must NEVER take the call (or the process) down with it.
        try {
            if (audio == null) audio = AudioBridge(this, { frame -> broadcastAudio(frame) },
                { text -> diag(text) })
            if (audio?.running != true) { audioFramesSent = 0; audioFramesRecv = 0 }
            audio?.callActive = lastEmittedState == "active"
            audio?.start(Prefs.audioMode(this))
            audio?.callActive = lastEmittedState == "active"
        } catch (e: Exception) {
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
            TelephonyManager.EXTRA_STATE_OFFHOOK -> { lastCallState = TelephonyManager.CALL_STATE_OFFHOOK; emitCallState("active", "broadcast") }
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
                        emitCallState("active", "phone-state")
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
