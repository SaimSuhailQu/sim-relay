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
import android.view.ViewGroup
import android.graphics.drawable.StateListDrawable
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
    private lateinit var revokeBox: LinearLayout
    private lateinit var auditView: TextView
    private lateinit var codeView: TextView
    private lateinit var healthView: TextView
    private lateinit var healthFixRow: LinearLayout
    private lateinit var ipView: TextView
    private lateinit var answerBtn: Button
    private lateinit var endBtn: Button
    private var lastRevokeSig = ""
    private var lastHealthSig = ""
    private lateinit var doctorView: TextView
    private var dashHero: TextView? = null
    private var dashChip: TextView? = null
    private var dashStats: TextView? = null
    private var dashBattery: TextView? = null
    private var dashSignal: TextView? = null
    private var dashClients: TextView? = null
    private var dashAudio: TextView? = null
    private var dashDoctor: TextView? = null
    private var dashActivity: TextView? = null
    private var dashBatterySub: TextView? = null
    private var dashSignalSub: TextView? = null
    private var dashClientsSub: TextView? = null
    private var dashAudioSub: TextView? = null
    private var digitRoot: View? = null
    private val pollHandler = Handler(Looper.getMainLooper())
    private val pollRunnable = object : Runnable { override fun run() {
        if (!isFinishing) { try { refreshCall() } catch (e: Throwable) { }
            pollHandler.postDelayed(this, 2000) } } }
    private var updatingSwitch = false
    private val permsList = arrayOf(Manifest.permission.RECEIVE_SMS, Manifest.permission.READ_SMS, Manifest.permission.SEND_SMS,
        Manifest.permission.READ_PHONE_STATE, Manifest.permission.CALL_PHONE, Manifest.permission.ANSWER_PHONE_CALLS,
        Manifest.permission.READ_CONTACTS, Manifest.permission.READ_CALL_LOG, Manifest.permission.RECORD_AUDIO,
        Manifest.permission.RECEIVE_MMS, Manifest.permission.READ_PHONE_NUMBERS)
    override fun onCreate(saved: Bundle?) {
        super.onCreate(saved)
        // Digit v1.7.17 opens-and-closes: any Error (not just
        // Exception) during UI/gateway startup must show a plain
        // recovery screen, never close silently.
        try { buildUi() } catch (e: Throwable) { showStartupError(e) }
    }
    private fun showStartupError(e: Throwable) {
        try { Prefs.audit(this, "Startup error shown: ${e.javaClass.simpleName} ${e.message}") } catch (_: Throwable) { }
        val tv = TextView(this).apply {
            text = "SIM Relay Digit could not start fully.\n\n" +
                "${e.javaClass.simpleName}: ${e.message}\n\n" +
                "Tap Retry. If it repeats, share this screen."
            textSize = 18f; setTextColor(Color.parseColor("#F5F5F4"))
            setPadding(24, 24, 24, 24)
        }
        val retry = Button(this).apply { text = "Retry"; textSize = 18f
            setOnClickListener { recreate() } }
        setContentView(LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#070708"))
            addView(tv); addView(retry)
        })
    }
    private fun buildUi() {
        val code = Prefs.pairingCode(this)
        val ip = localIp()
        // Clean dark surface (#070708) with solid elevated cards (#151518)
        // Noir Graphite (SSmart POS language): graphite gradient cards,
        // hairline border, green = ready/good, red = culprit/danger.
        fun cardBg(): GradientDrawable = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.parseColor("#1B1B20"), Color.parseColor("#101013"))).apply {
            cornerRadius = 56f; setStroke(2, Color.argb(36, 255, 255, 255)) }
        fun panelBg(): GradientDrawable = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.parseColor("#16161A"), Color.parseColor("#0E0E11"))).apply {
            cornerRadius = 48f; setStroke(2, Color.argb(28, 255, 255, 255)) }
        val digit = BuildConfig.DIGIT
        var mReady=0; var mPair=0; var mCall=0; var mPaired=0; var mHelp=0; var mMore=0; var mDoctor=0
        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()
        // Digit (~240x320 keypad): tiny padding, stacked full-width rows,
        // large text, D-pad focus (applyDigitLayout below). Oppo unchanged.
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL
            if (digit) setPadding(dp(8), dp(10), dp(8), dp(84))
            else setPadding(dp(16), dp(42), dp(16), dp(120)) } // bottom clearance: last row never hides behind floating pill
        if (digit) digitRoot = root
        fun tv(t: String, size: Float, color: String = "#F5F5F4") = TextView(this).apply {
            text = t; textSize = if (digit) DigitUi.textSize(size) else size
            setTextColor(Color.parseColor(color)); gravity = Gravity.CENTER
            if (digit) { setLineSpacing(0f, 1.15f); includeFontPadding = true }
            else {
                setLineSpacing(0f, 1.25f); includeFontPadding = true
                when {
                    size >= 26f -> { typeface = android.graphics.Typeface.DEFAULT_BOLD
                        letterSpacing = 0.02f; setPadding(0, dp(6), 0, dp(2)) }
                    // Section heading (green 18sp): graphite chip, left aligned
                    size == 18f && color == "#3CDC78" -> {
                        typeface = android.graphics.Typeface.DEFAULT_BOLD
                        letterSpacing = 0.04f; gravity = Gravity.START or Gravity.CENTER_VERTICAL
                        background = panelBg(); setPadding(dp(18), dp(14), dp(18), dp(14)) }
                    size == 16f -> { typeface = android.graphics.Typeface.DEFAULT_BOLD
                        gravity = Gravity.START; setPadding(dp(4), dp(10), dp(4), dp(2)) }
                    else -> setPadding(dp(6), dp(4), dp(6), dp(4))
                }
            } }

        if (digit) {
            root.addView(tv("SIM Relay Digit", 26f))
            root.addView(tv("v" + (try { packageManager.getPackageInfo(packageName, 0).versionName } catch (e: Exception) { "?" }) + " · encrypted · this phone holds the SIM", 13f, "#8E8E93"))
        } else {
            // Dashboard exactly as design composition: header, hero,
            // OVERVIEW 2x2 tiles, Doctor card, Recent activity.
            fun dt(t: String, size: Float, color: String = "#F5F5F4", bold: Boolean = false) =
                TextView(this).apply { text = t; textSize = size; tag = "dash"
                    setTextColor(Color.parseColor(color)); gravity = Gravity.START
                    includeFontPadding = true; setLineSpacing(0f, 1.15f)
                    if (bold) typeface = android.graphics.Typeface.DEFAULT_BOLD }
            fun dcard(green: Boolean = false) = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL; tag = "dash"
                background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                    if (green) intArrayOf(Color.parseColor("#0E3A22"), Color.parseColor("#071A10"))
                    else intArrayOf(Color.parseColor("#15151A"), Color.parseColor("#0C0C0F"))).apply {
                    cornerRadius = dp(22).toFloat()
                    setStroke(2, if (green) Color.argb(90, 60, 220, 120) else Color.argb(34, 255, 255, 255)) }
                setPadding(dp(18), dp(16), dp(18), dp(16))
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply {
                    topMargin = dp(6); bottomMargin = dp(6) } }
            fun chip(t: String) = dt(t, 12f, "#7DFFAA", true).apply {
                background = GradientDrawable().apply { cornerRadius = 999f
                    setColor(Color.argb(46, 60, 220, 120)); setStroke(2, Color.argb(90, 60, 220, 120)) }
                setPadding(dp(12), dp(6), dp(12), dp(6)) }
            fun wave(rows: Int, cols: Int): String {
                val glyphs = ".:-=+*#"
                return (0 until rows).joinToString("\n") { r ->
                    buildString { for (c in 0 until cols) {
                        val y = (sin(c * 0.32) * 2.2 + sin(c * 0.11 + 1.0) * 1.6 + rows / 2).toInt()
                        append(if (kotlin.math.abs(y - r) <= 1) glyphs[(c + r) % glyphs.length] else ' ') } } } }
            // Header: icon box + SIM Relay/GATEWAY + status, bell + avatar
            val header = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL; tag = "dash"
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply { bottomMargin = dp(10) } }
            header.addView(dt("▦", 24f, "#F5F5F4", true).apply { gravity = Gravity.CENTER
                background = panelBg(); setPadding(dp(12), dp(8), dp(12), dp(8)) })
            header.addView(LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; tag = "dash"
                setPadding(dp(14), 0, 0, 0)
                addView(dt("SIM Relay", 21f, "#FFFFFF", true))
                addView(dt("GATEWAY", 11f, "#B9B9BE", true).apply { letterSpacing = 0.28f })
                addView(dt("● GW-01  •  This phone holds the SIM", 12f, "#C9C9CE"))
                layoutParams = LinearLayout.LayoutParams(0, -2, 1f) })
            header.addView(dt("🔔", 18f).apply { gravity = Gravity.CENTER
                background = panelBg(); setPadding(dp(12), dp(10), dp(12), dp(10)) })
            header.addView(dt("GW", 14f, "#FFFFFF", true).apply { gravity = Gravity.CENTER
                background = GradientDrawable().apply { shape = GradientDrawable.OVAL
                    setColor(Color.parseColor("#26262E")); setStroke(2, Color.argb(40,255,255,255)) }
                setPadding(dp(12), dp(12), dp(12), dp(12))
                layoutParams = LinearLayout.LayoutParams(-2, -2).apply { leftMargin = dp(10) } })
            root.addView(header)
            // Hero
            val hero = dcard()
            val heroTop = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash"
                gravity = Gravity.CENTER_VERTICAL }
            dashChip = chip("● Connected"); heroTop.addView(dashChip)
            heroTop.addView(dt("v" + (try { packageManager.getPackageInfo(packageName, 0).versionName } catch (e: Exception) { "?" }) + "  ·  $ip", 12f, "#8E8E93").apply {
                gravity = Gravity.END; layoutParams = LinearLayout.LayoutParams(0, -2, 1f) })
            hero.addView(heroTop)
            dashHero = dt("Relay Online", 36f, "#FFFFFF", true).apply { setPadding(0, dp(10), 0, 0); maxLines = 1 }
            hero.addView(dashHero)
            hero.addView(dt("SIM  •  Encrypted  •  Voice Bridge", 15f, "#C9C9CE"))
            hero.addView(dt(wave(7, 42), 10f, "#2FA866").apply {
                typeface = android.graphics.Typeface.MONOSPACE; setLineSpacing(0f, 1.05f)
                gravity = Gravity.END })
            hero.addView(dt("─".repeat(36), 10f, "#234434"))
            dashStats = dt("Call state\nIdle", 15f, "#EDEDEA", true)
            hero.addView(dashStats)
            root.addView(hero)
            // Overview tiles 2x2
            val ov = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash"
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(12) } }
            ov.addView(dt("OVERVIEW", 12f, "#C9C9CE", true).apply { letterSpacing = 0.22f }.apply {
                layoutParams = LinearLayout.LayoutParams(0, -2, 1f) })
            ov.addView(dt("View all  ›", 12f, "#8E8E93"))
            root.addView(ov)
            fun tile(icon: String, name: String, big: Float): Triple<LinearLayout, TextView, TextView> {
                val c = dcard(); c.layoutParams = LinearLayout.LayoutParams(0, -2, 1f).apply {
                    setMargins(dp(4), dp(4), dp(4), dp(4)) }
                c.setPadding(dp(16), dp(16), dp(16), dp(16))
                c.addView(dt("$icon  $name", 11f, "#C9C9CE", true).apply { maxLines = 1; letterSpacing = 0.14f })
                val v = dt("—", big, "#FFFFFF", true).apply { setPadding(0, dp(12), 0, dp(2)); maxLines = 1 }
                val sub = dt("", 13f, "#C9C9CE").apply { setPadding(0, dp(2), 0, dp(4)) }
                c.addView(v); c.addView(sub); return Triple(c, v, sub) }
            val row1 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash" }
            val (batCard, batV, batS) = tile("▭", "BATTERY", 34f); dashBattery = batV; dashBatterySub = batS
            val (sigCard, sigV, sigS) = tile("▂▄▆", "SIGNAL", 22f); dashSignal = sigV; dashSignalSub = sigS
            row1.addView(batCard); row1.addView(sigCard); root.addView(row1)
            val row2 = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash" }
            val (cliCard, cliV, cliS) = tile("👥", "CLIENTS", 34f); dashClients = cliV; dashClientsSub = cliS
            val (audCard, audV, audS) = tile("𝄜", "AUDIO", 22f); dashAudio = audV; dashAudioSub = audS
            audCard.addView(dt("▂▅▃▇▅▂▆▃▅▇▃▅▂▆▅▃", 16f, "#3CDC78").apply { maxLines = 1 })
            row2.addView(cliCard); row2.addView(audCard); root.addView(row2)
            // Doctor green card
            val doc = dcard(green = true)
            val docTop = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash"
                gravity = Gravity.CENTER_VERTICAL }
            docTop.addView(dt("✚", 26f, "#7DFFAA", true).apply { gravity = Gravity.CENTER
                background = panelBg(); setPadding(dp(12), dp(8), dp(12), dp(8)) })
            dashDoctor = dt("Doctor\nAll systems healthy", 22f, "#FFFFFF", true).apply {
                setPadding(dp(14), 0, 0, 0); layoutParams = LinearLayout.LayoutParams(0, -2, 1f) }
            docTop.addView(dashDoctor)
            doc.addView(docTop)
            doc.addView(dt(wave(4, 42), 9f, "#1E6B43").apply {
                typeface = android.graphics.Typeface.MONOSPACE; gravity = Gravity.END })
            val docRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash"
                gravity = Gravity.CENTER_VERTICAL }
            docRow.addView(chip("● SIM OK")); docRow.addView(chip("● Link OK").apply {
                layoutParams = LinearLayout.LayoutParams(-2, -2).apply { leftMargin = dp(8) } })
            docRow.addView(Button(this).apply { tag = "dash"; isAllCaps = false
                text = "Run diagnostics →"; textSize = 14f; maxLines = 1
                typeface = android.graphics.Typeface.DEFAULT_BOLD
                setTextColor(Color.parseColor("#06280F"))
                background = GradientDrawable().apply { cornerRadius = 999f
                    setColor(Color.parseColor("#8CFF6E")) }
                setPadding(dp(10), dp(12), dp(10), dp(12))
                layoutParams = LinearLayout.LayoutParams(0, -2, 1f).apply { leftMargin = dp(10) }
                setOnClickListener {
                    if (::doctorView.isInitialized) {
                        doctorView.text = GatewayService.instance?.doctorReport()
                            ?: "Gateway not running yet — wait a few seconds, tap again."
                        val bad = doctorView.text.contains("CULPRITS FOUND")
                        doctorView.setTextColor(Color.parseColor(if (bad) "#FF5A5A" else "#3CDC78"))
                        dashDoctor?.text = if (bad) "Doctor\nCulprit found — see below"
                            else "Doctor\nAll systems healthy"
                        scrollView.smoothScrollTo(0, doctorView.top) } } })
            doc.addView(docRow)
            root.addView(doc)
            // Recent activity
            val ra = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; tag = "dash"
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply { topMargin = dp(12) } }
            ra.addView(dt("RECENT ACTIVITY", 12f, "#C9C9CE", true).apply { letterSpacing = 0.22f }.apply {
                layoutParams = LinearLayout.LayoutParams(0, -2, 1f) })
            ra.addView(dt("Live ●", 12f, "#7DFFAA", true))
            root.addView(ra)
            val act = dcard()
            dashActivity = dt("No activity yet", 15f, "#EDEDEA")
            act.addView(dashActivity); root.addView(act)
        }
        mReady = root.childCount; root.addView(tv("1 · Check everything is ready", 18f, "#3CDC78"))
        healthView = tv("Checking…", 14f, "#F5F5F4").apply { gravity = Gravity.START
            if (!digit) { background = panelBg(); setPadding(dp(18), dp(16), dp(18), dp(16)) } }
        root.addView(healthView)
        healthFixRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        root.addView(healthFixRow)
        mPair = root.childCount; root.addView(tv("2 · Pair your iPhone", 18f, "#3CDC78"))
        root.addView(tv("Scan this QR with the iPhone (Settings → Scan to pair). Anyone who can see this QR can pair — treat it like a password.", 13f, "#8E8E93"))
        root.addView(tv("Pairing code — type this on the iPhone only if you can't scan (weaker than QR)", 14f, "#8E8E93"))
        codeView = tv(code, 40f).apply {
            if (!digit) { typeface = android.graphics.Typeface.MONOSPACE
                letterSpacing = 0.18f; background = panelBg()
                setPadding(dp(18), dp(18), dp(18), dp(18)) } }
        root.addView(codeView)
        ipView = tv("Same-Wi-Fi address: $ip:${GatewayService.PORT} (only needed for manual pairing)", 14f, "#8E8E93"); root.addView(ipView)
        qrView = ImageView(this).apply {
            contentDescription = "Pairing QR code — scan with the iPhone or web client"
            if (!digit) { background = GradientDrawable().apply {
                    setColor(Color.WHITE); cornerRadius = 56f }
                setPadding(dp(18), dp(18), dp(18), dp(18)) } }
        refreshQr()
        val qrPx = if (digit) DigitUi.qrSizePx(resources.displayMetrics.widthPixels, dp(16)) else 560
        root.addView(qrView, LinearLayout.LayoutParams(qrPx, qrPx).apply { gravity = Gravity.CENTER })
        status = tv("", 14f, "#3CDC78"); root.addView(status)
        mCall = root.childCount; root.addView(tv("3 · Call controls on this phone", 18f, "#3CDC78"))
        callView = tv("Checking…", 15f, "#F5F5F4").apply {
            if (!digit) { background = panelBg(); setPadding(dp(18), dp(16), dp(18), dp(16))
                typeface = android.graphics.Typeface.DEFAULT_BOLD } }
        root.addView(callView)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Set as default phone app (needed for answer/end)"
            setOnClickListener { requestDefaultDialer() } })
        callRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        answerBtn = Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Answer"; setOnClickListener { GatewayService.instance?.localAnswer(); refreshCall() } }
        callRow.addView(answerBtn)
        endBtn = Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#FF5A5A"))
            text = "Reject"; setOnClickListener { GatewayService.instance?.localHangup(); refreshCall() } }
        callRow.addView(endBtn)
        root.addView(callRow)
        // Shown instead of Answer/End while the control lock is on: the S8
        // displays call status only, with no way to cut the iPhone's call.
        unlockBtn = Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "🔒 Call controls locked — tap to unlock with PIN"
            setOnClickListener { unlockFlow() } }
        root.addView(unlockBtn)
        root.addView(tv("Lock Answer/End on this phone (default: ON)", 16f))
        lockSwitch = Switch(this).apply {
            text = "Lock call controls on this phone"
            setTextColor(Color.parseColor("#F5F5F4")); textSize = 15f
            isChecked = Prefs.lockEnabled(this@MainActivity)
            setOnCheckedChangeListener { _, checked ->
                if (updatingSwitch) return@setOnCheckedChangeListener
                if (checked) {
                    Prefs.setLockEnabled(this@MainActivity, true); ControlLock.relock()
                    GatewayService.instance?.audit("Call-control lock turned ON on S8")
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
                        GatewayService.instance?.audit("Call-control lock turned OFF on S8 (PIN verified)")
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
        root.addView(tv("Pairing security", 16f))
        root.addView(tv("Scan the QR above to pair with strong encryption. " +
            "Typing the code only also works, but is weaker — the relay can see the code. " +
            "Rotating generates a new code + secret and cuts off every paired phone until it re-scans.",
            13f, "#8E8E93"))
        root.addView(Button(this).apply { background = cardBg()
            setTextColor(Color.parseColor("#FF5A5A"))
            text = "Rotate pairing code (cut off all phones)"
            setOnClickListener {
                AlertDialog.Builder(this@MainActivity, android.R.style.Theme_Material_Dialog_Alert)
                    .setTitle("Rotate pairing code?")
                    .setMessage("Old code stops working immediately. Every iPhone must scan the new QR to reconnect.")
                    .setPositiveButton("Rotate") { _, _ ->
                        gatedBlockEdit("rotate the pairing code") {
                            GatewayService.instance?.rotatePairing()
                                ?: run { Prefs.rotatePairing(this@MainActivity)
                                    Prefs.audit(this@MainActivity, "Pairing code ROTATED (service was stopped)") }
                            lastQrPayload = ""; refreshQr(); refreshCall()
                            Toast.makeText(this@MainActivity,
                                "New pairing code: ${Prefs.pairingCode(this@MainActivity)} — re-scan QR on iPhones",
                                Toast.LENGTH_LONG).show()
                        }
                    }
                    .setNegativeButton("Cancel", null).show()
            } })
        mPaired = root.childCount; root.addView(tv("4 · Paired phones — revoke a lost phone", 18f, "#3CDC78"))
        revokeBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        root.addView(revokeBox)
        root.addView(tv("Blocked numbers — auto-rejected, never ring iPhone", 16f))
        blockListView = tv("No blocked numbers", 14f, "#8E8E93"); root.addView(blockListView)
        val blockInput = EditText(this).apply { hint = "Number to block, e.g. 03xx-xxxxxxx"
            inputType = InputType.TYPE_CLASS_PHONE
            background = cardBg(); setTextColor(Color.parseColor("#F5F5F4"))
            setHintTextColor(Color.parseColor("#6E6E72")) }
        root.addView(blockInput)
        val blockRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        blockRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#FF5A5A"))
            text = "Block number"; setOnClickListener {
                val n = blockInput.text.toString().trim()
                if (n.isBlank()) { Toast.makeText(this@MainActivity, "Type a number first", Toast.LENGTH_SHORT).show(); return@setOnClickListener }
                gatedBlockEdit {
                    Prefs.addBlocked(this@MainActivity, n); blockInput.text.clear()
                    GatewayService.instance?.diag("Blocked number added on S8: $n")
                    GatewayService.instance?.broadcastStatus(); refreshCall()
                } } })
        blockRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Unblock number"; setOnClickListener {
                val n = blockInput.text.toString().trim()
                if (n.isBlank()) { Toast.makeText(this@MainActivity, "Type a number first", Toast.LENGTH_SHORT).show(); return@setOnClickListener }
                gatedBlockEdit {
                    Prefs.removeBlocked(this@MainActivity, n); blockInput.text.clear()
                    GatewayService.instance?.diag("Blocked number removed on S8: $n")
                    GatewayService.instance?.broadcastStatus(); refreshCall()
                } } })
        root.addView(blockRow)
        root.addView(tv("Blocked callers are rejected automatically and never ring your iPhone. " +
            "Editing this list on the S8 needs the PIN while the lock is on.", 13f, "#8E8E93"))
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Grant missing permissions"; setOnClickListener { requestPermissions(permsList, 1) } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Open app settings (if Grant shows nothing, allow there)"; setOnClickListener {
                try { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:$packageName"))) } catch (e: Exception) { } } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Send test ring"
            setOnClickListener {
                val svc = GatewayService.instance
                if (svc == null) { startGateway(); Toast.makeText(this@MainActivity, "Gateway starting — tap again in a few seconds", Toast.LENGTH_LONG).show() }
                else { svc.sendTestRing(); Toast.makeText(this@MainActivity, "Test ring sent — iPhone should ring 'Test ring'", Toast.LENGTH_LONG).show() }
                refreshCall() } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Send test tone to iPhone"
            setOnClickListener {
                val svc = GatewayService.instance
                if (svc == null) { startGateway(); Toast.makeText(this@MainActivity, "Gateway starting — tap again in a few seconds", Toast.LENGTH_LONG).show() }
                else { svc.sendTestTone(); Toast.makeText(this@MainActivity, "Test tone sent — iPhone should play 1kHz for 2s", Toast.LENGTH_LONG).show() }
                refreshCall() } })
        mHelp = root.childCount; root.addView(tv("5 · Help & diagnostics", 18f, "#3CDC78"))
        diagView = tv("No call commands yet", 12f, "#8E8E93").apply { gravity = Gravity.START }
        root.addView(Button(this).apply { background = cardBg()
            setTextColor(Color.parseColor("#EDEDEA"))
            text = "View diagnostics log"
            setOnClickListener {
                val sv = ScrollView(this@MainActivity).apply {
                    setBackgroundColor(Color.parseColor("#121215"))
                    addView(TextView(this@MainActivity).apply {
                        text = diagView.text; textSize = 12f
                        setTextColor(Color.parseColor("#E5E5EA"))
                        setPadding(36, 28, 36, 28)
                    })
                }
                AlertDialog.Builder(this@MainActivity)
                    .setTitle("Diagnostics log")
                    .setView(sv)
                    .setPositiveButton("Close", null)
                    .show()
            } })
        root.addView(Button(this).apply { background = cardBg()
            setTextColor(Color.parseColor("#EDEDEA"))
            text = "Share / copy diagnostics + audit log"
            setOnClickListener {
                val text = GatewayService.instance?.diagnosticsExport()
                    ?: "Gateway starting…"
                try {
                    val cm = getSystemService(CLIPBOARD_SERVICE) as ClipboardManager
                    cm.setPrimaryClip(ClipData.newPlainText("SIM Relay diagnostics", text))
                } catch (e: Exception) { }
                try {
                    startActivity(Intent.createChooser(
                        Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_SUBJECT, "SIM Relay diagnostics")
                            .putExtra(Intent.EXTRA_TEXT, text),
                        "Share diagnostics"))
                } catch (e: Exception) {
                    Toast.makeText(this@MainActivity, "Copied to clipboard", Toast.LENGTH_SHORT).show()
                }
            } })
        mMore = root.childCount; root.addView(tv("Call settings", 18f, "#3CDC78"))
        root.addView(tv("Record calls on this phone (default: OFF)", 16f))
        root.addView(tv("When ON, active calls record on THIS phone only (mixed both sides, WAV). " +
            "Recording calls may need the other person's consent — check your local law and tell the caller. " +
            "Files never leave the S8 unless you share them below.", 13f, "#8E8E93"))
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Record calls: ${if (Prefs.recordingEnabled(this@MainActivity)) "ON" else "OFF"} (tap to change)"
            setOnClickListener {
                val next = !Prefs.recordingEnabled(this@MainActivity)
                Prefs.setRecordingEnabled(this@MainActivity, next)
                text = "Record calls: ${if (next) "ON" else "OFF"} (tap to change)"
                GatewayService.instance?.audit("Call recording turned ${if (next) "ON" else "OFF"} on S8")
                GatewayService.instance?.broadcastStatus()
            } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Share latest call recording"
            setOnClickListener {
                val dir = java.io.File(getExternalFilesDir(null), "recordings")
                val latest = dir.listFiles()?.filter { it.name.endsWith(".wav") }
                    ?.maxByOrNull { it.lastModified() }
                if (latest == null) {
                    Toast.makeText(this@MainActivity, "No recordings yet — turn recording ON and make a call", Toast.LENGTH_LONG).show()
                } else {
                    try {
                        startActivity(Intent.createChooser(
                            Intent(Intent.ACTION_SEND).setType("audio/wav")
                                .putExtra(Intent.EXTRA_STREAM, RecordingProvider.uriFor(latest))
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
                            "Share ${latest.name}"))
                    } catch (e: Exception) {
                        Toast.makeText(this@MainActivity, "Share failed: ${e.message}", Toast.LENGTH_LONG).show()
                    }
                }
            } })
        auditView = tv("No audit events yet", 12f, "#8E8E93").apply { gravity = Gravity.START }
        root.addView(Button(this).apply { background = cardBg()
            setTextColor(Color.parseColor("#EDEDEA"))
            text = "View audit log"
            setOnClickListener {
                val sv = ScrollView(this@MainActivity).apply {
                    setBackgroundColor(Color.parseColor("#121215"))
                    addView(TextView(this@MainActivity).apply {
                        text = auditView.text; textSize = 12f
                        setTextColor(Color.parseColor("#E5E5EA"))
                        setPadding(36, 28, 36, 28)
                    })
                }
                AlertDialog.Builder(this@MainActivity)
                    .setTitle("Audit log")
                    .setView(sv)
                    .setPositiveButton("Close", null)
                    .show()
            } })
        root.addView(tv("Phones online now", 16f))
        devicesView = tv("No clients paired yet", 14f, "#8E8E93"); root.addView(devicesView)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Refresh device list"; setOnClickListener { refreshDevices() } })
        root.addView(tv("Internet relay — for calls away from home Wi-Fi. Prefilled and working; leave as is unless you run your own. Clearing it turns internet mode off.", 13f, "#8E8E93"))
        val relayInput = EditText(this).apply { hint = "Internet relay URL (wss://…)"
            setText(Prefs.relayUrl(this@MainActivity)); background = cardBg(); setTextColor(Color.parseColor("#F5F5F4")); setHintTextColor(Color.parseColor("#6E6E72")) }
        root.addView(relayInput)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Save relay + restart gateway (phones reconnect in a few seconds)"; setOnClickListener {
            Prefs.setRelayUrl(this@MainActivity, relayInput.text.toString().trim())
            stopService(Intent(this@MainActivity, GatewayService::class.java)); startGateway() } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            fun label(m: String) = when (m) {
                "acoustic" -> "Gateway pickup: Speaker pickup — NOT private, people near S8 can hear"
                "shizuku" -> "Gateway pickup: Shizuku — private (${ShizukuCapture.status()})"
                else -> "Gateway pickup: Normal — private (recommended)" }
            text = label(Prefs.audioMode(this@MainActivity)); setOnClickListener {
            val next = when (Prefs.audioMode(this@MainActivity)) {
                "voicecall" -> "shizuku"; "shizuku" -> "acoustic"; else -> "voicecall" }
            Prefs.setAudioMode(this@MainActivity, next); text = label(next); GatewayService.instance?.onAudioModeChanged()
            if (next == "shizuku") ShizukuCapture.requestPermission(1001)
            Toast.makeText(this@MainActivity, when (next) {
                "acoustic" -> "Speaker pickup: NOT private — people near S8 can hear. Applies from next call"
                "shizuku" -> "Shizuku pickup: ${ShizukuCapture.status()}. Applies from next call"
                else -> "Normal private pickup. Applies from next call" }, Toast.LENGTH_LONG).show() } })
        mDoctor = root.childCount; root.addView(tv("Doctor — find the culprit leg (same on Android, iPhone 7, XS)", 18f, "#3CDC78"))
        doctorView = tv("Tap Run Doctor. During a silent call it names the dead leg: link, owner, capture, uplink, Shizuku, route.", 13f, "#8E8E93").apply { gravity = Gravity.START
            if (!digit) { background = panelBg(); setPadding(dp(18), dp(16), dp(18), dp(16))
                typeface = android.graphics.Typeface.MONOSPACE } }
        root.addView(doctorView)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Run Doctor (Find Culprit)"
            setOnClickListener {
                val svc = GatewayService.instance
                doctorView.text = svc?.doctorReport()
                    ?: "Gateway not running yet — wait a few seconds, tap again. If it never starts, share diagnostics."
                doctorView.setTextColor(Color.parseColor(
                    if (doctorView.text.contains("CULPRITS FOUND")) "#FF5A5A" else "#3CDC78"))
            } })
        val doctorRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER }
        doctorRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Relay Audio ON (pre-arm)"
            setOnClickListener { GatewayService.instance?.preArmShizuku("manual Relay Audio ON")
                Toast.makeText(this@MainActivity, "Pre-arming capture taps idle — Doctor shows verdict", Toast.LENGTH_LONG).show() } })
        doctorRow.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA"))
            text = "Bypass (Normal Calls)"
            setOnClickListener { Prefs.setAudioMode(this@MainActivity, "voicecall")
                GatewayService.instance?.onAudioModeChanged()
                Toast.makeText(this@MainActivity, "Bypass: Normal private pickup, Shizuku pre-arm stopped idle. Normal calls unaffected.", Toast.LENGTH_LONG).show() } })
        root.addView(doctorRow)
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#3CDC78"))
            text = "Capture test (Shizuku)"
            setOnClickListener {
                if (!ShizukuCapture.ready()) {
                    ShizukuCapture.requestPermission(1001)
                    Toast.makeText(this@MainActivity, "Shizuku: ${ShizukuCapture.status()}", Toast.LENGTH_LONG).show()
                } else {
                    val client = ShizukuCaptureClient({ }, { line ->
                        GatewayService.instance?.diag(line)
                        runOnUiThread { refreshCall() }
                    }, testOnly = true)
                    if (client.start())
                        Toast.makeText(this@MainActivity, "Capture Test running (~10s) — open Diagnostics log to view", Toast.LENGTH_LONG).show()
                    else Toast.makeText(this@MainActivity, "Capture Test could not start — see Diagnostics log", Toast.LENGTH_LONG).show()
                } } })
        root.addView(Button(this).apply { background = cardBg(); setTextColor(Color.parseColor("#EDEDEA")); text = "Allow background running"; setOnClickListener {
            try { startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"))) } catch (e: Exception) { } } })
        val shell = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = if (digit) null else GradientDrawable(
                GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(Color.parseColor("#0B0B0E"), Color.parseColor("#070708"),
                    Color.parseColor("#0A0F0C")))
            if (digit) setBackgroundColor(Color.parseColor("#070708"))
        }
        // Professional pass (Oppo only): every control full-width with
        // consistent height/spacing, rows share width evenly. Visual
        // only — no listener, id or function changes; Digit untouched.
        if (!digit) {
            fun styleTree(v: android.view.View) {
                if (v.tag == "dash") return
                when (v) {
                    is Button -> {
                        v.isAllCaps = false; v.textSize = 15f
                        v.minHeight = dp(56); v.setPadding(dp(18), dp(14), dp(18), dp(14))
                        v.elevation = dp(2).toFloat()
                        val lp = v.layoutParams as? LinearLayout.LayoutParams
                        if (lp != null) { lp.topMargin = dp(5); lp.bottomMargin = dp(5)
                            if ((v.parent as? LinearLayout)?.orientation == LinearLayout.HORIZONTAL) {
                                lp.width = 0; lp.weight = 1f
                                lp.leftMargin = dp(4); lp.rightMargin = dp(4)
                            } else lp.width = LinearLayout.LayoutParams.MATCH_PARENT }
                    }
                    is EditText -> {
                        v.textSize = 15f; v.minHeight = dp(56)
                        v.setPadding(dp(18), dp(14), dp(18), dp(14))
                        (v.layoutParams as? LinearLayout.LayoutParams)?.let {
                            it.width = LinearLayout.LayoutParams.MATCH_PARENT
                            it.topMargin = dp(5); it.bottomMargin = dp(5) }
                    }
                    is Switch -> {
                        v.minHeight = dp(56); v.setPadding(dp(18), dp(12), dp(18), dp(12))
                        v.background = panelBg()
                        (v.layoutParams as? LinearLayout.LayoutParams)?.let {
                            it.width = LinearLayout.LayoutParams.MATCH_PARENT
                            it.topMargin = dp(5); it.bottomMargin = dp(5) }
                    }
                    is TextView -> {
                        (v.layoutParams as? LinearLayout.LayoutParams)?.let {
                            if (it.width != LinearLayout.LayoutParams.WRAP_CONTENT ||
                                v.background != null)
                                it.width = LinearLayout.LayoutParams.MATCH_PARENT
                            it.topMargin = dp(5); it.bottomMargin = dp(5) }
                    }
                }
                if (v is LinearLayout) for (i in 0 until v.childCount) styleTree(v.getChildAt(i))
            }
            styleTree(root)
        }
        scrollView = ScrollView(this).apply { addView(root)
            if (digit) { isFocusable = false; isFocusableInTouchMode = false
                isVerticalScrollBarEnabled = true; isSmoothScrollingEnabled = true } }
        if (digit) applyDigitLayout(root)
        shell.addView(scrollView, LinearLayout.LayoutParams(-1, 0, 1f))
        // Pinned opaque status footer — never overlaps scrollable controls.
        pillView = TextView(this).apply {
            text = "● Gateway starting…"; textSize = if (digit) 13f else 13f
            setTextColor(Color.parseColor("#F5F5F4")); gravity = Gravity.CENTER
            if (digit) { setPadding(dp(10), dp(10), dp(10), dp(10)); maxLines = 2 }
            else { setPadding(dp(20), dp(14), dp(20), dp(14)); maxLines = 1
                typeface = android.graphics.Typeface.DEFAULT_BOLD; elevation = dp(8).toFloat() }
            ellipsize = android.text.TextUtils.TruncateAt.END
            background = GradientDrawable().apply {
                if (digit) { setColor(Color.parseColor("#141418"))
                    setStroke(1, Color.argb(32, 255, 255, 255)) }
                else { setColor(Color.argb(235, 20, 20, 24)); cornerRadius = 999f
                    setStroke(2, Color.argb(48, 60, 220, 120)) }
            }
            setOnClickListener {
                val svc = GatewayService.instance
                val target = if (svc != null && svc.callStateName() != "idle")
                    callView.top else 0
                scrollView.smoothScrollTo(0, target)
                refreshCall()
            }
        }
        if (digit) shell.addView(pillView, LinearLayout.LayoutParams(-1, -2))
        else {
            pillView.visibility = View.GONE; shell.addView(pillView)
            val nav = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER; elevation = dp(10).toFloat()
                background = GradientDrawable().apply { cornerRadius = dp(34).toFloat()
                    setColor(Color.argb(242, 18, 18, 22))
                    setStroke(2, Color.argb(44, 255, 255, 255)) }
                setPadding(dp(8), dp(8), dp(8), dp(8))
                layoutParams = LinearLayout.LayoutParams(-1, -2).apply {
                    setMargins(dp(14), dp(6), dp(14), dp(14)) } }
            // Separate pages: each pill item shows ONLY related sections.
            val pageRanges = listOf(
                listOf(0 until mPair),                                  // Home: dashboard+ready
                listOf(mCall until mPaired, mDoctor until root.childCount), // Relay: call+doctor/audio
                listOf(mPair until mCall, mPaired until mHelp),         // SIMs: pairing+paired/blocked
                listOf(mHelp until mMore),                              // Logs: help/diagnostics
                listOf(mMore until mDoctor))                            // More: settings/relay URL
            fun showPage(page: Int) {
                for (i in 0 until root.childCount)
                    root.getChildAt(i).visibility =
                        if (pageRanges[page].any { i in it }) View.VISIBLE else View.GONE
                scrollView.scrollTo(0, 0); refreshCall()
            }
            val navItems = mutableListOf<TextView>()
            fun navItem(icon: String, label: String, page: Int) =
                TextView(this).apply { text = "$icon\n$label"; textSize = 13f
                    gravity = Gravity.CENTER; includeFontPadding = true
                    setTextColor(Color.parseColor(if (page == 0) "#0A0A0C" else "#C9C9CE"))
                    if (page == 0) { typeface = android.graphics.Typeface.DEFAULT_BOLD
                        background = GradientDrawable().apply { cornerRadius = dp(26).toFloat()
                            setColor(Color.WHITE) } }
                    setPadding(dp(6), dp(8), dp(6), dp(8))
                    layoutParams = LinearLayout.LayoutParams(0, -2, 1f)
                    setOnClickListener {
                        navItems.forEachIndexed { i, v ->
                            v.setTextColor(Color.parseColor(if (i == page) "#0A0A0C" else "#C9C9CE"))
                            v.background = if (i == page) GradientDrawable().apply {
                                cornerRadius = dp(26).toFloat(); setColor(Color.WHITE) } else null
                        }
                        showPage(page)
                    } }.also { navItems.add(it) }
            nav.addView(navItem("⌂", "Home", 0))
            nav.addView(navItem("📡", "Relay", 1))
            nav.addView(navItem("▦", "SIMs", 2))
            nav.addView(navItem("𝄜", "Logs", 3))
            nav.addView(navItem("•••", "More", 4))
            showPage(0)
            shell.addView(nav)
        }
        setContentView(shell)
        if (digit) root.post { digitFocusables().firstOrNull()?.requestFocus() }
        // First screen renders before optional startup: a gateway /
        // permission failure must never close the app on open
        // (v1.7.8 report: app closes when opened).
        try { requestPermissions(permsList, 1) } catch (e: Throwable) { }
        pollHandler.postDelayed({
            try { startGateway() } catch (e: Throwable) {
                Toast.makeText(this, "Gateway start failed: ${e.message} — tap Doctor / share diagnostics", Toast.LENGTH_LONG).show()
            }
            try { maybeOnboard() } catch (e: Throwable) { }
        }, 400)
    }

    /** v1.6.0 first-run wizard: chained dialogs, once, skippable.
     *  Covers the steps that silently break relaying if missed:
     *  permissions, default phone app, PIN lock, battery exemption,
     *  pairing. Sets pref 'onboarded' on finish or skip. */
    private fun maybeOnboard() {
        val prefs = Prefs.get(this)
        if (prefs.getBoolean("onboarded", false)) return
        val pages = listOf(
            "Welcome to SIM Relay Gateway" to
                "This phone holds the SIM. Your iPhone (or the web client in a browser) becomes the handset: calls, SMS and OTPs, end-to-end encrypted. Keep this phone charged, SIM inside, Wi-Fi/data on.",
            "1 · Permissions + default phone app" to
                "Grant every permission asked. Then tap \"Set as default phone app\" on the main screen — without it Android silently refuses answer/end from the iPhone.",
            "2 · Call-control PIN" to
                "Set the PIN (main screen). With the lock ON, nobody holding this phone can answer or end a call your iPhone is handling. Your iPhone keeps full control.",
            "3 · Battery exemption" to
                "Tap \"Allow background / battery exemption\" and disable Samsung battery optimisation for this app, or the gateway will be killed in the background.",
            "4 · Pair your handset" to
                "On the iPhone: Settings → Scan to pair, and scan the QR on this screen (it carries the strong-encryption secret). Or open the web client: saimsuhailqu.github.io/sim-relay-source"
        )
        fun show(i: Int) {
            if (isFinishing) return
            val (title, body) = pages[i]
            val last = i == pages.size - 1
            android.app.AlertDialog.Builder(this)
                .setTitle(title)
                .setMessage(body)
                .setCancelable(false)
                .setNegativeButton("Skip") { _, _ ->
                    prefs.edit().putBoolean("onboarded", true).apply() }
                .setPositiveButton(if (last) "Done" else "Next") { _, _ ->
                    if (last) prefs.edit().putBoolean("onboarded", true).apply()
                    else show(i + 1) }
                .show()
        }
        // Let the permission prompt settle first.
        Handler(Looper.getMainLooper()).postDelayed({ show(0) }, 1200)
    }
    override fun onResume() { super.onResume()
        try {
            if (::status.isInitialized)
                status.text = if (GatewayService.instance != null) "Gateway running" else "Gateway starting…"
            if (::devicesView.isInitialized) refreshDevices()
            refreshCall()
        } catch (e: Throwable) { }
        // ONE poll loop, removed on pause. v1.7.8 added a new 1s
        // handler on every resume and rebuilt health buttons every
        // tick — handler/button pile-up until the app closed.
        pollHandler.removeCallbacks(pollRunnable)
        pollHandler.postDelayed(pollRunnable, 2000) }
    override fun onPause() { super.onPause(); pollHandler.removeCallbacks(pollRunnable) }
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
        val lockedMs = Prefs.pinLockedForMs(this)
        if (lockedMs > 0) {
            Toast.makeText(this, "Too many wrong PINs — wait ${(lockedMs + 999) / 1000}s",
                Toast.LENGTH_LONG).show(); return
        }
        pinDialog(title, pinInput("PIN")) { pin ->
            val refusal = Prefs.verifyPinGuarded(this, pin)
            if (refusal == null) onOk()
            else {
                GatewayService.instance?.diag("LOCKED: $refusal")
                Prefs.audit(this, "Wrong PIN on S8 — $refusal")
                Toast.makeText(this, refusal, Toast.LENGTH_LONG).show()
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
    private fun gatedBlockEdit(reason: String = "edit blocked numbers", action: () -> Unit) {
        when {
            !Prefs.lockEnabled(this) || ControlLock.isTemporarilyUnlocked(this) -> action()
            !Prefs.hasPin(this) -> {
                Toast.makeText(this, "Set a PIN first — this is locked",
                    Toast.LENGTH_LONG).show()
                setPinFlow { gatedBlockEdit(reason, action) }
            }
            else -> promptPin("Enter PIN to $reason") { action() }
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
            GatewayService.instance?.audit(
                "Call controls UNLOCKED on S8 with PIN (re-locks when call ends or after 2 minutes)")
            GatewayService.instance?.broadcastStatus()
            refreshCall()
        }
    }
    // Hardware call keys (if a device has them) must not cut a locked call.
    // Note: the Power button is NOT delivered to apps — Android handles it
    // at OS level; see the Accessibility "Press Power key to end calls"
    // setting, which must be OFF on the S8.
    override fun onKeyDown(keyCode: Int, event: KeyEvent?): Boolean {
        // Digit: D-pad Up/Down/Left/Right walks every control in order
        // (wrapping), scrolling it on screen; Center/Enter activates
        // the focused button via Android's default key handling.
        if (BuildConfig.DIGIT && (keyCode == KeyEvent.KEYCODE_DPAD_DOWN ||
                keyCode == KeyEvent.KEYCODE_DPAD_RIGHT ||
                keyCode == KeyEvent.KEYCODE_DPAD_UP ||
                keyCode == KeyEvent.KEYCODE_DPAD_LEFT)) {
            val items = digitFocusables()
            if (items.isNotEmpty()) {
                val forward = keyCode == KeyEvent.KEYCODE_DPAD_DOWN ||
                    keyCode == KeyEvent.KEYCODE_DPAD_RIGHT
                val idx = DigitUi.nextIndex(items.indexOf(currentFocus), items.size, forward)
                if (idx >= 0) items[idx].requestFocus()
            }
            return true
        }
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
        // v2 QR also carries the pairing secret (strong encryption).
        // The secret never leaves this screen except inside the QR.
        val payload = "simrelay://pair?v=2&code=${Prefs.pairingCode(this)}" +
            "&host=${localIp()}&port=${GatewayService.PORT}" +
            "&relay=${Uri.encode(Prefs.relayUrl(this))}" +
            "&s=${Prefs.pairingSecret(this)}"
        if (payload != lastQrPayload) {
            lastQrPayload = payload
            qrView.setImageBitmap(qrBitmap(payload, if (BuildConfig.DIGIT) 256 else 560))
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
        // v1.6.2 health checklist: plain ✓/✗ rows, fix button only on
        // failing rows, refreshed by the same 1s poll.
        if (::healthView.isInitialized) {
            val svc = GatewayService.instance
            val missing = permsList.count { checkSelfPermission(it) != android.content.pm.PackageManager.PERMISSION_GRANTED }
            val rows = mutableListOf<Pair<Boolean, String>>()
            rows.add((svc?.isDefaultDialer() == true) to "Default phone app — needed to answer/end from iPhone")
            rows.add((missing == 0) to "Permissions — SMS, calls, contacts, mic" + if (missing > 0) " ($missing missing)" else "")
            rows.add((svc?.batteryExempt() == true) to "Battery exemption — stops Samsung killing the gateway")
            rows.add(Prefs.hasPin(this) to "PIN set — the lock protects only with a PIN")
            val online = svc?.deviceSummary()?.contains("●") == true
            rows.add(online to "iPhone connected")
            val bad = rows.count { !it.first }
            healthView.text = (if (bad == 0) "✓ Ready — everything below is set" else "⚠ Needs attention: $bad thing(s)") +
                "\n" + rows.joinToString("\n") { (if (it.first) "✓ " else "✗ ") + it.second }
            healthView.setTextColor(Color.parseColor(if (bad == 0) "#3CDC78" else "#FFB340"))
            val healthSig = rows.joinToString(",") { it.first.toString() }
            if (::healthFixRow.isInitialized && healthSig != lastHealthSig) {
                lastHealthSig = healthSig
                healthFixRow.removeAllViews()
                if (BuildConfig.DIGIT) healthFixRow.orientation = LinearLayout.VERTICAL
                fun fix(label: String, action: () -> Unit) {
                    healthFixRow.addView(Button(this).apply {
                        background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                            intArrayOf(Color.argb(107, 0x17, 0x17, 0x1A), Color.argb(107, 0x10, 0x10, 0x12))).apply {
                            cornerRadius = 48f; setStroke(2, Color.argb(20, 255, 255, 255)) }
                        setTextColor(Color.parseColor("#3CDC78")); text = label
                        setOnClickListener { action() } })
                }
                if (svc?.isDefaultDialer() != true) fix("Fix: default phone app") { requestDefaultDialer() }
                if (missing > 0) fix("Fix: grant permissions") { requestPermissions(permsList, 1) }
                if (svc?.batteryExempt() != true) fix("Fix: allow background") {
                    try { startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                        Uri.parse("package:$packageName"))) } catch (e: Exception) { } }
                if (!Prefs.hasPin(this)) fix("Set PIN") { setPinFlow { refreshCall() } }
                if (BuildConfig.DIGIT) applyDigitLayout(healthFixRow)
            }
        }
        // Answer/End only during a call, labelled by state; idle taps
        // used to do nothing visible.
        val callState = GatewayService.instance?.callStateName() ?: "idle"
        if (::callRow.isInitialized && !locked)
            callRow.visibility = if (callState == "idle") View.GONE else View.VISIBLE
        if (::answerBtn.isInitialized)
            answerBtn.visibility = if (callState == "ringing") View.VISIBLE else View.GONE
        if (::endBtn.isInitialized)
            endBtn.text = if (callState == "ringing") "Reject" else "End call"
        if (::status.isInitialized)
            status.text = if (GatewayService.instance != null) "Gateway running — keep this phone charged, SIM inside, Wi-Fi/data on" else "Gateway starting…"
        if (::devicesView.isInitialized) refreshDevices()
        if (::ipView.isInitialized)
            ipView.text = "Same-Wi-Fi address: ${localIp()}:${GatewayService.PORT} (only needed for manual pairing)"
        if (dashHero != null) {
            val st = GatewayService.instance?.dashboardStats()
            val online = (st?.get("online") as? Int) ?: 0
            val batt = (st?.get("battery") as? Int) ?: -1
            val sig = (st?.get("signal") as? Int) ?: -1
            val state = (st?.get("state") as? String) ?: "starting"
            dashHero?.text = if (st == null) "Starting…" else "Relay Online"
            dashChip?.text = if (online > 0) "● Connected" else "○ Waiting"
            dashStats?.text = "Call state        Clients        Path\n" +
                state.replaceFirstChar { it.uppercase() } + "                " + online +
                "                " + if (st?.get("relay") == true) "Wi-Fi + Relay" else "Wi-Fi"
            dashBattery?.text = if (batt >= 0) "$batt%" else "—"
            dashBatterySub?.text = if (st?.get("charging") == true) "Charging" else "On battery"
            dashSignal?.text = when { sig >= 4 -> "Excellent"; sig == 3 -> "Good"
                sig == 2 -> "Fair"; sig == 1 -> "Weak"; sig == 0 -> "No signal"; else -> "—" }
            dashSignalSub?.text = "▂▄▆█".take((sig + 1).coerceIn(0, 4)) + "  $sig/4"
            dashClients?.text = "$online"; dashClientsSub?.text = "Connected now"
            dashAudio?.text = when (st?.get("audioMode") as? String) {
                "acoustic" -> "Speaker" else -> "Ready" }
            dashAudioSub?.text = when (st?.get("audioMode") as? String) {
                "shizuku" -> "Shizuku private"
                "acoustic" -> "NOT private"
                else -> "Normal private" }
            val recent = synchronized(GatewayService.diagLog) { GatewayService.diagLog.take(3) }
            dashActivity?.text = if (recent.isEmpty()) "No activity yet"
                else recent.joinToString("\n\n") { "●  $it" }
        }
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
        if (::codeView.isInitialized) codeView.text = Prefs.pairingCode(this)
        if (::auditView.isInitialized) {
            val audit = Prefs.auditLog(this, 15)
            auditView.text = if (audit.isEmpty()) "No audit events yet"
                else audit.joinToString("\n")
        }
        refreshRevokeBox()
    }
    private fun refreshRevokeBox() {
        if (!::revokeBox.isInitialized) return
        val known = Prefs.knownDevices(this)
        val revoked = Prefs.revokedDevices(this)
        val sig = known.joinToString(",") { it.first + it.second } + revoked.sorted().joinToString(",")
        if (sig == lastRevokeSig) return
        lastRevokeSig = sig
        revokeBox.removeAllViews()
        if (known.isEmpty()) {
            revokeBox.addView(TextView(this).apply {
                text = "No paired devices yet"; textSize = 14f
                setTextColor(Color.parseColor("#8E8E93")); gravity = Gravity.CENTER })
            return
        }
        for ((id, name, _) in known) {
            val isRevoked = revoked.contains(id)
            revokeBox.addView(Button(this).apply {
                background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                    intArrayOf(Color.argb(107, 0x17, 0x17, 0x1A),
                               Color.argb(107, 0x10, 0x10, 0x12))).apply {
                    cornerRadius = 48f; setStroke(2, Color.argb(20, 255, 255, 255)) }
                setTextColor(Color.parseColor(if (isRevoked) "#3CDC78" else "#FF5A5A"))
                text = if (isRevoked) "Un-revoke $name" else "Revoke $name"
                setOnClickListener {
                    gatedBlockEdit("revoke or un-revoke this phone") {
                        GatewayService.instance?.setDeviceRevoked(id, !isRevoked, "S8")
                            ?: Prefs.setRevoked(this@MainActivity, id, !isRevoked)
                        lastRevokeSig = ""; refreshCall()
                    }
                }
            })
        }
        if (BuildConfig.DIGIT) applyDigitLayout(revokeBox)
    }

    // ---- Digit keypad UI (240x320-ish, D-pad) — Digit flavor only ----
    private fun digitFocusBg(): StateListDrawable {
        fun bg(alpha: Int, stroke: Int, strokeColor: Int) = GradientDrawable(
            GradientDrawable.Orientation.TOP_BOTTOM,
            intArrayOf(Color.argb(alpha, 0x2A, 0x2A, 0x2E), Color.argb(alpha, 0x17, 0x17, 0x1A))).apply {
            cornerRadius = 24f; setStroke(stroke, strokeColor) }
        return StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_focused),
                bg(255, 6, Color.parseColor("#3CDC78")))
            addState(intArrayOf(android.R.attr.state_pressed),
                bg(255, 4, Color.parseColor("#2DD4BF")))
            addState(intArrayOf(), bg(200, 2, Color.argb(60, 255, 255, 255)))
        }
    }
    /** Stack every row vertically, stretch controls full width, large
     *  text, tall D-pad targets with a visible green focus ring.
     *  Nothing can overflow 240px: no fixed widths except the QR,
     *  which is sized to the screen in onCreate. */
    private fun applyDigitLayout(view: View) {
        if (!BuildConfig.DIGIT) return
        val density = resources.displayMetrics.density
        fun dp(v: Int) = (v * density).toInt()
        if (view is LinearLayout && view.orientation == LinearLayout.HORIZONTAL)
            view.orientation = LinearLayout.VERTICAL
        val lp = view.layoutParams
        if (lp is LinearLayout.LayoutParams && view !is ImageView) {
            lp.width = LinearLayout.LayoutParams.MATCH_PARENT
            lp.height = LinearLayout.LayoutParams.WRAP_CONTENT
            lp.setMargins(0, dp(4), 0, dp(4)); view.layoutParams = lp
        }
        when (view) {
            is Button -> {
                view.isFocusable = true; view.isFocusableInTouchMode = false
                view.textSize = 16f; view.isAllCaps = false
                view.minWidth = 0; view.minimumWidth = 0
                view.minHeight = dp(52); view.minimumHeight = dp(52)
                view.setPadding(dp(10), dp(8), dp(10), dp(8))
                view.maxLines = 4; view.ellipsize = null
                view.background = digitFocusBg()
                view.setOnFocusChangeListener { v, has ->
                    if (has) v.post { v.requestRectangleOnScreen(
                        Rect(0, 0, v.width, v.height), false) } }
            }
            is EditText -> {
                view.isFocusable = true; view.isFocusableInTouchMode = true
                view.textSize = 16f; view.minHeight = dp(52)
                view.setPadding(dp(10), dp(8), dp(10), dp(8))
                view.setSingleLine(false); view.maxLines = 3
                view.background = digitFocusBg()
            }
            is Switch -> {
                view.isFocusable = true; view.isFocusableInTouchMode = false
                view.textSize = 16f; view.minHeight = dp(52)
                view.setPadding(dp(10), dp(8), dp(10), dp(8))
                view.background = digitFocusBg()
                view.setOnFocusChangeListener { v, has ->
                    if (has) v.post { v.requestRectangleOnScreen(
                        Rect(0, 0, v.width, v.height), false) } }
            }
            is TextView -> {
                if (view.textSize / resources.displayMetrics.scaledDensity < 15f)
                    view.textSize = 15f
                view.maxLines = Int.MAX_VALUE; view.ellipsize = null
                view.setLineSpacing(0f, 1.15f)
            }
        }
        if (view is ViewGroup) for (i in 0 until view.childCount)
            applyDigitLayout(view.getChildAt(i))
    }
    private fun digitFocusables(): List<View> {
        val out = mutableListOf<View>()
        fun walk(v: View) {
            if (v.visibility != View.VISIBLE) return
            if ((v is Button || v is EditText || v is Switch) && v.isEnabled) out.add(v)
            if (v is ViewGroup) for (i in 0 until v.childCount) walk(v.getChildAt(i))
        }
        digitRoot?.let { walk(it) }
        return out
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
        if (!::devicesView.isInitialized) return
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
