package com.simrelay.gateway
import android.content.Intent
import android.telecom.Call
import android.telecom.InCallService
import android.telecom.VideoProfile

/**
 * InCallService — only bound when this app is the DEFAULT phone app.
 * That role is what makes answer / reject / end / DTMF actually work:
 * TelecomManager.endCall() needs the signature MODIFY_PHONE_STATE
 * permission or the default-dialer role and otherwise returns false
 * silently (the v1.1.5 "cut call does nothing" bug). With this service
 * we hold the real android.telecom.Call and drive it directly.
 */
class CallService : InCallService() {
    companion object {
        @Volatile var instance: CallService? = null
        @Volatile var currentCall: Call? = null
        // Second incoming call while one is active (call waiting).
        @Volatile var waitingCall: Call? = null
        fun stateName(state: Int): String = when (state) {
            Call.STATE_NEW -> "new"; Call.STATE_DIALING -> "dialing"
            Call.STATE_RINGING -> "ringing"; Call.STATE_ACTIVE -> "active"
            Call.STATE_HOLDING -> "holding"; Call.STATE_DISCONNECTED -> "disconnected"
            Call.STATE_CONNECTING -> "connecting"; Call.STATE_DISCONNECTING -> "disconnecting"
            else -> "state$state"
        }
    }
    private val callback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) {
            GatewayService.instance?.onTelecomCallState(call, state)
        }
        override fun onDetailsChanged(call: Call, details: Call.Details) {
            GatewayService.instance?.onTelecomCallState(call, call.state)
        }
    }
    override fun onCallAdded(call: Call) {
        instance = this
        // Telecom may bind us in a fresh process where GatewayService is
        // not running yet — start it so ringing is never dropped, and
        // log raw even before it exists.
        val rawNum = call.details?.handle?.schemeSpecificPart ?: ""
        synchronized(GatewayService.diagLog) {
            GatewayService.diagLog.add(0, java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
                .format(java.util.Date()) + " Raw telecom onCallAdded state=${stateName(call.state)} $rawNum")
        }
        if (GatewayService.instance == null) {
            try { startForegroundService(Intent(this, GatewayService::class.java)) } catch (e: Exception) { }
            // Replay once the service is up.
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                GatewayService.instance?.onTelecomCallState(call, call.state)
            }, 1500)
        }
        val number = call.details?.handle?.schemeSpecificPart ?: ""
        // Block list: auto-reject before any client rings.
        if (number.isNotBlank() && Prefs.isBlocked(this, number)) {
            GatewayService.instance?.diag("Blocked caller $number auto-rejected")
            try {
                if (call.state == Call.STATE_RINGING) call.reject(false, null)
                else call.disconnect()
            } catch (e: Exception) { }
            return
        }
        if (currentCall != null && currentCall != call &&
            currentCall!!.state == Call.STATE_ACTIVE) {
            // Call waiting: keep the active call primary, alert clients.
            waitingCall = call
            call.registerCallback(callback)
            GatewayService.instance?.onCallWaiting(number)
            return
        }
        currentCall = call
        call.registerCallback(callback)
        GatewayService.instance?.onTelecomCallState(call, call.state)
        // We declared IN_CALL_SERVICE_UI, so we must show call UI:
        // bring the gateway screen up (it has Answer / End buttons).
        try {
            startActivity(Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra("from_call", true))
        } catch (e: Exception) {
            GatewayService.instance?.diag("Could not show call screen: ${e.message}")
        }
    }
    override fun onCallRemoved(call: Call) {
        try { call.unregisterCallback(callback) } catch (e: Exception) { }
        if (waitingCall == call) {
            waitingCall = null
            GatewayService.instance?.onCallWaitingEnded()
        }
        val wasCurrent = currentCall == call
        if (wasCurrent) currentCall = null
        // Terminal broadcast: clients clear the call screen even if
        // PhoneStateListener never delivers IDLE.
        if (wasCurrent) GatewayService.instance?.onTelecomCallRemoved()
        else GatewayService.instance?.diag("Telecom call removed (not current)")
    }
    fun rejectWaiting(): Boolean {
        val c = waitingCall ?: return false
        try {
            if (c.state == Call.STATE_RINGING) c.reject(false, null) else c.disconnect()
        } catch (e: Exception) { return false }
        return true
    }
    override fun onDestroy() { if (instance == this) instance = null; super.onDestroy() }

    fun answer(): Boolean {
        val c = currentCall ?: return false
        if (c.state != Call.STATE_RINGING) return false
        c.answer(VideoProfile.STATE_AUDIO_ONLY); return true
    }
    fun reject(): Boolean {
        val c = currentCall ?: return false
        if (c.state == Call.STATE_RINGING) { c.reject(false, null); return true }
        c.disconnect(); return true
    }
    fun disconnect(): Boolean {
        val c = currentCall ?: return false
        c.disconnect(); return true
    }
    fun dtmf(digit: String): Boolean {
        val c = currentCall ?: return false
        if (digit.isEmpty()) return false
        c.playDtmfTone(digit[0])
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            try { c.stopDtmfTone() } catch (e: Exception) { }
        }, 200)
        return true
    }
}
