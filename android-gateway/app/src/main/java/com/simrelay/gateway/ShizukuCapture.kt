package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.content.ContextWrapper
import android.content.ComponentName
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.ApplicationInfo
import android.media.*
import android.os.Build
import android.os.IBinder
import android.os.Process
import rikka.shizuku.Shizuku
import kotlin.concurrent.thread

/** Shizuku call capture (Digit Android 8.1+ flavor; Oppo Android 11).
 *
 *  Why: a normal app cannot open VOICE_CALL/VOICE_DOWNLINK on locked
 *  phones (S8 proof: "Cannot create AudioRecord", captured=0). On
 *  the shell identity (uid 2000) may hold the capture
 *  privilege, and Shizuku runs our UserService as shell — so the
 *  AudioRecord is created in THAT process, not the app process.
 *  Frames (16 kHz mono PCM16, 640 B / 20 ms) stream back over AIDL
 *  into the existing AudioBridge send path. Uplink playback stays in
 *  the app process (it already worked: played=601 on the S8).
 *
 *  Limits, plainly: Digit Android 8.1 is allowed and Capture Test
 *  decides whether its shell can open call taps (not assumed);
 *  Shizuku must be installed and started (computer/adb on Android
 *  8.1, restart after every reboot), and the
 *  user must grant this app Shizuku permission. Any leg missing ->
 *  status() says which, and AudioBridge falls back to Normal sources
 *  instead of going silent. Capture runs only during a relay call
 *  (AudioBridge start/stop), never for ordinary gateway calls. */
object ShizukuCapture {
    fun status(): String {
        if (Build.VERSION.SDK_INT < 26)
            return "needs Android 8+ (this phone is Android ${Build.VERSION.RELEASE}) — use Normal pickup"
        return try {
            if (!Shizuku.pingBinder()) "Shizuku not running — install Shizuku, start it via computer/adb (Android 8.1) or wireless debugging, then grant permission"
            else if (Shizuku.checkSelfPermission() != android.content.pm.PackageManager.PERMISSION_GRANTED)
                "Shizuku running (uid=${Shizuku.getUid()}) but permission not granted — tap Gateway pickup until Shizuku and allow"
            else "ready (uid=${Shizuku.getUid()}, Android ${Build.VERSION.RELEASE})"
        } catch (e: Throwable) { "unavailable: ${e.javaClass.simpleName} ${e.message}" }
    }
    fun ready(): Boolean = status().startsWith("ready")
    fun requestPermission(code: Int) {
        try { if (Shizuku.pingBinder()) Shizuku.requestPermission(code) } catch (e: Throwable) { }
    }
}

/** Runs in the Shizuku UserService process as shell (uid 2000) or
 *  root (uid 0). No Context APIs here — AudioRecord only. */
class ShizukuCaptureService : IShizukuCapture.Stub() {
    companion object {
        @Volatile var running = false
        @Volatile var startedSource = "none"
        @Volatile var startedFrames = 0L
    }
    @Volatile private var callActive = false
    @Volatile private var callback: IShizukuCaptureCallback? = null
    private var worker: Thread? = null

    private fun diag(s: String) { try { callback?.onDiag(s) } catch (e: Exception) { } }

