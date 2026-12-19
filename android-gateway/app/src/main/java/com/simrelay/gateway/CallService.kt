package com.simrelay.gateway
import android.content.Intent
import android.telecom.Call
import android.telecom.DisconnectCause
import android.telecom.InCallService
import android.telecom.VideoProfile

/**
 * InCallService — only bound when this app is the DEFAULT phone app.
 * That role is what makes answer / reject / end / DTMF actually work:
 * TelecomManager.endCall() needs the signature MODIFY_PHONE_STATE
 * permission or the default-dialer role and otherwise returns false
 * silently. With this service we hold the real android.telecom.Call.
 *
 * v1.3.7 hardening (caller heard "number is powered off" while the
 * iPhone showed the ring): EVERY reject/disconnect now goes through
 * one guarded, logged path. Nothing auto-rejects except a strict
 * block-list match on a RINGING incoming call. DisconnectCause is
 * logged and broadcast so the next failure names itself.
 */
class CallService : InCallService() {
    companion object {
        @Volatile var instance: CallService? = null
        @Volatile var currentCall: Call? = null
        @Volatile var waitingCall: Call? = null
        fun stateName(state: Int): String = when (state) {
            Call.STATE_NEW -> "new"; Call.STATE_DIALING -> "dialing"
            Call.STATE_RINGING -> "ringing"; Call.STATE_ACTIVE -> "active"
            Call.STATE_HOLDING -> "holding"; Call.STATE_DISCONNECTED -> "disconnected"
            Call.STATE_CONNECTING -> "connecting"; Call.STATE_DISCONNECTING -> "disconnecting"
            else -> "state$state"
        }
        fun causeName(code: Int): String = when (code) {
            DisconnectCause.UNKNOWN -> "UNKNOWN"
            DisconnectCause.LOCAL -> "LOCAL (ended on this phone)"
            DisconnectCause.REMOTE -> "REMOTE (other side ended)"
            DisconnectCause.CANCELED -> "CANCELED (caller hung up before answer)"
            DisconnectCause.MISSED -> "MISSED (ring timeout)"
            DisconnectCause.REJECTED -> "REJECTED (rejected on this phone)"
            DisconnectCause.BUSY -> "BUSY"
            DisconnectCause.ERROR -> "ERROR (network/telecom error)"
            DisconnectCause.RESTRICTED -> "RESTRICTED"
            DisconnectCause.OTHER -> "OTHER"
            else -> "code$code"
        }
        fun disconnectCauseText(call: Call): String = try {
            val dc = call.details?.disconnectCause
            if (dc == null) "cause=none"
            else "cause=${causeName(dc.code)}" +
                (if (!dc.label.isNullOrBlank()) " label=${dc.label}" else "") +
                (if (!dc.reason.isNullOrBlank()) " reason=${dc.reason}" else "")
        } catch (e: Exception) { "cause=unreadable" }
    }
    private fun log(text: String) {
        val svc = GatewayService.instance
        if (svc != null) svc.diag(text) else synchronized(GatewayService.diagLog) {
            GatewayService.diagLog.add(0, java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US)
                .format(java.util.Date()) + " " + text)
        }
    }
    private val callback = object : Call.Callback() {
        override fun onStateChanged(call: Call, state: Int) {
            if (state == Call.STATE_DISCONNECTED)
                log("Telecom DISCONNECTED ${disconnectCauseText(call)}")
            GatewayService.instance?.onTelecomCallState(call, state)
        }
        override fun onDetailsChanged(call: Call, details: Call.Details) {
            GatewayService.instance?.onTelecomCallState(call, call.state)
        }
    }
    override fun onCallAdded(call: Call) {
        instance = this
        val rawNum = call.details?.handle?.schemeSpecificPart ?: ""
        log("Raw telecom onCallAdded state=${stateName(call.state)} $rawNum" +
            " blockedList=${Prefs.blockedNumbers(this).size} entries")
        if (GatewayService.instance == null) {
            try { startForegroundService(Intent(this, GatewayService::class.java)) } catch (e: Exception) { }
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                GatewayService.instance?.onTelecomCallState(call, call.state)
            }, 1500)
        }
        // Block list: ONLY a ringing incoming call, ONLY a strict match.
        // Before v1.3.7 any non-ringing call (incl. an OUTGOING call to a
        // blocked number, or an incoming still in STATE_NEW) was
        // disconnect()ed here — a call-killing path with no user action.
        val match = if (rawNum.isNotBlank()) Prefs.blockedMatch(this, rawNum) else null
        if (match != null && call.state == Call.STATE_RINGING) {
            log("AUTO-REJECT blocked caller $rawNum (matched entry $match) — explicit block-list rule")
            try { call.reject(false, null) } catch (e: Exception) {
                log("Blocked reject failed: ${e.message}") }
            GatewayService.instance?.onBlockedCallRejected(rawNum)
            return
        }
        if (match != null)
            log("Number $rawNum is on block list but call state=${stateName(call.state)} — NOT auto-rejecting (only ringing incoming is rejected)")
        // Call waiting ONLY when the current call is genuinely live and
        // the new one is ringing. A stale currentCall (previous call
        // never removed / stuck ACTIVE) must not swallow a fresh
        // incoming call as "waiting".
        val cur = currentCall
        if (cur != null && cur != call &&
            (cur.state == Call.STATE_ACTIVE || cur.state == Call.STATE_HOLDING) &&
            call.state == Call.STATE_RINGING) {
            waitingCall = call
            call.registerCallback(callback)
            log("Call waiting: second ringing call $rawNum while current is ${stateName(cur.state)}")
            GatewayService.instance?.onCallWaiting(rawNum)
            return
        }
        if (cur != null && cur != call)
            log("Replacing stale currentCall (state=${stateName(cur.state)}) with new call state=${stateName(call.state)} $rawNum")
        currentCall = call
        call.registerCallback(callback)
        GatewayService.instance?.onTelecomCallState(call, call.state)
        // We declared IN_CALL_SERVICE_UI, so we must show call UI promptly.
        try {
            startActivity(Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra("from_call", true))
        } catch (e: Exception) {
            log("Could not show call screen: ${e.message}")
        }
    }
    override fun onCallRemoved(call: Call) {
        log("Raw telecom onCallRemoved state=${stateName(call.state)} ${disconnectCauseText(call)}")
        try { call.unregisterCallback(callback) } catch (e: Exception) { }
        if (waitingCall == call) {
            waitingCall = null
            GatewayService.instance?.onCallWaitingEnded()
        }
        val wasCurrent = currentCall == call
        if (wasCurrent) currentCall = null
        if (wasCurrent) GatewayService.instance?.onTelecomCallRemoved(call)
        else log("Telecom call removed (not current)")
    }
    /** Explicit user action only (iPhone Reject-second tap). */
    fun rejectWaiting(): Boolean {
        val c = waitingCall ?: run { log("Reject-waiting refused: no waiting call"); return false }
        if (c.state != Call.STATE_RINGING) {
            log("Reject-waiting refused: waiting call state=${stateName(c.state)}, not ringing"); return false }
        log("REJECT waiting call (explicit iPhone tap)")
        return try { c.reject(false, null); true } catch (e: Exception) {
            log("Reject-waiting failed: ${e.message}"); false }
    }
    override fun onDestroy() { if (instance == this) instance = null; super.onDestroy() }

    fun answer(): Boolean {
        val c = currentCall ?: run { log("Answer refused: no telecom call"); return false }
        if (c.state != Call.STATE_RINGING) {
            log("Answer refused: call state=${stateName(c.state)}, not ringing"); return false }
        return try { c.answer(VideoProfile.STATE_AUDIO_ONLY); true }
        catch (e: Exception) { log("Answer failed: ${e.message}"); false }
    }
    /** Explicit user action only. Ringing calls only — never disconnect
     *  an active call from a stray reject (pre-v1.3.7 bug). */
    fun reject(): Boolean {
        val c = currentCall ?: run { log("Reject refused: no telecom call"); return false }
        if (c.state != Call.STATE_RINGING) {
            log("Reject refused: call state=${stateName(c.state)}, not ringing — use End for a live call")
            return false }
        log("REJECT ringing call (explicit user tap)")
        return try { c.reject(false, null); true } catch (e: Exception) {
            log("Reject failed: ${e.message}"); false }
    }
    /** Explicit user End tap. A ringing call ended this way is a reject. */
    fun disconnect(): Boolean {
        val c = currentCall ?: run { log("End refused: no telecom call"); return false }
        log("END call state=${stateName(c.state)} (explicit user tap)")
        return try {
            if (c.state == Call.STATE_RINGING) c.reject(false, null) else c.disconnect()
            true
        } catch (e: Exception) { log("End failed: ${e.message}"); false }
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
