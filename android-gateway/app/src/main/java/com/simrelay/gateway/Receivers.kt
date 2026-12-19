package com.simrelay.gateway
import android.content.*
import android.provider.Telephony
class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        for (m in Telephony.Sms.Intents.getMessagesFromIntent(i) ?: emptyArray()) {
            GatewayService.instance?.onSmsReceived(m.originatingAddress ?: "", m.messageBody ?: "", m.timestampMillis)
        }
    }
}
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        c.startForegroundService(Intent(c, GatewayService::class.java))
    }
}

/** Third incoming-detection path: PHONE_STATE broadcast. Works even if
 *  the PhoneStateListener was GC'd and the app is not default dialer.
 *  Starts the gateway service if needed so the event is never dropped. */
class PhoneStateReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        val state = i.getStringExtra(android.telephony.TelephonyManager.EXTRA_STATE) ?: return
        val number = i.getStringExtra(android.telephony.TelephonyManager.EXTRA_INCOMING_NUMBER) ?: ""
        val svc = GatewayService.instance
        if (svc != null) { svc.onPhoneStateBroadcast(state, number); return }
        // Service not running: stash + start it; it replays on create.
        GatewayService.pendingPhoneState = state to number
        try { c.startForegroundService(Intent(c, GatewayService::class.java)) } catch (e: Exception) { }
    }
}
