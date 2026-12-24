package com.simrelay.gateway
import android.annotation.SuppressLint
import android.content.Context
import android.content.ContextWrapper
import android.content.AttributionSource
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

/** Shizuku (Android 11+) call capture, separate from the S8 path.
 *
 *  Why: a normal app cannot open VOICE_CALL/VOICE_DOWNLINK on locked
 *  phones (S8 proof: "Cannot create AudioRecord", captured=0). On
 *  Android 11+ the shell identity (uid 2000) holds the capture
 *  privilege, and Shizuku runs our UserService as shell — so the
 *  AudioRecord is created in THAT process, not the app process.
 *  Frames (16 kHz mono PCM16, 640 B / 20 ms) stream back over AIDL
 *  into the existing AudioBridge send path. Uplink playback stays in
 *  the app process (it already worked: played=601 on the S8).
 *
 *  Limits, plainly: Android 11+ only (shell capture arrived in 11;
 *  the Android 9 S8 gains nothing), Shizuku must be installed and
 *  started (wireless debugging, restart after every reboot), and the
 *  user must grant this app Shizuku permission. Any leg missing ->
 *  status() says which, and AudioBridge falls back to Normal sources
 *  instead of going silent. Capture runs only during a relay call
 *  (AudioBridge start/stop), never for ordinary gateway calls. */
