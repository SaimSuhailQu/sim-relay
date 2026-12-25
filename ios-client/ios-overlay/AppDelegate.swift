import Flutter
import UIKit
import AVFoundation
import BackgroundTasks
import LocalAuthentication

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var engine = AVAudioEngine()
  private var player = AVAudioPlayerNode()
  private var audioSink: FlutterEventSink?
  // Optional, never force-unwrapped: if the format cannot be created the
  // audio path disables itself instead of crashing the app at launch.
  // Wire format to/from the gateway: 16 kHz Int16 mono PCM.
  private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)
  // AVAudioEngine graph format MUST be Float32: connecting/scheduling an
  // Int16 player raises an uncatchable NSException (the v1.1.0 launch crash:
  // keepalive started right after the notification prompt on first open,
  // then on every tap once permission was persisted).
  private let graphFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)
  private var channelsRegistered = false
  private var keepaliveEngine: AVAudioEngine?
  private var keepalivePlayer: AVAudioPlayerNode?
  private var keepaliveWanted = false
  private var callAudioActive = false
  // Desired call route: earpiece unless Dart says speaker (persisted
  // preference, default OFF). Stored even before a call starts so a
  // pre-answer toggle / Settings choice applies at startAudio.
  private var speakerRoute = false
  // Idle voice-test playback (down=200 not heard, 2026-12-23): test tone
  // played at earpiece/voiceChat volume while user holds phone away.
  // Test mode forces loudspeaker + .default mode (media volume); the
  // call route preference is restored when test mode ends. Calls are
  // never affected: Dart clears test mode on dial/answer.
  private var testSpeaker = false
  private var effectiveSpeaker: Bool { testSpeaker || speakerRoute }
  private var scheduledFrames = 0 // playback backlog, for jitter control
  private var droppedFrames = 0 // jitter-cap drops (quality counter)
  private var underruns = 0 // playback backlog drained to 0 (evidence only)
  private var playGeneration = 0 // stale completion callbacks must not drain new backlog
  private var lastPlayedCallbackAt = Date.distantPast
  private var playedFrames = 0
  private var flushes = 0 // live-edge flushes (backlog>320ms)
  // Mic envelope AGC (v1.6.25): XS mic was "a lot difficult to hear"
  // at far side. Envelope (not per-frame peak) so gain does not pump;
  // fast down, slow up, cap 4x, soft limit. Android uplink AGC is
  // the second stage; combined they lift without clipping.
  private var micGain = 1.0
  private var micEnvelope = 0.0
  private var observersRegistered = false
  private var micTapInstalled = false
  private var micFrames = 0
  private var micRawFrames = 0
  private var micStartedAt = Date.distantPast
  private var micLastError = ""
  private var lastEngineRestart = Date.distantPast
  private var privacyBlur: UIVisualEffectView?

  override func application(_ application: UIApplication,
      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    // Superclass first: in scene-based Flutter scaffolds the window and root
    // view controller do not exist yet at this point, so touching them here
    // (the old force-cast) crashed the app on launch.
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    GeneratedPluginRegistrant.register(with: self)
    registerAudioChannels()
    registerAudioObservers()
    registerBackgroundRefresh()
    registerPrivacyBlur()
    return launched
  }

  private func registerAudioChannels() {
    guard !channelsRegistered else { return }
    // Obtain the binary messenger through the plugin registry — no window,
    // no root view controller, no force-cast. Fall back to the window's
    // FlutterViewController only if the registrar is unavailable.
    let messenger: FlutterBinaryMessenger?
    if let registrar = self.registrar(forPlugin: "SimRelayAudio") {
      messenger = registrar.messenger()
    } else if let controller = window?.rootViewController as? FlutterViewController {
      messenger = controller.binaryMessenger
    } else {
      messenger = nil
    }
    guard let binaryMessenger = messenger else { return }
    channelsRegistered = true
    let method = FlutterMethodChannel(name: "simrelay/audio", binaryMessenger: binaryMessenger)
    method.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "start": result(self?.startAudio(force: (call.arguments as? Bool) ?? false) ?? "no self")
      case "stop": self?.stopAudio(); result(nil)
      case "keepalive_start": result(self?.startKeepalive() ?? "no self")
      case "keepalive_stop": self?.stopKeepalive(); result(nil)
      case "keepalive_status": result(self?.keepaliveStatus() ?? "unknown")
      case "audio_status": result(self?.audioStatus() ?? "no self")
      case "play":
        if let data = call.arguments as? FlutterStandardTypedData { result(self?.play(data.data) ?? 0) } else { result(0) }
      case "set_speaker":
        // Echo-safe toggle: earpiece (override off) vs loudspeaker.
        // Always remember the desired route; apply now only if a call
        // is live, otherwise startAudio applies it at call start.
        let speaker = (call.arguments as? Bool) ?? false
        self?.speakerRoute = speaker
        if self?.callAudioActive == true {
          try? AVAudioSession.sharedInstance()
            .overrideOutputAudioPort(speaker ? .speaker : .none)
        }
        result(nil)
      case "set_test_speaker":
        let on = (call.arguments as? Bool) ?? false
        self?.testSpeaker = on
        if self?.callAudioActive == true {
          try? AVAudioSession.sharedInstance()
            .overrideOutputAudioPort((self?.effectiveSpeaker ?? false) ? .speaker : .none)
        }
        result(nil)
      case "scan_qr":
        self?.startScan(result: result)
      case "biometric_auth":
        self?.biometricAuth(result: result)
      case "share_text":
        self?.shareText((call.arguments as? String) ?? "", result: result)
      default: result(FlutterMethodNotImplemented)
      }
    }
    let events = FlutterEventChannel(name: "simrelay/audio_in", binaryMessenger: binaryMessenger)
    events.setStreamHandler(AudioStreamHandler { [weak self] sink in self?.audioSink = sink })
  }

  // ---- biometric Settings lock (v1.6.0) ----
  // Face/Touch ID with device-passcode fallback
  // (.deviceOwnerAuthentication). No entitlement is required, so this
  // is safe in a sideloaded build; Info.plist carries
  // NSFaceIDUsageDescription (added in CI). Returns "ok",
  // "cancelled", or "unavailable:<reason>" — Dart never locks the
  // user out when biometrics/passcode are unavailable.
  private func biometricAuth(result: @escaping FlutterResult) {
    let context = LAContext()
    context.localizedFallbackTitle = "Use passcode"
    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
      result("unavailable:\(error?.localizedDescription ?? "no biometrics or passcode")")
      return
    }
    context.evaluatePolicy(.deviceOwnerAuthentication,
        localizedReason: "Unlock SIM Relay Settings") { success, authError in
      DispatchQueue.main.async {
        if success {
          result("ok")
        } else if let laError = authError as? LAError,
                  laError.code == .userCancel || laError.code == .systemCancel
                    || laError.code == .appCancel {
          result("cancelled")
        } else {
          result("failed:\(authError?.localizedDescription ?? "unknown")")
        }
      }
    }
  }

  // ---- background survival ----
  // Sideloaded apps get no VoIP push, so a silent-audio keepalive is the
  // only way the WebSocket survives backgrounding. It must restart after
  // interruptions (real phone call, Siri, alarm), route changes and media
  // resets, and it must get out of the way of call audio (two engines on
  // one session with different categories = silent call audio).
  private func registerAudioObservers() {
    guard !observersRegistered else { return }
    observersRegistered = true
    let nc = NotificationCenter.default
    nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      guard let self = self,
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      if type == .ended {
        // Resume whichever audio should be running now.
        if self.callAudioActive { _ = self.startAudio() }
        else if self.keepaliveWanted { _ = self.startKeepalive() }
      }
    }
    nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self = self else { return }
      if self.keepaliveWanted && !self.callAudioActive &&
          !(self.keepaliveEngine?.isRunning ?? false) { _ = self.startKeepalive() }
    }
    nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self = self else { return }
      self.keepaliveEngine = nil; self.keepalivePlayer = nil
      if self.callAudioActive { _ = self.startAudio() }
      else if self.keepaliveWanted { _ = self.startKeepalive() }
    }
    nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      guard let self = self else { return }
      if self.keepaliveWanted && !self.callAudioActive { _ = self.startKeepalive() }
      self.scheduleBackgroundRefresh()
    }
  }
  // BGAppRefresh: if iOS suspended us anyway, this wakes the app
  // periodically so keepalive + connection can re-establish. It cannot
  // resurrect a force-quit app (nothing can, sideloaded).
  private func registerBackgroundRefresh() {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: "com.simrelay.refresh", using: nil) { [weak self] task in
      self?.scheduleBackgroundRefresh()
      if self?.keepaliveWanted == true && self?.callAudioActive == false {
        _ = self?.startKeepalive()
      }
      task.setTaskCompleted(success: true)
    }
  }
  private func scheduleBackgroundRefresh() {
    let req = BGAppRefreshTaskRequest(identifier: "com.simrelay.refresh")
    req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    try? BGTaskScheduler.shared.submit(req)
  }

  func audioStatus() -> String {
    let session = AVAudioSession.sharedInstance()
    let route = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
    let input = session.currentRoute.inputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
    return "route=[\(route)] input=[\(input)] engine=\(engine.isRunning) callAudio=\(callAudioActive) micFrames=\(micFrames) micRaw=\(micRawFrames) tap=\(micTapInstalled) micPerm=\(session.recordPermission.rawValue) category=\(session.category.rawValue) mode=\(session.mode.rawValue) speakerPref=\(speakerRoute) testSpeaker=\(testSpeaker) dropped=\(droppedFrames) scheduled=\(scheduledFrames) played=\(playedFrames) underruns=\(underruns) flushes=\(flushes) backlogMs=\(scheduledFrames/16) playerPlaying=\(player.isPlaying) micGain=\(String(format: "%.1f", micGain)) micErr=\(micLastError)"
  }
  private func keepaliveStatus() -> String {
    let running = keepaliveEngine?.isRunning ?? false
    return "wanted=\(keepaliveWanted) running=\(running) callAudio=\(callAudioActive) category=\(AVAudioSession.sharedInstance().category.rawValue)"
  }

  @discardableResult
  private func startAudio(force: Bool = false) -> String {
    guard let format = format, let graphFormat = graphFormat else { return "no audio format" }
    // Keepalive engine must not fight the call engine for the session.
    stopKeepaliveEngine()
    callAudioActive = true
    let session = AVAudioSession.sharedInstance()
    do {
      // No .defaultToSpeaker: earpiece is the default route (v1.6.2).
      // .allowBluetooth keeps Bluetooth/headphones winning when
      // connected; the override below only forces loudspeaker when
      // the user explicitly chose it.
      try session.setCategory(.playAndRecord,
                              mode: testSpeaker ? .default : .voiceChat,
                              options: testSpeaker ? [.allowBluetooth, .defaultToSpeaker] : [.allowBluetooth])
      try session.setPreferredIOBufferDuration(0.02)
      try session.setActive(true)
      try? session.overrideOutputAudioPort(effectiveSpeaker ? .speaker : .none)
    } catch {
      // !int (560557684) = cannot interrupt others: keepalive/other
      // session held it. Deactivate + retry once; never leave
      // callAudioActive=true with a dead engine (silent XS).
      let first = error as NSError
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      do {
        try session.setCategory(.playAndRecord,
                                mode: testSpeaker ? .default : .voiceChat,
                                options: testSpeaker ? [.allowBluetooth, .defaultToSpeaker] : [.allowBluetooth])
        try session.setActive(true)
        try? session.overrideOutputAudioPort(effectiveSpeaker ? .speaker : .none)
      } catch {
        callAudioActive = false
        return "session failed OSStatus=\(first.code) retry=\((error as NSError).code) \(error.localizedDescription)"
      }
    }
    if engine.isRunning && !force && micTapInstalled && micRawFrames > 0 { player.play(); return "already running micFrames=\(micFrames) micRaw=\(micRawFrames)" }
    if engine.isRunning && !force && micTapInstalled && Date().timeIntervalSince(micStartedAt) < 2 { player.play(); return "already running (mic starting) micRaw=\(micRawFrames)" }
    // Engine running >2s with zero tap callbacks = dead mic (micFrames=0
    // device proof): fall through and rebuild instead of trusting tap flag.
    // v1.6.19: engine running but tap removed (keepalive/interruption)
    // = downlink plays, mic dead up=0 (device-proven). Rebuild below.
    if engine.isRunning {
      // Rebuild at telecom ACTIVE (v1.6.3): drop ringing-era tap/route.
      engine.inputNode.removeTap(onBus: 0); micTapInstalled = false; player.stop(); engine.stop()
      scheduledFrames = 0; playGeneration += 1
    }
    engine = AVAudioEngine(); player = AVAudioPlayerNode(); scheduledFrames = 0; playGeneration += 1
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: graphFormat)
    player.volume = 1.0; engine.mainMixerNode.outputVolume = 1.0
    let input = engine.inputNode
    let inFormat = input.outputFormat(forBus: 0)
    guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
          AVAudioConverter(from: inFormat, to: format) != nil else {
      return "mic format unavailable (rate=\(inFormat.sampleRate) ch=\(inFormat.channelCount))"
    }
    input.removeTap(onBus: 0); micTapInstalled = false; micFrames = 0; micRawFrames = 0; micLastError = ""
    micGain = 1.0; micEnvelope = 0.0; underruns = 0; playedFrames = 0; lastPlayedCallbackAt = Date()
    if session.recordPermission == .undetermined { session.requestRecordPermission { _ in } }
    // format:nil = hardware tap format. The pre-start inFormat can change
    // after route/session activation; converting buffers whose format no
    // longer matches the captured converter silently produced 0 frames.
    var tapConverter: AVAudioConverter?
    var tapFormat: AVAudioFormat?
    input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
      guard let self = self, let format = self.format else { return }
      self.micRawFrames += 1
      if tapFormat?.sampleRate != buffer.format.sampleRate || tapFormat?.channelCount != buffer.format.channelCount || tapConverter == nil {
        tapFormat = buffer.format
        tapConverter = AVAudioConverter(from: buffer.format, to: format)
      }
      guard let converter = tapConverter else { self.micLastError = "no converter \(buffer.format)"; return }
      let inFormat = buffer.format
      // Convert ALL of the input: output capacity scaled by rate ratio,
      // loop until the converter has no more data (the old fixed 320-frame
      // buffer silently truncated most of each mic buffer).
      let ratio = 16000.0 / inFormat.sampleRate
      var first = true
      while true {
        let cap = AVAudioFrameCount(max(320.0, Double(buffer.frameLength) * ratio + 64))
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, st in
          if first { st.pointee = .haveData; return buffer }
          st.pointee = .noDataNow; return nil
        }
        first = false
        if error != nil { self.micLastError = error!.localizedDescription }
        if error == nil, let ch = out.int16ChannelData, out.frameLength > 0 {
          // Mic AGC: envelope attack instant, decay ~0.987/20ms.
          var peak = 0
          for i in 0..<Int(out.frameLength) { peak = max(peak, abs(Int(ch[0][i]))) }
          self.micEnvelope = max(Double(peak), self.micEnvelope * 0.987)
          if self.micEnvelope > 200 {
            let want = min(4.0, max(1.0, 12000.0 / self.micEnvelope))
            self.micGain += (want - self.micGain) * (want < self.micGain ? 0.35 : 0.008)
          }
          if self.micGain > 1.02 {
            for i in 0..<Int(out.frameLength) {
              let x = Double(ch[0][i]) * self.micGain
              let a = abs(x); let knee = 23000.0
              let y = a <= knee ? a : knee + (32767.0 - knee) * (1.0 - exp(-(a - knee) / (32767.0 - knee)))
              ch[0][i] = Int16(max(-32768.0, min(32767.0, x < 0 ? -y : y)))
            }
          }
          let data = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
          self.micFrames += 1
          DispatchQueue.main.async { self.audioSink?(FlutterStandardTypedData(bytes: data)) }
        }
        if status != .haveData || out.frameLength == 0 { break }
      }
    }
    micTapInstalled = true; micStartedAt = Date()
    do { try engine.start() } catch { micTapInstalled = false; return "engine failed: \(error.localizedDescription)" }
    // Earpiece default: voiceChat + playAndRecord can land on Speaker
    // (device diag route=[Speaker]) despite override .none before start.
    // Re-assert after engine start; .none = receiver/earpiece.
    try? session.overrideOutputAudioPort(effectiveSpeaker ? .speaker : .none)
    // Player playing from the start (proven audible path; v1.6.25
    // prime-then-play regressed to silence, see play()).
    player.play()
    let route = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
    return "running in=\(Int(inFormat.sampleRate))Hz route=[\(route)] micPerm=\(session.recordPermission.rawValue) tap=\(micTapInstalled) category=\(session.category.rawValue) mode=\(session.mode.rawValue) dropped=\(droppedFrames) underruns=\(underruns) micGain=\(String(format: "%.1f", micGain))"
  }

  // Background keepalive: silent looping playback keeps the app (and its
  // WebSocket) alive in the background so incoming calls/SMS can alert.
  // Costs some battery; user-toggleable in Settings, default ON.
  @discardableResult
  private func startKeepalive() -> String {
    keepaliveWanted = true
    // Never fight call audio: dialing/ringing/active all set
    // callAudioActive; a live mic tap also means a call owns session.
    if callAudioActive || micTapInstalled { return "deferred: call audio active" }
    // Idle = playback ONLY. Defensively tear down any call-audio state
    // (input tap + engine) so the mic can never stay live while idle,
    // and if a previous call left the session in playAndRecord, restart
    // keepalive to force the category back to .playback (no mic input,
    // no orange mic indicator). Background audio survival needs only
    // playback — record is not required.
    engine.inputNode.removeTap(onBus: 0); micTapInstalled = false; player.stop(); engine.stop()
    if keepaliveEngine?.isRunning == true,
       AVAudioSession.sharedInstance().category == .playback {
      return "already running (playback-only, mic off)"
    }
    stopKeepaliveEngine()
    guard let format = graphFormat else { return "no audio format" }
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
    } catch { return "session failed: \(error.localizedDescription)" }
    let eng = AVAudioEngine(); let node = AVAudioPlayerNode()
    eng.attach(node); eng.connect(node, to: eng.mainMixerNode, format: format)
    guard let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000) else { return "no buffer" }
    silent.frameLength = 16000 // 1s of silence, looped
    do { try eng.start() } catch { return "engine failed: \(error.localizedDescription)" }
    node.scheduleBuffer(silent, at: nil, options: .loops, completionHandler: nil)
    node.play()
    keepaliveEngine = eng; keepalivePlayer = node
    scheduleBackgroundRefresh()
    return "running"
  }
  private func stopKeepaliveEngine() {
    keepalivePlayer?.stop(); keepaliveEngine?.stop()
    keepalivePlayer = nil; keepaliveEngine = nil
  }
  private func stopKeepalive() {
    keepaliveWanted = false
    stopKeepaliveEngine()
  }
  private func stopAudio() {
    callAudioActive = false
    engine.inputNode.removeTap(onBus: 0); micTapInstalled = false; player.stop(); engine.stop()
    scheduledFrames = 0; playGeneration += 1
    // Hand the session back to keepalive instead of deactivating it:
    // setActive(false) here used to kill background survival after
    // every call, so the next incoming call never arrived.
    if keepaliveWanted { _ = startKeepalive() }
    else {
      // Leave no playAndRecord session behind: mic indicator must go off.
      try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
  }

  // Native QR scanner (AVFoundation) — no plugin, no extra entitlements,
  // builds cleanly for sideload. Returns the scanned string, nil on
  // cancel, or a CAMERA_DENIED FlutterError.
  private func startScan(result: @escaping FlutterResult) {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      presentScanner(result: result)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        DispatchQueue.main.async {
          if granted { self?.presentScanner(result: result) }
          else {
            result(FlutterError(code: "CAMERA_DENIED",
                                message: "Camera permission denied", details: nil))
          }
        }
      }
    default:
      result(FlutterError(code: "CAMERA_DENIED",
                          message: "Camera permission denied", details: nil))
    }
  }
  // Scene-based Flutter scaffold: the AppDelegate's own `window` is nil —
  // the SceneDelegate owns the window (same root cause as the v1.1.0
  // launch crash, and why the scanner reported "No view controller").
  // Resolve the presenting controller through the connected scenes.
  private func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .sorted { a, b in
        // Foreground-active scene first, then any foreground scene.
        func rank(_ s: UIWindowScene) -> Int {
          switch s.activationState {
          case .foregroundActive: return 0
          case .foregroundInactive: return 1
          default: return 2
          }
        }
        return rank(a) < rank(b)
      }
    var root: UIViewController?
    for scene in scenes {
      let windows = scene.windows.sorted { a, b in
        if a.isKeyWindow != b.isKeyWindow { return a.isKeyWindow }
        return a.windowLevel.rawValue > b.windowLevel.rawValue
      }
      if let found = windows.first(where: { $0.rootViewController != nil })?.rootViewController {
        root = found
        break
      }
    }
    if root == nil { root = window?.rootViewController }
    guard var top = root else { return nil }
    while let presented = top.presentedViewController, !presented.isBeingDismissed {
      top = presented
    }
    return top
  }

  private func presentScanner(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let top = self.topViewController() else {
        result(FlutterError(code: "NO_UI",
                            message: "Could not open the scanner. Type the pairing code manually.",
                            details: nil))
        return
      }
      let scanner = ScanViewController()
      scanner.onFinish = { value in result(value) }
      scanner.modalPresentationStyle = .fullScreen
      top.present(scanner, animated: true, completion: nil)
    }
  }
  // Privacy blur (v1.4.0): cover the UI in the app switcher / when
  // resigning active so SMS/OTPs and call numbers are not readable
  // from the switcher snapshot. Removed on becoming active.
  private func registerPrivacyBlur() {
    let nc = NotificationCenter.default
    nc.addObserver(forName: UIApplication.willResignActiveNotification,
                   object: nil, queue: .main) { [weak self] _ in
      self?.showPrivacyBlur()
    }
    nc.addObserver(forName: UIApplication.didBecomeActiveNotification,
                   object: nil, queue: .main) { [weak self] _ in
      self?.privacyBlur?.removeFromSuperview()
      self?.privacyBlur = nil
    }
  }
  private func showPrivacyBlur() {
    guard privacyBlur == nil else { return }
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    var target: UIWindow?
    for scene in scenes {
      if let w = scene.windows.first(where: { $0.isKeyWindow }) {
        target = w; break
      }
      if target == nil { target = scene.windows.first }
    }
    guard let window = target ?? self.window else { return }
    let blur = UIVisualEffectView(
      effect: UIBlurEffect(style: .systemMaterialDark))
    blur.frame = window.bounds
    blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    let label = UILabel()
    label.text = "SIM Relay"
    label.textColor = .white
    label.font = UIFont.boldSystemFont(ofSize: 22)
    label.textAlignment = .center
    label.frame = blur.bounds
    label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    blur.contentView.addSubview(label)
    window.addSubview(blur)
    privacyBlur = blur
  }
  private func shareText(_ text: String, result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let top = self.topViewController() else {
        result(FlutterError(code: "NO_UI", message: "No view controller",
                            details: nil))
        return
      }
      let sheet = UIActivityViewController(activityItems: [text],
                                           applicationActivities: nil)
      if let pop = sheet.popoverPresentationController {
        pop.sourceView = top.view
        pop.sourceRect = CGRect(x: top.view.bounds.midX,
                                y: top.view.bounds.midY, width: 1, height: 1)
      }
      top.present(sheet, animated: true) { result(nil) }
    }
  }
  private func play(_ data: Data) -> Int {
    guard let graphFormat = graphFormat else { return 0 }
    let frames = AVAudioFrameCount(data.count / 2)
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: graphFormat, frameCapacity: frames),
          let out = buffer.floatChannelData else { return 0 }
    buffer.frameLength = frames
    var peak = 0
    data.withUnsafeBytes { raw in
      let src = raw.bindMemory(to: Int16.self)
      for i in 0..<Int(frames) { let v = Float(src[i]) / 32768.0; peak = max(peak, abs(Int(src[i]))); out[0][i] = v } // unity gain: AGC/soft-clip pumping = bzumm
    }
    // NEVER auto-start call audio here: a stray/late audio frame while
    // idle used to switch the microphone on (playAndRecord + input tap)
    // with nothing ever turning it off — the always-on mic indicator.
    // Mic runs only when Dart explicitly starts it for an active call.
    if callAudioActive && !engine.isRunning {
      // Session/engine died mid-call (!int): throttled restart so
      // downlink does not stay silent while frames keep arriving.
      let now = Date()
      if now.timeIntervalSince(lastEngineRestart) > 2 {
        lastEngineRestart = now
        _ = startAudio(force: true)
      }
    }
    guard callAudioActive, engine.isRunning else { return peak }
    // Route watchdog: if earpiece chosen but route flipped to Speaker
    // (route change / engine rebuild), force receiver again.
    if !effectiveSpeaker {
      let outs = AVAudioSession.sharedInstance().currentRoute.outputs
      if outs.contains(where: { $0.portType == .builtInSpeaker }) &&
         !outs.contains(where: { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .headphones }) {
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
      }
    }
    // Play-on-arrival v1.6.26 (regression fix): v1.6.25 primed 240ms
    // and STOPPED the player on underrun. Device result: Android and
    // iPhone-7 configs both went silent on XS, internet relay first
    // broken/delayed then silent. Downlink frames can arrive slower
    // than realtime / in bursts, so prime+stop = mostly silence, and
    // stop() discarding buffers can strand scheduledFrames at the cap
    // dropping every later frame. Restore the proven v1.6.24 audible
    // path: player already playing, each frame plays on arrival.
    // Backlog accounting is generation-guarded and self-heals: if no
    // completion callback for >1s while backlog is high, reset the
    // counter instead of dropping voice forever.
    // Low delay (user: voice lots delayed): backlog is delay.
    // >320ms scheduled = hearing old voice; flush to live edge:
    // stop discards stale buffers, generation guard ignores their
    // callbacks, then this newest frame plays immediately. Flush
    // ONLY on excess, never on underrun (that muted v1.6.25).
    if scheduledFrames > 5120 {
      flushes += 1
      player.stop()
      scheduledFrames = 0; playGeneration += 1; lastPlayedCallbackAt = Date()
    }
    scheduledFrames += Int(frames)
    let gen = playGeneration
    player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self = self, gen == self.playGeneration else { return }
        self.lastPlayedCallbackAt = Date()
        self.playedFrames += Int(frames)
        self.scheduledFrames = max(0, self.scheduledFrames - Int(frames))
        if self.scheduledFrames == 0 && self.callAudioActive { self.underruns += 1 }
        // Never player.stop() here: an empty playing node plays the
        // next scheduled frame immediately on arrival.
      }
    }
    if !player.isPlaying { player.play() }
    return peak
  }

}
class AudioStreamHandler: NSObject, FlutterStreamHandler {
  let onListen: (FlutterEventSink?) -> Void
  init(_ cb: @escaping (FlutterEventSink?) -> Void) { onListen = cb }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    onListen(events); return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? { onListen(nil); return nil }
}

