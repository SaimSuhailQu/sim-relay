package com.simrelay.gateway
import android.content.Intent
import android.telecom.Call
import android.telecom.CallAudioState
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
        @Volatile var heldCall: Call? = null // v1.5.0 swap: parked call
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
        private var lastDetailsState = -1
        override fun onDetailsChanged(call: Call, details: Call.Details) {
            // Details fire constantly on ColorOS; re-emitting the
            // same state each time storms privacy/audio paths.
            if (call.state == lastDetailsState) return
            lastDetailsState = call.state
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
        if (heldCall == call) {
            heldCall = null
            log("Held call ended")
            GatewayService.instance?.onHeldCallEnded()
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
    /** v1.6.3 call privacy: force telecom route to earpiece so a
     *  handset-owned call is not audible on the S8 speaker. Only
     *  when earpiece is a supported route; Bluetooth/wired routes
     *  the user chose on the S8 are left alone if earpiece absent.
     *  Returns a diagnostic string naming the route. */
    fun applyEarpieceRoute(reason: String): String {
        return try {
            val st = callAudioState ?: return "route=unknown (no CallAudioState, $reason)"
            val supported = st.supportedRouteMask
            if (supported and CallAudioState.ROUTE_EARPIECE == 0)
                return "route=${routeName(st.route)} earpiece not supported (supported=${supportedRoutes(supported)}, $reason)"
            if (st.route != CallAudioState.ROUTE_EARPIECE) setAudioRoute(CallAudioState.ROUTE_EARPIECE)
            "route=${routeName(callAudioState?.route ?: st.route)} (earpiece forced, supported=${supportedRoutes(supported)}, $reason)"
        } catch (e: Exception) { "route apply failed ($reason): ${e.message}" }
    }
    /** v1.7.19 Oppo silence: shell connects a fake wired headset
     *  (AudioSystem.setDeviceConnectionState) so telecom offers
     *  ROUTE_WIRED_HEADSET; pick it (or BLUETOOTH) so call audio
     *  goes to an absent device and the earpiece gets nothing.
     *  v1.7.14 proof: forceUse readback NONE, masterMute=null,
     *  restores=80 — those layers alone never silenced it. */
    fun applySilentRoute(reason: String): String {
        return try {
            val st = callAudioState ?: return "telecomSilent=false route=unknown (no CallAudioState, $reason)"
            val supported = st.supportedRouteMask
            val target = when {
                supported and CallAudioState.ROUTE_WIRED_HEADSET != 0 -> CallAudioState.ROUTE_WIRED_HEADSET
                supported and CallAudioState.ROUTE_BLUETOOTH != 0 -> CallAudioState.ROUTE_BLUETOOTH
                else -> 0
            }
            if (target == 0)
                return "telecomSilent=false route=${routeName(st.route)} no wired/BT route offered (supported=${supportedRoutes(supported)}, $reason)"
            if (st.route != target) setAudioRoute(target)
            val now = callAudioState?.route ?: st.route
            val silent = now == CallAudioState.ROUTE_WIRED_HEADSET ||
                now == CallAudioState.ROUTE_BLUETOOTH
            "telecomSilent=$silent route=${routeName(now)} (silent route picked, supported=${supportedRoutes(supported)}, $reason)"
        } catch (e: Exception) { "telecomSilent=false route apply failed ($reason): ${e.message}" }
    }
    /** Names of routes Android actually offers this call. Bluetooth/
     *  wired appear only when such a device is connected — there is
     *  no silent/virtual route a third-party InCallService can pick
     *  (Samsung continuity uses a privileged system audio path). */
    fun supportedRoutes(mask: Int): String = listOf(
        CallAudioState.ROUTE_EARPIECE to "EARPIECE",
        CallAudioState.ROUTE_BLUETOOTH to "BLUETOOTH",
        CallAudioState.ROUTE_WIRED_HEADSET to "WIRED_HEADSET",
        CallAudioState.ROUTE_SPEAKER to "SPEAKER",
    ).filter { mask and it.first != 0 }.joinToString("+") { it.second }
        .ifEmpty { "none(mask=$mask)" }
    fun routeName(route: Int): String = when (route) {
        CallAudioState.ROUTE_EARPIECE -> "EARPIECE"
        CallAudioState.ROUTE_BLUETOOTH -> "BLUETOOTH"
        CallAudioState.ROUTE_WIRED_HEADSET -> "WIRED_HEADSET"
        CallAudioState.ROUTE_SPEAKER -> "SPEAKER"
        else -> "route$route"
    }
    override fun onCallAudioStateChanged(state: CallAudioState) {
        log("Telecom audio route changed: ${routeName(state.route)} supported=${supportedRoutes(state.supportedRouteMask)} muted=${state.isMuted}")
        GatewayService.instance?.onCallAudioRouteChanged(state.route)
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
    /** v1.5.0 hold/resume. Only when telecom says the call can hold;
     *  otherwise refuse plainly instead of guessing. */
    fun canHold(c: Call?): Boolean = try {
        c != null && (c.details?.callCapabilities ?: 0) and
            Call.Details.CAPABILITY_HOLD != 0
    } catch (e: Exception) { false }
    fun hold(): Boolean {
        val c = currentCall ?: run { log("Hold refused: no telecom call"); return false }
        if (c.state != Call.STATE_ACTIVE) {
            log("Hold refused: call state=${stateName(c.state)}, not active"); return false }
        if (!canHold(c)) { log("Hold refused: carrier/call does not allow hold (CAPABILITY_HOLD absent)"); return false }
        return try { c.hold(); log("HOLD sent (explicit iPhone tap)"); true }
        catch (e: Exception) { log("Hold failed: ${e.message}"); false }
    }
    fun unhold(): Boolean {
        val c = currentCall ?: run { log("Resume refused: no telecom call"); return false }
        if (c.state != Call.STATE_HOLDING) {
            log("Resume refused: call state=${stateName(c.state)}, not holding"); return false }
        return try { c.unhold(); log("UNHOLD/resume sent (explicit iPhone tap)"); true }
        catch (e: Exception) { log("Resume failed: ${e.message}"); false }
    }
    /**
     * v1.5.0 swap waiting/held call. Safe path only: current call must
     * support hold. Hold current -> answer waiting (or unhold held).
     * If hold is not allowed we refuse and the caller keeps the
     * reject-second option — answering would drop the live call.
     */
    fun swap(): String {
        val cur = currentCall ?: return "no live call to swap from"
        val waiting = waitingCall
        val held = heldCall
        if (waiting != null && waiting.state == Call.STATE_RINGING) {
            if (!canHold(cur)) return "this call cannot be put on hold, so swapping would drop it — reject the second call instead"
            return try {
                cur.hold()
                heldCall = cur; currentCall = waiting; waitingCall = null
                waiting.answer(android.telecom.VideoProfile.STATE_AUDIO_ONLY)
                log("SWAP: held current, answered waiting (explicit iPhone tap)")
                ""
            } catch (e: Exception) { log("Swap failed: ${e.message}"); "swap failed: ${e.message}" }
        }
        if (held != null && held.state == Call.STATE_HOLDING) {
            if (!canHold(cur)) return "this call cannot be put on hold, so swapping back would drop it"
            return try {
                cur.hold()
                val back = held; heldCall = cur; currentCall = back
                back.unhold()
                log("SWAP BACK: held current, resumed held call (explicit iPhone tap)")
                ""
            } catch (e: Exception) { log("Swap back failed: ${e.message}"); "swap failed: ${e.message}" }
        }
        return "no waiting or held call to swap to"
    }
    /** v1.5.0 gateway mute via InCallService (telecom-level). */
    fun setTelecomMuted(muted: Boolean): Boolean = try {
        setMuted(muted); log("Gateway telecom mute=$muted"); true
    } catch (e: Exception) { log("setMuted failed: ${e.message}"); false }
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
