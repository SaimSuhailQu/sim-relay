package com.simrelay.gateway
import android.app.*
import android.content.*
import android.net.Uri
import android.os.*
import android.telecom.TelecomManager
import android.telephony.*
import android.media.ToneGenerator
import android.media.AudioManager
import org.java_websocket.WebSocket
import org.java_websocket.client.WebSocketClient
import org.java_websocket.handshake.ClientHandshake
import org.java_websocket.handshake.ServerHandshake
import org.java_websocket.server.WebSocketServer
import org.json.JSONObject
import java.net.InetSocketAddress
import java.net.URI
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap

class GatewayService : Service() {
    companion object {
        @Volatile var instance: GatewayService? = null
        const val PORT = 8765
    }
    private val authed = ConcurrentHashMap<WebSocket, Boolean>()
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
        startLocalServer(); connectRelay(); listenCalls()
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
            override fun onClose(conn: WebSocket, code: Int, reason: String, remote: Boolean) { authed.remove(conn); nonces.remove(conn) }
            override fun onMessage(conn: WebSocket, message: String) = handleText({ conn.send(it) }, conn, message)
            override fun onMessage(conn: WebSocket, message: ByteBuffer) { if (authed[conn] == true) audio?.play(message.array()) }
            override fun onError(conn: WebSocket?, ex: Exception) { }
            override fun onStart() { }
        }.apply { isReuseAddr = true; start() }
    }
    fun connectRelay() {
        val base = Prefs.relayUrl(this); if (base.isBlank()) return
        val url = base.trimEnd('/') + "/?room=" + Prefs.pairingCode(this) + "&role=gateway"
        try { relayClient?.close() } catch (e: Exception) { }
        relayClient = object : WebSocketClient(URI(url)) {
            override fun onOpen(hs: ServerHandshake) { relayAuthed = true; broadcastStatus() }
            override fun onMessage(message: String) = handleText({ send(it) }, null, message, viaRelay = true)
            override fun onMessage(message: ByteBuffer) { audio?.play(message.array()) }
            override fun onClose(code: Int, reason: String, remote: Boolean) {
                relayAuthed = false
                Handler(Looper.getMainLooper()).postDelayed({ if (instance != null) connectRelay() }, 5000)
            }
            override fun onError(ex: Exception) { }
        }.apply { connect() }
    }
    fun broadcast(text: String) {
        authed.keys.filter { authed[it] == true }.forEach { try { it.send(text) } catch (e: Exception) { } }
        if (relayAuthed) try { relayClient?.send(text) } catch (e: Exception) { }
    }
    private fun broadcastAudio(frame: ByteArray) {
        authed.keys.filter { authed[it] == true }.forEach { try { it.send(frame) } catch (e: Exception) { } }
        if (relayAuthed) try { relayClient?.send(frame) } catch (e: Exception) { }
    }
    fun broadcastStatus() = broadcast(msg("status", "sim" to simInfo(), "relay" to relayAuthed,
        "audioSource" to (audio?.captureSourceUsed ?: "none"), "audioMode" to Prefs.audioMode(this)))
    private fun simInfo(): String = try {
        val tm = getSystemService(TelephonyManager::class.java)
        "${tm.networkOperatorName ?: "?"} · ${if (tm.simState == TelephonyManager.SIM_STATE_READY) "SIM ready" else "SIM state ${tm.simState}"}"
    } catch (e: Exception) { "unknown" }

    // ---------- commands ----------
    private fun handleText(reply: (String) -> Unit, conn: WebSocket?, text: String, viaRelay: Boolean = false) {
        val o = try { JSONObject(text) } catch (e: Exception) { return }
        when (o.optString("type")) {
            "auth" -> {
                if (viaRelay) { reply(msg("auth_ok")); broadcastStatus(); return }
                val nonce = conn?.let { nonces[it] } ?: ""
                val expected = sha256(Prefs.pairingCode(this) + ":" + nonce)
                if (o.optString("token") == expected && conn != null) {
                    authed[conn] = true; reply(msg("auth_ok")); broadcastStatus()
                } else reply(msg("auth_fail"))
            }
            else -> {
                if (!viaRelay && conn != null && authed[conn] != true) { reply(msg("auth_fail")); return }
                handleCommand(reply, o)
            }
        }
    }
    private fun handleCommand(reply: (String) -> Unit, o: JSONObject) {
        when (o.optString("type")) {
            "ping" -> reply(msg("pong"))
            "get_status" -> broadcastStatus()
            "get_contacts" -> reply(msg("contacts", "items" to DataProviders.contacts(this)))
            "get_call_log" -> reply(msg("call_log", "items" to DataProviders.callLog(this)))
            "get_sms" -> reply(msg("sms_list", "items" to DataProviders.smsThreads(this)))
            "send_sms" -> sendSms(o.optString("to"), o.optString("body"), o.optString("id"))
            "dial" -> dial(o.optString("number"))
            "answer" -> answer()
            "reject", "hangup" -> endCall()
            "dtmf" -> dtmf(o.optString("digit"))
            "audio_start" -> startAudio()
            "audio_stop" -> { audio?.stop(); broadcastStatus() }
            "set_audio_mode" -> { Prefs.setAudioMode(this, o.optString("mode", "voicecall")); broadcastStatus() }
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
    private fun dial(number: String) {
        if (number.isBlank()) return
        try {
            startActivity(Intent(Intent.ACTION_CALL, Uri.parse("tel:$number")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            broadcast(msg("call_state", "state" to "dialing", "number" to number,
                "name" to DataProviders.contactName(this, number)))
        } catch (e: Exception) { broadcast(msg("error", "message" to "Dial failed: ${e.message}")) }
    }
    private fun answer() {
        try { getSystemService(TelecomManager::class.java).acceptRingingCall() }
        catch (e: Exception) { broadcast(msg("error", "message" to "Answer failed: ${e.message}")) }
    }
    private fun endCall() {
        try { @Suppress("DEPRECATION") getSystemService(TelecomManager::class.java).endCall() }
        catch (e: Exception) { broadcast(msg("error", "message" to "End call failed: ${e.message}")) }
    }
    private fun dtmf(digit: String) {
        val tones = mapOf("0" to ToneGenerator.TONE_DTMF_0, "1" to ToneGenerator.TONE_DTMF_1, "2" to ToneGenerator.TONE_DTMF_2,
            "3" to ToneGenerator.TONE_DTMF_3, "4" to ToneGenerator.TONE_DTMF_4, "5" to ToneGenerator.TONE_DTMF_5,
            "6" to ToneGenerator.TONE_DTMF_6, "7" to ToneGenerator.TONE_DTMF_7, "8" to ToneGenerator.TONE_DTMF_8,
            "9" to ToneGenerator.TONE_DTMF_9, "*" to ToneGenerator.TONE_DTMF_S, "#" to ToneGenerator.TONE_DTMF_P)
        tones[digit]?.let { ToneGenerator(AudioManager.STREAM_VOICE_CALL, 100).startTone(it, 200) }
    }
    private fun startAudio() {
        if (audio == null) audio = AudioBridge(this) { frame -> broadcastAudio(frame) }
        audio?.start(Prefs.audioMode(this)); broadcastStatus()
    }
    private fun listenCalls() {
        val tm = getSystemService(TelephonyManager::class.java)
        @Suppress("DEPRECATION")
        tm.listen(object : PhoneStateListener() {
            @Deprecated("deprecated") override fun onCallStateChanged(state: Int, number: String?) {
                if (!number.isNullOrBlank()) ringingNumber = number
                val name = DataProviders.contactName(this@GatewayService, ringingNumber)
                when (state) {
                    TelephonyManager.CALL_STATE_RINGING ->
                        broadcast(msg("call_state", "state" to "ringing", "number" to ringingNumber, "name" to name))
                    TelephonyManager.CALL_STATE_OFFHOOK -> {
                        broadcast(msg("call_state", "state" to "active", "number" to ringingNumber, "name" to name))
                        startAudio()
                    }
                    TelephonyManager.CALL_STATE_IDLE -> {
                        val missed = lastCallState == TelephonyManager.CALL_STATE_RINGING
                        broadcast(msg("call_state", "state" to if (missed) "missed" else "ended",
                            "number" to ringingNumber, "name" to name))
                        audio?.stop(); ringingNumber = ""
                    }
                }
                lastCallState = state
            }
        }, PhoneStateListener.LISTEN_CALL_STATE)
    }
}