// Full-screen QR scanner: live preview, first QR wins, Cancel returns nil.
class ScanViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  var onFinish: ((String?) -> Void)?
  private var session: AVCaptureSession?
  private var finished = false
  private var appeared = false
  private var pendingFinish: String??

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    let session = AVCaptureSession()
    self.session = session
    guard let device = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: device),
          session.canAddInput(input) else {
      finish(nil)
      return
    }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else { finish(nil); return }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
    output.metadataObjectTypes = [.qr]
    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    preview.frame = view.bounds
    view.layer.addSublayer(preview)
    let label = UILabel()
    label.text = "Point at the QR code on the S8 gateway screen"
    label.textColor = .white
    label.textAlignment = .center
    label.numberOfLines = 2
    label.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(label)
    let cancel = UIButton(type: .system)
    cancel.setTitle("Cancel", for: .normal)
    cancel.setTitleColor(.white, for: .normal)
    cancel.titleLabel?.font = UIFont.boldSystemFont(ofSize: 18)
    cancel.translatesAutoresizingMaskIntoConstraints = false
    cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
    view.addSubview(cancel)
    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
      label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
      label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
      cancel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
      cancel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
    ])
    DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    view.layer.sublayers?.first?.frame = view.bounds
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    appeared = true
    if let pending = pendingFinish {
      pendingFinish = nil
      finish(pending)
    }
  }

  @objc private func cancelTapped() { finish(nil) }

  func metadataOutput(_ output: AVCaptureMetadataOutput,
                      didOutput metadataObjects: [AVMetadataObject],
                      from connection: AVCaptureConnection) {
    guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          obj.type == .qr, let value = obj.stringValue else { return }
    finish(value)
  }

  private func finish(_ value: String?) {
    guard !finished else { return }
    // Camera setup can fail in viewDidLoad, before presentation finishes;
    // defer so we never return a result and then present a blank scanner.
    if !appeared {
      pendingFinish = value
      return
    }
    finished = true
    session?.stopRunning()
    if presentingViewController == nil {
      onFinish?(value)
    } else {
      dismiss(animated: true) { [weak self] in self?.onFinish?(value) }
    }
  }
}
