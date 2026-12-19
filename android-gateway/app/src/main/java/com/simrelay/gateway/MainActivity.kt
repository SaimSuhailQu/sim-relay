package com.simrelay.gateway
import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.*
import android.graphics.*
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.*
import android.provider.Settings
import android.telecom.TelecomManager
import android.text.InputType
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.widget.*
import android.graphics.drawable.GradientDrawable
import kotlin.math.sin
import kotlin.math.PI
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter

class MainActivity : Activity() {
    private lateinit var status: TextView
    private lateinit var devicesView: TextView
    private lateinit var callView: TextView
    private lateinit var diagView: TextView
    private lateinit var callRow: LinearLayout
    private lateinit var unlockBtn: Button
    private lateinit var lockSwitch: Switch
    private lateinit var pinBtn: Button
    private lateinit var blockListView: TextView
    private lateinit var qrView: ImageView
    private lateinit var pillView: TextView
    private lateinit var scrollView: ScrollView
    private var lastQrPayload = ""
    private var updatingSwitch = false
    private val permsList = arrayOf(Manifest.permission.RECEIVE_SMS, Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS,
        Manifest.permission.READ_PHONE_STATE, Manifest.permission.CALL_PHONE, Manifest.permission.ANSWER_PHONE_CALLS,
        Manifest.permission.READ_CONTACTS, Manifest.permission.READ_CALL_LOG, Manifest.permission.RECORD_AUDIO)
    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        requestPermissions(permsList, 1)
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
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(48, 64, 48, 300) } // bottom clearance: last row never hides behind floating pill
        fun tv(t: String, size: Float, color: String = "#F5F5F4") = TextView(this).apply {
            text = t; textSize = size; setTextColor(Color.parseColor(color)); gravity = Gravity.CENTER }
        root.addView(tv("SIM Relay Gateway", 26f))
        root.addView(tv("Pairing code", 14f, "#8E8E93"))
        root.addView(tv(code, 40f))
        root.addView(tv("Local address: $ip:${GatewayService.PORT}", 15f, "#8E8E93"))
        root.addView(tv("Scan with iPhone: Settings → Scan to pair", 14f, "#3CDC78"))
        qrView = ImageView(this)
        refreshQr()
        root.addView(qrView, LinearLayout.LayoutParams(560, 560).apply { gravity = Gravity.CENTER })
        status = tv("", 14f, "#3CDC78"); root.addView(status)
        root.addView(tv("Call control (answer / end)", 16f))
        callView = tv("Checking…", 14f, "#8E8E93"); root.addView(callView)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Set as default phone app (needed for answer/end)"
            setOnClickListener { requestDefaultDialer() } })
        callRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        callRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Answer"; setOnClickListener { GatewayService.instance?.localAnswer(); refreshCall() } })
        callRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#FF5A5A"))
            text = "End / Reject"; setOnClickListener { GatewayService.instance?.localHangup(); refreshCall() } })
        root.addView(callRow)
        // Shown instead of Answer/End while the control lock is on: the S8
        // displays call status only, with no way to cut the iPhone's call.
        unlockBtn = Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "🔒 Call controls locked — tap to unlock with PIN"
            setOnClickListener { unlockFlow() } }
        root.addView(unlockBtn)
        root.addView(tv("Call-control lock", 16f))
        lockSwitch = Switch(this).apply {
            text = "Lock call controls on this phone"
            setTextColor(Color.parseColor("#F5F5F4")); textSize = 15f
            isChecked = Prefs.lockEnabled(this@MainActivity)
            setOnCheckedChangeListener { _, checked ->
                if (updatingSwitch) return@setOnCheckedChangeListener
                if (checked) {
                    Prefs.setLockEnabled(this@MainActivity, true); ControlLock.relock()
                    GatewayService.instance?.diag("Call-control lock turned ON in settings")
                    GatewayService.instance?.broadcastStatus(); refreshCall()
                } else {
                    // Turning the lock OFF always needs the PIN. No PIN yet?
                    // Set one first — otherwise anyone holding the S8 could
                    // simply switch the protection off.
                    revertSwitch()
                    if (!Prefs.hasPin(this@MainActivity)) {
                        Toast.makeText(this@MainActivity,
                            "Set a PIN first, then you can turn the lock off with it",
                            Toast.LENGTH_LONG).show()
                        setPinFlow { }
                    } else promptPin("Enter PIN to turn the lock OFF") {
                        Prefs.setLockEnabled(this@MainActivity, false)
                        GatewayService.instance?.diag("Call-control lock turned OFF in settings (PIN verified)")
                        GatewayService.instance?.broadcastStatus(); refreshCall()
                    }
                }
            } }
        root.addView(lockSwitch)
        pinBtn = Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = if (Prefs.hasPin(this@MainActivity)) "Change PIN" else "Set PIN (needed to unlock)"
            setOnClickListener {
                if (Prefs.hasPin(this@MainActivity))
                    promptPin("Enter current PIN") { setPinFlow { } }
                else setPinFlow { }
            } }
        root.addView(pinBtn)
        root.addView(tv("While locked, this phone only shows call status — nobody can " +
            "answer, reject or end the call from the S8. Your iPhone keeps full control. " +
            "Unlocking lasts until the call ends or 2 minutes, then it re-locks itself.", 13f, "#8E8E93"))
        root.addView(tv("Blocked numbers (auto-rejected)", 16f))
        blockListView = tv("No blocked numbers", 14f, "#8E8E93"); root.addView(blockListView)
        val blockInput = EditText(this).apply { hint = "Number to block"
            inputType = InputType.TYPE_CLASS_PHONE
            background = cardBg(); setTextColor(Color.parseColor("#F5F5F4"))
            setHintTextColor(Color.parseColor("#6E6E72")) }
        root.addView(blockInput)
        val blockRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        blockRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#FF5A5A"))
            text = "Block number"; setOnClickListener {
                val n = blockInput.text.toString().trim()
                if (n.isBlank()) return@setOnClickListener
                gatedBlockEdit {
                    Prefs.addBlocked(this@MainActivity, n); blockInput.text.clear()
                    GatewayService.instance?.diag("Blocked number added on S8: $n")
                    GatewayService.instance?.broadcastStatus(); refreshCall()
                } } })
        blockRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Unblock number"; setOnClickListener {
                val n = blockInput.text.toString().trim()
                if (n.isBlank()) return@setOnClickListener
                gatedBlockEdit {
                    Prefs.removeBlocked(this@MainActivity, n); blockInput.text.clear()
                    GatewayService.instance?.diag("Blocked number removed on S8: $n")
                    GatewayService.instance?.broadcastStatus(); refreshCall()
                } } })
        root.addView(blockRow)
        root.addView(tv("Blocked callers are rejected automatically and never ring your iPhone. " +
            "Editing this list on the S8 needs the PIN while the lock is on.", 13f, "#8E8E93"))
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Grant permissions again"; setOnClickListener { requestPermissions(permsList, 1) } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Open app settings (permissions)"; setOnClickListener {
                try { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName"))) } catch (e: Exception) { } } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Send test ring to iPhones"
            setOnClickListener {
                val svc = GatewayService.instance
                if (svc == null) { startGateway(); Toast.makeText(this@MainActivity, "Gateway starting — tap again in a few seconds", Toast.LENGTH_LONG).show() }
                else { svc.sendTestRing(); Toast.makeText(this@MainActivity, "Test ring sent — iPhone should ring 'Test ring'", Toast.LENGTH_LONG).show() }
                refreshCall() } })
        root.addView(tv("Test ring isolates the fault: if the iPhone rings, transport is fine and only SIM-call detection/default-phone-app needs fixing; if it does not ring, the connection/path is the problem.", 13f, "#8E8E93"))
        root.addView(tv("Diagnostics (call commands)", 16f))
        diagView = tv("No call commands yet", 12f, "#8E8E93").apply { gravity = Gravity.START }
        root.addView(diagView)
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
        scrollView = ScrollView(this).apply { addView(root) }
        frame.addView(scrollView)
        // Floating status pill, SSmart POS style: capsule, translucent
        // graphite (floatingAlpha 0.50), hairline border, always
        // visible over the page. Android has no cheap backdrop blur
        // for a plain View on API 28, so translucency carries the look;
        // the waves show through. Tap scrolls to status/call section;
        // it never answers/ends a call (control lock stays intact).
        pillView = TextView(this).apply {
            text = "● Gateway starting…"; textSize = 14f
            setTextColor(Color.parseColor("#F5F5F4")); gravity = Gravity.CENTER
            setPadding(56, 30, 56, 30); maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.argb(128, 0x17, 0x17, 0x1A),
                           Color.argb(128, 0x10, 0x10, 0x12))).apply {
                cornerRadius = 999f; setStroke(2, Color.argb(40, 255, 255, 255)) }
            setOnClickListener {
                val svc = GatewayService.instance
                val target = if (svc != null && svc.callStateName() != "idle")
                    callView.top else 0
                scrollView.smoothScrollTo(0, target)
                refreshCall()
            }
        }
        frame.addView(pillView, FrameLayout.LayoutParams(-2, -2).apply {
            gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
            setMargins(48, 0, 48, 42) })
        setContentView(frame)
        startGateway()
    }
    override fun onResume() { super.onResume()
        status.text = if (GatewayService.instance != null) "Gateway running" else "Gateway starting…"
        refreshDevices(); refreshCall()
        // Poll while visible so call state + diagnostics stay live.
        val h = Handler(Looper.getMainLooper())
        h.postDelayed(object : Runnable { override fun run() {
            if (!isFinishing) { refreshCall(); h.postDelayed(this, 1000) } } }, 1000) }
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        // Listener registered before READ_PHONE_STATE was granted may
        // never deliver — re-register now that permissions settled.
        GatewayService.instance?.refreshCallListener()
        GatewayService.instance?.diag("Permissions settled — call listener re-registered")
        refreshCall()
    }
    override fun onNewIntent(intent: Intent?) { super.onNewIntent(intent); setIntent(intent); refreshCall() }
    private fun revertSwitch() {
        updatingSwitch = true
        lockSwitch.isChecked = Prefs.lockEnabled(this)
        updatingSwitch = false
    }
    private fun pinInput(hint: String) = EditText(this).apply {
        this.hint = hint
        inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
        setTextColor(Color.parseColor("#F5F5F4")); setHintTextColor(Color.parseColor("#6E6E72"))
        gravity = Gravity.CENTER; textSize = 22f
    }
    private fun pinDialog(title: String, input: EditText, ok: (String) -> Unit) {
        AlertDialog.Builder(this, android.R.style.Theme_Material_Dialog_Alert)
            .setTitle(title).setView(input)
            .setPositiveButton("OK") { _, _ -> ok(input.text.toString().trim()) }
            .setNegativeButton("Cancel", null).show()
    }
    /** Ask for the existing PIN; [onOk] runs only if it verifies. */
    private fun promptPin(title: String, onOk: () -> Unit) {
        pinDialog(title, pinInput("PIN")) { pin ->
            if (Prefs.verifyPin(this, pin)) onOk()
            else {
                GatewayService.instance?.diag("LOCKED: wrong PIN entered on S8 — refused")
                Toast.makeText(this, "Wrong PIN", Toast.LENGTH_SHORT).show()
                refreshCall()
            }
        }
    }
    /** Set a new 4-6 digit PIN (enter + confirm). Stored salted+hashed. */
    private fun setPinFlow(after: () -> Unit) {
        pinDialog("Set PIN (4-6 digits)", pinInput("New PIN")) { first ->
            if (first.length !in 4..6 || !first.all { it.isDigit() }) {
                Toast.makeText(this, "PIN must be 4-6 digits", Toast.LENGTH_SHORT).show()
                return@pinDialog
            }
            pinDialog("Confirm PIN", pinInput("Repeat PIN")) { second ->
                if (first != second) {
                    Toast.makeText(this, "PINs do not match — try again", Toast.LENGTH_SHORT).show()
                } else {
                    Prefs.setPin(this, first)
                    GatewayService.instance?.diag("Call-control PIN set/changed on S8")
                    GatewayService.instance?.broadcastStatus()
                    Toast.makeText(this, "PIN saved", Toast.LENGTH_SHORT).show()
                    after()
                }
                refreshCall()
            }
        }
    }
    /** Block-list editing on the S8 is behind the PIN while the lock is on. */
    private fun gatedBlockEdit(action: () -> Unit) {
        when {
            !Prefs.lockEnabled(this) || ControlLock.isTemporarilyUnlocked(this) -> action()
            !Prefs.hasPin(this) -> {
                Toast.makeText(this, "Set a PIN first — block list is locked",
                    Toast.LENGTH_LONG).show()
                setPinFlow { gatedBlockEdit(action) }
            }
            else -> promptPin("Enter PIN to edit blocked numbers") { action() }
        }
    }
    private fun unlockFlow() {
        if (!Prefs.hasPin(this)) {
            // No PIN yet: lock stays effective; set one, then unlock with it.
            Toast.makeText(this, "Set a PIN first — controls stay locked until then",
                Toast.LENGTH_LONG).show()
            setPinFlow { unlockFlow() }
            return
        }
        promptPin("Enter PIN to unlock call controls") {
            ControlLock.unlock()
            GatewayService.instance?.diag(
                "Call controls unlocked on S8 with PIN (re-locks when call ends or after 2 minutes)")
            GatewayService.instance?.broadcastStatus()
            refreshCall()
        }
    }
    // Hardware call keys (if a device has them) must not cut a locked call.
    // Note: the Power button is NOT delivered to apps — Android handles it
    // at OS level; see the Accessibility "Press Power key to end calls"
    // setting, which must be OFF on the S8.
    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        if ((keyCode == KeyEvent.KEYCODE_ENDCALL || keyCode == KeyEvent.KEYCODE_CALL) &&
            ControlLock.isLocked(this)) {
            GatewayService.instance?.diag("LOCKED: hardware call key pressed on S8 — ignored")
            return true
        }
        return super.onKeyDown(keyCode, event)
    }
    // Versioned pairing payload:
    // simrelay://pair?v=1&code=<CODE>&host=<S8-IP>&port=8765&relay=<wss-url>
    // Showing it while locked is fine: pairing still needs physical sight
    // of this screen, and the lock only guards call controls.
    private fun refreshQr() {
        if (!::qrView.isInitialized) return
        val payload = "simrelay://pair?v=1&code=${Prefs.pairingCode(this)}" +
            "&host=${localIp()}&port=${GatewayService.PORT}" +
            "&relay=${Uri.encode(Prefs.relayUrl(this))}"
        if (payload != lastQrPayload) {
            lastQrPayload = payload
            qrView.setImageBitmap(qrBitmap(payload, 560))
        }
    }
    private fun refreshCall() {
        if (!::callView.isInitialized) return
        refreshQr()
        val locked = ControlLock.isLocked(this)
        if (::callRow.isInitialized) callRow.visibility = if (locked) View.GONE else View.VISIBLE
        if (::unlockBtn.isInitialized) {
            unlockBtn.visibility = if (locked) View.VISIBLE else View.GONE
            unlockBtn.text = if (Prefs.hasPin(this))
                "🔒 Call controls locked — tap to unlock with PIN"
            else "🔒 Call controls locked — tap to set a PIN"
        }
        if (::lockSwitch.isInitialized) revertSwitch()
        if (::pinBtn.isInitialized) pinBtn.text =
            if (Prefs.hasPin(this)) "Change PIN" else "Set PIN (needed to unlock)"
        if (::blockListView.isInitialized) {
            val blocked = Prefs.blockedNumbers(this)
            blockListView.text = if (blocked.isEmpty()) "No blocked numbers"
                else blocked.joinToString("\n") { "🚫 $it" }
        }
        callView.text = GatewayService.instance?.callControlSummary()
            ?: "Gateway starting…"
        if (::pillView.isInitialized) {
            val batt = try {
                val i = registerReceiver(null,
                    IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                val lvl = i?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
                val scale = i?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
                if (lvl >= 0 && scale > 0) lvl * 100 / scale else -1
            } catch (e: Exception) { -1 }
            pillView.text = (GatewayService.instance?.pillSummary()
                ?: "● Gateway starting…") +
                if (batt >= 0) " · $batt%" else ""
        }
        val log = synchronized(GatewayService.diagLog) { GatewayService.diagLog.take(12) }
        diagView.text = if (log.isEmpty()) "No call commands yet" else log.joinToString("\n")
    }
    private fun requestDefaultDialer() {
        val tm = getSystemService(TelecomManager::class.java)
        if (tm.defaultDialerPackage == packageName) {
            Toast.makeText(this, "Already the default phone app", Toast.LENGTH_SHORT).show(); return
        }
        try {
            startActivity(Intent(TelecomManager.ACTION_CHANGE_DEFAULT_DIALER)
                .putExtra(TelecomManager.EXTRA_CHANGE_DEFAULT_DIALER_PACKAGE_NAME, packageName))
        } catch (e: Exception) {
            try { startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)) }
            catch (e2: Exception) {
                Toast.makeText(this, "Settings → Apps → Default apps → Phone app → SIM Relay Gateway",
                    Toast.LENGTH_LONG).show()
            }
        }
    }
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
