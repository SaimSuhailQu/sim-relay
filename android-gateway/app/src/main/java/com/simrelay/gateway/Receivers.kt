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