object ShizukuCapture {
    fun status(): String {
        if (Build.VERSION.SDK_INT < 30)
            return "needs Android 11+ (this phone is Android ${Build.VERSION.RELEASE}) — use Normal pickup"
        return try {
            if (!Shizuku.pingBinder()) "Shizuku not running — install Shizuku, start it via wireless debugging, then grant permission"
            else if (Shizuku.checkSelfPermission() != android.content.pm.PackageManager.PERMISSION_GRANTED)
                "Shizuku running (uid=${Shizuku.getUid()}) but permission not granted — tap Gateway pickup until Shizuku and allow"
            else "ready (uid=${Shizuku.getUid()}, Android ${Build.VERSION.RELEASE})"
        } catch (e: Exception) { "unavailable: ${e.javaClass.simpleName} ${e.message}" }
    }
    fun ready(): Boolean = status().startsWith("ready")
    fun requestPermission(code: Int) {
        try { if (Shizuku.pingBinder()) Shizuku.requestPermission(code) } catch (e: Exception) { }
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
        override fun getOpPackageName() = "com.android.shell"
        override fun getAttributionSource(): AttributionSource =
            AttributionSource.Builder(Process.myUid())
                .setPackageName("com.android.shell").build()
    }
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
        } catch (e: Exception) { false }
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
            diag("Shizuku mInitialApplication replaced with shell Application (was ${init?.javaClass?.simpleName}) opPkg=${fake.opPackageName}")
            fake.opPackageName == "com.android.shell"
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
        val appOp = cur?.let { initialApplication(at, it) as? Context }?.opPackageName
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
                diag("Shizuku attribution context via $name pkg=${shellCtx?.packageName} opPkg=${shellCtx?.opPackageName} currentOpPackageName=$opPkg uid=${Process.myUid()} sdk=${Build.VERSION.SDK_INT}")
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
        val r = shellCmd("am", "start", "-n", "com.android.shell/.HeapDumpActivity")
        diag("Shizuku dummy HeapDumpActivity via am start ($reason): $r")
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
        val set = shellCmd("cmd", "appops", "set", "--uid", "com.android.shell", "RECORD_AUDIO", "allow")
        val get = shellCmd("cmd", "appops", "get", "com.android.shell", "RECORD_AUDIO")
        diag("Shizuku app-op RECORD_AUDIO set allow: '${set.ifEmpty { "ok" }}' get: $get")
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
    override fun setCallActive(active: Boolean) { callActive = active }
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
                val sources = listOf(
                    MediaRecorder.AudioSource.VOICE_DOWNLINK to "VOICE_DOWNLINK",
                    MediaRecorder.AudioSource.VOICE_CALL to "VOICE_CALL",
                    8 to "REMOTE_SUBMIX",
                    MediaRecorder.AudioSource.MIC to "MIC")
                var anyStarted = false
                for ((src, name) in sources) {
                    var record: AudioRecord? = null
                    try {
                        record = buildRecord(src, 1, 16000)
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
    override fun stopCapture() {
        running = false
        worker?.interrupt(); worker = null
        diag("Shizuku capture stopped")
    }
    override fun destroy() { stopCapture(); System.exit(0) }

    @SuppressLint("MissingPermission")
    private fun captureLoop() {
        // Far side first (private, no local voice echo), then the mix.
        // Ladder: far-side downlink, full call mix, privileged output
        // mix (REMOTE_SUBMIX, gated on CAPTURE_AUDIO_OUTPUT which shell
        // holds on Android 11+), then stereo VOICE_CALL (some vendors
        // only start the telephony tap in stereo).
        // (source, name, channels, rate); 48k variants last — some
        // vendor HALs only start the telephony tap at native 48k.
        val sources = listOf(
            listOf(MediaRecorder.AudioSource.VOICE_DOWNLINK, 1, 16000),
            listOf(MediaRecorder.AudioSource.VOICE_CALL, 1, 16000),
            listOf(8, 1, 16000),
            listOf(MediaRecorder.AudioSource.VOICE_CALL, 2, 16000),
            listOf(MediaRecorder.AudioSource.VOICE_DOWNLINK, 1, 48000),
            listOf(MediaRecorder.AudioSource.VOICE_CALL, 2, 48000),
            listOf(MediaRecorder.AudioSource.VOICE_UPLINK, 1, 16000))
        val names = listOf("VOICE_DOWNLINK","VOICE_CALL","REMOTE_SUBMIX",
            "VOICE_CALL_STEREO","VOICE_DOWNLINK_48K","VOICE_CALL_STEREO_48K","VOICE_UPLINK")
        var index = 0
        var consecutiveStartFailures = 0
        allowRecordAppOp()
        startDummyActivity("capture start")
        while (running) {
            val spec = sources[index % sources.size]; val name = names[index % names.size]; index++
            val src = spec[0]; val channels = spec[1]; val rate = spec[2]
            var record: AudioRecord? = null
            try {
                record = buildRecord(src, channels, rate)
                if (record.state != AudioRecord.STATE_INITIALIZED) {
                    diag("Shizuku $name not initialised (state=${record.state} uid=${Process.myUid()}) — next source")
                    record.release(); Thread.sleep(200); continue
                }
                record.startRecording()
                // Some vendors flip to RECORDING asynchronously; the old
                // instant check released the record before it could start
                // and thrashed the HAL. Poll briefly before giving up.
                var waited = 0
                while (running && record.recordingState != AudioRecord.RECORDSTATE_RECORDING && waited < 1500) {
                    Thread.sleep(50); waited += 50
                }
                if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                    consecutiveStartFailures++
                    diag("Shizuku $name recordingState=${record.recordingState} after start+${waited}ms (state=${record.state} uid=${Process.myUid()} failures=$consecutiveStartFailures) — next source")
                    record.release()
                    // Whole ladder refused: shell likely fell out of
                    // foreground again — re-raise the dummy activity.
                    if (consecutiveStartFailures % sources.size == 0)
                        startDummyActivity("ladder cycle $consecutiveStartFailures failures")
                    // Back off instead of hammering every 150ms.
                    Thread.sleep(if (consecutiveStartFailures >= sources.size) 2000 else 300)
                    continue
                }
                consecutiveStartFailures = 0
                startedSource = name; startedFrames = 0
                diag("Shizuku capture started: $name ${rate}Hz uid=${Process.myUid()} callActive=$callActive ${if (!callActive) "(pre-armed idle — keeping alive through ringing/active)" else ""}")
                val buf = ByteArray(640 * channels * rate / 16000)
                val pending = java.io.ByteArrayOutputStream()
                var lastFrameAt = System.currentTimeMillis()
                var frames = 0L; var heard = false; var activeSilent = 0L
                var noFrameDiagDone = false
                var rotate: String? = null
                while (running) {
                    val n = try { record.read(buf, 0, buf.size, AudioRecord.READ_NON_BLOCKING) }
                            catch (e: Exception) { -99 }
                    val now = System.currentTimeMillis()
                    if (n > 0) {
                        lastFrameAt = now
                        // Downmix + decimate to 16k mono (48k -> /3).
                        val step = rate / 16000
                        var i = 0; var sampleIdx = 0
                        while (i + 2 * channels - 1 < n) {
                            if (sampleIdx % step == 0) {
                                var sum = 0
                                for (c in 0 until channels) {
                                    val v = ((buf[i + 2 * c].toInt() and 0xFF) or (buf[i + 2 * c + 1].toInt() shl 8))
                                    sum += if (v > 32767) v - 65536 else v
                                }
                                val m = sum / channels
                                pending.write(m and 0xFF); pending.write((m shr 8) and 0xFF)
                            }
                            sampleIdx++; i += 2 * channels
                        }
                        while (pending.size() >= 640) {
                            val all = pending.toByteArray()
                            val frame = all.copyOfRange(0, 640)
                            pending.reset()
                            if (all.size > 640) pending.write(all, 640, all.size - 640)
                            var peak = 0; var i = 0
                            while (i + 1 < frame.size) {
                                val v = (frame[i].toInt() and 0xFF) or (frame[i + 1].toInt() shl 8)
                                val a = if (v > 32767) 65536 - v else v
                                if (a > peak) peak = a
                                i += 2
                            }
                            frames++; startedFrames = frames
                            if (peak > 64 && callActive) {
                                if (!heard) diag("Shizuku $name HEARD SOUND (peak $peak) — locked for this call")
                                heard = true; activeSilent = 0
                            } else if (callActive && !heard) {
                                activeSilent++
                                if (activeSilent == 200L)
                                    diag("Shizuku $name silent 4s while ACTIVE — keeping record open (in-call recreation fails v1.7.6), still sending frames")
                            }
                            try { callback?.onFrame(frame) } catch (e: Exception) {
                                rotate = "callback dead: ${e.message}"; break
                            }
                        }
                        if (rotate != null) break
                        // No silent-rotate while ACTIVE: releasing a
                        // started record in-call cannot be recreated
                        // (v1.7.6 Cannot create AudioRecord).
                    } else {
                        // Keep-alive: a started record is NEVER
                        // released for no-frames/silence — recreating
                        // it in-call is the proven Cannot-create
                        // failure. Diag once, keep reading.
                        if (now - lastFrameAt >= 5000 && !noFrameDiagDone) {
                            noFrameDiagDone = true
                            diag("Shizuku $name no frames 5s (callActive=$callActive) — keeping pre-armed record open, not rotating")
                        }
                        Thread.sleep(5)
                    }
                }
                diag("Shizuku capture attempt end: $name frames=$frames heard=$heard reason=${rotate ?: "stopped"}")
            } catch (e: InterruptedException) { break }
              catch (e: Exception) {
                consecutiveStartFailures++
                diag("Shizuku $name failed: ${e.javaClass.simpleName} ${e.message} failures=$consecutiveStartFailures callActive=$callActive — next source")
                // v1.7.6: exception path hammered every 150ms with no
                // dummy re-raise. Whole ladder refused in-call likely
                // means shell fell out of foreground (call UI on top):
                // force dummy + back off.
                if (consecutiveStartFailures % sources.size == 0) {
                    startDummyActivity("create-failure cycle $consecutiveStartFailures", force = true)
                    allowRecordAppOpForce()
                    Thread.sleep(2000)
                } else Thread.sleep(300)
              }
              finally {
                try { record?.stop() } catch (e: Exception) { }
                try { record?.release() } catch (e: Exception) { }
            }
            if (running) Thread.sleep(150)
        }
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
        ComponentName("com.simrelay.gateway", ShizukuCaptureService::class.java.name))
        .daemon(false).processNameSuffix("shizuku_capture").debuggable(false).version(9)
    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = IShizukuCapture.Stub.asInterface(binder)
            bound = true
            diag("Shizuku UserService connected — starting ${if (testOnly) "Capture Test" else "capture"}")
            try { if (testOnly) service?.testCapture(callback) else service?.startCapture(callback) }
            catch (e: Exception) { diag("Shizuku startCapture failed: ${e.message}") }
        }
        override fun onServiceDisconnected(name: ComponentName?) {
            bound = false; service = null
            diag("Shizuku UserService disconnected (Shizuku stopped? restart it after reboot)")
        }
    }
    private val callback = object : IShizukuCaptureCallback.Stub() {
        override fun onFrame(frame: ByteArray?) { if (frame != null) onFrame(frame) }
        override fun onDiag(line: String?) { if (line != null) diag(line) }
    }
    fun start(): Boolean {
        if (!ShizukuCapture.ready()) { diag("Shizuku capture not ready: ${ShizukuCapture.status()}"); return false }
        return try { Shizuku.bindUserService(args, conn); true }
        catch (e: Exception) { diag("Shizuku bindUserService failed: ${e.javaClass.simpleName} ${e.message}"); false }
    }
    fun setCallActive(active: Boolean) { try { service?.setCallActive(active) } catch (e: Exception) { } }
    fun stop() {
        try { service?.stopCapture() } catch (e: Exception) { }
        try { Shizuku.unbindUserService(args, conn, true) } catch (e: Exception) { }
        bound = false; service = null
    }
}