    // Oppo/ColorOS proof 2026-12-24 (v1.7.1 diag): Builder(Context)
    // does not exist (NoSuchMethod) so every source fell back
    // unattributed and stayed recordingState=1, captured=0. The real
    // API is Builder.setContext() (API 31+) with a context that calls
    // itself com.android.shell: system context alone attributes as
    // package "android" with uid 2000, which app-op refuses. Fresh
    // ActivityThread (not systemMain/current) + ShellContext wrapper
    // overriding package/op-package/attribution (scrcpy/XDA shell
    // call-capture technique).
    private class ShellContext(base: Context) : ContextWrapper(base) {
        override fun getPackageName() = "com.android.shell"
        // getOpPackageName/AttributionSource are API31-era surfaces:
        // referencing them crashes class loading on Android 8.1.
        // Package name + in-place ContextImpl mutation below carry
        // attribution on old Android; setContext is API31-guarded.
    }
    private fun safeOpPkg(ctx: Context?): String? = try {
        ctx?.javaClass?.getMethod("getOpPackageName")?.invoke(ctx) as? String
    } catch (e: Throwable) { ctx?.packageName }
    @Volatile private var shellCtx: Context? = null
    // v1.7.3 diag: "dummy activity skipped: no shell context",
    // captured=0 — the fresh-constructor ActivityThread never produced
    // a system context (no Looper/systemMain init) and the failure was
    // cached forever. scrcpy's FakeContext uses ActivityThread
    // .systemMain() + getSystemContext(). Try every route, diag each
    // failure with its cause, never cache a failure.
    private fun fieldInHierarchy(cls: Class<*>, name: String): java.lang.reflect.Field? {
        var c: Class<*>? = cls
        while (c != null) {
            try { return c.getDeclaredField(name).apply { isAccessible = true } }
            catch (e: Exception) { c = c.superclass }
        }
        return null
    }
    private fun readBoundPackage(at: Class<*>, thread: Any): String? = try {
        val bound = at.getDeclaredField("mBoundApplication")
            .apply { isAccessible = true }.get(thread)
        val info = bound?.let {
            it.javaClass.getDeclaredField("appInfo")
                .apply { isAccessible = true }.get(it) as? ApplicationInfo }
        info?.packageName
    } catch (e: Exception) { null }
    private fun currentOpPackageName(at: Class<*>): String? = try {
        at.getDeclaredMethod("currentOpPackageName")
            .apply { isAccessible = true }.invoke(null) as? String
    } catch (e: Exception) { null }
    // v1.7.5 diag (Oppo sdk30): boundPkg=com.android.shell but
    // currentOpPackageName stayed com.simrelay.gateway NOT APPLIED.
    // Root cause: currentOpPackageName() does NOT read
    // mBoundApplication — AOSP: am.getApplication().getOpPackageName(),
    // i.e. mInitialApplication -> ContextImpl.mOpPackageName (cached
    // string, gateway). Renaming LoadedApk.mPackageName alone never
    // touches that cached field. Mutate the whole chain in place:
    // Application.mBase (ContextImpl) mOpPackageName/mPackageName,
    // its LoadedApk (mPackageInfo) name + ApplicationInfo pkg/uid,
    // walking any wrapper chain.
    private fun trySetField(obj: Any, name: String, value: Any?): Boolean {
        return try {
            val f = fieldInHierarchy(obj.javaClass, name) ?: return false
            f.set(obj, value); true
        } catch (e: Throwable) { false }
    }
    private fun mutateContextChain(ctx: Any?) {
        var cur: Any? = ctx; var depth = 0
        while (cur != null && depth < 6) {
            trySetField(cur, "mOpPackageName", "com.android.shell")
            trySetField(cur, "mPackageName", "com.android.shell")
            trySetField(cur, "mBasePackageName", "com.android.shell")
            try {
                val apk = fieldInHierarchy(cur.javaClass, "mPackageInfo")?.get(cur)
                    ?: fieldInHierarchy(cur.javaClass, "mLoadedApk")?.get(cur)
                if (apk != null) {
                    trySetField(apk, "mPackageName", "com.android.shell")
                    val info = fieldInHierarchy(apk.javaClass, "mApplicationInfo")
                        ?.get(apk) as? ApplicationInfo
                    if (info != null) {
                        info.packageName = "com.android.shell"; info.uid = Process.myUid()
                    }
                }
            } catch (e: Exception) { }
            cur = try { fieldInHierarchy(cur.javaClass, "mBase")?.get(cur) }
                  catch (e: Exception) { null }
            depth++
        }
    }
    private fun initialApplication(at: Class<*>, thread: Any): Any? = try {
        at.getDeclaredField("mInitialApplication")
            .apply { isAccessible = true }.get(thread)
    } catch (e: Exception) { null }
    private fun mutateInitialApplication(at: Class<*>, thread: Any) {
        try {
            val init = initialApplication(at, thread) ?: return
            try {
                val info = (init as? Context)?.applicationInfo
                if (info != null) {
                    info.packageName = "com.android.shell"; info.uid = Process.myUid()
                }
            } catch (e: Exception) { }
            val base = try { fieldInHierarchy(init.javaClass, "mBase")?.get(init) }
                       catch (e: Exception) { null }
            mutateContextChain(base)
            mutateContextChain(init)
        } catch (e: Exception) { }
    }
    // If in-place mutation is refused (final fields on some builds),
    // replace mInitialApplication itself with a plain Application
    // attached to ShellContext: getApplication().getOpPackageName()
    // then returns com.android.shell by construction. Original base
    // is kept underneath so resources/services still resolve.
    private fun replaceInitialApplication(at: Class<*>, thread: Any): Boolean {
        return try {
            val init = initialApplication(at, thread)
            val origBase = init?.let {
                try { fieldInHierarchy(it.javaClass, "mBase")?.get(it) as? Context }
                catch (e: Exception) { null } }
            val baseCtx: Context = shellContext()
                ?: origBase?.let { ShellContext(it) } ?: return false
            val fake = android.app.Application()
            var cls: Class<*>? = fake.javaClass; var attached = false
            while (cls != null && !attached) {
                try {
                    cls.getDeclaredMethod("attach", Context::class.java)
                        .apply { isAccessible = true }.invoke(fake, baseCtx)
                    attached = true
                } catch (e: Exception) { cls = cls.superclass }
            }
            if (!attached) return false
            at.getDeclaredField("mInitialApplication")
                .apply { isAccessible = true }.set(thread, fake)
            try {
                val all = at.getDeclaredField("mAllApplications")
                    .apply { isAccessible = true }.get(thread) as? MutableList<Any?>
                if (all != null && init != null) {
                    val i = all.indexOf(init); if (i >= 0) all[i] = fake
                }
            } catch (e: Exception) { }
            diag("Shizuku mInitialApplication replaced with shell Application (was ${init?.javaClass?.simpleName}) opPkg=${safeOpPkg(fake)}")
            safeOpPkg(fake) == "com.android.shell"
        } catch (e: Exception) {
            diag("Shizuku mInitialApplication replace failed: ${cause(e)}"); false
        }
    }
    // v1.7.4 diag: Capture Test all BLOCKED, dummy via context failed
    // "package=android does not belong to uid=2000" — attribution was
    // assumed, never verified at build time. Bind must land on the
    // thread currentOpPackageName() actually reads
    // (currentActivityThread), mutate its existing AppBindData in
    // place (replacing it can be overwritten / ignored), then READ
    // BACK both mBoundApplication and currentOpPackageName().
    private fun bindShellApp(at: Class<*>, thread: Any): Boolean {
        return try {
            val boundField = at.getDeclaredField("mBoundApplication")
                .apply { isAccessible = true }
            val existing = boundField.get(thread)
            if (existing != null) {
                val infoField = existing.javaClass.getDeclaredField("appInfo")
                    .apply { isAccessible = true }
                val info = infoField.get(existing) as? ApplicationInfo
                if (info != null) {
                    info.packageName = "com.android.shell"; info.uid = Process.myUid()
                } else infoField.set(existing, ApplicationInfo().apply {
                    packageName = "com.android.shell"; uid = Process.myUid() })
                try { existing.javaClass.getDeclaredField("processName")
                    .apply { isAccessible = true }.set(existing, "com.android.shell") }
                catch (e: Exception) { }
            } else {
                val bindData = Class.forName("android.app.ActivityThread\$AppBindData")
                    .getDeclaredConstructor().apply { isAccessible = true }.newInstance()
                bindData.javaClass.getDeclaredField("appInfo")
                    .apply { isAccessible = true }.set(bindData, ApplicationInfo().apply {
                        packageName = "com.android.shell"; uid = Process.myUid() })
                try { bindData.javaClass.getDeclaredField("processName")
                    .apply { isAccessible = true }.set(bindData, "com.android.shell") }
                catch (e: Exception) { }
                boundField.set(thread, bindData)
            }
            try { at.getDeclaredField("sCurrentActivityThread")
                .apply { isAccessible = true }.set(null, thread) }
            catch (e: Exception) { }
            mutateInitialApplication(at, thread)
            readBoundPackage(at, thread) == "com.android.shell"
        } catch (e: Exception) {
            diag("Shizuku mBoundApplication bind failed: ${cause(e)}")
            false
        }
    }
    @Volatile private var attributionVerified = false
    // Apply + verify attribution right before AudioRecord is built
    // (pre-API31 AudioRecord reads ActivityThread.currentOpPackageName
    // in its constructor; setContext does not exist on sdk30).
    @Synchronized private fun ensureShellAttribution(reason: String): Boolean {
        val at = try { Class.forName("android.app.ActivityThread") }
            catch (e: Exception) {
                diag("Shizuku attribution verify ($reason): ActivityThread failed ${cause(e)}")
                return false }
        val before = currentOpPackageName(at)
        if (before == "com.android.shell" && attributionVerified) return true
        // The UserService process's own ActivityThread is the one
        // currentOpPackageName() reads (sCurrentActivityThread).
        // Keep THAT thread current throughout: shellContext()'s
        // systemMain route swaps sCurrentActivityThread to a new
        // thread, which would strand the bind on the wrong object.
        val cur = try { at.getDeclaredMethod("currentActivityThread")
            .apply { isAccessible = true }.invoke(null) } catch (e: Exception) { null }
        if (cur != null) bindShellApp(at, cur)
        var after = currentOpPackageName(at)
        if (after != "com.android.shell" && cur != null) {
            // In-place ContextImpl mutation refused: swap the
            // Application object currentOpPackageName() reads.
            replaceInitialApplication(at, cur)
            // replaceInitialApplication may call shellContext(),
            // which can swap sCurrentActivityThread: restore ours
            // and re-bind before reading back.
            try { at.getDeclaredField("sCurrentActivityThread")
                .apply { isAccessible = true }.set(null, cur) }
            catch (e: Exception) { }
            bindShellApp(at, cur)
            after = currentOpPackageName(at)
        }
        attributionVerified = after == "com.android.shell"
        val appOp = cur?.let { initialApplication(at, it) as? Context }?.let { safeOpPkg(it) }
        diag("Shizuku attribution verify ($reason): currentOpPackageName before=$before after=$after appOpPkg=$appOp boundPkg=${cur?.let { readBoundPackage(at, it) }} uid=${Process.myUid()} sdk=${Build.VERSION.SDK_INT} ${if (attributionVerified) "APPLIED" else "NOT APPLIED"}")
        return attributionVerified
    }
    private fun cause(e: Exception): String {
        val c = (e as? java.lang.reflect.InvocationTargetException)?.targetException ?: e
        return "${c.javaClass.simpleName} ${c.message}"
    }
    @Synchronized private fun shellContext(): Context? {
        shellCtx?.let { cached ->
            try {
                val at = Class.forName("android.app.ActivityThread")
                val cur = at.getDeclaredMethod("currentActivityThread")
                    .apply { isAccessible = true }.invoke(null)
                if (cur != null && readBoundPackage(at, cur) != "com.android.shell")
                    bindShellApp(at, cur)
            } catch (e: Exception) { }
            return cached }
        val at = try { Class.forName("android.app.ActivityThread") }
            catch (e: Exception) { diag("Shizuku ActivityThread class failed: ${cause(e)}"); return null }
        // (name, thread supplier)
        // currentActivityThread FIRST: systemMain() swaps
        // sCurrentActivityThread to a fresh thread, stranding the
        // attribution bind (v1.7.5 NOT APPLIED leg).
        val routes: List<Pair<String, () -> Any?>> = listOf(
            "currentActivityThread" to { at.getDeclaredMethod("currentActivityThread")
                .apply { isAccessible = true }.invoke(null) },
            "systemMain" to { at.getDeclaredMethod("systemMain")
                .apply { isAccessible = true }.invoke(null) },
            "freshThread" to { at.getDeclaredConstructor()
                .apply { isAccessible = true }.newInstance() })
        for ((name, supply) in routes) {
            try {
                val thread = supply()
                if (thread == null) {
                    diag("Shizuku shell context route $name: thread null"); continue
                }
                bindShellApp(at, thread)
                val sys = try {
                    at.getDeclaredMethod("getSystemContext")
                        .apply { isAccessible = true }.invoke(thread) as? Context
                } catch (e: Exception) {
                    diag("Shizuku shell context route $name getSystemContext failed: ${cause(e)}")
                    // Direct ContextImpl.createSystemContext(thread)
                    try {
                        Class.forName("android.app.ContextImpl")
                            .getDeclaredMethod("createSystemContext", at)
                            .apply { isAccessible = true }.invoke(null, thread) as? Context
                    } catch (e2: Exception) {
                        diag("Shizuku shell context route $name createSystemContext failed: ${cause(e2)}"); null
                    }
                } ?: continue
                shellCtx = ShellContext(sys)
                val opPkg = try { at.getDeclaredMethod("currentOpPackageName")
                    .apply { isAccessible = true }.invoke(null) } catch (e: Exception) { "?" }
                diag("Shizuku attribution context via $name pkg=${shellCtx?.packageName} opPkg=${safeOpPkg(shellCtx)} currentOpPackageName=$opPkg uid=${Process.myUid()} sdk=${Build.VERSION.SDK_INT}")
                return shellCtx
            } catch (e: Exception) {
                diag("Shizuku shell context route $name failed: ${cause(e)}")
            }
        }
        diag("Shizuku shell context: ALL routes failed — dummy activity/app-op via shell commands, capture unattributed")
        return null
    }

    // Foreground/app-op leg (scrcpy Android 11 technique): RECORD_AUDIO
    // app-op is only allowed while the shell uid is foreground. The
    // UserService is a cached background process, so startRecording()
    // never leaves RECORDSTATE_STOPPED. Briefly starting shell's own
    // HeapDumpActivity puts uid 2000 in the foreground; capture started
    // in that window is allowed and keeps running after it finishes.
    // Screen must be unlocked for the activity to resume.
    @Volatile private var lastDummyAt = 0L
    private fun shellCmd(vararg cmd: String): String = try {
        val proc = Runtime.getRuntime().exec(cmd)
        val out = proc.inputStream.bufferedReader().readText().trim()
        val err = proc.errorStream.bufferedReader().readText().trim()
        proc.waitFor()
        listOf(out, err).filter { it.isNotEmpty() }.joinToString(" ").take(160)
    } catch (e: Exception) { "exec failed: ${e.javaClass.simpleName} ${e.message}" }
    private fun startDummyActivity(reason: String, force: Boolean = false) {
        val now = System.currentTimeMillis()
        if (!force && now - lastDummyAt < 8000) return
        lastDummyAt = now
        // am start only: startActivity via the system context always
        // fails "package=android does not belong to uid=2000" (v1.7.4
        // diag) because ContextImpl carries its own package. We ARE
        // shell (uid 2000), am start needs no context.
        var r = shellCmd("am", "start", "-n", "com.android.shell/.HeapDumpActivity")
        diag("Shizuku dummy HeapDumpActivity via am start ($reason): $r")
        if (BuildConfig.DIGIT && (r.contains("Error", true) || r.contains("Exception", true) ||
                r.contains("does not exist", true) || r.contains("not found", true))) {
            // Android 8.1 shell may lack HeapDumpActivity: try the
            // other shell-owned activities that foreground uid 2000.
            for (act in listOf("com.android.shell/.BugreportWarningActivity",
                               "com.android.shell/.ShellWarningActivity")) {
                r = shellCmd("am", "start", "-n", act)
                diag("Shizuku dummy $act via am start ($reason): $r")
                if (!r.contains("Error", true) && !r.contains("Exception", true)) break
            }
        }
        Thread.sleep(800)
    }

