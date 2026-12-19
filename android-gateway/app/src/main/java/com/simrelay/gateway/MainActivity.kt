package com.simrelay.gateway
import android.Manifest
import android.app.Activity
import android.content.*
import android.graphics.*
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.*
import android.provider.Settings
import android.view.Gravity
import android.widget.*
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter

class MainActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var devicesView: TextView
    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        val perms = arrayOf(Manifest.permission.RECEIVE_SMS, Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS,
            Manifest.permission.READ_PHONE_STATE, Manifest.permission.CALL_PHONE, Manifest.permission.ANSWER_PHONE_CALLS,
            Manifest.permission.READ_CONTACTS, Manifest.permission.READ_CALL_LOG, Manifest.permission.RECORD_AUDIO)
        requestPermissions(perms, 1)
        val code = Prefs.pairingCode(this)
        val ip = localIp()
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(48, 64, 48, 48)
            setBackgroundColor(Color.parseColor("#070708")) }
        fun tv(t: String, size: Float, color: String = "#F2F2F5") = TextView(this).apply {
            text = t; textSize = size; setTextColor(Color.parseColor(color)); gravity = Gravity.CENTER }
        root.addView(tv("SIM Relay Gateway", 26f))
        root.addView(tv("Pairing code", 14f, "#9A9AA5"))
        root.addView(tv(code, 40f))
        root.addView(tv("Local address: $ip:${GatewayService.PORT}", 15f, "#9A9AA5"))
        val qr = ImageView(this)
        qr.setImageBitmap(qrBitmap("simrelay://pair?code=$code&host=$ip&port=${GatewayService.PORT}", 560))
        root.addView(qr, LinearLayout.LayoutParams(560, 560).apply { gravity = Gravity.CENTER })
        status = tv("", 14f, "#3CDC78"); root.addView(status)
        root.addView(tv("Connected devices", 16f))
        devicesView = tv("No clients paired yet", 14f, "#9A9AA5"); root.addView(devicesView)
        root.addView(Button(this).apply { text = "Refresh device list"; setOnClickListener { refreshDevices() } })
        val relayInput = EditText(this).apply { hint = "Internet relay URL (wss://…) — optional"
            setText(Prefs.relayUrl(this@MainActivity)); setTextColor(Color.WHITE); setHintTextColor(Color.GRAY) }
        root.addView(relayInput)
        root.addView(Button(this).apply { text = "Save relay URL + restart service"; setOnClickListener {
            Prefs.setRelayUrl(this@MainActivity, relayInput.text.toString().trim())
            stopService(Intent(this@MainActivity, GatewayService::class.java)); startGateway() } })
        root.addView(Button(this).apply { text = "Audio mode: ${Prefs.audioMode(this@MainActivity)} (tap to toggle)"; setOnClickListener {
            val next = if (Prefs.audioMode(this@MainActivity) == "voicecall") "acoustic" else "voicecall"
            Prefs.setAudioMode(this@MainActivity, next); text = "Audio mode: $next (tap to toggle)" } })
        root.addView(Button(this).apply { text = "Allow background / battery exemption"; setOnClickListener {
            try { startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"))) } catch (e: Exception) { } } })
        root.addView(tv("Keep this phone charged, SIM inside, Wi-Fi/data on. Grant every permission. " +
            "Samsung: Settings → Battery → disable optimisation for this app, and allow background activity.", 13f, "#9A9AA5"))
        setContentView(ScrollView(this).apply { addView(root) })
        startGateway()
    }
    override fun onResume() { super.onResume()
        status.text = if (GatewayService.instance != null) "Gateway running" else "Gateway starting…"
        refreshDevices() }
    private fun refreshDevices() {
        devicesView.text = GatewayService.instance?.deviceSummary() ?: "Gateway starting…" }
    private fun startGateway() { startForegroundService(Intent(this, GatewayService::class.java)) }
    private fun localIp(): String = try {
        val wm = applicationContext.getSystemService(WIFI_SERVICE) as WifiManager
        @Suppress("DEPRECATION") val ip = wm.connectionInfo.ipAddress
        "%d.%d.%d.%d".format(ip and 0xff, ip shr 8 and 0xff, ip shr 16 and 0xff, ip shr 24 and 0xff)
    } catch (e: Exception) { "?" }
    private fun qrBitmap(content: String, size: Int): Bitmap {
        val bits = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, size, size)
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.RGB_565)
        for (x in 0 until size) for (y in 0 until size)
            bmp.setPixel(x, y, if (bits[x, y]) Color.BLACK else Color.WHITE)
        return bmp
    }
}
