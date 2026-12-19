import Flutter
import UIKit
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var engine = AVAudioEngine()
  private var player = AVAudioPlayerNode()
  private var audioSink: FlutterEventSink?
  private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

  override func application(_ application: UIApplication,
      didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    let controller = window?.rootViewController as! FlutterViewController
    let method = FlutterMethodChannel(name: "simrelay/audio", binaryMessenger: controller.binaryMessenger)
    method.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "start": self?.startAudio(); result(nil)
      case "stop": self?.stopAudio(); result(nil)
      case "play":
        if let data = call.arguments as? FlutterStandardTypedData { self?.play(data.data) }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
    let events = FlutterEventChannel(name: "simrelay/audio_in", binaryMessenger: controller.binaryMessenger)
    events.setStreamHandler(AudioStreamHandler { [weak self] sink in self?.audioSink = sink })
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func startAudio() {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth])
    try? session.setActive(true)
    engine = AVAudioEngine(); player = AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    let input = engine.inputNode
    let inFormat = input.outputFormat(forBus: 0)
    guard let converter = AVAudioConverter(from: inFormat, to: format) else { return }
    input.installTap(onBus: 0, bufferSize: 320, format: inFormat) { [weak self] buffer, _ in
      guard let self = self else { return }
      let out = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: 320)!
      var error: NSError?
      converter.convert(to: out, error: &error) { _, status in status.pointee = .haveData; return buffer }
      if let ch = out.int16ChannelData {
        let data = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
        DispatchQueue.main.async { self.audioSink?(FlutterStandardTypedData(bytes: data)) }
      }
    }
    try? engine.start(); player.play()
  }
  private func stopAudio() {
    engine.inputNode.removeTap(onBus: 0); player.stop(); engine.stop()
    try? AVAudioSession.sharedInstance().setActive(false)
  }
  private func play(_ data: Data) {
    let frames = AVAudioFrameCount(data.count / 2)
    guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
    buffer.frameLength = frames
    data.withUnsafeBytes { raw in
      if let base = raw.baseAddress, let ch = buffer.int16ChannelData {
        memcpy(ch[0], base, data.count)
      }
    }
    if !engine.isRunning { startAudio() }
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
