package com.simrelay.gateway
import android.content.*
import android.provider.Telephony

/** Every receiver is crash-guarded: a receiver exception must never
 *  take the gateway (or a ringing call) down with it. */
class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        try {
            for (m in Telephony.Sms.Intents.getMessagesFromIntent(i) ?: emptyArray()) {
                GatewayService.instance?.onSmsReceived(
                    m.originatingAddress ?: "", m.messageBody ?: "", m.timestampMillis)
            }
        } catch (e: Exception) { }
    }
}

/** Boot / quick-boot / app-updated restart: gateway comes back by
 *  itself after reboot or an APK update, no tap needed. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        try {
            Prefs.audit(c, "Gateway restart triggered (${i.action})")
            c.startForegroundService(Intent(c, GatewayService::class.java))
        } catch (e: Exception) { }
    }
}

/** Third incoming-detection path: PHONE_STATE broadcast. Works even if
 *  the PhoneStateListener was GC'd and the app is not default dialer.
 *  Starts the gateway service if needed so the event is never dropped. */
class PhoneStateReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        try {
            val state = i.getStringExtra(android.telephony.TelephonyManager.EXTRA_STATE) ?: return
            val number = i.getStringExtra(android.telephony.TelephonyManager.EXTRA_INCOMING_NUMBER) ?: ""
            val svc = GatewayService.instance
            if (svc != null) { svc.onPhoneStateBroadcast(state, number); return }
            // Service not running: stash + start it; it replays on create.
            GatewayService.pendingPhoneState = state to number
            try { c.startForegroundService(Intent(c, GatewayService::class.java)) }
            catch (e: Exception) { }
        } catch (e: Exception) { }
    }
}
