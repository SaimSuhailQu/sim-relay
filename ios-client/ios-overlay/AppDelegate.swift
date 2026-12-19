import Flutter
import UIKit
import AVFoundation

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

  override func application(_ application: UIApplication,
      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    // Superclass first: in scene-based Flutter scaffolds the window and root
    // view controller do not exist yet at this point, so touching them here
    // (the old force-cast) crashed the app on launch.
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    GeneratedPluginRegistrant.register(with: self)
    registerAudioChannels()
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
      case "start": self?.startAudio(); result(nil)
      case "stop": self?.stopAudio(); result(nil)
      case "keepalive_start": self?.startKeepalive(); result(nil)
      case "keepalive_stop": self?.stopKeepalive(); result(nil)
      case "play":
        if let data = call.arguments as? FlutterStandardTypedData { self?.play(data.data) }
        result(nil)
      case "set_speaker":
        // Echo-safe toggle: earpiece (override off) vs loudspeaker.
        let speaker = (call.arguments as? Bool) ?? true
        try? AVAudioSession.sharedInstance()
          .overrideOutputAudioPort(speaker ? .speaker : .none)
        result(nil)
      case "scan_qr":
        self?.startScan(result: result)
      default: result(FlutterMethodNotImplemented)
      }
    }
    let events = FlutterEventChannel(name: "simrelay/audio_in", binaryMessenger: binaryMessenger)
    events.setStreamHandler(AudioStreamHandler { [weak self] sink in self?.audioSink = sink })
  }

  private func startAudio() {
    guard let format = format, let graphFormat = graphFormat else { return }
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
    try? session.setActive(true)
    engine = AVAudioEngine(); player = AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: graphFormat)
    let input = engine.inputNode
    let inFormat = input.outputFormat(forBus: 0)
    guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
          let converter = AVAudioConverter(from: inFormat, to: format) else { return }
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 320, format: inFormat) { [weak self] buffer, _ in
      guard let self = self, let format = self.format,
            let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320) else { return }
      var error: NSError?
      converter.convert(to: out, error: &error) { _, status in status.pointee = .haveData; return buffer }
      if error == nil, let ch = out.int16ChannelData, out.frameLength > 0 {
        let data = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
        DispatchQueue.main.async { self.audioSink?(FlutterStandardTypedData(bytes: data)) }
      }
    }
    do { try engine.start() } catch { return }
    player.play()
  }
  // Background keepalive: silent looping playback keeps the app (and its
  // WebSocket) alive in the background so incoming calls/SMS can alert.
  // Costs some battery; user-toggleable in Settings, default ON.
  private func startKeepalive() {
    guard keepaliveEngine == nil, let format = graphFormat else { return }
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try? session.setActive(true)
    let eng = AVAudioEngine(); let node = AVAudioPlayerNode()
    eng.attach(node); eng.connect(node, to: eng.mainMixerNode, format: format)
    guard let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000) else { return }
    silent.frameLength = 16000 // 1s of silence, looped
    do { try eng.start() } catch { return }
    node.scheduleBuffer(silent, at: nil, options: .loops, completionHandler: nil)
    node.play()
    keepaliveEngine = eng; keepalivePlayer = node
  }
  private func stopKeepalive() {
    keepalivePlayer?.stop(); keepaliveEngine?.stop()
    keepalivePlayer = nil; keepaliveEngine = nil
  }
  private func stopAudio() {
    engine.inputNode.removeTap(onBus: 0); player.stop(); engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false)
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
  private func play(_ data: Data) {
    guard let graphFormat = graphFormat else { return }
    let frames = AVAudioFrameCount(data.count / 2)
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: graphFormat, frameCapacity: frames),
          let out = buffer.floatChannelData else { return }
    buffer.frameLength = frames
    data.withUnsafeBytes { raw in
      let src = raw.bindMemory(to: Int16.self)
      for i in 0..<Int(frames) { out[0][i] = Float(src[i]) / 32768.0 }
    }
    if !engine.isRunning { startAudio() }
    guard engine.isRunning else { return }
    player.scheduleBuffer(buffer, completionHandler: nil)
    if !player.isPlaying { player.play() }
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
