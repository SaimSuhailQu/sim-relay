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
