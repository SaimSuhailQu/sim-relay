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
import android.graphics.drawable.GradientDrawable
import kotlin.math.sin
import kotlin.math.PI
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
        // Noir Graphite + ASCII waves, same values as SSmart POS:
        // screenBase #070708, card gradient #17171A->#101012 at pattern
        // alpha 0.42, hairline #14FFFFFF, waves ink #2EA0A0AF.
        fun cardBg(): GradientDrawable = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.argb(107, 0x17, 0x17, 0x1A), Color.argb(107, 0x10, 0x10, 0x12))).apply {
            cornerRadius = 48f; setStroke(2, Color.argb(20, 255, 255, 255)) }
        fun waves(): String {
            val chars = " .:-=+*#%@"; val cols = 64; val rows = 110
            val sb = StringBuilder()
            for (r in 0 until rows) {
                for (c in 0 until cols) {
                    val x = c.toDouble() / cols; val y = r.toDouble() / rows
                    val w = 0.5 + 0.5 * sin((x * 3 + y * 6) * PI + sin(x * 10) * 1.2)
                    sb.append(chars[(w * 0.55 * chars.length).toInt().coerceIn(0, chars.length - 1)])
                }
                sb.append('\n')
            }
            return sb.toString()
        }
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(48, 64, 48, 48) }
        fun tv(t: String, size: Float, color: String = "#F5F5F4") = TextView(this).apply {
            text = t; textSize = size; setTextColor(Color.parseColor(color)); gravity = Gravity.CENTER }
        root.addView(tv("SIM Relay Gateway", 26f))
        root.addView(tv("Pairing code", 14f, "#8E8E93"))
        root.addView(tv(code, 40f))
        root.addView(tv("Local address: $ip:${GatewayService.PORT}", 15f, "#8E8E93"))
        val qr = ImageView(this)
        qr.setImageBitmap(qrBitmap("simrelay://pair?code=$code&host=$ip&port=${GatewayService.PORT}", 560))
        root.addView(qr, LinearLayout.LayoutParams(560, 560).apply { gravity = Gravity.CENTER })
        status = tv("", 14f, "#3CDC78"); root.addView(status)
        root.addView(tv("Connected devices", 16f))
        devicesView = tv("No clients paired yet", 14f, "#8E8E93"); root.addView(devicesView)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Refresh device list"; setOnClickListener { refreshDevices() } })
        val relayInput = EditText(this).apply { hint = "Internet relay URL (wss://…) — optional"
            setText(Prefs.relayUrl(this@MainActivity)); background = cardBg(); setTextColor(Color.parseColor("#F5F5F4")); setHintTextColor(Color.parseColor("#6E6E72")) }
        root.addView(relayInput)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Save relay URL + restart service"; setOnClickListener {
            Prefs.setRelayUrl(this@MainActivity, relayInput.text.toString().trim())
            stopService(Intent(this@MainActivity, GatewayService::class.java)); startGateway() } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Audio mode: ${Prefs.audioMode(this@MainActivity)} (tap to toggle)"; setOnClickListener {
            val next = if (Prefs.audioMode(this@MainActivity) == "voicecall") "acoustic" else "voicecall"
            Prefs.setAudioMode(this@MainActivity, next); text = "Audio mode: $next (tap to toggle)" } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Allow background / battery exemption"; setOnClickListener {
            try { startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"))) } catch (e: Exception) { } } })
        root.addView(tv("Keep this phone charged, SIM inside, Wi-Fi/data on. Grant every permission. " +
            "Samsung: Settings → Battery → disable optimisation for this app, and allow background activity.", 13f, "#8E8E93"))
        val frame = FrameLayout(this).apply { setBackgroundColor(Color.parseColor("#070708")) }
        frame.addView(TextView(this).apply { text = waves(); typeface = Typeface.MONOSPACE
            textSize = 9f; setLineSpacing(0f, 1.15f)
            setTextColor(Color.argb(46, 0xA0, 0xA0, 0xAF)) },
            FrameLayout.LayoutParams(-1, -1))
        frame.addView(ScrollView(this).apply { addView(root) })
        setContentView(frame)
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