    // Belt and braces: ask AppOps to allow RECORD_AUDIO (op 27) for
    // shell. Shell may hold MANAGE_APP_OPS_MODES; if not, diag says so
    // and the foreground activity above is the deciding leg.
    @Volatile private var appOpTried = false
    private fun allowRecordAppOpForce() { appOpTried = false; allowRecordAppOp() }
    private fun allowRecordAppOp() {
        if (appOpTried) return
        appOpTried = true
        var set = shellCmd("cmd", "appops", "set", "--uid", "com.android.shell", "RECORD_AUDIO", "allow")
        if (set.contains("No shell", true) || set.contains("Unknown", true) || set.contains("not found", true))
            set = shellCmd("appops", "set", "--uid", "com.android.shell", "RECORD_AUDIO", "allow")
        var get = shellCmd("cmd", "appops", "get", "com.android.shell", "RECORD_AUDIO")
        if (get.contains("No shell", true) || get.contains("Unknown", true) || get.contains("not found", true))
            get = shellCmd("appops", "get", "com.android.shell", "RECORD_AUDIO")
        diag("Shizuku app-op RECORD_AUDIO set allow: '${set.ifEmpty { "ok" }}' get: $get")
        if (BuildConfig.DIGIT) {
            // VOICE_DOWNLINK/CALL taps also gate on CAPTURE_AUDIO_OUTPUT
            // on some 8.1 builds; shell may or may not hold it — diag
            // names it instead of guessing.
            var cs = shellCmd("cmd", "appops", "set", "--uid", "com.android.shell", "CAPTURE_AUDIO_OUTPUT", "allow")
            if (cs.contains("No shell", true) || cs.contains("Unknown", true) || cs.contains("not found", true))
                cs = shellCmd("appops", "set", "--uid", "com.android.shell", "CAPTURE_AUDIO_OUTPUT", "allow")
            val perm = shellCmd("dumpsys", "package", "com.android.shell")
            diag("Shizuku app-op CAPTURE_AUDIO_OUTPUT set allow: '${cs.ifEmpty { "ok" }}' shellHoldsCaptureAudioOutput=${perm.contains("CAPTURE_AUDIO_OUTPUT")} uid=${Process.myUid()} sdk=${Build.VERSION.SDK_INT}")
        }
    }

    @SuppressLint("MissingPermission")
    private fun buildRecord(src: Int, channels: Int, rate: Int): AudioRecord {
        val fmt = AudioFormat.Builder().setSampleRate(rate)
            .setChannelMask(if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO)
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build()
        val minBuf = AudioRecord.getMinBufferSize(rate,
            if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT)
        val bufSize = maxOf(if (minBuf > 0) minBuf * 2 else 0, 6400 * channels * rate / 16000)
        val builder = AudioRecord.Builder()
        ensureShellAttribution("buildRecord")
        if (Build.VERSION.SDK_INT >= 31) {
            val ctx = shellContext()
            if (ctx != null) {
                try { builder.setContext(ctx) }
                catch (e: Exception) { diag("Shizuku Builder.setContext failed: ${e.javaClass.simpleName} ${e.message}") }
            }
        } else diag("Shizuku setContext needs API31+, sdk=${Build.VERSION.SDK_INT} — op-package attribution via mInitialApplication")
        return try {
            builder.setAudioSource(src).setAudioFormat(fmt)
                .setBufferSizeInBytes(bufSize).build()
        } catch (e: Exception) {
            // v1.7.6 in-call proof: Builder.build() throws
            // UnsupportedOperationException "Cannot create AudioRecord"
            // for every source during a telecom call, while the same
            // sources START idle (Capture Test). Legacy constructor
            // takes a different native path; try it before giving up.
            diag("Shizuku buildRecord src=$src Builder failed: ${e.javaClass.simpleName} ${e.message} — legacy constructor")
            ensureShellAttribution("legacyRecord")
            @Suppress("DEPRECATION")
            AudioRecord(src, rate,
                if (channels == 2) AudioFormat.CHANNEL_IN_STEREO else AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, bufSize)
        }
    }

    override fun startCapture(cb: IShizukuCaptureCallback?) {
        callback = cb
        if (running) { diag("Shizuku capture already running (uid=${Process.myUid()})"); return }
        running = true
        diag("Shizuku capture starting as uid=${Process.myUid()} (2000=shell, 0=root) Android ${Build.VERSION.RELEASE}")
        worker = thread(isDaemon = true, name = "simrelay-shizuku-capture") { captureLoop() }
    }
    override fun setCallActive(active: Boolean) {
        if (callActive != active) diag("Shizuku setCallActive=$active selected=$startedSource frames=$startedFrames")
        callActive = active
        if (active) thread(isDaemon = true, name = "simrelay-uplink-probe") { ensureUplinkTrack() }
        else stopUplink()
    }
    // Capture Test: no call needed. Each source 2s; verdict names
    // which sources leave RECORDSTATE_STOPPED + frames/peak. This is
    // the deciding leg that used to need a full relay call per try.
    override fun testCapture(cb: IShizukuCaptureCallback?) {
        if (running) {
            // Pre-armed record alive is the idle STARTED proof; never
            // steal its callback (that would break the pre-arm).
            try { cb?.onDiag("Capture Test: Shizuku capture already pre-armed/alive source=$startedSource frames=$startedFrames callActive=$callActive — idle creation STARTED, test a relay call for voice") } catch (e: Exception) { }
            return
        }
        callback = cb
        running = true
        thread(isDaemon = true, name = "simrelay-shizuku-test") {
            try {
                diag("Capture Test starting uid=${Process.myUid()} sdk=${Build.VERSION.SDK_INT} (no call: silent frames OK, recordingState is the verdict)")
                allowRecordAppOp(); startDummyActivity("capture test")
                val specs = if (BuildConfig.DIGIT)
                    DigitAudio.specsForCycle(1, true) + DigitAudio.specsForCycle(2, true) +
                        DigitAudio.Spec(MediaRecorder.AudioSource.MIC, "MIC", 16000)
                else listOf(
                    DigitAudio.Spec(MediaRecorder.AudioSource.VOICE_DOWNLINK, "VOICE_DOWNLINK", 16000),
                    DigitAudio.Spec(MediaRecorder.AudioSource.VOICE_CALL, "VOICE_CALL", 16000),
                    DigitAudio.Spec(8, "REMOTE_SUBMIX", 16000),
                    DigitAudio.Spec(MediaRecorder.AudioSource.MIC, "MIC", 16000))
                val sources = specs.map { it.src to "${it.name}@${it.rate}Hz/${it.channels}ch" }
                var anyStarted = false
                for ((src, name) in sources) {
                    var record: AudioRecord? = null
                    try {
                        val spec = specs.first { "${it.name}@${it.rate}Hz/${it.channels}ch" == name }
                        record = buildRecord(src, spec.channels, spec.rate)
                        record.startRecording()
                        var waited = 0
                        while (record.recordingState != AudioRecord.RECORDSTATE_RECORDING && waited < 1500) {
                            Thread.sleep(50); waited += 50
                        }
                        var frames = 0L; var peak = 0
                        if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                            anyStarted = true
                            val buf = ByteArray(640); val until = System.currentTimeMillis() + 2000
                            while (System.currentTimeMillis() < until) {
                                val n = try { record.read(buf, 0, buf.size, AudioRecord.READ_NON_BLOCKING) } catch (e: Exception) { -1 }
                                if (n > 0) { frames++
                                    var i = 0
                                    while (i + 1 < n) {
                                        val v = (buf[i].toInt() and 0xFF) or (buf[i + 1].toInt() shl 8)
                                        val a = if (v > 32767) 65536 - v else v
                                        if (a > peak) peak = a
                                        i += 2
                                    }
                                } else Thread.sleep(5)
                            }
                        }
                        diag("Capture Test $name: recordingState=${record.recordingState} frames=$frames peak=$peak ${if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) "STARTED" else "BLOCKED"}")
                    } catch (e: Exception) {
                        diag("Capture Test $name failed: ${e.javaClass.simpleName} ${e.message}")
                    } finally {
                        try { record?.stop() } catch (e: Exception) { }
                        try { record?.release() } catch (e: Exception) { }
                    }
                }
                diag(if (anyStarted) "Capture Test verdict: capture CAN start — test a relay call for voice"
                     else "Capture Test verdict: ALL sources BLOCKED (recordingState=1) — send this diag")
            } finally { running = false }
        }
    }

    // ---- v1.7.10 uplink injection (telephony TX) ----
    // Root cause of "voice came from speaker but mic did not go
    // through": app-process AudioTrack(STREAM_VOICE_CALL) only
    // plays to earpiece/speaker; XS mic reached the far side
    // acoustically through the live gateway mic. Privacy mute +
    // speaker OFF (v1.7.2+) killed that path, so played>0 yet far
    // side heard nothing. Real injection: stereo track in the
    // shell process, preferred device TYPE_TELEPHONY (the modem
    // uplink mix port, incall_music_uplink on Qualcomm HALs) +
    // incall_music_enabled parameter. Only when that route is
    // accepted may the gateway mic be muted (private). Otherwise
    // playUplink returns false and AudioBridge falls back to
    // earpiece playback with mic LIVE, labelled not private.
    @Volatile private var uplinkTrack: AudioTrack? = null
    @Volatile private var uplinkRoute = "none"
    @Volatile private var uplinkPlayed = 0L
    @Volatile private var uplinkErrors = 0L
    // 10 frames = 200ms jitter buffer (20=400ms added delay;
    // user: voice lots delayed).
    private val uplinkQueue = java.util.concurrent.ArrayBlockingQueue<ByteArray>(10)
    // XS mic was "a lot difficult to hear" (v1.7.10): lift it here,
    // envelope AGC capped 6x with soft limiting, reset per call.
    private val uplinkAgc = PcmAgc(target = 14000.0, maxGain = 6.0)
    @Volatile private var uplinkWriterAlive = false
    @Volatile private var uplinkStereo = true

    private fun setIncallMusic(on: Boolean): String {
        return try {
            val ctx = shellContext() ?: return "no-shell-context"
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val m = AudioManager::class.java.getMethod("setParameters", String::class.java)
            m.invoke(am, "incall_music_enabled=$on")
            "setParameters(incall_music_enabled=$on) ok"
        } catch (e: Exception) { "setParameters failed ${cause(e)}" }
    }
    @Synchronized private fun ensureUplinkTrack(): Boolean {
        if (uplinkTrack != null) return uplinkRoute.startsWith("telephony")
        val ctx = shellContext()
        if (ctx == null) { uplinkRoute = "none no-shell-context"; diag("Uplink inject: $uplinkRoute"); return false }
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val outputs = try { am.getDevices(AudioManager.GET_DEVICES_OUTPUTS) } catch (e: Exception) { emptyArray() }
        diag("Uplink inject: outputs=" + outputs.joinToString(",") { "${it.type}:${it.productName}" })
        val telephony = outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
        if (telephony == null) {
            if (BuildConfig.DIGIT) return ensureDigitAcousticUplink(am, outputs)
            uplinkRoute = "none no-TYPE_TELEPHONY-output"
            diag("Uplink inject: $uplinkRoute — earpiece acoustic fallback, gateway mic must stay LIVE")
            return false
        }
        diag("Uplink inject: " + setIncallMusic(true))
        val minBuf = AudioTrack.getMinBufferSize(16000, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        val track = try {
            AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(16000)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(maxOf(minBuf, 6400))
                .setTransferMode(AudioTrack.MODE_STREAM).build()
        } catch (e: Exception) {
            uplinkRoute = "none track-create-failed ${cause(e)}"; diag("Uplink inject: $uplinkRoute"); return false
        }
        val accepted = try { track.setPreferredDevice(telephony) } catch (e: Throwable) { false }
        if (!accepted) {
            try { track.release() } catch (e: Exception) { }
            if (BuildConfig.DIGIT) return ensureDigitAcousticUplink(am, outputs)
            uplinkRoute = "none preferred-TELEPHONY-rejected"
            diag("Uplink inject: $uplinkRoute — earpiece acoustic fallback, gateway mic must stay LIVE")
            return false
        }
        uplinkStereo = true
        try { track.setVolume(1.0f); track.play() } catch (e: Exception) { }
        diag("Uplink inject: " + setIncallMusic(true))
        uplinkTrack = track
        uplinkRoute = "telephony id=${telephony.id} routedType=${try { track.routedDevice?.type } catch (e: Exception) { -1 }}"
        diag("Uplink inject: route=$uplinkRoute state=${track.state} playState=${track.playState} — gateway mic may now be muted (private)")
        if (!uplinkWriterAlive) {
            uplinkWriterAlive = true
            thread(isDaemon = true, name = "simrelay-shizuku-uplink") {
                while (true) {
                    val frame = try { uplinkQueue.poll(500, java.util.concurrent.TimeUnit.MILLISECONDS) } catch (e: Exception) { null }
                    if (frame == null) { if (uplinkTrack == null) { uplinkWriterAlive = false; break } else continue }
                    val boosted = uplinkAgc.process(frame)
                    // Telephony incall_music is stereo; Digit
                    // acoustic fallback track is mono.
                    val outBytes = if (uplinkStereo) {
                        val stereo = ByteArray(boosted.size * 2)
                        var i = 0
                        while (i + 1 < boosted.size) {
                            stereo[i * 2] = boosted[i]; stereo[i * 2 + 1] = boosted[i + 1]
                            stereo[i * 2 + 2] = boosted[i]; stereo[i * 2 + 3] = boosted[i + 1]
                            i += 2
                        }
                        stereo
                    } else boosted
                    val w = try { uplinkTrack?.write(outBytes, 0, outBytes.size) ?: -1 } catch (e: Exception) { -1 }
                    if (w > 0) uplinkPlayed++ else {
                        uplinkErrors++
                        if (uplinkErrors == 1L || uplinkErrors % 100 == 0L)
                            diag("Uplink inject write=$w errors=$uplinkErrors route=$uplinkRoute")
                    }
                }
            }
        }
        return true
    }
    /** Digit Android 8.1: no TYPE_TELEPHONY output (Doctor
     *  uplink-inject culprit). Alternatives, in order: incall-music
     *  parameter + shell voice-communication track routed to the
     *  built-in speaker/earpiece so the live gateway mic picks XS
     *  voice up acoustically. NOT private — mic stays LIVE and
     *  gateway silence is suspended app-side while this route is
     *  in use; Doctor names it acoustic, never telephony. */
    @Synchronized private fun ensureDigitAcousticUplink(
        am: AudioManager, outputs: Array<AudioDeviceInfo>): Boolean {
        diag("Uplink inject Digit: no TYPE_TELEPHONY (outputs=" +
            outputs.joinToString(",") { "${it.type}:${it.productName}" } +
            ") — trying incall-music + shell acoustic track")
        diag("Uplink inject Digit: " + setIncallMusic(true))
        val speaker = outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
        val earpiece = outputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
        val device = speaker ?: earpiece
        val minBuf = AudioTrack.getMinBufferSize(16000,
            AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        var track: AudioTrack? = try {
            AudioTrack.Builder()
                .setAudioAttributes(AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
                .setAudioFormat(AudioFormat.Builder().setSampleRate(16000)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(maxOf(minBuf, 6400))
                .setTransferMode(AudioTrack.MODE_STREAM).build()
        } catch (e: Exception) {
            diag("Uplink inject Digit: Builder track failed ${cause(e)} — legacy STREAM_VOICE_CALL")
            null
        }
        if (track == null || track.state != AudioTrack.STATE_INITIALIZED) {
            try { track?.release() } catch (e: Exception) { }
            track = try {
                @Suppress("DEPRECATION")
                AudioTrack(AudioManager.STREAM_VOICE_CALL, 16000,
                    AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT,
                    maxOf(minBuf, 6400), AudioTrack.MODE_STREAM)
            } catch (e: Exception) { null }
        }
        if (track == null || track.state != AudioTrack.STATE_INITIALIZED) {
            uplinkRoute = "none digit-acoustic-track-failed"
            diag("Uplink inject Digit: $uplinkRoute — app earpiece fallback, mic LIVE")
            try { track?.release() } catch (e: Exception) { }
            return false
        }
        val accepted = if (device != null)
            try { track.setPreferredDevice(device) } catch (e: Throwable) { false } else false
        try { track.setVolume(1.0f); track.play() } catch (e: Exception) { }
        uplinkStereo = false
        uplinkTrack = track
        uplinkRoute = "acoustic-${if (speaker != null) "speaker" else "earpiece"}-shell" +
            " preferredAccepted=$accepted routedType=${try { track.routedDevice?.type } catch (e: Exception) { -1 }}" +
            " incallMusic=true"
        diag("Uplink inject Digit: route=$uplinkRoute state=${track.state} playState=${track.playState} — NOT private, gateway mic must stay LIVE, silence suspended")
        startUplinkWriter()
        return true
    }
    private fun startUplinkWriter() {
        if (uplinkWriterAlive) return
        uplinkWriterAlive = true
        thread(isDaemon = true, name = "simrelay-shizuku-uplink") {
            while (true) {
                val frame = try { uplinkQueue.poll(500, java.util.concurrent.TimeUnit.MILLISECONDS) } catch (e: Exception) { null }
                if (frame == null) { if (uplinkTrack == null) { uplinkWriterAlive = false; break } else continue }
                val boosted = uplinkAgc.process(frame)
                val outBytes = if (uplinkStereo) {
                    val stereo = ByteArray(boosted.size * 2)
                    var i = 0
                    while (i + 1 < boosted.size) {
                        stereo[i * 2] = boosted[i]; stereo[i * 2 + 1] = boosted[i + 1]
                        stereo[i * 2 + 2] = boosted[i]; stereo[i * 2 + 3] = boosted[i + 1]
                        i += 2
                    }
                    stereo
                } else boosted
                val w = try { uplinkTrack?.write(outBytes, 0, outBytes.size) ?: -1 } catch (e: Exception) { -1 }
                if (w > 0) uplinkPlayed++ else {
                    uplinkErrors++
                    if (uplinkErrors == 1L || uplinkErrors % 100 == 0L)
                        diag("Uplink inject write=$w errors=$uplinkErrors route=$uplinkRoute")
                }
            }
        }
    }
    override fun playUplink(frame: ByteArray?): Boolean {
        if (frame == null || !callActive) return false
        if (!ensureUplinkTrack()) return false
        if (!uplinkQueue.offer(frame)) { uplinkQueue.poll(); uplinkQueue.offer(frame) }
        return true
    }
    override fun uplinkStatus(): String =
        "route=$uplinkRoute played=$uplinkPlayed errors=$uplinkErrors micGain=${"%.1f".format(uplinkAgc.gain)} micEnv=${uplinkAgc.envelope.toInt()} callActive=$callActive"
    @Synchronized private fun stopUplink() {
        val t = uplinkTrack; uplinkTrack = null
        uplinkQueue.clear()
        if (t != null) {
            diag("Uplink inject stopped: played=$uplinkPlayed errors=$uplinkErrors route=$uplinkRoute")
            try { t.stop(); t.release() } catch (e: Exception) { }
            diag("Uplink inject: " + setIncallMusic(false))
        }
        uplinkRoute = "none"; uplinkPlayed = 0; uplinkErrors = 0; uplinkAgc.reset()
    }

    // ---- v1.7.14 gateway silence (shell silent-route) ----
    // v1.7.13 device proof (Oppo Doctor): voiceVol=1/7
    // streamMute=false shellSilent=false, "cmd audio: No shell
    // command implementation". Root cause: STREAM_VOICE_CALL
    // minimum index is 1 on this phone (setStreamVolume(0) clamps
    // to min) and Android ignores stream-mute for the voice-call
    // stream, so volume/mute legs can never silence the earpiece.
    // Real silence = route communication audio to a device that
    // is not plugged in: AudioSystem.setForceUse(FOR_COMMUNICATION,
    // FORCE_WIRED_ACCESSORY/BT_SCO) via reflection from the shell
    // process (uid 2000 holds MODIFY_AUDIO_ROUTING), read back
    // with getForceUse. Fallback if forceUse is refused/ignored:
    // IAudioService.setMasterMute via ServiceManager binder.
    // Volume still pinned to device minimum + speaker OFF.
    // Relay-owner only (app gate); restored on call end/stop so a
    // normal Oppo call is untouched. Watchdog runs while silence
    // is WANTED (v1.7.13 watchdog keyed on proof and exited
    // immediately when proof failed — never re-asserted).
    @Volatile private var silenceWanted = false
    @Volatile private var shellSilent = false
    @Volatile private var shellSavedVoiceVol = -1
    @Volatile private var masterMuteSetByUs = false
    @Volatile private var forceUseSetByUs = false
    @Volatile private var fakeWiredSetByUs = false
    @Volatile private var scoSetByUs = false
    @Volatile private var ttySaved = -1
    @Volatile private var nativeIdxSilent = false
    @Volatile private var paramSilent = false
    @Volatile private var wiredOnSetByUs = false
    @Volatile private var silenceLayers = "layers=none"
    @Volatile private var shellSilenceDetail = "shellSilent=false not-applied"
    @Volatile private var lastShellSilenceDiag = ""
    @Volatile private var silenceWatchdogAlive = false
    @Volatile private var silenceRestores = 0L
    @Volatile private var silenceForceCount = 0L
    private fun shellAudio(): AudioManager? = try {
        shellContext()?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    } catch (e: Exception) { null }
    private fun minVoiceVol(am: AudioManager): Int = try {
        AudioManager::class.java.getMethod("getStreamMinVolume", Int::class.javaPrimitiveType)
            .invoke(am, AudioManager.STREAM_VOICE_CALL) as Int
    } catch (e: Exception) { 0 }
    // AudioSystem forceUse constants (hidden API, stable since API 1):
    // FOR_COMMUNICATION=0, FOR_COMMUNICATION_FORCED=8; FORCE_NONE=0,
    // FORCE_HEADPHONES=2, FORCE_BT_SCO=3, FORCE_WIRED_ACCESSORY=5.
    // v1.7.14 device proof: forceUse readback NONE + masterMute=null
    // + restores=80/29s — setForceUse was refused/reset and the
    // IAudioService master-mute path errored silently. v1.7.19 logs
    // every layer's return code/error and adds layers ColorOS
    // cannot ignore the same way: fake wired-headset device
    // connection (telecom then offers ROUTE_WIRED_HEADSET, app
    // picks it — earpiece gets nothing), setWiredHeadsetOn,
    // Bluetooth SCO on, master-mute via AudioSystem/AudioManager/
    // IAudioService, forceUse on BOTH communication usages.
    private fun causeShort(e: Throwable): String {
        val c = (e as? java.lang.reflect.InvocationTargetException)?.targetException ?: e
        return "${c.javaClass.simpleName}:${c.message?.take(60)}"
    }
    private fun forceUse(usage: Int, config: Int?): Pair<Int, String> = try {
        val cls = Class.forName("android.media.AudioSystem")
        if (config == null)
            (cls.getMethod("getForceUse", Int::class.javaPrimitiveType)
                .invoke(null, usage) as Int) to "ok"
        else {
            val rc = cls.getMethod("setForceUse", Int::class.javaPrimitiveType,
                Int::class.javaPrimitiveType).invoke(null, usage, config) as Int
            val back = cls.getMethod("getForceUse", Int::class.javaPrimitiveType)
                .invoke(null, usage) as Int
            back to "rc=$rc"
        }
    } catch (e: Throwable) { -99 to causeShort(e) }
    private fun forceUseName(v: Int) = when (v) {
        0 -> "NONE"; 1 -> "SPEAKER"; 2 -> "HEADPHONES"; 3 -> "BT_SCO"
        5 -> "WIRED_ACCESSORY"; -99 -> "unavailable"; else -> "force$v" }
    private fun audioService(): Pair<Any?, String> = try {
        val sm = Class.forName("android.os.ServiceManager")
        val binder = sm.getMethod("getService", String::class.java)
            .invoke(null, "audio") as? IBinder
        if (binder == null) null to "binder=null" else
            Class.forName("android.media.IAudioService\$Stub")
                .getMethod("asInterface", IBinder::class.java)
                .invoke(null, binder) to "ok"
    } catch (e: Throwable) { null to causeShort(e) }
    /** Master mute via every known surface; returns readback+detail. */
    private fun masterMute(am: AudioManager, mute: Boolean?): Pair<Boolean?, String> {
        val notes = mutableListOf<String>()
        // 1) AudioSystem static hidden API.
        try {
            val cls = Class.forName("android.media.AudioSystem")
            if (mute != null) {
                val rc = cls.getMethod("setMasterMute", Boolean::class.javaPrimitiveType)
                    .invoke(null, mute) as Int
                notes += "asRc=$rc"
            }
            val v = cls.getMethod("isMasterMute").invoke(null) as Boolean
            if (mute == null || v == mute) return v to notes.joinToString(",")
            notes += "asRead=$v"
        } catch (e: Throwable) { notes += "as=${causeShort(e)}" }
        // 2) AudioManager hidden API.
        try {
            if (mute != null) {
                try { AudioManager::class.java.getMethod("setMasterMute",
                    Boolean::class.javaPrimitiveType, Int::class.javaPrimitiveType)
                    .invoke(am, mute, 0); notes += "amSet=ok" }
                catch (e: NoSuchMethodException) {
                    AudioManager::class.java.getMethod("setMasterMute",
                        Boolean::class.javaPrimitiveType).invoke(am, mute)
                    notes += "amSet1=ok" }
            }
            val v = AudioManager::class.java.getMethod("isMasterMute")
                .invoke(am) as Boolean
            if (mute == null || v == mute) return v to notes.joinToString(",")
            notes += "amRead=$v"
        } catch (e: Throwable) { notes += "am=${causeShort(e)}" }
        // 3) IAudioService binder.
        val (svc, svcNote) = audioService()
        if (svc == null) { notes += "svc=$svcNote"; return null to notes.joinToString(",") }
        return try {
            if (mute != null) {
                val forms: List<Array<Any>> = listOf(
                    arrayOf(mute, 0, "android", 0),
                    arrayOf(mute, 0, "android"),
                    arrayOf(mute, 0))
                var done = false
                for (args in forms) {
                    try {
                        val types = args.map {
                            when (it) { is Boolean -> Boolean::class.javaPrimitiveType
                                is Int -> Int::class.javaPrimitiveType
                                else -> String::class.java } }.toTypedArray()
                        svc.javaClass.getMethod("setMasterMute", *types)
                            .invoke(svc, *args); done = true; break
                    } catch (e: NoSuchMethodException) { }
                }
                notes += "svcSet=$done"
            }
            val v = svc.javaClass.getMethod("isMasterMute").invoke(svc) as Boolean
            v to notes.joinToString(",")
        } catch (e: Throwable) { notes += "svc=${causeShort(e)}"; null to notes.joinToString(",") }
    }
    /** Fake wired headset: AudioSystem.setDeviceConnectionState
     *  (DEVICE_OUT_WIRED_HEADSET=0x4, AVAILABLE=1). Telecom then
     *  offers ROUTE_WIRED_HEADSET; app layer picks it. Readback:
     *  AudioManager.getDevices outputs contains TYPE_WIRED_HEADSET(3)
     *  or TYPE_WIRED_HEADPHONES(4) that was not there before. */
    private fun wiredDevicePresent(am: AudioManager): Boolean = try {
        am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any { it.type == 3 || it.type == 4 }
    } catch (e: Throwable) { false }
    private fun fakeWired(am: AudioManager, connect: Boolean): Pair<Boolean, String> {
        val before = wiredDevicePresent(am)
        if (!connect && !fakeWiredSetByUs) return before to "fakeWired=not-ours present=$before"
        var note = ""
        try {
            val cls = Class.forName("android.media.AudioSystem")
            val state = if (connect) 1 else 0
            // Android 11: (int device, int state, String address, String name)
            // newer: + int encodedFormats. Try both.
            var rc: Int? = null
            try {
                rc = cls.getMethod("setDeviceConnectionState",
                    Int::class.javaPrimitiveType, Int::class.javaPrimitiveType,
                    String::class.java, String::class.java)
                    .invoke(null, 0x4, state, "", "SimRelaySilent") as Int
            } catch (e: NoSuchMethodException) {
                rc = cls.getMethod("setDeviceConnectionState",
                    Int::class.javaPrimitiveType, Int::class.javaPrimitiveType,
                    String::class.java, String::class.java, Int::class.javaPrimitiveType)
                    .invoke(null, 0x4, state, "", "SimRelaySilent", 0) as Int
            }
            note = "devConnRc=$rc"
            if (connect && rc == 0) fakeWiredSetByUs = true
            if (!connect) fakeWiredSetByUs = false
        } catch (e: Throwable) { note = "devConn=${causeShort(e)}" }
        // setWiredHeadsetOn hidden AudioManager API as second leg.
        try {
            AudioManager::class.java.getMethod("setWiredHeadsetOn",
                Boolean::class.javaPrimitiveType).invoke(am, connect)
            if (connect) wiredOnSetByUs = true else wiredOnSetByUs = false
            note += ",wiredOn=ok"
        } catch (e: Throwable) { note += ",wiredOn=${causeShort(e)}" }
        val after = wiredDevicePresent(am)
        return (if (connect) after else !after) to "$note fakeWiredPresent=$after"
    }

    // v1.7.20: v1.7.19 Doctor proof — route EARPIECE only,
    // supported=EARPIECE+SPEAKER, every routing layer refused:
    // devConnRc=1, fu rc=1, masterMute SecurityException missing
    // MODIFY_AUDIO_ROUTING (ColorOS shell identity does not hold
    // it). Layers below need only MODIFY_AUDIO_SETTINGS /
    // WRITE_SECURE_SETTINGS, which shell holds:
    // 1) TTY mode: telecom forces call audio to wired-headset
    //    route when tty_mode=full (secure setting + HAL param).
    // 2) Native stream-volume index 0 via AudioSystem
    //    setStreamVolumeIndexAS, bypassing AudioService min=1
    //    clamp, read back with getStreamVolumeIndex.
    // 3) AudioSystem.setVoiceVolume(0f)/setMasterVolume(0f).
    // 4) HAL setParameters routing/SetVoiceVolume keys.
    private fun ttyLayer(am: AudioManager, on: Boolean): String {
        val notes = mutableListOf<String>()
        try {
            // shellContext() can carry package="android" (fails uid 2000 check
            // on Settings.Secure.putInt); run `settings` directly as shell.
            fun runSettings(vararg args: String): String {
                val p = Runtime.getRuntime().exec(arrayOf("settings") + args)
                val out = p.inputStream.bufferedReader().readText().trim()
                p.waitFor()
                return out
            }
            if (on && ttySaved < 0) {
                ttySaved = runSettings("get", "secure", "tty_mode").toIntOrNull() ?: 0
            }
            val v = if (on) 1 else (if (ttySaved >= 0) ttySaved else 0)
            runSettings("put", "secure", "tty_mode", v.toString())
            val back = runSettings("get", "secure", "tty_mode").toIntOrNull() ?: -9
            notes += "ttySetting=${back == v}/$back"
            if (!on) ttySaved = -1
        } catch (e: Throwable) { notes += "ttySetting=${causeShort(e)}" }
        try {
            am.setParameters(if (on) "tty_mode=full" else "tty_mode=off")
            notes += "ttyParam=ok"
        } catch (e: Throwable) { notes += "ttyParam=${causeShort(e)}" }
        return notes.joinToString(",")
    }
    private fun nativeVolumeLayer(am: AudioManager, silence: Boolean): String {
        val notes = mutableListOf<String>()
        val cls = try { Class.forName("android.media.AudioSystem") }
            catch (e: Throwable) { return "nativeVol=${causeShort(e)}" }
        // DEVICE_OUT_EARPIECE=0x1 SPEAKER=0x2 WIRED_HEADSET=0x4
        val target = if (silence) 0 else maxOf(minVoiceVol(am),
            if (shellSavedVoiceVol >= 0) shellSavedVoiceVol else minVoiceVol(am))
        var idxBack = -9
        for (dev in intArrayOf(0x1, 0x2, 0x4, 0)) {
            try {
                val rc = cls.getMethod("setStreamVolumeIndexAS",
                    Int::class.javaPrimitiveType, Int::class.javaPrimitiveType,
                    Int::class.javaPrimitiveType)
                    .invoke(null, AudioManager.STREAM_VOICE_CALL, target, dev) as Int
                val back = cls.getMethod("getStreamVolumeIndex",
                    Int::class.javaPrimitiveType, Int::class.javaPrimitiveType)
                    .invoke(null, AudioManager.STREAM_VOICE_CALL, dev) as Int
                if (dev == 0x1) idxBack = back
                notes += "idx$dev:rc=$rc,back=$back"
            } catch (e: Throwable) { notes += "idx$dev:${causeShort(e)}" }
        }
        nativeIdxSilent = silence && idxBack == 0
        // setVoiceVolume/setMasterVolume float HAL volume.
        for ((name, v) in listOf("setVoiceVolume" to if (silence) 0f else 1f,
                                 "setMasterVolume" to if (silence) 0f else 1f)) {
            try {
                val rc = cls.getMethod(name, Float::class.javaPrimitiveType)
                    .invoke(null, v) as Int
                notes += "$name:rc=$rc"
                if (silence && rc == 0) paramSilent = true
            } catch (e: Throwable) { notes += "$name:${causeShort(e)}" }
        }
        if (!silence) paramSilent = false
        return notes.joinToString(",")
    }
    private fun paramLayer(am: AudioManager, silence: Boolean): String {
        val pairs = if (silence) listOf(
            "routing=4", "SetVoiceVolume=0", "voice_volume=0",
            "speech_volume=0", "SetSpeechVolume=0")
        else listOf("routing=1", "SetVoiceVolume=7", "voice_volume=7",
            "speech_volume=7", "SetSpeechVolume=7")
        val notes = mutableListOf<String>()
        for (kv in pairs) {
            try { am.setParameters(kv); notes += "$kv:ok" }
            catch (e: Throwable) { notes += "$kv:${causeShort(e)}" }
        }
        try { notes += "get=${am.getParameters("routing;tty_mode")?.take(60)}" }
        catch (e: Throwable) { notes += "get=${causeShort(e)}" }
        return notes.joinToString(",")
    }
    /** Apply every silence layer; returns readback detail. */
    private fun applyShellSilence(am: AudioManager): String {
        if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
        am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, minVoiceVol(am), 0)
        val notes = mutableListOf<String>()
        // Layer 1: fake wired headset device (telecom wired route).
        val (fakeOk, fakeNote) = fakeWired(am, true); notes += fakeNote
        notes += "tty[${ttyLayer(am, true)}]"
        notes += "native[${nativeVolumeLayer(am, true)}]"
        notes += "param[${paramLayer(am, true)}]"
        // Layer 2: forceUse both communication usages, with rc.
        var fu = forceUse(0, null).first
        var fuForced = forceUse(8, null).first
        if (fu != 5 && fu != 3 && fu != 2) {
            val (back, rc) = forceUse(0, 5); fu = back; notes += "fu0:$rc"
            if (fu != 5) { val (b2, rc2) = forceUse(0, 3); fu = b2; notes += "fu0bt:$rc2" }
        }
        if (fuForced != 5 && fuForced != 3 && fuForced != 2) {
            val (back, rc) = forceUse(8, 5); fuForced = back; notes += "fu8:$rc"
            if (fuForced != 5) { val (b2, rc2) = forceUse(8, 3); fuForced = b2; notes += "fu8bt:$rc2" }
        }
        if (fu == 5 || fu == 3 || fu == 2 || fuForced == 5 || fuForced == 3 || fuForced == 2)
            forceUseSetByUs = true
        val routeSilent = fu == 5 || fu == 3 || fu == 2 ||
            fuForced == 5 || fuForced == 3 || fuForced == 2
        // Layer 3: Bluetooth SCO on (routes comm audio to absent BT).
        var sco = false
        try {
            if (!am.isBluetoothScoOn) { am.startBluetoothSco(); am.isBluetoothScoOn = true; scoSetByUs = true }
            sco = am.isBluetoothScoOn; notes += "sco=$sco"
        } catch (e: Throwable) { notes += "sco=${causeShort(e)}" }
        // Layer 4: master mute only if no route layer stuck (it may
        // also mute injected uplink). All surfaces, errors logged.
        var mm: Boolean? = null
        if (!routeSilent && !fakeOk) {
            val (v, note) = masterMute(am, true); mm = v; notes += "mm:$note"
            if (mm == true) masterMuteSetByUs = true
        } else {
            val (v, note) = masterMute(am, null); mm = v; notes += "mmRead:$note"
        }
        if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
        am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, minVoiceVol(am), 0)
        val vol = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
        val min = minVoiceVol(am)
        // shellSilent here = a route/mute layer read back true.
        // Fake-wired alone is NOT proof until telecom route is
        // WIRED_HEADSET — app layer confirms that (telecomSilent).
        shellSilent = vol <= min && !am.isSpeakerphoneOn &&
            (routeSilent || mm == true || nativeIdxSilent)
        silenceLayers = notes.joinToString(" ")
        return "shellSilent=$shellSilent silent-route voiceVol=$vol/" +
            "${am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)} minVol=$min " +
            "streamMute=${am.isStreamMute(AudioManager.STREAM_VOICE_CALL)} " +
            "speakerphone=${am.isSpeakerphoneOn} micMute=${am.isMicrophoneMute} " +
            "forceUse=${forceUseName(fu)} forceUseForced=${forceUseName(fuForced)} " +
            "masterMute=$mm fakeWired=$fakeOk sco=$sco layers[$silenceLayers] " +
            "silenceRestores=$silenceRestores silenceForces=$silenceForceCount"
    }
    @Synchronized override fun setGatewaySilent(silent: Boolean): String {
        val am = shellAudio()
        if (am == null) {
            shellSilenceDetail = "shellSilent=false no-shell-audio"
            return shellSilenceDetail
        }
        try {
            if (silent) {
                silenceWanted = true
                val cur = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
                if (shellSavedVoiceVol < 0 && cur > minVoiceVol(am))
                    shellSavedVoiceVol = cur
                // Mic mute NOT here: app layer mutes only when
                // telephony-TX accepted (else acoustic uplink dies).
                shellSilenceDetail = applyShellSilence(am)
            } else {
                silenceWanted = false
                if (forceUseSetByUs) { forceUse(0, 0); forceUse(8, 0); forceUseSetByUs = false }
                if (masterMuteSetByUs) { masterMute(am, false); masterMuteSetByUs = false }
                fakeWired(am, false)
                ttyLayer(am, false); nativeVolumeLayer(am, false); paramLayer(am, false)
                if (scoSetByUs) { try { am.isBluetoothScoOn = false; am.stopBluetoothSco() } catch (e: Throwable) { }; scoSetByUs = false }
                if (shellSavedVoiceVol >= 0)
                    am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, shellSavedVoiceVol, 0)
                if (am.isMicrophoneMute) am.isMicrophoneMute = false
                if (am.isSpeakerphoneOn) am.isSpeakerphoneOn = false
                shellSilent = false; shellSavedVoiceVol = -1
                silenceRestores = 0; silenceForceCount = 0
                shellSilenceDetail = "shellSilent=false restored voiceVol=" +
                    "${am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)} " +
                    "forceUse=${forceUseName(forceUse(0, null).first)} masterMute=${masterMute(am, null).first} fakeWiredPresent=${wiredDevicePresent(am)} " +
                    "speakerphone=${am.isSpeakerphoneOn} micMute=${am.isMicrophoneMute}"
            }
        } catch (e: Exception) {
            shellSilenceDetail = "shellSilent=$shellSilent error=${cause(e)}"
        }
        if (silent) startSilenceWatchdog()
        if (shellSilenceDetail != lastShellSilenceDiag) {
            lastShellSilenceDiag = shellSilenceDetail
            diag("Gateway silence shell: $shellSilenceDetail")
        }
        return shellSilenceDetail
    }

    // ColorOS/telecom can restore route+volume mid-call. Watchdog
    // forces silent-route + min volume + speaker OFF every 300ms
    // while silence is wanted; restores counted for Doctor.
    private fun startSilenceWatchdog() {
        if (silenceWatchdogAlive) return
        silenceWatchdogAlive = true
        thread(isDaemon = true, name = "simrelay-silence-watchdog") {
            while (silenceWanted) {
                try {
                    val am = shellAudio()
                    if (am != null) {
                        val vol = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
                        val fu = forceUse(0, null).first
                        val fuF = forceUse(8, null).first
                        // Fake wired present = telecom silent route
                        // leg is up (app picks WIRED_HEADSET); do
                        // not re-apply layers every 300ms then.
                        val routeSilent = fu == 5 || fu == 3 || fu == 2 ||
                            fuF == 5 || fuF == 3 || fuF == 2 ||
                            wiredDevicePresent(am) || nativeIdxSilent ||
                            masterMute(am, null).first == true
                        if (vol > minVoiceVol(am) || !routeSilent || am.isSpeakerphoneOn) {
                            silenceRestores++
                            shellSilenceDetail = applyShellSilence(am)
                            if (silenceRestores == 1L || silenceRestores % 20L == 0L)
                                diag("Gateway silence watchdog: system restored voiceVol=$vol forceUse=${forceUseName(fu)} speakerphone=${am.isSpeakerphoneOn} — forced silent-route (restores=$silenceRestores)")
                        } else {
                            shellSilent = true
                            shellSilenceDetail = "shellSilent=true silent-route voiceVol=$vol/" +
                                "${am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)} minVol=${minVoiceVol(am)} " +
                                "speakerphone=${am.isSpeakerphoneOn} micMute=${am.isMicrophoneMute} " +
                                "forceUse=${forceUseName(fu)} forceUseForced=${forceUseName(fuF)} masterMute=${masterMute(am, null).first} fakeWiredPresent=${wiredDevicePresent(am)} layers[$silenceLayers] " +
                                "silenceRestores=$silenceRestores silenceForces=$silenceForceCount"
                        }
                        silenceForceCount++
                    }
                } catch (e: Exception) { }
                Thread.sleep(300)
            }
            silenceWatchdogAlive = false
        }
    }
    override fun silenceStatus(): String = shellSilenceDetail
    override fun stopCapture() {
        try { setGatewaySilent(false) } catch (e: Exception) { }
        stopUplink()
        running = false
        worker?.interrupt(); worker = null
        diag("Shizuku capture stopped")
    }
    override fun destroy() { stopCapture(); System.exit(0) }

    @SuppressLint("MissingPermission")
    private fun captureLoop() {
        // v1.7.9 multi-source pre-arm (root-cause fix for "uplink
        // works, XS hears nothing"): v1.7.8 pre-armed ONE source
        // (VOICE_DOWNLINK first) idle and could never rotate in-call
        // (creation refused), so a silent/muted downlink tap locked
        // the whole call silent even if VOICE_CALL had the voice.
        // Now every candidate tap is created IDLE and kept alive;
        // selection between already-started records needs no
        // in-call creation. Loudest real source wins during ACTIVE,
        // same wrong-unit escape as the iPhone 7 gateway fix.
        data class Tap(val src: Int, val name: String, val record: AudioRecord,
                       val rate: Int = 16000, val channels: Int = 1,
                       val pending: java.io.ByteArrayOutputStream = java.io.ByteArrayOutputStream(),
                       var frames: Long = 0, var peak: Int = 0, var recent: Int = 0,
                       var readErrors: Long = 0,
                       var lastFrameAt: Long = System.currentTimeMillis())
        allowRecordAppOp()
        startDummyActivity("capture start")
        var cycle = -1
        var rebuildsThisCall = 0
        var lastRebuildAt = 0L
        while (running) {
            cycle++
            // Digit cycles tap sets (proven 16k -> 8k native ->
            // wide/stereo); Oppo always the proven set.
            val specs = DigitAudio.specsForCycle(cycle, BuildConfig.DIGIT)
            val taps = mutableListOf<Tap>()
            for (spec in specs) {
                val src = spec.src
                val name = "${spec.name}@${spec.rate}Hz/${spec.channels}ch"
                var record: AudioRecord? = null
                try {
                    record = buildRecord(src, spec.channels, spec.rate)
                    if (record.state != AudioRecord.STATE_INITIALIZED) {
                        diag("Shizuku pre-arm $name not initialised state=${record.state} uid=${Process.myUid()}")
                        record.release(); continue
                    }
                    record.startRecording()
                    var waited = 0
                    while (running && record.recordingState != AudioRecord.RECORDSTATE_RECORDING && waited < 1500) {
                        Thread.sleep(50); waited += 50
                    }
                    if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                        diag("Shizuku pre-arm $name recordingState=${record.recordingState} after ${waited}ms — tap unavailable")
                        record.release(); continue
                    }
                    taps.add(Tap(src, name, record, spec.rate, spec.channels))
                    diag("Shizuku pre-arm $name STARTED idle=${!callActive} uid=${Process.myUid()}")
                } catch (e: Exception) {
                    diag("Shizuku pre-arm $name failed: ${e.javaClass.simpleName} ${e.message}")
                    try { record?.release() } catch (_: Exception) { }
                }
            }
            if (taps.isEmpty()) {
                diag("DOCTOR culprit: no Shizuku tap could start (cycle $cycle specs=${specs.joinToString(",") { it.name + "@" + it.rate }} callActive=$callActive sdk=${Build.VERSION.SDK_INT}) — Shizuku/foreground/app-op leg, next cycle tries another tap set")
                startDummyActivity("no tap started cycle $cycle", force = true)
                allowRecordAppOpForce()
                Thread.sleep(3000)
                continue
            }
            var selected = taps.first()
            startedSource = selected.name; startedFrames = 0
            diag("Shizuku capture alive: taps=${taps.joinToString(",") { it.name }} selected=${selected.name} callActive=$callActive — selection can switch in-call, no recreation")
            var heard = false
            // v1.7.11 envelope AGC (was per-frame peak chase -> gain
            // 7x -> hard clipping, broken voice on XS).
            val agc = PcmAgc(target = 11000.0, maxGain = 3.0)
            var switchStreak = 0
            var lastDoctorAt = System.currentTimeMillis()
            var activeSince = if (callActive) System.currentTimeMillis() else 0L
            var wasActive = callActive
            val buf = ByteArray(640)
            try {
                while (running) {
                    val now = System.currentTimeMillis()
                    if (callActive && !wasActive) {
                        wasActive = true; activeSince = now; heard = false
                        rebuildsThisCall = 0; lastRebuildAt = now
                        taps.forEach { it.recent = 0; it.peak = 0 }
                        diag("DOCTOR: call ACTIVE, selected=${selected.name} taps=${taps.joinToString(",") { it.name }} — watching every tap for far voice")
                    }
                    if (!callActive && wasActive) {
                        wasActive = false; activeSince = 0L; agc.reset()
                        diag("DOCTOR: call ended heard=$heard selected=${selected.name} " +
                            taps.joinToString(" ") { "${it.name}:frames=${it.frames},peak=${it.peak}" } +
                            " — taps stay pre-armed for next call")
                    }
                    var anyRead = false
                    for (tap in taps) {
                        val n = try { tap.record.read(buf, 0, buf.size, AudioRecord.READ_NON_BLOCKING) }
                                catch (e: Exception) { -99 }
                        if (n < 0) tap.readErrors++
                        if (n <= 0) continue
                        anyRead = true
                        tap.lastFrameAt = now
                        val mono = DigitAudio.to16kMono(buf, n, tap.rate, tap.channels)
                        tap.pending.write(mono, 0, mono.size)
                        while (tap.pending.size() >= 640) {
                            val all = tap.pending.toByteArray()
                            val frame = all.copyOfRange(0, 640)
                            tap.pending.reset()
                            if (all.size > 640) tap.pending.write(all, 640, all.size - 640)
                            var peak = 0; var i = 0
                            while (i + 1 < frame.size) {
                                val v = (frame[i].toInt() and 0xFF) or (frame[i + 1].toInt() shl 8)
                                val a = if (v > 32767) 65536 - v else v
                                if (a > peak) peak = a
                                i += 2
                            }
                            tap.frames++
                            if (peak > tap.peak) tap.peak = peak
                            tap.recent = maxOf(peak, (tap.recent * 0.92).toInt())
                            if (tap === selected) {
                                startedFrames = tap.frames
                                if (peak > 64 && callActive && !heard) {
                                    heard = true
                                    diag("Shizuku ${tap.name} HEARD SOUND peak=$peak — far voice on selected tap")
                                }
                                val out = if (callActive) agc.process(frame) else frame
                                try { callback?.onFrame(out) } catch (e: Exception) {
                                    diag("Shizuku callback dead: ${e.message} — restarting taps")
                                    throw InterruptedException("callback dead")
                                }
                            }
                        }
                    }
                    // Wrong-tap escape: selected quiet, another tap
                    // clearly carrying voice -> switch selection only.
                    if (callActive) {
                        val best = taps.maxByOrNull { it.recent }
                        if (best != null && best !== selected && best.recent > 800 &&
                            best.recent > selected.recent * 4 + 200) {
                            if (++switchStreak >= 10) {
                                diag("DOCTOR culprit: selected ${selected.name} recent=${selected.recent} silent/weak, ${best.name} recent=${best.recent} has voice — switching tap (no recreation)")
                                selected = best; startedSource = best.name
                                switchStreak = 0; heard = best.recent > 64
                            }
                        } else switchStreak = 0
                        if (now - lastDoctorAt >= 5000) {
                            lastDoctorAt = now
                            val activeSecs = if (activeSince > 0) (now - activeSince) / 1000 else 0
                            val verdict = when {
                                heard -> "far voice captured on ${selected.name}"
                                taps.all { it.frames == 0L } -> "CULPRIT capture: no tap delivering frames"
                                taps.all { it.recent <= 64 } -> "CULPRIT capture: every tap silent ${activeSecs}s into ACTIVE (far side not speaking, or HAL muted all taps${if (BuildConfig.DIGIT) "; Digit recovery rebuilds taps in-call cycle=$cycle rebuilds=$rebuildsThisCall" else ""})"
                                else -> "voice on a non-selected tap — switch pending"
                            }
                            diag("DOCTOR Shizuku active=${activeSecs}s selected=${selected.name} gain=${"%.1f".format(agc.gain)} env=${agc.envelope.toInt()} " +
                                taps.joinToString(" ") { "${it.name}:f=${it.frames},peak=${it.peak},recent=${it.recent},err=${it.readErrors}" } +
                                " verdict: $verdict")
                        }
                        // Digit recovery: pre-armed taps delivering
                        // no frames / all silent in ACTIVE never
                        // recovered in v1.7.16 (inner loop ran the
                        // whole call). Rebuild in-call with the next
                        // tap set (8k native, then wide/stereo).
                        if (DigitAudio.shouldRebuild(BuildConfig.DIGIT, callActive, heard,
                                now - activeSince, now - lastRebuildAt, rebuildsThisCall)) {
                            rebuildsThisCall++; lastRebuildAt = now
                            diag("DOCTOR Digit recovery: rebuild taps in-call #$rebuildsThisCall cycle=$cycle->${cycle + 1} heard=$heard " +
                                taps.joinToString(" ") { "${it.name}:f=${it.frames},peak=${it.peak},err=${it.readErrors}" } +
                                " — releasing taps, next set ${DigitAudio.specsForCycle(cycle + 1, true).joinToString(",") { it.name + "@" + it.rate }}")
                            startDummyActivity("digit tap rebuild $rebuildsThisCall", force = true)
                            allowRecordAppOpForce()
                            break
                        }
                    }
                    if (!anyRead) Thread.sleep(5)
                }
            } catch (e: InterruptedException) {
                if (!running) break
            } finally {
                for (tap in taps) {
                    try { tap.record.stop() } catch (_: Exception) { }
                    try { tap.record.release() } catch (_: Exception) { }
                }
            }
            if (running) Thread.sleep(500)
        }
        diag("Shizuku capture stopped")
    }
}

/** App-process client: binds the UserService, forwards frames. */
class ShizukuCaptureClient(
    private val onFrame: (ByteArray) -> Unit,
    private val diag: (String) -> Unit,
    private val testOnly: Boolean = false) {
    @Volatile private var service: IShizukuCapture? = null
    @Volatile var bound = false; private set
    private val args = Shizuku.UserServiceArgs(
        ComponentName(BuildConfig.APPLICATION_ID, ShizukuCaptureService::class.java.name))
        .daemon(false).processNameSuffix("shizuku_capture").debuggable(false).version(18)
    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = IShizukuCapture.Stub.asInterface(binder)
            bound = true
            diag("Shizuku UserService connected — starting ${if (testOnly) "Capture Test" else "capture"}")
            try { if (testOnly) service?.testCapture(callback) else service?.startCapture(callback) }
            catch (e: Throwable) { diag("Shizuku startCapture failed: ${e.javaClass.simpleName} ${e.message}") }
        }
        override fun onServiceDisconnected(name: ComponentName?) {
            bound = false; service = null
            diag("Shizuku UserService disconnected (Shizuku stopped? restart it after reboot)")
        }
    }
    private val callback = object : IShizukuCaptureCallback.Stub() {
        override fun onFrame(frame: ByteArray?) { try { if (frame != null) this@ShizukuCaptureClient.onFrame(frame) } catch (e: Throwable) { } }
        override fun onDiag(line: String?) { try { if (line != null) this@ShizukuCaptureClient.diag(line) } catch (e: Throwable) { } }
    }
    fun start(): Boolean {
        if (!ShizukuCapture.ready()) { diag("Shizuku capture not ready: ${ShizukuCapture.status()}"); return false }
        return try { Shizuku.bindUserService(args, conn); true }
        catch (e: Throwable) { diag("Shizuku bindUserService failed: ${e.javaClass.simpleName} ${e.message}"); false }
    }
    fun setCallActive(active: Boolean) { try { service?.setCallActive(active) } catch (e: Throwable) { } }
    /** True only when shell telephony-TX injection accepted the
     *  frame; false -> caller uses earpiece acoustic fallback. */
    fun playUplink(frame: ByteArray): Boolean = try { service?.playUplink(frame) ?: false } catch (e: Throwable) { false }
    fun uplinkStatus(): String = try { service?.uplinkStatus() ?: "route=none service=null" } catch (e: Throwable) { "route=none error=${e.javaClass.simpleName} ${e.message}" }
    fun setGatewaySilent(silent: Boolean): String = try {
        service?.setGatewaySilent(silent) ?: "shellSilent=false service=null"
    } catch (e: Exception) { "shellSilent=false error=${e.message}" }
    fun silenceStatus(): String = try {
        service?.silenceStatus() ?: "shellSilent=false service=null"
    } catch (e: Exception) { "shellSilent=false error=${e.message}" }
    fun stop() {
        try { service?.stopCapture() } catch (e: Throwable) { }
        try { Shizuku.unbindUserService(args, conn, true) } catch (e: Throwable) { }
        bound = false; service = null
    }
}
